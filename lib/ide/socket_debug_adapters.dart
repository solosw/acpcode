import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../debug/common/debug_types.dart';
import '../debug/session/debug_adapter.dart';
import '../debug/session/debug_session.dart';
import '../debug/session/stream_debug_adapter.dart';
import '../kernel/claude_code/claude_environment.dart';
import 'debug_tools.dart';
import 'managed_runtimes.dart';

// js-debug's startDebugging request identifies a target pending in the same
// server. Each child gets a new connection, owned by its own session.
final _jsServers = Expando<_AdapterServer>();

DebugAdapterTransport socketDebugAdapter(
  String type,
  String cwd, {
  DebugSession? session,
  DebugTools? tools,
}) {
  if (type == 'go') return _AdapterServer('dlv', cwd, tools);
  if (type != 'node' && type != 'pwa-node') {
    throw ArgumentError.value(type, 'type');
  }
  final parent = session?.parentSession;
  if (parent != null) {
    final server = _jsServers[parent];
    if (server == null || server._stopping != null || server._socket == null) {
      throw StateError('The parent js-debug server is no longer running.');
    }
    _jsServers[session!] = server;
    return SocketDebugAdapterTransport(_loopback, server._socket!.port);
  }
  final server = _AdapterServer('js-debug-adapter', cwd, tools);
  if (session != null) _jsServers[session] = server;
  return server;
}

const _loopback = '127.0.0.1';

final class _AdapterServer extends EmitterDebugAdapterTransport
    implements DebugAdapterStartup {
  @override
  Duration get startTimeout =>
      tools == null ? const Duration(seconds: 30) : const Duration(minutes: 10);

  _AdapterServer(this.tool, this.cwd, this.tools);
  final DebugTools? tools;

  final String tool;
  final String cwd;
  Process? _process;
  SocketDebugAdapterTransport? _socket;
  final _ready = Completer<int?>();
  Future<void>? _stopping;
  String _diagnostic = '';

  Future<void> _launch() async {
    final env = Map.of(await ClaudeEnvironment.of());
    final go = tool == 'dlv';
    final variable = go ? 'BAOCODE_DLV' : 'BAOCODE_JS_DEBUG';
    final installer = tools != null && await autoInstallTools() ? tools : null;
    final separator = Platform.isWindows ? ';' : ':';
    // Never search '.' or workspace bins for the adapter or its runtime.
    final root = await Directory(cwd).resolveSymbolicLinks();
    bool inProject(String file) =>
        p.equals(root, file) || p.isWithin(root, file);
    final dirs = <String>[];
    Future<void> setPath() async {
      final path = env['PATH'] ?? env['Path'] ?? '';
      dirs.clear();
      for (final dir in path.split(separator)) {
        if (!p.isAbsolute(dir)) continue;
        try {
          if (!inProject(await Directory(dir).resolveSymbolicLinks())) {
            dirs.add(dir);
          }
        } on FileSystemException {
          // A PATH entry that no longer exists.
        }
      }
      env['PATH'] = dirs.join(separator);
    }

    await setPath();
    Future<String?> resolve(String name) async {
      for (final dir in dirs) {
        final file = File(p.join(dir, Platform.isWindows ? '$name.exe' : name));
        if (await file.exists() &&
            !inProject(await file.resolveSymbolicLinks())) {
          return file.path;
        }
      }
      return null;
    }

    final selected = env[variable];
    String? executable;
    if (selected != null && selected.isNotEmpty) {
      if (!p.isAbsolute(selected) || !await File(selected).exists()) {
        throw StateError(
          '$variable must point to an existing absolute file: $selected',
        );
      }
      executable = selected;
    } else {
      executable = await resolve(tool);
    }
    final runtime = go ? 'go' : 'node';
    var binary = await resolve(runtime);
    if (installer != null && _stopping == null) {
      if (binary == null) {
        installer.notify('Preparing $runtime…');
        final managed = await ManagedRuntimes.current.ensure({runtime});
        env['PATH'] = managed['PATH'] ?? managed['Path'] ?? '';
        await setPath();
        binary = await resolve(runtime);
        if (binary == null) {
          throw StateError('Cannot find $runtime outside the project.');
        }
      }
      if (_stopping != null) return;
      executable ??= go
          ? await installer.delve(binary, env)
          : await installer.jsDebug();
    }
    if (executable == null) {
      final hint = go
          ? 'Install Delve (go install github.com/go-delve/delve/cmd/dlv@latest) or set $variable.'
          : 'Install vscode-js-debug or set $variable to its src/dapDebugServer.js.';
      throw StateError('Cannot find $tool on PATH. $hint');
    }
    // Delve otherwise prefers Command Line Tools' debugserver, which can
    // hang on launch when it is older than the selected Xcode.
    if (go && Platform.isMacOS && !env.containsKey('DELVE_DEBUGSERVER_PATH')) {
      final selected = await Process.run('/usr/bin/xcode-select', ['-p']);
      if (selected.exitCode == 0) {
        final server = p.normalize(
          p.join(
            (selected.stdout as String).trim(),
            '..',
            'SharedFrameworks/LLDB.framework/Versions/A/Resources/debugserver',
          ),
        );
        if (await File(server).exists()) env['DELVE_DEBUGSERVER_PATH'] = server;
      }
    }
    final script = !go && p.extension(executable).toLowerCase() == '.js';
    final command = script
        ? binary ?? (throw StateError('Install Node.js to run js-debug.'))
        : executable;
    if (_stopping != null) return;
    _spawning = true;
    final process = _process = await Process.start(
      command,
      go
          ? ['dap', '--listen=$_loopback:0']
          : [if (script) executable, '0', _loopback],
      workingDirectory: cwd,
      environment: env,
      includeParentEnvironment: false,
    );
    final banner = go
        ? 'DAP server listening at: '
        : 'Debug server listening at ';
    void read(String line) {
      if (_ready.isCompleted) return;
      final prefix = '$banner$_loopback:';
      if (line.startsWith(prefix)) {
        final port = int.tryParse(line.substring(prefix.length));
        if (port != null && port > 0 && port <= 65535) {
          _ready.complete(port);
          return;
        }
      }
      if (line.isNotEmpty) _diagnostic = line;
    }

    for (final stream in [process.stdout, process.stderr]) {
      stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(read, onError: fireError);
    }
    unawaited(
      process.exitCode.then((code) {
        _process = null;
        if (!_ready.isCompleted) {
          _diagnostic = 'exit $code: $_diagnostic';
          _ready.complete(null);
        }
      }),
    );
  }

  bool _spawning = false;
  Future<void>? _launching;

  @override
  Future<void> start() async {
    try {
      await (_launching = _launch());
      final port = await _ready.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => null,
      );
      if (port == null || _stopping != null) {
        throw StateError('$tool did not start on $_loopback. $_diagnostic');
      }
      final socket = _socket = SocketDebugAdapterTransport(_loopback, port);
      socket.onMessage(acceptMessage);
      socket.onError(fireError);
      socket.onExit((code) {
        if (_stopping == null) {
          fireExit(code);
          unawaited(stop());
        }
      });
      await socket.start();
      if (_stopping != null) {
        socket.dispose();
        throw StateError('$tool stopped before connecting.');
      }
    } on Object {
      await stop();
      rethrow;
    }
  }

  @override
  void send(Json message) {
    // The standalone server understands pwa-node; VS Code normally maps
    // the legacy node alias before the adapter sees it.
    if (tool == 'js-debug-adapter' && message['type'] == 'request') {
      final key = switch (message['command']) {
        'initialize' => 'adapterID',
        'launch' || 'attach' => 'type',
        _ => null,
      };
      final arguments = message.obj('arguments');
      if (key != null && arguments?[key] == 'node') {
        message = {
          ...message,
          'arguments': {...?arguments, key: 'pwa-node'},
        };
      }
    }
    _socket?.send(message);
  }

  @override
  Future<void> stop() => _stopping ??= _stop();

  Future<void> _stop() async {
    if (!_ready.isCompleted) _ready.complete(null);
    try {
      // A shared tool download can finish without this session. Only a
      // process spawn already in flight needs waiting on to avoid leaking it.
      if (_spawning) await _launching;
    } on Object {
      // start() reports the launch failure.
    }
    _socket?.dispose();
    final process = _process;
    if (process == null) return;
    // On macOS a cancelled Delve launch can leave debugserver waiting
    // for authorization with its own child suspended. Only clean up that
    // server's children, never an independently running attach target.
    if (Platform.isMacOS && tool == 'dlv') {
      try {
        final servers = await Process.run('/usr/bin/pgrep', [
          '-P',
          '${process.pid}',
          '-x',
          'debugserver',
        ]);
        for (final pid in const LineSplitter().convert(
          servers.stdout as String,
        )) {
          if (_process == null || int.tryParse(pid) == null) continue;
          await Process.run('/usr/bin/pkill', ['-KILL', '-P', pid]);
          await Process.run('/usr/bin/pkill', [
            '-KILL',
            '-P',
            '${process.pid}',
            '-x',
            'debugserver',
          ]);
        }
      } on ProcessException {
        // Terminate the adapter itself even if the utilities are unavailable.
      }
    }
    process.kill();
    await process.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return process.exitCode;
      },
    );
  }

  @override
  void dispose() {
    unawaited(stop());
    super.dispose();
  }
}

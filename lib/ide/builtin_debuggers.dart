import 'dart:io';

import 'package:path/path.dart' as p;

import '../base/uri.dart' show VsUri;
import '../debug/common/debug_types.dart';
import '../debug/service/debug_configuration_manager.dart';
import '../debug/service/debug_service.dart';
import '../debug/service/debugger.dart';
import '../debug/session/debug_adapter.dart';
import '../debug/session/debug_session.dart';
import '../debug/session/stream_debug_adapter.dart';
import '../kernel/claude_code/claude_environment.dart';
import 'debug_tools.dart';
import 'java_debug_adapter.dart';
import 'managed_runtimes.dart';
import 'lsp/language_features.dart';
import 'project_environment.dart';
import 'socket_debug_adapters.dart';

const _debuggers = {
  'debugpy': ('Python', ['python']),
  'dart': ('Dart', ['dart']),
  'flutter': ('Flutter', <String>[]),
  'pwa-node': (
    'Node.js',
    [
      'javascript',
      'typescript',
      'javascriptreact',
      'typescriptreact',
      'jsx',
      'tsx',
    ],
  ),
  'go': ('Go', ['go']),
  'java': ('Java', ['java']),
  'lldb': (
    'LLDB',
    ['c', 'cpp', 'rust', 'swift', 'objective-c', 'objective-cpp'],
  ),
};

/// A first F5 may arrive while the language catalog is still loading.
String? debugLanguageFor(String file) =>
    switch (p.extension(file).toLowerCase()) {
      '.py' || '.pyw' => 'python',
      '.dart' => 'dart',
      '.js' || '.mjs' || '.cjs' => 'javascript',
      '.ts' || '.mts' || '.cts' => 'typescript',
      '.jsx' => 'javascriptreact',
      '.tsx' => 'typescriptreact',
      '.go' => 'go',
      '.java' => 'java',
      '.rs' => 'rust',
      '.swift' => 'swift',
      '.c' || '.h' => 'c',
      '.cc' || '.cpp' || '.cxx' || '.hpp' => 'cpp',
      _ => null,
    };

void registerBuiltinDebuggers(
  DebugService service,
  LanguageFeatures? languages, {
  DebugTools? tools,
}) {
  final factory = _BuiltinAdapters(service, languages, tools);
  service.registry.setExtensions([
    DebuggerExtension(
      id: 'baocode.debug',
      isBuiltin: true,
      debuggers: [
        for (final MapEntry(:key, :value) in _debuggers.entries)
          {'type': key, 'label': value.$1, 'languages': value.$2},
      ],
      breakpoints: [
        for (final (_, languages) in _debuggers.values)
          for (final id in languages) {'language': id},
      ],
    ),
  ]);
  service.registry.registerDebugAdapterFactory(
    _debuggers.keys.toList(),
    factory,
  );
  final providers = service.configurationManager.providers;
  for (final MapEntry(:key, :value) in const {
    'python': 'debugpy',
    'node': 'pwa-node',
    'lldb-dap': 'lldb',
  }.entries) {
    providers.register(
      DebugConfigurationProvider(
        type: key,
        resolveDebugConfiguration: (_, config, _) async => {
          ...config,
          'type': value,
        },
      ),
    );
  }
  for (final MapEntry(key: type, value: (label, _)) in _debuggers.entries) {
    final initial = <String, Object?>{
      'type': type,
      'name': '$label: Launch',
      'request': 'launch',
      'program': switch (type) {
        'lldb' => r'${workspaceFolder}/build/program',
        'flutter' => r'${workspaceFolder}/lib/main.dart',
        _ => r'${file}',
      },
    };
    providers.register(
      DebugConfigurationProvider(
        type: type,
        provideDebugConfigurations: (_, _) async => [cloneJson(initial)],
        resolveDebugConfiguration: (_, config, _) async {
          final launch = config['request'] != 'attach';
          final needsProgram =
              launch &&
              ![
                'program',
                'module',
                if (type == 'pwa-node') 'runtimeExecutable',
                'code',
                '__pendingTargetId',
              ].any(config.containsKey);
          if (needsProgram && type == 'lldb') {
            final program = await service.host.showInputBox(
              prompt: 'Path to the compiled executable',
            );
            if (program == null || program.isEmpty) return null;
            config['program'] = program;
          }
          return <String, Object?>{
            'type': type,
            'name': initial['name'],
            'request': 'launch',
            if (needsProgram) 'program': initial['program'],
            ...config,
          };
        },
        resolveDebugConfigurationWithSubstitutedVariables: (
          folder,
          config,
          _,
        ) => factory.configure(folder, config),
      ),
    );
  }
}

final class _BuiltinAdapters implements DebugAdapterFactory {
  _BuiltinAdapters(this.service, this.languages, this.tools);
  final DebugTools? tools;
  final LanguageFeatures? languages;
  final DebugService service;
  Map<String, String>? _environment;

  @override
  Future<Json> substituteVariables(
    DebugWorkspaceFolder? folder,
    Json config,
  ) async => config;

  @override
  Future<int?> runInTerminal(Json args, String sessionId) =>
      service.host.runInTerminal(args, sessionId);

  // debugpy accepts an interpreter alone or a command with interpreter flags.
  String? _pythonCommand(Json config) => switch (config['python']) {
    [final String executable, ...] => executable,
    final String executable => executable,
    _ => config.str('pythonPath'),
  };

  // Resolve tools only after workspace trust and launch.json substitution.
  Future<Json?> configure(VsUri? folder, Json config) async {
    if (config.containsKey('__pendingTargetId')) return config;
    final host = service.host;
    final workspace =
        (folder ??
                host.lastActiveWorkspaceRoot ??
                host.workspaceFolders.first.uri)
            .fsPath(windows: host.isWindows);
    final cwd = p.normalize(p.join(workspace, config.str('cwd') ?? ''));
    final program = config.str('program');
    final file = program == null
        ? host.activeEditor?.uri.fsPath(windows: host.isWindows)
        : p.normalize(p.join(cwd, program));
    final project =
        program == null &&
            config.containsKey('cwd') &&
            (config.containsKey('module') ||
                config.containsKey('runtimeExecutable')) &&
            (p.equals(cwd, workspace) || p.isWithin(workspace, cwd))
        ? await ProjectEnvironment.forFolder(workspace, cwd)
        : await ProjectEnvironment.resolve(workspace, file: file);
    config['cwd'] = config.containsKey('cwd') ? cwd : project.root;
    if (program != null) config['program'] = file;
    _environment ??= await ClaudeEnvironment.of();
    final launch = config['request'] == 'launch';
    switch (config['type']) {
      case 'java':
        config['program'] ??= file;
        return configureJavaDebug(languages, config, tools: tools);
      case 'debugpy':
        if (!launch && config['connect'] != null) return config;
        var python = _pythonCommand(config) ?? project.python;
        final installer = tools;
        config.remove('__baocodeDebugpy');
        if (installer != null && await autoInstallTools()) {
          if (python == null) {
            final runtimes = ManagedRuntimes.current;
            python = await runtimes.which('python3', _environment!);
            if (python == null && Platform.isWindows) {
              python = await runtimes.which('python', _environment!);
            }
            if (python == null) {
              installer.notify('Preparing Python 3…');
              final env = await runtimes.ensure({'python3'});
              python =
                  await runtimes.which('python3', env) ??
                  (throw StateError('Cannot find Python 3.'));
            }
          }
          final adapter = await installer.debugpy(
            config.str('debugAdapterPython') ?? python,
            config['cwd'] as String,
            _environment!,
          );
          if (adapter != null) config['__baocodeDebugpy'] = adapter;
        }
        config['python'] ??=
            python ?? (Platform.isWindows ? 'python' : 'python3');
        if (launch) config['console'] ??= 'internalConsole';
      case 'pwa-node':
        if (launch) config['console'] ??= 'internalConsole';
      case 'go':
        if (launch) {
          config['mode'] ??= file?.endsWith('_test.go') == true
              ? 'test'
              : 'debug';
          config['outputMode'] ??= 'remote';
        }
      case 'dart':
      case 'flutter':
        final pubspec = File(p.join(project.root, 'pubspec.yaml'));
        if (config['type'] == 'dart' &&
            (config['flutterMode'] != null ||
                (await pubspec.exists() &&
                    RegExp(
                      r'^\s+sdk:\s*flutter\s*(?:#.*)?$',
                      multiLine: true,
                    ).hasMatch(await pubspec.readAsString())))) {
          config['type'] = 'flutter';
        }
        if (config['type'] == 'flutter') {
          config['flutterExecutable'] ??=
              project.flutter ??
              (Platform.isWindows ? 'flutter.bat' : 'flutter');
        } else {
          config['dartExecutable'] ??=
              project.dart ?? (Platform.isWindows ? 'dart.exe' : 'dart');
        }
    }
    return config;
  }

  @override
  DebugAdapterTransport createDebugAdapter(DebugSession session) {
    final config = session.configuration;
    final type = config.str('type')!;
    final cwd =
        config.str('cwd') ??
        service.host.workspaceFolders.first.uri.fsPath(
          windows: Platform.isWindows,
        );
    if (type == 'java') return javaDebugAdapter(languages, config);
    // debugpy.listen() already hosts a DAP adapter for the target process.
    if (type == 'debugpy' &&
        config['request'] == 'attach' &&
        config['connect'] != null) {
      final connect = config.obj('connect');
      final host = connect?.str('host') ?? '127.0.0.1';
      final port = connect?['port'];
      if (port is! int ||
          port < 1 ||
          port > 65535 ||
          (host != 'localhost' &&
              InternetAddress.tryParse(host)?.isLoopback != true)) {
        throw StateError(
          'Python attach requires a local connect.host and a valid connect.port.',
        );
      }
      return SocketDebugAdapterTransport(host, port);
    }
    if (type == 'pwa-node' || type == 'go') {
      return socketDebugAdapter(type, cwd, session: session, tools: tools);
    }
    final (command, args) = switch (type) {
      'debugpy' => (
        config.str('debugAdapterPython') ?? _pythonCommand(config)!,
        [
          if (config.str('__baocodeDebugpy') case final adapter?)
            adapter
          else ...[
            '-m',
            'debugpy.adapter',
          ],
        ],
      ),
      'dart' || 'flutter' => (
        config.str('${type}Executable')!,
        [
          'debug_adapter',
          if (config.str('program')?.endsWith('_test.dart') == true) '--test',
        ],
      ),
      'lldb' when Platform.isMacOS => ('/usr/bin/xcrun', ['lldb-dap']),
      'lldb' => ('lldb-dap', <String>[]),
      _ => throw UnsupportedError(type),
    };
    return StdioDebugAdapterTransport(
      command,
      args,
      workingDirectory: cwd,
      environment: _environment,
      onStderr: (text) {
        if (type == 'debugpy' &&
            text.contains('No module named') &&
            text.contains('debugpy')) {
          service.host.showError(
            'Install debugpy in the selected interpreter: "$command" -m pip install debugpy',
          );
        }
      },
    );
  }
}

import 'dart:io';

import 'package:path/path.dart' as p;

import '../debug/common/debug_types.dart';
import '../debug/session/debug_adapter.dart';
import '../debug/session/stream_debug_adapter.dart';
import 'debug_tools.dart';
import 'lsp/language_features.dart';
import 'lsp/local_lsp_manager.dart';
import 'lsp/lsp_client.dart';

Future<LspClient> _client(
  LanguageFeatures? languages,
  Json config, {
  DebugTools? tools,
}) {
  final file = config.str('program');
  if (languages is! LocalLspManager ||
      file == null ||
      !p.isAbsolute(file) ||
      !file.endsWith('.java')) {
    throw StateError('Open a local .java file in Fast IDE to debug Java.');
  }
  return languages.javaDebugClient(file, tools: tools);
}

Future<Object?> _command(LspClient client, String name, List<Object?> args) =>
    client.request('workspace/executeCommand', {
      'command': name,
      'arguments': args,
    });

/// JDT LS owns the imported project. Ask it for the runtime classpath instead
/// of guessing a Maven, Gradle or Eclipse build output directory.
Future<Json> configureJavaDebug(
  LanguageFeatures? languages,
  Json config, {
  DebugTools? tools,
}) async {
  final client = await _client(languages, config, tools: tools);
  if (config['request'] == 'attach') {
    config['hostName'] ??= 'localhost';
    if (!_validPort(config['port'])) {
      throw StateError(
        'Set port to the Java process JDWP port in launch.json.',
      );
    }
    return config;
  }
  final uri = Uri.file(config.str('program')!).toString();
  if (config['mainClass'] == null) {
    final result = await _command(client, 'vscode.java.resolveMainClass', [
      uri,
    ]);
    final candidates = [
      if (result is List)
        for (final entry in result.whereType<Map>())
          if (entry['mainClass'] is String &&
              (entry['filePath'] == null ||
                  entry['filePath'] == config['program'] ||
                  entry['filePath'] == uri))
            entry,
    ];
    if (candidates.length != 1) {
      throw StateError(
        'Specify a unique fully qualified mainClass in launch.json.',
      );
    }
    config['mainClass'] = candidates.single['mainClass'];
    config['projectName'] ??= candidates.single['projectName'];
  }
  if (config['classPaths'] == null && config['modulePaths'] == null) {
    final build = await client.request(
      'java/buildWorkspace',
      false,
      timeout: const Duration(minutes: 2),
    );
    if (build != 1) {
      throw StateError(
        'JDT LS could not build the Java project. Check Problems.',
      );
    }
    final result = await _command(client, 'java.project.getClasspaths', [
      uri,
      '{"scope":"runtime"}',
    ]);
    if (result is Map) {
      for (final name in ['classPaths', 'modulePaths']) {
        final entries = result[name.toLowerCase()];
        if (entries is List && entries.isNotEmpty) {
          config[name] = entries.cast<String>();
        }
      }
    }
    if (config['classPaths'] == null && config['modulePaths'] == null) {
      throw StateError(
        'JDT LS returned no runtime paths. Specify classPaths in launch.json.',
      );
    }
  }
  config['console'] ??= 'internalConsole';
  return config;
}

bool _validPort(Object? port) => port is int && port > 0 && port <= 65535;

DebugAdapterTransport javaDebugAdapter(
  LanguageFeatures? languages,
  Json config,
) => _JavaDebugAdapter(languages, config);

/// The plugin starts a loopback listener in JDT LS. Disconnecting from it
/// must leave the language server available to editors and other sessions.
final class _JavaDebugAdapter extends EmitterDebugAdapterTransport {
  _JavaDebugAdapter(this.languages, this.config);
  final LanguageFeatures? languages;
  final Json config;
  SocketDebugAdapterTransport? _socket;
  bool _stopped = false;

  @override
  Future<void> start() async {
    final client = await _client(languages, config);
    if (_stopped) throw StateError('Java debugging cancelled.');
    final command = client.commands.contains('java.debug.startDebugSession')
        ? 'java.debug.startDebugSession'
        : 'vscode.java.startDebugSession';
    final result = await _command(client, command, const []);
    final port = result is String ? int.tryParse(result.trim()) : result;
    if (!_validPort(port)) {
      throw StateError('Invalid DAP port from JDT LS: $result');
    }
    if (_stopped) throw StateError('Java debugging cancelled.');
    final socket = _socket = SocketDebugAdapterTransport(
      InternetAddress.loopbackIPv4.address,
      port as int,
    );
    socket.onMessage(acceptMessage);
    socket.onError(fireError);
    socket.onExit(fireExit);
    try {
      await socket.start();
      if (_stopped) throw StateError('Java debugging cancelled.');
    } on Object {
      socket.dispose();
      rethrow;
    }
  }

  @override
  void send(Json message) => _socket?.send(message);

  @override
  Future<void> stop() async {
    _stopped = true;
    _socket?.dispose();
    _socket = null;
  }

  @override
  void dispose() {
    _stopped = true;
    _socket?.dispose();
    super.dispose();
  }
}

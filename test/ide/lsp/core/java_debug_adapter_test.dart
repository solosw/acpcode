import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/ide/debug_tools.dart';
import 'package:baocode/ide/java_debug_adapter.dart';
import 'package:baocode/ide/lsp/catalog/bundled_lsp_catalog.dart';
import 'package:baocode/ide/lsp/catalog/standard_lsp.dart';
import 'package:baocode/ide/lsp/json_rpc.dart';
import 'package:baocode/ide/lsp/local_lsp_manager.dart';
import 'package:baocode/ide/lsp/lsp_process.dart';
import 'package:baocode/ide/lsp/packs/lsp_user_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../../fixtures/lsp/fake_lsp.dart';

class _JdtProcess implements LspProcess {
  _JdtProcess(this.pid, String command) {
    rpc = JsonRpcConnection(input.stream, output.add)
      ..onRequest('initialize', (params) {
        options = (params as Map)['initializationOptions'] as Map;
        return {
          'capabilities': {
            'textDocumentSync': 2,
            'executeCommandProvider': {
              'commands': [command],
            },
          },
        };
      })
      ..onRequest('java/buildWorkspace', (params) {
        expect(params, false);
        return buildStatus;
      })
      ..onRequest('workspace/executeCommand', (params) {
        calls.add(params as Map);
        switch (params['command']) {
          case 'vscode.java.resolveMainClass':
            return [
              {'mainClass': 'app.Main', 'projectName': 'module'},
            ];
          case 'java.project.getClasspaths':
            return {
              'classpaths': ['/bin'],
              'modulepaths': ['/modules'],
            };
          default:
            expect(params['command'], command);
            return port;
        }
      })
      ..onRequest('shutdown', (_) => null)
      ..onNotification('exit', (_) => kill());
  }

  late final JsonRpcConnection rpc;
  late Map options;
  int buildStatus = 1;
  Object port = 0;
  final calls = <Map>[];
  final input = StreamController<List<int>>();
  final output = StreamController<List<int>>();
  final exit = Completer<int>();
  @override
  final int pid;
  @override
  Stream<List<int>> get stdout => output.stream;
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  void write(List<int> bytes) => input.add(bytes);
  @override
  Future<void> closeStdin() => input.close();
  @override
  Future<int> get exitCode => exit.future;
  @override
  bool get stopRequested => exit.isCompleted;
  @override
  void kill({bool force = false}) {
    if (stopRequested) return;
    exit.complete(0);
    input.close();
    output.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late String root;
  late String source;
  late String jar;
  late LocalLspManager manager;
  late BundledLspCatalog catalog;
  late File settings;
  late String command;
  final processes = <_JdtProcess>[];

  Future<void> configure(String? path) async {
    settings.writeAsStringSync(
      jsonEncode({
        'javaDebugJar': ?path,
        'servers': {
          'jdtls': {
            'command': 'jdtls',
            'initializationOptions': {
              'bundles': ['existing.jar'],
            },
          },
        },
        'languages': {
          'java': {
            'servers': ['jdtls'],
          },
        },
      }),
    );
    await catalog.load();
    manager.reloadCatalog();
  }

  setUp(() async {
    temp = Directory(
      Directory.systemTemp
          .createTempSync('java-debug')
          .resolveSymbolicLinksSync(),
    );
    root = p.join(temp.path, 'project');
    Directory(root).createSync();
    source = p.join(root, 'Main.java');
    jar = p.join(temp.path, 'java-debug.jar');
    File(jar).createSync();
    settings = File(p.join(temp.path, 'lsp.json'));
    command = 'vscode.java.startDebugSession';
    processes.clear();
    catalog = BundledLspCatalog(overlays: [LspUserSettings(settings.path)]);
    manager = LocalLspManager(
      root,
      LoadingLspCatalog()..loaded = catalog,
      FakeProvider(),
      startProcess: (launch) async {
        expect(launch.serverId, 'jdtls');
        final process = _JdtProcess(processes.length + 1, command);
        processes.add(process);
        return process;
      },
    );
    await configure(jar);
  });

  tearDown(() async {
    await manager.shutdown();
    temp.deleteSync(recursive: true);
  });

  test(
    'first Java debug loads a private bundle and restarts JDT LS once',
    () async {
      await configure(null);
      final tools = DebugTools(temp.path, (message) => fail(message));
      File(tools.javaDebugPath).createSync(recursive: true);
      manager.openDocument(source, 'class Main {}');
      for (var i = 0; i < 2; i++) {
        final config = await configureJavaDebug(manager, {
          'program': source,
          'request': 'launch',
        }, tools: tools);
        expect(config['mainClass'], 'app.Main');
      }
      expect(processes, hasLength(2));
      expect(processes.first.stopRequested, isTrue);
      expect(processes.last.options['bundles'], [
        'existing.jar',
        tools.javaDebugPath,
      ]);
    },
  );

  test('reuses the open JDT LS, resolves launch, exchanges DAP and leaves the server alive', () async {
    manager.openDocument(source, 'class Main {}');
    final config = await configureJavaDebug(manager, {
      'program': source,
      'request': 'launch',
    });
    final process = processes.single;
    expect(process.options['bundles'], ['existing.jar', jar]);
    expect(
      process.options['extendedClientCapabilities'],
      containsPair('classFileContentsSupport', true),
    );
    expect(config['mainClass'], 'app.Main');
    expect(config['projectName'], 'module');
    expect(config['classPaths'], ['/bin']);
    expect(config['modulePaths'], ['/modules']);
    expect(process.calls.last['arguments'], [
      Uri.file(source).toString(),
      '{"scope":"runtime"}',
    ]);
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    process.port = '${listener.port}';
    final connection = listener.first;
    final adapter = javaDebugAdapter(manager, config);
    addTearDown(adapter.dispose);
    await adapter.start();
    final peer = await connection;
    addTearDown(peer.destroy);
    expect(process.calls.last['command'], command);
    final response = Completer<Map>();
    adapter.onMessage(response.complete);
    peer.listen((bytes) => peer.add(bytes));
    final request = {'type': 'request', 'seq': 1, 'command': 'initialize'};
    adapter.send(request);
    expect(await response.future.timeout(const Duration(seconds: 2)), request);
    await configure(jar);
    expect(process.stopRequested, isFalse);
    await adapter.stop();
    expect(processes, hasLength(1));
    expect(process.stopRequested, isFalse);
    expect(await manager.javaDebugClient(source), isNotNull);
  });

  test('blocks local, linked, missing and relative JARs and removes authorization on reload', () async {
    manager.openDocument(source, '');
    await manager.javaDebugClient(source);
    final local = File(p.join(root, 'bad.jar'))..createSync();
    final link = Link(p.join(temp.path, 'link.jar'));
    if (!Platform.isWindows) link.createSync(local.path);
    for (final path in [
      local.path,
      if (!Platform.isWindows) link.path,
      '$jar.missing.jar',
      'relative.jar',
      null,
    ]) {
      await configure(path);
      await expectLater(manager.javaDebugClient(source), throwsStateError);
      expect(processes.last.options['bundles'], ['existing.jar']);
    }
    expect(processes.first.stopRequested, isTrue);
  });

  test('attach skips project build, uses the advertised command, rejects invalid ports', () async {
    command = 'java.debug.startDebugSession';
    manager.openDocument(source, '');
    final config = await configureJavaDebug(manager, {
      'program': source,
      'request': 'attach',
      'port': 5005,
    });
    expect(config['hostName'], 'localhost');
    final process = processes.single;
    expect(process.calls, isEmpty);
    process.port = 65536;
    final adapter = javaDebugAdapter(manager, config);
    addTearDown(adapter.dispose);
    await expectLater(adapter.start(), throwsStateError);
    expect(process.calls.single['command'], command);
    await expectLater(
      configureJavaDebug(manager, {...config, 'port': 0}),
      throwsStateError,
    );
  });

  test(
    'rejects unopened files and failed builds, accepts explicit runtime paths',
    () async {
      final config = {
        'program': source,
        'request': 'launch',
        'mainClass': 'app.Main',
      };
      await expectLater(configureJavaDebug(manager, config), throwsStateError);
      manager.openDocument(source, '');
      await manager.javaDebugClient(source);
      processes.single.buildStatus = 2;
      await expectLater(configureJavaDebug(manager, config), throwsStateError);
      final resolved = await configureJavaDebug(manager, {
        ...config,
        'classPaths': ['/out'],
      });
      expect(resolved['classPaths'], ['/out']);
      expect(processes.single.calls, isEmpty);
    },
  );
}

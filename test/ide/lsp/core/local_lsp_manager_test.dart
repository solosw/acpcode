@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/ide/lsp/catalog/bundled_lsp_catalog.dart';
import 'package:baocode/ide/lsp/catalog/standard_lsp.dart';
import 'package:baocode/ide/lsp/language_features.dart';
import 'package:baocode/ide/lsp/local_lsp_manager.dart';
import 'package:baocode/ide/lsp/lsp_process.dart';
import 'package:baocode/ide/lsp/lsp_process_io.dart';
import 'package:baocode/ide/lsp/lsp_protocol.dart';
import 'package:baocode/ide/lsp/lsp_server_definition.dart';
import 'package:baocode/ide/lsp/packs/lsp_user_settings.dart';
import 'package:baocode/ide/managed_runtimes.dart';
import 'package:baocode/ide/project_environment.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/platform/child_process_registry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../../fixtures/lsp/fake_lsp.dart';

class _Runtimes extends ManagedRuntimes {
  _Runtimes(String root) : super(root: root);
  final requests = <Set<String>>[];

  @override
  Future<Map<String, String>> ensure(Set<String> tools) async {
    requests.add(tools);
    return {'PATH': '/private/tools/bin'};
  }
}

class _Provider implements LspServerProvider {
  final lookups = <LspServerDefinition>[];
  final executables = <String, String>{};

  @override
  Future<LspServerLocation> locate(LspServerDefinition server) async {
    lookups.add(server);
    if (executables[server.id] case final executable?) {
      return LspServerFound(executable);
    }
    return LspServerMissing(package: server.masonPackage);
  }

  @override
  Future<void> install(String package, {void Function(String)? onProgress}) =>
      throw StateError('Unexpected install: $package');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String root;
  late String module;
  late String main;
  late File settings;
  late BundledLspCatalog catalog;
  late LocalLspManager manager;
  late _Provider provider;

  File write(String path, [String content = '']) => File(p.join(module, path))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(content);

  Future<void> configure(JsonMap values) async {
    settings.writeAsStringSync(jsonEncode(values));
    await catalog.load();
    manager.reloadCatalog();
  }

  setUp(() async {
    root = Directory.systemTemp
        .createTempSync('local-lsp')
        .resolveSymbolicLinksSync();
    module = p.join(root, 'module');
    main = p.join(module, 'main.py');
    write('pyproject.toml', '[project]\nname = "sample"\n');
    settings = File(p.join(root, 'lsp.json'));
    catalog = BundledLspCatalog(overlays: [LspUserSettings(settings.path)]);
    await catalog.load();
    provider = _Provider();
    manager = LocalLspManager(
      root,
      LoadingLspCatalog()..loaded = catalog,
      provider,
    );
  });

  tearDown(() async {
    await manager.shutdown();
    await stopLspProcesses();
    Directory(root).deleteSync(recursive: true);
  });

  test(
    'nearest project inherits tools only up to the workspace root',
    () async {
      final interpreter = write('venv/bin/python3').path;
      final nested = write('pkg/pyproject.toml').parent.path;
      final source = p.join(nested, 'src', 'start.py');
      write('pkg/src/package.json', '{}');
      final result = await ProjectEnvironment.resolve(root, file: source);
      expect(result.root, nested);
      expect(result.python, interpreter);
      final isolated = await ProjectEnvironment.resolve(nested, file: source);
      expect(isolated.python, isNull);
      expect(isolated.root, nested);
      final preferred = write('pkg/.venv/bin/python').path;
      expect(
        (await ProjectEnvironment.resolve(root, file: source)).python,
        preferred,
      );
      final outside = await ProjectEnvironment.resolve(nested, file: main);
      expect(outside.root, nested);
      expect(outside.python, preferred);
    },
  );

  test(
    'nested Python project and inherited tools honor custom root markers',
    () async {
      final interpreter = write('venv/bin/python3').path;
      final nested = write('pkg/requirements.txt').parent.path;
      final source = p.join(nested, 'main.py');
      write('pkg/src/sample.py');
      await configure({
        'trustedToolchainRoots': [root],
        'languages': {
          'python': {
            'servers': ['pyright'],
          },
        },
      });
      manager.openDocument(source, '');
      await until(() => provider.lookups.isNotEmpty);
      final python = provider.lookups.single.settings!['python'] as Map;
      expect(python['pythonPath'], interpreter);
      expect(python['analysis'], {
        'extraPaths': [p.join(nested, 'src')],
      });
      await configure({
        'trustedToolchainRoots': [root],
        'languages': {
          'python': {
            'servers': ['pyright'],
            'rootMarkers': ['pyproject.toml'],
          },
        },
      });
      await until(() => provider.lookups.length == 2);
      expect(
        provider.lookups.last.settings!['python'],
        isNot(contains('analysis')),
      );
    },
  );

  late _Runtimes runtimes;
  final launches = <LspLaunch>[];
  Future<FakeProvider> managed({String? failure}) async {
    await manager.shutdown();
    ClaudeEnvironment.use(Platform.environment);
    LspProcesses.registry = ChildProcessRegistry(
      file: File(p.join(root, '.lsp-processes.json')),
    );
    final fake = FakeProvider(
      missing: {'typescript-language-server'},
      missingRuntime: 'node',
      failInstall: failure,
    );
    launches.clear();
    runtimes = _Runtimes(root);
    manager = LocalLspManager(
      root,
      LoadingLspCatalog()..loaded = catalog,
      fake,
      runtimes: runtimes,
      startProcess: (launch) {
        launches.add(launch);
        return startLspProcess(
          LspLaunch(
            serverId: launch.serverId,
            executable: launch.executable,
            arguments: [fakeServerScript],
            workingDirectory: launch.workingDirectory,
          ),
        );
      },
    );
    manager.reloadCatalog();
    return fake;
  }

  test('first open installs once and starts both documents with the managed runtime', () async {
    final fake = await managed();
    final gate = fake.installGate = Completer<void>();
    final file = write('main.ts').path;
    manager.openDocument(file, 'let a = 1;');
    manager.openDocument(write('lib.ts').path, 'let b = 2;');
    await until(() => fake.installs.isNotEmpty);
    expect(
      manager.statusFor(file).single.state,
      LanguageServerState.installing,
    );
    expect(launches, isEmpty);
    manager.changeDocument(file, 'let a = 2;', version: 2);
    gate.complete();
    await until(
      () => manager.statusFor(file).single.state == LanguageServerState.running,
    );
    expect(fake.installs, ['typescript-language-server']);
    expect(runtimes.requests.single, {'node', 'npm'});
    expect(launches.single.environment['PATH'], '/private/tools/bin');
    expect(manager.statusFor(file).single.missingRuntime, isNull);
    expect(
      manager.statusFor(write('lib.ts').path).single.state,
      LanguageServerState.running,
    );
  });

  test(
    'no auto-install for disabled settings or a user-selected executable',
    () async {
      final fake = await managed();
      await configure({'autoInstallTools': false});
      expect(catalog.problems, isEmpty);
      final file = write('main.ts').path;
      manager.openDocument(file, '');
      await until(
        () =>
            manager.statusFor(file).single.state == LanguageServerState.missing,
      );
      await configure({
        'servers': {
          'typescript-language-server': {'command': '/my/custom/server'},
        },
      });
      await until(
        () =>
            manager.statusFor(file).single.state == LanguageServerState.missing,
      );
      expect(fake.installs, isEmpty);
      expect(runtimes.requests, isEmpty);
      expect(launches, isEmpty);
    },
  );

  test(
    'failed install reports the error and retries only on request',
    () async {
      final fake = await managed(failure: 'network offline');
      final file = write('main.ts').path;
      manager.openDocument(file, '');
      await until(
        () =>
            manager.statusFor(file).single.state == LanguageServerState.failed,
      );
      expect(
        manager.statusFor(file).single.message,
        contains('network offline'),
      );
      expect(fake.installs, hasLength(1));
      manager.retry('typescript-language-server');
      await until(() => fake.installs.length == 2);
      expect(launches, isEmpty);
    },
  );

  test(
    'closing the document during install does not leave a server running',
    () async {
      final fake = await managed();
      final gate = fake.installGate = Completer<void>();
      final file = write('main.ts').path;
      manager.openDocument(file, '');
      await until(() => fake.installs.isNotEmpty);
      manager.closeDocument(file);
      gate.complete();
      await until(() => fake.missing.isEmpty);
      expect(launches, isEmpty);
      manager.openDocument(file, '');
      await until(
        () =>
            manager.statusFor(file).single.state == LanguageServerState.running,
      );
      expect(fake.installs, hasLength(1));
      expect(runtimes.requests.last, {'node'});
    },
  );

  test(
    'one primary Python server, existing Ruff and no automatic install',
    () async {
      manager.openDocument(main, '');
      await until(
        () =>
            manager.statusFor(main).firstOrNull?.state ==
            LanguageServerState.missing,
      );
      expect(manager.statusFor(main).map((s) => s.serverId), [
        'basedpyright',
        'ruff',
      ]);
      await configure({
        'languages': {
          'python': {
            'servers': ['pyright'],
          },
        },
      });
      expect(manager.statusFor(main).single.serverId, 'pyright');
      await configure({
        'languages': {
          'python': {'servers': []},
        },
      });
      expect(manager.statusFor(main), isEmpty);
    },
  );

  test(
    'nested Python venv is data only until user trusts this exact workspace',
    () async {
      final interpreter = write('.venv/bin/python').path;
      write('.venv/pyvenv.cfg');
      final packages = write('.venv/lib/python3.13/site-packages/lib.py')
          .parent
          .path;
      final src = write('src/lib.py').parent.path;
      const language = {
        'languages': {
          'python': {
            'servers': ['basedpyright'],
          },
        },
      };
      await configure({
        ...language,
        'trustedToolchainRoots': [module],
      });
      manager.openDocument(main, '');
      await until(() => provider.lookups.isNotEmpty);
      final detected = provider.lookups.single;
      expect(detected.settings, {
        'basedpyright': {
          'analysis': {
            'extraPaths': [src, packages],
          },
        },
      });
      expect(detected.environment, isEmpty);
      await configure({
        ...language,
        'trustedToolchainRoots': [root],
      });
      await until(() => provider.lookups.length == 2);
      final trusted = provider.lookups.last;
      expect((trusted.settings!['python'] as Map)['pythonPath'], interpreter);
      expect(trusted.environment['VIRTUAL_ENV'], p.join(module, '.venv'));
      await configure({
        ...language,
        'trustedToolchainRoots': ['relative'],
      });
      await until(() => provider.lookups.length == 3);
      expect(catalog.problems.single.message, contains('absolute paths'));
      expect(provider.lookups.last.settings, detected.settings);
    },
  );

  test(
    'user settings and feature restrictions take precedence over detection',
    () async {
      write('.venv/bin/python');
      write('.venv/pyvenv.cfg');
      write('src/mod.py');
      const user = LspServerDefinition(
        id: 'pyright',
        command: '/usr/local/bin/pyright-langserver',
        onlyFeatures: {LspFeature.hover},
        settings: {
          'python': {
            'pythonPath': '/bin/custom',
            'analysis': {
              'extraPaths': ['custom'],
              'typeCheckingMode': 'strict',
            },
          },
        },
      );
      final result = await projectServer(user, module, trusted: true);
      expect(result.settings, user.settings);
      expect(result.environment, isEmpty);
      expect(result.command, user.command);
      expect(result.onlyFeatures, user.onlyFeatures);
    },
  );

  test('TypeScript and Dart toolchains require trust and preserve explicit overrides', () async {
    final ts = write('node_modules/typescript/lib/tsserver.js').path;
    write('node_modules/typescript/lib/typescript.js');
    write('package.json', '{}');
    final dart = write('.fvm/flutter_sdk/bin/dart').path;
    final flutter = write('.fvm/flutter_sdk/bin/flutter').path;
    write('pubspec.yaml', 'name: test');
    final typescript = catalog.server('typescript-language-server')!;
    final sdk = catalog.server('dart')!;
    final vtsls = await projectServer(
      catalog.server('vtsls')!,
      module,
      trusted: false,
    );
    for (final config in [vtsls.initializationOptions!, vtsls.settings!]) {
      expect((config['vtsls'] as Map)['autoUseWorkspaceTsdk'], isFalse);
    }
    expect(
      await projectServer(typescript, module, trusted: false),
      same(typescript),
    );
    expect(await projectServer(sdk, module, trusted: false), same(sdk));
    final launch = await projectServer(typescript, module, trusted: true);
    expect(launch.initializationOptions!['tsserver'], {'path': ts});
    expect(
      launch.initializationOptions!['typescript'],
      typescript.initializationOptions!['typescript'],
    );
    final analysis = await projectServer(sdk, module, trusted: true);
    expect(analysis.command, dart);
    expect(analysis.environment['FLUTTER_ROOT'], p.dirname(p.dirname(flutter)));
    const custom = LspServerDefinition(id: 'dart', command: '/opt/sdk/dart');
    expect(await projectServer(custom, module, trusted: true), same(custom));
  });

  test('clangd uses nested build database unless user chose one', () async {
    final database = write('build/compile_commands.json', '[]').parent.path;
    manager.openDocument(p.join(module, 'src', 'test.cpp'), '');
    await until(() => provider.lookups.isNotEmpty);
    expect(provider.lookups.single.args, ['--compile-commands-dir=$database']);
    const server = LspServerDefinition(
      id: 'clangd',
      command: 'clangd',
      args: ['--compile-commands-dir', '/custom'],
    );
    expect(await projectServer(server, module, trusted: false), same(server));
  });

  final clangd = Platform.environment['BAOCODE_TEST_CLANGD'];
  test(
    'clangd uses include paths from the module compilation database',
    () async {
      ClaudeEnvironment.use(Platform.environment);
      LspProcesses.registry = ChildProcessRegistry(
        file: File(p.join(root, '.lsp-processes.json')),
      );
      provider.executables['clangd'] = clangd!;
      final header = write(
        'headers/lib.hpp',
        'inline int answer() { return 42; }\n',
      );
      const source = '#include <lib.hpp>\nint main() { return answer(); }\n';
      final cpp = write('src/main.cpp', source);
      write(
        'build/compile_commands.json',
        jsonEncode([
          {
            'directory': module,
            'file': cpp.path,
            'arguments': ['clang++', '-I', header.parent.path, '-c', cpp.path],
          },
        ]),
      );
      manager.openDocument(cpp.path, source, version: 1);
      final results = await manager.definition(
        cpp.path,
        const LspPosition(1, 22),
      );
      expect(
        results.map((loc) => loc.uri),
        contains(header.uri.toString()),
        reason: manager.statusFor(cpp.path).first.message,
      );
    },
    skip: clangd == null,
  );

  // Opt in with an absolute basedpyright-langserver and a venv containing debugpy.
  final binary = Platform.environment['BAOCODE_TEST_BASEDPYRIGHT'];
  final venv = Platform.environment['BAOCODE_TEST_PYTHON_VENV'];
  for (final trust in [false, true]) {
    test(
      'basedpyright navigation, rename, package completion and unsaved diagnostics (trust=$trust)',
      () async {
        ClaudeEnvironment.use(Platform.environment);
        LspProcesses.registry = ChildProcessRegistry(
          file: File(p.join(root, '.lsp-processes.json')),
        );
        Link(p.join(module, '.venv')).createSync(venv!);
        provider.executables['basedpyright'] = binary!;
        await configure({
          'trustedToolchainRoots': [if (trust) root],
        });
        final lib = write(
          'src/sample.py',
          'def answer() -> int:\n    return 42\n',
        );
        const source =
            'from sample import answer\nimport debugpy\nvalue: int = answer()\ndebugpy.listen(5678)\n';
        write('main.py', source);
        manager.openDocument(main, source, version: 1);
        final results = await manager.definition(
          main,
          const LspPosition(2, 15),
        );
        expect(
          results.map((loc) => loc.uri),
          contains(lib.uri.toString()),
          reason: manager.statusFor(main).first.message,
        );
        final completion = await manager.completion(
          main,
          const LspPosition(3, 8),
        );
        expect(completion.items.map((item) => item.label), contains('listen'));
        final edit = await manager.rename(
          main,
          const LspPosition(2, 15),
          'result',
        );
        expect(
          edit?.changes.keys,
          containsAll([lib.uri.toString(), File(main).uri.toString()]),
        );
        manager.changeDocument(
          main,
          source.replaceFirst('value: int', 'value: str'),
          version: 2,
        );
        await until(
          () => manager
              .diagnosticsFor(main)
              .any((d) => d.code == 'reportAssignmentType'),
        );
        expect(File(main).readAsStringSync(), source);
        manager.changeDocument(main, source, version: 3);
        await until(
          () => !manager
              .diagnosticsFor(main)
              .any((d) => d.code == 'reportAssignmentType'),
        );
      },
      skip: binary == null || venv == null,
    );
  }
}

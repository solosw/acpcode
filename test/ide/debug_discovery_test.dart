import 'dart:convert';
import 'dart:io';

import 'package:baocode/debug/service/debug_configuration_manager.dart';
import 'package:baocode/ide/debug_discovery.dart';
import 'package:baocode/ide/ide_debug_host.dart';
import 'package:baocode/ide/ide_workspace.dart';
import 'package:baocode/settings/jsonc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File launch;
  const folder = r'${workspaceFolder}';
  setUp(() {
    root = Directory.systemTemp.createTempSync('fast ide entries ');
    launch = File(p.join(root.path, '.vscode', 'launch.json'));
  });
  tearDown(() => root.deleteSync(recursive: true));

  File put(String path, [String text = '']) => File(p.join(root.path, path))
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  Future<ConfigurationManager> open() async {
    final workspace = IdeWorkspace(root.path);
    addTearDown(workspace.dispose);
    final debug = await IdeDebug.open(
      workspace: workspace,
      userDirectory: null,
    );
    addTearDown(debug.dispose);
    final manager = debug.service.configurationManager;
    await manager.ready;
    return manager;
  }

  test('desktop Flutter and alternative entry points stay in memory until explicitly saved', () async {
    put('pubspec.yaml', 'dependencies:\n  flutter: {sdk: flutter}\n');
    put('lib/main.dart');
    put('lib/main_dev.dart');
    put('lib/main_helper_test.dart');
    put('${Platform.operatingSystem}/runner');
    final manager = await open();
    final selected = await manager.selectedConfiguration.getConfig();
    expect(selected?['program'], '$folder/lib/main.dart');
    expect(selected?['toolArgs'], ['-d', Platform.operatingSystem]);
    expect(manager.detected, hasLength(4));
    expect(launch.parent.existsSync(), isFalse);
    final dev = manager.detected.last;
    await manager.selectConfiguration(dev.launch, name: dev.label);
    expect(launch.existsSync(), isFalse);
    await manager.saveDetected();
    expect(manager.selectedDetected, isNull);
    expect(manager.selectedConfiguration.name, dev.label);
    expect(manager.detected, hasLength(3));
    expect(jsonDecode(launch.readAsStringSync()), {
      'version': '0.2.0',
      'configurations': [dev.config],
    });
    await manager.saveDetected();
    await manager.reload();
    expect(manager.getAllConfigurations(), hasLength(4));
    expect(manager.selectedConfiguration.name, dev.label);
  });

  test(
    'saved configs win and JSONC comments, compounds and inputs survive append',
    () async {
      put('main.py');
      put('.vscode/launch.json', '''{
      // keep my launch configuration
      "configurations": [{"name":"My launch","type":"debugpy","request":"launch","program":"other.py"}],
      "compounds": [{"name":"All","configurations":["My launch"]}],
      "inputs": [{"id":"port"}],
    }''');
      final manager = await open();
      expect(manager.selectedConfiguration.name, 'My launch');
      final item = manager.detected.single;
      await manager.selectConfiguration(item.launch, name: item.label);
      await manager.saveDetected();
      final text = launch.readAsStringSync();
      expect(text, contains('// keep my launch configuration'));
      final parsed = parseJsonc(text) as Map;
      expect(parsed['configurations'], hasLength(2));
      expect(parsed['configurations'][0]['program'], 'other.py');
      expect(parsed['inputs'][0]['id'], 'port');
      expect(parsed['compounds'][0]['name'], 'All');
      expect(manager.selectedDetected, isNull);
    },
  );

  test('a malformed or dirty launch file cannot be overwritten', () async {
    put('main.py');
    put('.vscode/launch.json', '{"configurations":[');
    final manager = await open();
    await expectLater(manager.saveDetected(), throwsStateError);
    expect(launch.readAsStringSync(), '{"configurations":[');
    launch.writeAsStringSync('{}');
    final workspace = (manager.host as IdeDebugHost).workspace;
    await workspace.open(launch.path);
    workspace.active!.text = '{"inputs":[]}';
    await expectLater(manager.saveDetected(), throwsStateError);
    expect(launch.readAsStringSync(), '{}');
    expect(workspace.active!.dirty, isTrue);
  });

  test('refresh drops stale targets and suppresses a name already saved externally', () async {
    put('main.py');
    final manager = await open();
    final detected = manager.detected.single;
    put(
      '.vscode/launch.json',
      jsonEncode({
        'configurations': [
          {...detected.config, 'program': 'custom.py'},
        ],
      }),
    );
    await manager.saveDetected();
    expect(manager.detected, isEmpty);
    expect(
      (await manager.selectedConfiguration.getConfig())?['program'],
      'custom.py',
    );
    final other = put('app.py');
    await manager.refreshDetected();
    final app = manager.detected.single;
    await manager.selectConfiguration(app.launch, name: app.label);
    other.deleteSync();
    await manager.refreshDetected();
    expect(manager.selectedConfiguration.name, detected.label);
  });

  test(
    'Python web apps, Go packages, Java and Dart in a mixed workspace',
    () async {
      put(
        'manage.py',
        'from django.core.management import execute_from_command_line',
      );
      put('app/main.py', 'api = FastAPI()');
      put('cmd/api/main.go', 'package main\nfunc main() {}');
      put('cmd/lib/main.go', 'package lib');
      put(
        'src/main/java/org/example/App.java',
        'public static void main(String[] args) {}',
      );
      put('apps/demo/pubspec.yaml', 'name: demo');
      put('apps/demo/bin/start.dart');
      final configs = await discoverDebugConfigurations(root.path);
      expect(configs, hasLength(5));
      expect(configs.first['args'], ['runserver', '--noreload']);
      expect(configs[1]['module'], 'uvicorn');
      expect(configs[1]['args'], ['app.main:api']);
      expect(configs[2]['program'], '$folder/cmd/api');
      expect(configs[3]['type'], 'java');
      expect(configs[4]['cwd'], '$folder/apps/demo');
      expect(configs[4]['program'], '$folder/apps/demo/bin/start.dart');
    },
  );

  test('Node scripts are never executed, direct and manifest paths are deduplicated', () async {
    put(
      'package.json',
      jsonEncode({
        'main': './src/start.ts',
        'scripts': {'start': 'node src/start.ts', 'dev': 'touch unexpected'},
      }),
    );
    put('src/start.ts');
    put('node_modules/other/main.py');
    put('packages/broken/package.json', '{');
    final configs = await discoverDebugConfigurations(root.path);
    expect(configs, hasLength(2));
    expect(configs.first['program'], '$folder/src/start.ts');
    expect(configs.last['runtimeArgs'], ['run', 'dev']);
    expect(configs.last.containsKey('program'), isFalse);
    expect(File(p.join(root.path, 'unexpected')).existsSync(), isFalse);
  });

  test('no links, traversal or variable injection from manifests', () async {
    put('packages/bad/package.json', '{"main":"../../outside.js"}');
    put('outside.js');
    put('services/bad/package.json', r'{"main":"${file}.js"}');
    put(r'services/bad/${file}.js');
    put('lib/helper.py');
    if (!Platform.isWindows) {
      Link(p.join(root.path, 'main.py')).createSync('lib/helper.py');
    }
    expect(await discoverDebugConfigurations(root.path), isEmpty);
  });

  test(
    'only existing executable Rust and CMake targets are suggested',
    () async {
      put('Cargo.toml', '[package]\nname="cli"\n');
      put(
        'CMakeLists.txt',
        'add_executable(tool main.cpp)\nadd_executable(missing missing.cpp)',
      );
      expect(await discoverDebugConfigurations(root.path), isEmpty);
      for (final name in ['target/debug/cli', 'build/tool']) {
        final file = put(Platform.isWindows ? '$name.exe' : name);
        if (!Platform.isWindows) {
          expect(Process.runSync('chmod', ['+x', file.path]).exitCode, 0);
        }
      }
      final configs = await discoverDebugConfigurations(root.path);
      expect(configs.map((e) => e['type']), ['lldb', 'lldb']);
    },
  );
}

import 'dart:convert';
import 'dart:io';

import 'package:baocode/base/uri.dart' show VsUri;
import 'package:baocode/debug/common/debug_types.dart';
import 'package:baocode/ide/ide_debug_host.dart';
import 'package:baocode/ide/ide_workspace.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../debug/real/support/real_adapter.dart';
import '../debug/support/fake_debug_adapter.dart' show until;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Directory data;
  late IdeWorkspace workspace;
  late IdeDebug debug;
  var trusted = false;
  var confirmations = 0;
  final venv = Platform.environment['BAOCODE_TEST_DEBUGPY_VENV'];
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fast ide debug ');
    data = await Directory.systemTemp.createTemp('fast ide debug tools ');
    workspace = IdeWorkspace(dir.path);
    trusted = false;
    confirmations = 0;
    ClaudeEnvironment.use(Platform.environment);
    debug = await IdeDebug.open(
      workspace: workspace,
      userDirectory: p.join(data.path, 'User'),
      confirm: (_) async {
        confirmations++;
        return trusted;
      },
    );
    await until(
      () => debug.service.configurationManager.getLaunches().isNotEmpty,
    );
  });
  tearDown(() async {
    await debug.dispose();
    workspace.dispose();
    ClaudeEnvironment.use(null);
    await dir.delete(recursive: true);
    await data.delete(recursive: true);
  });

  test(
    'project debugging requires consent before launching any program',
    () async {
      final service = debug.service;
      expect(
        service.registry.debuggers.map((d) => d.type),
        containsAll([
          'debugpy',
          'pwa-node',
          'go',
          'dart',
          'flutter',
          'lldb',
          'java',
        ]),
      );
      expect(await service.startDebugging(null, {'type': 'python'}), isFalse);
      expect(confirmations, 1);
      expect(service.model.getSessions(), isEmpty);
      expect(Directory(p.join(data.path, 'servers')).existsSync(), isFalse);
      expect(
        await IdeDebugHost(workspace: workspace).requestWorkspaceTrust('test'),
        isFalse,
      );
    },
  );

  test('Python attach stops at a breakpoint and detaches without killing the target', () async {
    trusted = true;
    final service = debug.service;
    final program = File(p.join(dir.path, 'attach.py'));
    await program.writeAsString('''import debugpy
print(debugpy.listen(('127.0.0.1', 0))[1], flush=True)
debugpy.wait_for_client()
n = 40
n += 2
with open(__file__ + '.result', 'w') as result:
    result.write(str(n))
''');
    final process = await Process.start(p.join(venv!, 'bin', 'python'), [
      program.path,
    ]);
    addTearDown(() => process.kill());
    final lines = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final port = int.parse(
      await lines.first.timeout(const Duration(seconds: 10)),
    );
    await workspace.open(program.path);
    await service.addBreakpoints(VsUri.file(program.path), [
      BreakpointData(lineNumber: 5),
    ]);
    final ok = await service
        .startDebugging(service.configurationManager.getLaunches().first, {
          'name': 'Attach',
          'type': 'python',
          'request': 'attach',
          'connect': {'host': '127.0.0.1', 'port': port},
        })
        .timeout(const Duration(seconds: 12));
    expect(
      ok,
      isTrue,
      reason: workspace.notifications.notifications
          .map((n) => n.message)
          .join(', '),
    );
    await until(
      () => service.viewModel.focusedStackFrame?.range.startLineNumber == 5,
      timeout: const Duration(seconds: 10),
    );
    await service.stopSession(null);
    expect(await process.exitCode.timeout(const Duration(seconds: 8)), 0);
    expect(await File('${program.path}.result').readAsString(), '42');
  }, skip: venv == null || Platform.isWindows);

  test('private debugpy runs a project venv without changing it', () async {
    trusted = true;
    final python = p.join(venv!, 'bin', 'python');
    final project = p.join(dir.path, '.venv');
    final setup = await Process.run(python, [
      '-m',
      'venv',
      '--without-pip',
      project,
    ]);
    expect(setup.exitCode, 0, reason: setup.stderr.toString());
    final installed = await Process.run(python, [
      '-c',
      'import debugpy,os; print(os.path.dirname(debugpy.__file__))',
    ]);
    expect(installed.exitCode, 0, reason: installed.stderr.toString());
    final cache = await Directory(
      p.join(data.path, 'servers', '.debug', 'debugpy-1.8.22'),
    ).create(recursive: true);
    await Link(p.join(cache.path, 'debugpy'))
        .create((installed.stdout as String).trim());
    final program = File(p.join(dir.path, 'main.py'));
    await program.writeAsString('''import sys
n = 40
n += 2
''');
    final service = debug.service;
    await workspace.open(program.path);
    await service.addBreakpoints(VsUri.file(program.path), [
      BreakpointData(lineNumber: 3),
    ]);
    expect(
      await service.startDebugging(
        service.configurationManager.getLaunches().first,
        {},
      ),
      isTrue,
      reason: workspace.notifications.notifications
          .map((n) => n.message)
          .join(', '),
    );
    final vm = service.viewModel;
    await until(
      () => vm.focusedStackFrame?.range.startLineNumber == 3,
      timeout: const Duration(seconds: 10),
    );
    service.addWatchExpression('sys.executable');
    final watch = service.model.getWatchExpressions().single;
    await watch.evaluate(vm.focusedSession!, vm.focusedStackFrame!, 'watch');
    expect(watch.value, contains(p.join(project, 'bin', 'python')));
    await vm.focusedThread!.continue_();
    await until(
      () => service.model.getSessions().isEmpty,
      timeout: const Duration(seconds: 10),
    );
    final check = await Process.run(p.join(project, 'bin', 'python'), [
      '-c',
      'import importlib.util; assert importlib.util.find_spec("debugpy") is None',
    ]);
    expect(check.exitCode, 0);
  }, skip: venv == null || Platform.isWindows);

  for (final ext in ['py', 'dart', 'js', 'flutter', 'cpp', 'rs']) {
    test(
      'Fast IDE current .$ext: launch, breakpoint, evaluate, step, exit',
      () async {
        trusted = true;
        final service = debug.service;
        final folder = await Directory(p.join(dir.path, 'app')).create();
        final program = File(
          p.join(
            folder.path,
            ext == 'flutter' ? 'main_test.dart' : 'main.$ext',
          ),
        );
        final launch = <String, Object?>{};
        if (ext == 'js' && !Platform.isWindows) {
          final env = Map.of(Platform.environment);
          final script = env.remove('BAOCODE_JS_DEBUG')!;
          if (script.endsWith('dapDebugServer.js')) {
            final cache = await Directory(
              p.join(data.path, 'servers', '.debug', 'js-debug-1.140.1'),
            ).create(recursive: true);
            await Link(p.join(cache.path, 'js-debug'))
                .create(p.dirname(p.dirname(script)));
            ClaudeEnvironment.use(env);
          }
        }
        if (ext == 'cpp' || ext == 'rs') {
          final rust = ext == 'rs';
          await program.writeAsString(
            rust
                ? '''fn main() {
  let mut n = 40;
  n += 2;
  println!("{}", n);
}
'''
                : '''int main() {
  int n = 40;
  n += 2;
  return n == 42 ? 0 : 1;
}
''',
          );
          final binary = p.join(folder.path, 'program');
          final build = await Process.run(rust ? 'rustc' : 'clang++', [
            '-g',
            program.path,
            '-o',
            binary,
          ]);
          expect(build.exitCode, 0, reason: build.stderr.toString());
          launch.addAll({
            'type': 'lldb-dap',
            'program': binary,
            'cwd': folder.path,
          });
        } else if (ext == 'flutter') {
          await File(p.join(folder.path, 'pubspec.yaml'))
              .writeAsString('''name: sample
environment:
  sdk: ^3.9.0
dependencies:
  flutter:
    sdk: flutter
dev_dependencies:
  flutter_test:
    sdk: flutter
''');
          final build = await Process.run('flutter', [
            'pub',
            'get',
            '--offline',
          ], workingDirectory: folder.path);
          expect(build.exitCode, 0, reason: build.stderr.toString());
          await program.writeAsString(
            '''import 'package:flutter_test/flutter_test.dart';
void main() { test('answer', () { var n = 40;
  n += 2;
  expect(n, 42);
}); }
''',
          );
        } else if (ext == 'py') {
          await Link(p.join(folder.path, '.venv')).create(venv!);
          await program.writeAsString('''def main():
    n = 40
    n += 2
    print(n)
main()
''');
        } else {
          await File(
            p.join(
              folder.path,
              ext == 'dart' ? 'pubspec.yaml' : 'package.json',
            ),
          ).writeAsString(ext == 'dart' ? 'name: sample\n' : '{}');
          await program.writeAsString(
            '''${ext == 'dart' ? 'void' : 'function'} main() {
  var n = 40;
  n += 2;
  ${ext == 'dart' ? 'print' : 'console.log'}(n);
}
${ext == 'dart' ? '' : 'main();'}
''',
          );
        }
        await workspace.open(program.path);
        final uri = VsUri.file(program.path, windows: Platform.isWindows);
        await service.addBreakpoints(uri, [
          BreakpointData(
            lineNumber: 3,
            condition: ext == 'py' ? 'n == 40' : null,
          ),
        ]);
        final ok = await service
            .startDebugging(
              service.configurationManager.getLaunches().first,
              launch,
            )
            .timeout(const Duration(seconds: 20));
        expect(
          ok,
          isTrue,
          reason: workspace.notifications.notifications
              .map((n) => n.message)
              .join('\n'),
        );
        final vm = service.viewModel;
        Future<void> stopped(int line) => until(
          () =>
              vm.focusedThread?.stopped == true &&
              vm.focusedStackFrame?.range.startLineNumber == line,
          timeout: const Duration(seconds: 15),
        );
        await stopped(3);
        final frame = vm.focusedStackFrame!;
        final config = service.model.getSessions().first.configuration;
        expect(config['cwd'], folder.path);
        expect(config['program'], launch['program'] ?? program.path);
        if (ext == 'flutter') expect(config['type'], 'flutter');
        if (ext == 'py') {
          expect(config['python'], startsWith(p.join(folder.path, '.venv')));
        }
        expect(confirmations, 1);
        expect(
          (await scopeValues(
            frame,
            RegExp('local', caseSensitive: false),
          ))['n'],
          '40',
        );
        service.addWatchExpression('n + 2');
        final watch = service.model.getWatchExpressions().single;
        await watch.evaluate(vm.focusedSession!, frame, 'watch');
        expect(watch.value, '42');
        await vm.focusedThread!.next();
        await stopped(4);
        await vm.focusedThread!.continue_();
        await until(
          () => service.model.getSessions().isEmpty,
          timeout: const Duration(seconds: 15),
        );
        expect(
          File(p.join(dir.path, '.vscode', 'launch.json')).existsSync(),
          isFalse,
        );
      },
      skip: switch (ext) {
        'cpp' || 'rs' when Platform.environment['BAOCODE_TEST_LLDB'] == null =>
          'Set BAOCODE_TEST_LLDB with clang++, rustc and lldb-dap available',
        'flutter'
            when Platform.environment['BAOCODE_TEST_FLUTTER_DEBUG'] == null =>
          'Set BAOCODE_TEST_FLUTTER_DEBUG',
        'py' when venv == null => 'Set BAOCODE_TEST_DEBUGPY_VENV',
        'js' when Platform.environment['BAOCODE_JS_DEBUG'] == null =>
          'Set BAOCODE_JS_DEBUG',
        'dart' when Platform.environment['BAOCODE_TEST_DART_DEBUG'] == null =>
          'Set BAOCODE_TEST_DART_DEBUG',
        _ => false,
      },
    );
  }
}

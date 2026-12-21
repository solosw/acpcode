// Set BAOCODE_DLV and BAOCODE_JS_DEBUG to opt into the real adapter tests.
import 'dart:async';
import 'dart:io';

import 'package:bao_remote/lsp_install.dart' show Downloader;

import 'package:baocode/base/uri.dart' show VsUri;
import 'package:baocode/debug/common/debug_types.dart';
import 'package:baocode/ide/debug_tools.dart';
import 'package:baocode/ide/socket_debug_adapters.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/real_adapter.dart';

class _SlowDownload implements Downloader {
  final started = Completer<void>();
  final finish = Completer<void>();

  @override
  Future<void> download(
    Uri url,
    String destination, {
    void Function(int, int?)? onProgress,
  }) async {
    started.complete();
    await finish.future;
    throw StateError('offline');
  }
}

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fast ide dap ');
    ClaudeEnvironment.use(Platform.environment);
  });
  tearDown(() async {
    ClaudeEnvironment.use(null);
    await dir.delete(recursive: true);
  });

  test(
    'rejects relative overrides and does not discover tools in the project',
    () async {
      final name = Platform.isWindows ? 'dlv.exe' : 'dlv';
      await File(p.join(dir.path, name)).writeAsString('not a debugger');
      for (final env in [
        {'PATH': dir.path},
        {'BAOCODE_DLV': name},
      ]) {
        ClaudeEnvironment.use(env);
        final adapter = socketDebugAdapter('go', dir.path);
        addTearDown(adapter.dispose);
        await expectLater(
          adapter.start(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'hint',
              contains('BAOCODE_DLV'),
            ),
          ),
        );
        await adapter.stop();
      }
    },
  );

  test('missing js-debug gives installation instructions', () async {
    ClaudeEnvironment.use({});
    final adapter = socketDebugAdapter('node', dir.path);
    addTearDown(adapter.dispose);
    await expectLater(
      adapter.start(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'hint',
          contains('BAOCODE_JS_DEBUG'),
        ),
      ),
    );
  });

  test(
    'the user can opt out, and cancelling never waits for a shared download',
    () async {
      final previous = DataDirectory.current;
      final data = await Directory.systemTemp.createTemp('fast ide tools ');
      DataDirectory.current = DataDirectory(data.path);
      addTearDown(() async {
        DataDirectory.current = previous;
        await data.delete(recursive: true);
      });
      await File(p.join(data.path, Platform.isWindows ? 'node.exe' : 'node'))
          .create();
      ClaudeEnvironment.use({'PATH': data.path});
      final settings = await File(DataDirectory.current.lspSettingsFile)
          .create(recursive: true);
      await settings.writeAsString('{"autoInstallTools":false}');
      final downloader = _SlowDownload();
      final tools = DebugTools(data.path, (_) {}, downloader: downloader);
      final disabled = socketDebugAdapter('node', dir.path, tools: tools);
      await expectLater(disabled.start(), throwsStateError);
      expect(downloader.started.isCompleted, isFalse);
      disabled.dispose();
      await settings.writeAsString('{}');
      final adapter = socketDebugAdapter('node', dir.path, tools: tools);
      final pending = expectLater(adapter.start(), throwsStateError);
      await downloader.started.future.timeout(const Duration(seconds: 3));
      try {
        await adapter.stop().timeout(const Duration(seconds: 1));
      } finally {
        downloader.finish.complete();
        await pending;
        adapter.dispose();
      }
    },
  );

  test('stopping while resolving the adapter cancels startup', () async {
    ClaudeEnvironment.use({'BAOCODE_DLV': Platform.resolvedExecutable});
    final adapter = socketDebugAdapter('go', dir.path);
    addTearDown(adapter.dispose);
    final pending = expectLater(adapter.start(), throwsStateError);
    await adapter.stop();
    await pending;
    await adapter.stop();
  });

  test('early exit reports the adapter and exit status', () async {
    ClaudeEnvironment.use({'BAOCODE_DLV': '/usr/bin/false'});
    final adapter = socketDebugAdapter('go', dir.path);
    addTearDown(adapter.dispose);
    await expectLater(
      adapter.start(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'diagnostic',
          allOf(contains('dlv'), contains('exit 1')),
        ),
      ),
    );
  }, skip: !File('/usr/bin/false').existsSync());

  test(
    'real Delve builds, runs and exits without debugger privileges',
    () async {
      final program = p.join(dir.path, 'main.go');
      await File(program)
          .writeAsString('package main\nfunc main(){ println(42) }\n');
      final factory = RealAdapterFactory(
        (session) => socketDebugAdapter('go', dir.path),
      );
      final d = await createRealDebugService(
        type: 'go',
        label: 'Delve',
        factory: factory,
        folder: dir.path,
      );
      addTearDown(() => shutDown(d));
      final ok = await d.service.startDebugging(
        d.service.configurationManager.getLaunches().first,
        {
          'type': 'go',
          'name': 'run',
          'request': 'launch',
          'mode': 'debug',
          'noDebug': true,
          'outputMode': 'remote',
          'program': program,
          'cwd': dir.path,
        },
      );
      expect(ok, isTrue, reason: factory.tail());
      await waitFor(d, () => d.service.model.getSessions().isEmpty, 'exit');
      expect(
        factory
            .events('output')
            .any(
              (event) =>
                  event.obj('body')?.str('output')?.contains('42') ?? false,
            ),
        isTrue,
        reason: factory.tail(),
      );
    },
    skip: Platform.environment['BAOCODE_DLV'] == null
        ? 'Set BAOCODE_DLV to enable'
        : false,
  );

  for (final ext in ['go', 'js', 'ts']) {
    final go = ext == 'go';
    final variable = go ? 'BAOCODE_DLV' : 'BAOCODE_JS_DEBUG';
    final type = go
        ? 'go'
        : ext == 'js'
        ? 'node'
        : 'pwa-node';
    test(
      'real $ext: breakpoint, locals, watch, step and exit',
      () async {
        final program = p.join(dir.path, 'main.$ext');
        await File(program).writeAsString(
          go
              ? '''package main
func main() {
  n := 40
  n += 2
  println(n)
}
'''
              : '''function main() {
  let n${ext == 'ts' ? ': number' : ''} = 40;
  n += 2;
  console.log(n);
}
main();
''',
        );
        final factory = RealAdapterFactory(
          (session) => socketDebugAdapter(type, dir.path, session: session),
        );
        final d = await createRealDebugService(
          type: type,
          label: type,
          factory: factory,
          folder: dir.path,
        );
        addTearDown(() => shutDown(d));
        final line = go ? 4 : 3;
        await d.service.addBreakpoints(VsUri.file(program), [
          BreakpointData(lineNumber: line),
        ]);
        final ok = await d.service.startDebugging(
          d.service.configurationManager.getLaunches().first,
          {
            'type': type,
            'name': 'test $ext',
            'request': 'launch',
            'program': program,
            'cwd': dir.path,
            if (go) ...{
              'mode': 'debug',
              'outputMode': 'remote',
            } else
              'console': 'internalConsole',
          },
        );
        expect(ok, isTrue, reason: '${d.host.errors}\n${factory.tail()}');
        final frame = await waitForStop(
          d,
          line: line,
          timeout: const Duration(seconds: 15),
        );
        expect((await scopeValues(frame, 'Local'))['n'], '40');
        if (!go) {
          expect(d.service.viewModel.focusedSession!.parentSession, isNotNull);
        }
        d.service.addWatchExpression('n + 2');
        final watch = d.service.model.getWatchExpressions().single;
        await watch.evaluate(
          d.service.viewModel.focusedSession!,
          frame,
          'watch',
        );
        expect(watch.value, '42');
        await d.service.viewModel.focusedThread!.next();
        final next = await waitForStop(d, line: line + 1);
        expect((await scopeValues(next, 'Local'))['n'], '42');
        await d.service.viewModel.focusedThread!.continue_();
        await waitFor(d, () => d.service.model.getSessions().isEmpty, 'exit');
      },
      skip: Platform.environment[variable] == null
          ? 'Set $variable to enable'
          : go &&
                Platform.isMacOS &&
                Platform.environment['BAOCODE_TEST_GO_DEBUG'] != '1'
          ? 'Set BAOCODE_TEST_GO_DEBUG=1 on a Mac authorized to debug locally'
          : false,
    );
  }
}

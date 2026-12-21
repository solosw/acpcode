import 'dart:async';
import 'dart:io';

import 'package:baocode/debug/common/debug_types.dart';
import 'package:baocode/debug/session/stream_debug_adapter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../fixtures/lsp/fake_lsp.dart' show processRunning;
import 'real/support/real_adapter.dart';
import 'support/fake_debug_adapter.dart';

const _launch = {'type': 'fake', 'request': 'launch', 'name': 'app'};

class _Adapter extends FakeDebugAdapter {
  _Adapter([this.block])
    : super(
        stopOnEntry: false,
        capabilities: {
          'supportTerminateDebuggee': true,
          'supportsTerminateRequest': true,
        },
      );
  final String? block;
  int disposals = 0;

  @override
  Future<void> start() async {
    await super.start();
    if (block == 'start') await Completer<void>().future;
    if (block == 'fail') throw StateError('cannot start');
  }

  @override
  void send(Json message) {
    if (message['command'] == block) {
      requests.add(message);
    } else {
      super.send(message);
    }
  }

  @override
  void dispose() {
    disposals++;
    super.dispose();
  }
}

class _DelayedHost extends FakeDebugHost {
  _DelayedHost(this.event);
  final String event;
  final entered = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> activateByEvent(String event) async {
    if (event == this.event && !entered.isCompleted) {
      entered.complete();
      await resume.future;
    }
  }
}

void main() {
  for (final request in ['launch', 'attach']) {
    test(
      'disposing a $request disconnects once and only terminates owned programs',
      () async {
        final adapter = _Adapter();
        final f = await createFakeDebugService(
          factory: FakeAdapterFactory((_) => adapter),
        );
        expect(
          await f.service.startDebugging(null, {
            ..._launch,
            'request': request,
          }),
          isTrue,
        );
        final session = f.service.model.getSessions().single;
        f.service.dispose();
        f.service.dispose();
        expect(session.raw, isNull);
        expect(session.state, DebugState.inactive);
        await until(() => adapter.disposals > 0);
        expect(adapter.stopped, isTrue);
        expect(adapter.disposals, 1);
        final disconnect = adapter.requests.singleWhere(
          (r) => r['command'] == 'disconnect',
        );
        expect(
          disconnect.obj('arguments')!['terminateDebuggee'],
          request == 'launch',
        );
      },
    );
  }

  for (final event in ['onDebug', 'onDebugAdapterProtocolTracker']) {
    test('Stop All during $event prevents a late adapter launch', () async {
      final host = _DelayedHost(event);
      final f = await createFakeDebugService(
        host: host,
        factory: FakeAdapterFactory((_) => _Adapter()),
      );
      addTearDown(f.service.dispose);
      final starting = f.service.startDebugging(null, _launch);
      await host.entered.future;
      await f.service.stopSession(null);
      expect(await starting.timeout(const Duration(seconds: 1)), isFalse);
      host.resume.complete();
      await Future<void>.delayed(Duration.zero);
      expect(f.service.model.getSessions(), isEmpty);
      expect(f.factory.adapters.where((a) => a.started), isEmpty);
      for (final adapter in f.factory.adapters.cast<_Adapter>()) {
        expect(adapter.disposals, 1);
      }
    });
  }

  for (final block in ['start', 'initialize', 'launch']) {
    test(
      'stopping during $block settles startup and reclaims the adapter',
      () async {
        final adapter = _Adapter(block);
        final f = await createFakeDebugService(
          factory: FakeAdapterFactory((_) => adapter),
        );
        addTearDown(f.service.dispose);
        var ends = 0;
        f.service.onDidEndSession((_) => ends++);
        final starting = f.service.startDebugging(null, _launch);
        await until(
          () => block == 'start'
              ? adapter.started
              : adapter.commands.contains(block),
        );
        final session = f.service.model.getSessions().single;
        await Future.wait([
          f.service.stopSession(session),
          f.service.stopSession(session),
        ]).timeout(const Duration(seconds: 3));
        expect(await starting.timeout(const Duration(seconds: 1)), isFalse);
        expect(f.host.errors, isEmpty);
        expect(ends, 1);
        expect(adapter.disposals, 1);
        expect(f.service.model.getSessions(), isEmpty);
        expect(
          adapter.commands.where((command) => command == 'disconnect').length,
          lessThanOrEqualTo(1),
        );
      },
    );
  }

  test(
    'Stop All between restart and relaunch prevents a second process',
    () async {
      final f = await createFakeDebugService();
      addTearDown(f.service.dispose);
      expect(await f.service.startDebugging(null, _launch), isTrue);
      final restarting = f.service.restartSession(
        f.service.model.getSessions().single,
      );
      await until(() => f.factory.last.stopped);
      await f.service.stopSession(null);
      await restarting;
      expect(f.factory.adapters, hasLength(1));
      expect(f.service.model.getSessions(), isEmpty);
    },
  );

  testWidgets(
    'a silent initialize times out and cleans up without a manual stop',
    (tester) async {
      final adapter = _Adapter('initialize');
      final f = await createFakeDebugService(
        factory: FakeAdapterFactory((_) => adapter),
      );
      addTearDown(f.service.dispose);
      final starting = f.service.startDebugging(null, _launch);
      await tester.pump();
      expect(adapter.commands, ['initialize']);
      await tester.pump(const Duration(seconds: 31));
      await tester.pump();
      expect(await starting, isFalse);
      expect(f.host.errors.single, contains('Timeout'));
      expect(adapter.disposals, 1);
      expect(f.service.model.getSessions(), isEmpty);
    },
  );

  test(
    'a failed adapter start ends the session and reports the error once',
    () async {
      final adapter = _Adapter('fail');
      final f = await createFakeDebugService(
        factory: FakeAdapterFactory((_) => adapter),
      );
      addTearDown(f.service.dispose);
      expect(await f.service.startDebugging(null, _launch), isFalse);
      expect(f.service.state, DebugState.inactive);
      expect(f.service.model.getSessions(), isEmpty);
      expect(f.host.errors.single, contains('cannot start'));
      expect(adapter.disposals, 1);
    },
  );

  test('an unresponsive terminate request falls back to disconnect', () async {
    final adapter = _Adapter('terminate');
    final f = await createFakeDebugService(
      factory: FakeAdapterFactory((_) => adapter),
    );
    addTearDown(f.service.dispose);
    expect(await f.service.startDebugging(null, _launch), isTrue);
    await f.service.stopSession(null).timeout(const Duration(seconds: 4));
    expect(adapter.commands, containsAllInOrder(['terminate', 'disconnect']));
    expect(adapter.disposals, 1);
    expect(f.service.model.getSessions(), isEmpty);
  });

  test('a late stdio spawn is reaped after synchronous disposal', () async {
    final transport = StdioDebugAdapterTransport('/bin/sleep', ['30']);
    final starting = transport.start();
    transport.dispose();
    await expectLater(starting, throwsA(isA<DebugCancelledError>()));
    expect(transport.pid, isNull);
  }, skip: Platform.isWindows);

  test('stop awaits exit even when the adapter ignores closed stdin', () async {
    final transport = StdioDebugAdapterTransport('/bin/sleep', ['30']);
    addTearDown(transport.dispose);
    await transport.start();
    final pid = transport.pid!;
    expect(processRunning(pid), isTrue);
    await transport.stop().timeout(const Duration(seconds: 4));
    expect(processRunning(pid), isFalse);
  }, skip: Platform.isWindows);

  final venv = Platform.environment['BAOCODE_TEST_DEBUGPY_VENV'];
  test('dispose reaps a real running debugpy program and adapter', () async {
    final dir = Directory.systemTemp.createTempSync('debugpy-dispose');
    addTearDown(() => dir.deleteSync(recursive: true));
    final program = File(p.join(dir.path, 'main.py'))
      ..writeAsStringSync('''import os, time
with open('pid', 'w') as f:
    f.write(str(os.getpid()))
time.sleep(45)
''');
    final pidFile = File(p.join(dir.path, 'pid'));
    final python = p.join(venv!, 'bin', 'python');
    final adapter = StdioDebugAdapterTransport(python, [
      '-m',
      'debugpy.adapter',
    ], workingDirectory: dir.path);
    final f = await createRealDebugService(
      type: 'debugpy',
      label: 'Python',
      factory: RealAdapterFactory((_) => adapter),
      folder: dir.path,
    );
    addTearDown(f.service.dispose);
    final started = await f.service.startDebugging(null, {
      'type': 'debugpy',
      'name': 'main',
      'request': 'launch',
      'program': program.path,
      'python': python,
      'console': 'internalConsole',
      'cwd': dir.path,
    });
    expect(started, isTrue, reason: f.host.errors.join(', '));
    await until(() => pidFile.existsSync() && pidFile.lengthSync() > 0);
    final pid = int.parse(pidFile.readAsStringSync());
    final adapterPid = adapter.pid!;
    expect(processRunning(pid), isTrue);
    f.service.dispose();
    await until(
      () => !processRunning(adapterPid) && !processRunning(pid),
      timeout: const Duration(seconds: 8),
    );
  }, skip: Platform.isWindows || venv == null);
}

import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show AgentPaths, SessionStore;
import 'package:bao_remote/local.dart' show ClaudeSessions;
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_storage_io.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_registry.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/plugins/kernel_plugin_manager.dart';
import 'package:baocode/kernel/plugins/plugin_claude_transport.dart';
import 'package:baocode/kernel/plugins/plugin_kernel.dart';
import 'package:baocode/kernel/plugins/plugin_process.dart';
import 'package:flutter_test/flutter_test.dart';

class _Agent with KernelEventSource implements AgentKernel {
  final sent = <String>[];
  final first = Completer<void>();
  int cancels = 0;

  @override
  void send(KernelTurn turn) {
    sent.add(turn.id);
    if (!first.isCompleted) first.complete();
  }

  @override
  void cancel() => cancels++;
  @override
  KernelDescriptor get descriptor => KernelRegistry.claudeCode;
  @override
  KernelHealth get health => KernelHealth.ready;
  @override
  String get sessionId => 'saved';
  @override
  void answer(String requestId, InteractionAnswer answer) {}
  @override
  void prepare() {}
  @override
  void restart() {}
  @override
  void release() {}
  @override
  void dispose() => closeEvents();
  @override
  Future<void> get stopped async {}
}

class _DelayedProcess implements PluginProcess {
  final creation = Completer<Object?>();
  final sent = <String>[];

  @override
  bool get isRunning => true;
  @override
  void attachSession(String instanceId, PluginSessionHooks hooks) {}
  @override
  void detachSession(String instanceId) {}
  @override
  Future<Object?> request(
    String method, [
    Object? params,
    Duration? timeout,
    Future<void>? cancel,
  ]) async {
    if (method == 'session/create') return creation.future;
    if (method == 'session/send') {
      sent.add(((params as Map)['turn'] as Map)['id'] as String);
    }
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const plugin = KernelPluginManager.genericAcpId;
  late Directory temp;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('generic-acp-resume-');
    addTearDown(() => temp.deleteSync(recursive: true));
  });

  test(
    'Generic ACP cancellation during startup does not send a stale prompt',
    () async {
      final process = _DelayedProcess();
      final kernel = PluginKernel(
        descriptor: KernelRegistry.claudeCode,
        context: KernelContext(cwd: temp.path),
        process: process,
        resolveAcpLaunch: (_) async => const {},
      );
      addTearDown(kernel.dispose);
      final ended = kernel.events
          .where((e) => e is TurnEnded)
          .cast<TurnEnded>()
          .first;
      kernel.send(const KernelTurn(id: 'old', text: 'old'));
      kernel.cancel();
      kernel.send(const KernelTurn(id: 'priority', text: 'priority'));
      process.creation.complete({});
      await pumpEventQueue();
      expect(process.sent, ['priority']);
      expect((await ended).turnId, 'old');
      expect((await ended).interrupted, isTrue);
    },
  );

  for (final indexed in [false, true]) {
    test('Generic ACP scopes lazy resume to Agent (index $indexed)', () async {
      final env = {'CLAUDE_CONFIG_DIR': '${temp.path}/config'};
      const sid = 'shared';
      final file = AgentPaths.from(env).sessionFile(temp.path, sid);
      final store = SessionStore(sessionId: sid, cwd: temp.path, file: file);
      store.append({
        'type': 'user',
        'uuid': 'old',
        'message': {'role': 'user', 'content': 'Hello'},
      });
      void note(String agentId, String? remote) => store.note({
        'type': 'kernel-session',
        'kernelId': plugin,
        'agentId': agentId,
        'remoteSessionId': remote,
        'syncedUuid': 'old',
      });
      note('agent/a', 'a-1');
      note('b', 'b-1');
      note('agent/a', 'a-2');
      note('c', 'c-1');
      note('c', null);
      if (indexed) {
        final page = await ClaudeSessions.readPage(
          file,
          turns: 1,
          indexDir: ClaudeStorage.indexCacheDir,
        );
        expect(
          page.entries
              .where((e) => e['type'] == 'kernel-session')
              .map((e) => e['remoteSessionId']),
          ['b-1', 'a-2'],
        );
      } else {
        File(file).writeAsStringSync(
          '{"type":"kernel-session","kernelId":"generic-acp",',
          mode: FileMode.append,
        );
      }
      for (final (agentId, expected) in [
        ('agent/a', 'a-2'),
        ('b', 'b-1'),
        ('c', null),
        ('d', null),
      ]) {
        final created = Completer<KernelContext>();
        final transport = await PluginClaudeTransport.start(
          ClaudeLaunch(
            cwd: temp.path,
            resume: sid,
            pluginId: plugin,
            model: agentId == 'b' ? null : genericAcpModelId(agentId, 'same'),
          ),
          pluginId: plugin,
          label: 'Generic ACP',
          environment: env,
          acpAgentId: 'b',
          createKernel: (ctx) {
            created.complete(ctx);
            return _Agent();
          },
        );
        addTearDown(transport.close);
        transport.write({
          'type': 'control_request',
          'request_id': 'init',
          'request': {'subtype': 'initialize'},
        });
        final context = await created.future;
        expect(context.settings['acpAgentId'], agentId);
        expect(context.resume?.id, expected);
      }
    });
  }

  test('Generic ACP interrupts once for priority now and waits for the active prompt', () async {
    final agent = _Agent();
    final transport = await PluginClaudeTransport.start(
      ClaudeLaunch(cwd: temp.path, pluginId: plugin),
      pluginId: plugin,
      label: 'Generic ACP',
      acpAgentId: 'a',
      store: SessionStore(sessionId: 'chat', cwd: temp.path),
      createKernel: (_) => agent,
    );
    addTearDown(transport.close);
    void send(String id, {bool now = false}) => transport.write({
      'type': 'user',
      'uuid': id,
      'priority': now ? 'now' : 'later',
      'message': {'role': 'user', 'content': id},
    });
    send('one');
    await agent.first.future;
    send('two');
    send('withdrawn');
    send('first', now: true);
    send('second', now: true);
    transport.write({
      'type': 'control_request',
      'request_id': 'cancel',
      'request': {
        'subtype': 'cancel_async_message',
        'message_uuid': 'withdrawn',
      },
    });
    expect(agent.cancels, 1);
    expect(agent.sent, ['one']);
    for (final id in ['one', 'second', 'first', 'two']) {
      final result = transport.messages.firstWhere(
        (m) => m['type'] == 'result',
      );
      agent.emit(TurnEnded(agent.nextSeq, id, interrupted: id == 'one'));
      await result;
      await pumpEventQueue();
    }
    expect(agent.sent, ['one', 'second', 'first', 'two']);
  });
}

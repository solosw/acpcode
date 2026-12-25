import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_code_translator.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/plugins/kernel_plugin_manager.dart';
import 'package:baocode/kernel/plugins/plugin_claude_transport.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

class _Agent with KernelEventSource implements AgentKernel {
  @override
  KernelDescriptor get descriptor => KernelDescriptor(
    id: KernelPluginManager.genericAcpId,
    label: 'ACP',
    icon: Icons.hub,
    description: 'ACP',
    create: (_) => this,
  );

  @override
  KernelHealth get health => const KernelHealth(KernelHealthStatus.ready);
  @override
  String get sessionId => 'test';
  @override
  void prepare() {}
  @override
  void send(KernelTurn turn) {
    emit(TurnStarted(nextSeq, turn.id));
    const card = AgentItem(description: 'Outer', id: 'outer');
    emit(ItemUpserted(nextSeq, 'outer', card));
    emit(
      ItemUpserted(
        nextSeq,
        'acp_session_message_1',
        const UserMessageItem(text: 'ab'),
      ),
    );
    emit(
      ItemUpserted(
        nextSeq,
        'acp_session_message_1',
        const UserMessageItem(text: 'abc'),
      ),
    );
    emit(
      ItemUpserted(
        nextSeq,
        'outer',
        card.copyWith(
          status: CommandStatus.succeeded,
          children: const [
            AgentItem(
              id: 'child',
              description: 'Child',
              status: CommandStatus.failed,
              children: [
                UserMessageItem(text: 'task'),
                ToolCallItem(
                  kind: ToolKind.read,
                  target: 'read',
                  callId: 'r',
                  input: {'path': 'demo'},
                  output: 'content',
                ),
                AssistantTextItem('reply'),
              ],
            ),
          ],
        ),
      ),
    );
    emit(TurnEnded(nextSeq, turn.id));
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {}
  @override
  void cancel() {}
  @override
  void restart() {}
  @override
  void release() {}
  @override
  void dispose() => closeEvents();
  @override
  Future<void> get stopped async {}
}

void main() {
  test('Generic ACP preserves nested tasks and inter-session messages live and on replay', () async {
    final cwd = Directory.current.path;
    const pluginId = KernelPluginManager.genericAcpId;
    final store = SessionStore(sessionId: 'test', cwd: cwd);
    final transport = await PluginClaudeTransport.start(
      ClaudeLaunch(cwd: cwd, pluginId: pluginId),
      pluginId: pluginId,
      acpAgentId: 'local',
      label: 'ACP',
      store: store,
      createKernel: (_) => _Agent(),
    );
    addTearDown(() async {
      transport.close();
      await transport.exited;
    });
    final live = <Map<String, Object?>>[];
    final sub = transport.messages.listen(live.add);
    addTearDown(sub.cancel);
    final done = transport.messages.firstWhere((m) => m['type'] == 'result');
    transport.write({
      'type': 'user',
      'uuid': 'turn',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'go'},
        ],
      },
    });
    expect((await done)['is_error'], isFalse);
    for (final replay in [false, true]) {
      final events = <KernelEvent>[];
      var seq = 0;
      final translator = ClaudeTranslator(
        emit: events.add,
        nextSeq: () => ++seq,
      )..replaying = replay;
      for (final message in replay ? store.chain : live) {
        translator.translate(
          jsonDecode(jsonEncode(message)) as Map<String, Object?>,
        );
      }
      final items = {
        for (final e in events.whereType<ItemUpserted>()) e.id: e.item,
      };
      expect((items['acp_session_message_1'] as UserMessageItem).text, 'abc');
      final outer = items['outer'] as AgentItem;
      expect(outer.status, CommandStatus.succeeded);
      final child = outer.children.single as AgentItem;
      expect(child.status, CommandStatus.failed);
      final read = child.children.whereType<ToolCallItem>().single;
      expect(read.callId, 'r');
      expect(read.input, {'path': 'demo'});
      expect(read.output, 'content');
      expect((child.children.last as AssistantTextItem).text, 'reply');
      expect(items.containsKey('child'), isFalse);
      expect(items.containsKey('r'), isFalse);
      final tasks = events.whereType<TasksReported>().last.tasks;
      expect(tasks.map((t) => t.id), ['outer', 'child']);
      expect(tasks.every((t) => !t.stoppable), isTrue);
    }
  });
}

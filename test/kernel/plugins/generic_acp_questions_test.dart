import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_registry.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/plugins/kernel_plugin_manager.dart';
import 'package:baocode/kernel/plugins/plugin_claude_transport.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:flutter_test/flutter_test.dart';

class _AskingPlugin with KernelEventSource implements AgentKernel {
  final answers = <(String, QuestionAnswer)>[];

  void ask(String id) => emit(
    InteractionRequested(
      nextSeq,
      QuestionRequest(
        id: id,
        title: 'Choose a command',
        questions: const [
          Question(
            prompt: 'Which one?',
            header: 'Command',
            options: [QuestionOption('First'), QuestionOption('Second, item')],
            allowOther: false,
          ),
        ],
      ),
    ),
  );

  @override
  void answer(String requestId, InteractionAnswer answer) {
    answers.add((requestId, answer as QuestionAnswer));
    emit(InteractionResolved(nextSeq, requestId));
  }

  @override
  void send(KernelTurn turn) => ask('first');
  @override
  KernelDescriptor get descriptor => KernelRegistry.claudeCode;
  @override
  KernelHealth get health => KernelHealth.ready;
  @override
  String get sessionId => 'test';
  @override
  void prepare() {}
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
  test(
    'Generic ACP fixed choices survive the host round trip in full access mode',
    () async {
      final temp = Directory.systemTemp.createTempSync('acp-questions-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final plugin = _AskingPlugin();
      final kernel = ClaudeCodeKernel(
        KernelRegistry.claudeCode,
        KernelContext(
          cwd: temp.path,
          settings: const {'permission': 'bypassPermissions'},
        ),
        providers: ModelProviders.memory(),
        start: (launch) => PluginClaudeTransport.start(
          launch,
          pluginId: KernelPluginManager.genericAcpId,
          label: 'Generic ACP',
          store: SessionStore(sessionId: 'questions', cwd: temp.path),
          createKernel: (_) => plugin,
        ),
      );
      addTearDown(kernel.dispose);
      final panels = <QuestionRequest>[];
      final sub = kernel.events.listen((event) {
        if (event case InteractionRequested(
          request: final QuestionRequest panel,
        )) {
          panels.add(panel);
        }
      });
      addTearDown(sub.cancel);
      kernel.send(const KernelTurn(id: 'turn', text: 'ask'));
      await pumpEventQueue();
      final panel = panels.single;
      expect(panel.title, 'Choose a command');
      expect(panel.questions.single.header, 'Command');
      expect(panel.questions.single.allowOther, isFalse);
      expect(plugin.answers, isEmpty);
      kernel.answer(
        panel.id,
        const QuestionAnswer([
          ['Second, item'],
        ]),
      );
      await pumpEventQueue();
      expect(plugin.answers.single.$1, 'first');
      expect(plugin.answers.single.$2.picks, [
        ['Second, item'],
      ]);

      plugin.ask('second');
      await pumpEventQueue();
      expect(panels, hasLength(2));
      kernel.answer(panels.last.id, const QuestionAnswer([], skipped: true));
      await pumpEventQueue();
      expect(plugin.answers.last.$1, 'second');
      expect(plugin.answers.last.$2.skipped, isTrue);
    },
  );
}

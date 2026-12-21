// The debugger's commands (debugCommands.ts, debug.contribution.ts), its
// context keys, and the status bar's mark of a session debugged
// (statusbarColorProvider.ts), over the window's DebugViewService.

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../debug/common/debug_model.dart' show Thread;
import '../../../debug/common/debug_types.dart';
import '../../../debug/ui/debug_strings.dart';
import '../../../debug/ui/debug_toolbar.dart' show debugActionThread;
import '../../../keybindings/keybinding_service.dart';
import '../../../theme/codicons.dart';
import '../../../theme/workbench_theme.dart' show themeColors;
import '../../ide_status_bar.dart';
import '../../services/debug_view.dart';
import '../actions.dart';
import '../context_keys.dart';
import '../contributions.dart';
import '../services.dart';
import '../statusbar.dart';
import '../views.dart';

/// The status bar's debugging mark: right of the remote's entry.
const debuggingPriority = 90.0;

class DebugContribution extends WorkbenchRegistrations {
  DebugContribution(WorkbenchServices services) {
    final debug = services.get<DebugViewService>();
    final host = services.get<WorkbenchHost>();
    bool hasDebugger(WorkbenchServices _) => debug.service != null;
    bool canStart(WorkbenchServices _) =>
        debug.service?.state == DebugState.inactive;

    /// One on the thread stepped (the focused one, else the first stopped).
    WorkbenchAction step(
      String id,
      Future<void> Function(Thread thread) run, {
      DebugState state = DebugState.stopped,
    }) => WorkbenchAction.catalog(
      'workbench.action.debug.$id',
      precondition: (_) =>
          debug.service?.state == state &&
          debugActionThread(debug.service!) != null,
      run: (_, _) {
        final thread = switch (debug.service) {
          final service? => debugActionThread(service),
          null => null,
        };
        if (thread != null) unawaited(run(thread).catchError(host.report));
      },
    );

    add(
      services.get<ActionRegistry>().registerAll([
        WorkbenchAction.catalog(
          'workbench.view.debug',
          precondition: hasDebugger,
          run: (_, _) => host.showView(IdeSideView.debug),
        ),
        WorkbenchAction.catalog(
          'debug.start',
          precondition: canStart,
          run: (_, _) => debug.runAndDebug((view) => view.start()),
        ),
        WorkbenchAction.catalog(
          'debug.startFromConfig',
          precondition: hasDebugger,
          takesArgs: true,
          run: (_, args) {
            final config = args is Map ? args.cast<String, Object?>() : null;
            debug.runAndDebug((view) => view.start(config: config));
          },
        ),
        WorkbenchAction.catalog(
          'debug.addConfiguration',
          precondition: hasDebugger,
          run: (_, _) => debug.runAndDebug((view) => view.addConfiguration()),
        ),
        WorkbenchAction.catalog(
          'debug.openConfigFile',
          precondition: hasDebugger,
          run: (_, _) => debug.runAndDebug((view) => view.openConfigFile()),
        ),
        WorkbenchAction.catalog(
          'workbench.action.debug.run',
          precondition: canStart,
          run: (_, _) =>
              debug.runAndDebug((view) => view.runWithoutDebugging()),
        ),
        WorkbenchAction.catalog(
          'workbench.action.toggleRepl',
          precondition: hasDebugger,
          run: (_, _) => debug.toggleRepl(),
        ),
        WorkbenchAction.catalog(
          'workbench.action.debug.stop',
          precondition: (_) => debug.inDebugMode,
          run: (_, _) {
            final service = debug.service!;
            unawaited(
              service
                  .stopSession(
                    service.viewModel.focusedSession,
                    disconnect: service.viewModel.focusedSessionIsAttach,
                  )
                  .catchError(host.report),
            );
          },
        ),
        WorkbenchAction.catalog(
          'workbench.action.debug.restart',
          precondition: (_) => debug.service?.viewModel.focusedSession != null,
          run: (_, _) {
            final service = debug.service;
            final session = service?.viewModel.focusedSession;
            if (session != null) {
              unawaited(
                service!.restartSession(session).catchError(host.report),
              );
            }
          },
        ),
        WorkbenchAction.catalog(
          'editor.debug.action.toggleBreakpoint',
          precondition: (_) {
            final service = debug.service;
            final editor = service?.host.activeEditor;
            return editor != null &&
                editor.lineNumber != null &&
                service!.canSetBreakpointsIn(editor.languageId);
          },
          run: (_, _) =>
              unawaited(debug.toggleBreakpoint().catchError(host.report)),
        ),
        step('continue', (thread) => thread.continue_()),
        step('pause', (thread) => thread.pause(), state: DebugState.running),
        step('stepOver', (thread) => thread.next()),
        step('stepInto', (thread) => thread.stepIn()),
        step('stepOut', (thread) => thread.stepOut()),
      ]),
    );
    add(
      services.get<ContextKeyService>().addProvider(
        (key) => switch (key) {
          'inDebugMode' => debug.inDebugMode,
          'debugState' => debug.service?.state.name,
          _ => null,
        },
      ),
    );
    add(
      services
          .get<StatusbarService>()
          .addEntry(
            'status.debugging',
            StatusbarAlignment.left,
            priority: debuggingPriority,
            changes: Listenable.merge([debug, KeybindingService.instance]),
            (context) => _debuggingItem(context, debug, host),
          )
          .dispose,
    );
  }
}

/// While a session is debugged, a mark of the debugging colors: the bar
/// on the window's color, not the bar of them upstream's
/// (statusbarColorProvider.ts).
IdeStatusBarItem? _debuggingItem(
  BuildContext context,
  DebugViewService debug,
  WorkbenchHost host,
) {
  final service = debug.service;
  if (service == null || service.state == DebugState.inactive) return null;
  final s = DebugStrings.of(context);
  final background = themeColors['statusBar.debuggingBackground'];
  final foreground = themeColors['statusBar.debuggingForeground'];
  return IdeStatusBarItem(
    service.viewModel.focusedSession?.getLabel() ?? s.runAndDebug,
    icon: Codicons.debugAltSmall,
    color: foreground,
    background: background,
    hoverBackground: Color.alphaBlend(
      foreground.withValues(alpha: 0.12),
      background,
    ),
    tooltip: KeybindingService.instance.titleWithKeybinding(
      s.runAndDebug,
      'workbench.view.debug',
    ),
    onTap: () => host.showView(IdeSideView.debug),
  );
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../chat/chat_session.dart';
import '../chat/composer/composer_picker.dart';
import '../chat/composer/kernel_option_text.dart';
import '../chat/widgets/tool_call_row.dart' show scheduleCronIcon;
import '../ide/ide_button.dart';
import '../ide/ide_modal.dart';
import '../kernel/agent_kernel.dart';
import '../kernel/kernel_types.dart';
import '../l10n/l10n.dart';
import '../remote/remote_location.dart';
import '../settings/pages/settings_widgets.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../workspace/workspace.dart';
import '../workspace/workspace_page_header.dart';
import 'schedule_label.dart';
import 'scheduled_executor.dart';
import 'scheduled_task.dart';
import 'task_scheduler.dart';

class ScheduledTasksView extends StatefulWidget {
  const ScheduledTasksView({
    super.key,
    required this.scheduler,
    required this.workspace,
    required this.onClose,
    required this.onOpenAgent,
    this.leading,
    this.titleBarInset = 12,
  });
  final TaskScheduler scheduler;
  final Workspace workspace;
  final VoidCallback onClose;
  final ValueChanged<AgentThread> onOpenAgent;
  final Widget? leading;
  final double titleBarInset;

  @override
  State<ScheduledTasksView> createState() => _ScheduledTasksViewState();
}

String _date(BuildContext context, DateTime? date) => date == null
    ? '—'
    : '${MaterialLocalizations.of(context).formatShortDate(date)} ${TimeOfDay.fromDateTime(date).format(context)}';

class _ScheduledTasksViewState extends State<ScheduledTasksView> {
  ScheduledTask? _editing;
  bool _creating = false;

  void _closeEditor() => setState(() {
    _creating = false;
    _editing = null;
  });

  Future<void> _delete(ScheduledTask task) async {
    final l10n = context.l10n;
    final confirmed = await showIdeModal<bool>(
      context,
      builder: (context) => IdeModal(
        title: l10n.scheduledDelete,
        width: 380,
        actions: [
          IdeButton(
            label: l10n.scheduledCancel,
            secondary: true,
            onPressed: () => Navigator.pop(context, false),
          ),
          IdeButton(
            label: l10n.scheduledDelete,
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
        child: Text(
          task.name,
          style: SettingsText.label,
          maxLines: 4,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
    if (confirmed == true && mounted) await widget.scheduler.remove(task);
  }

  Future<void> _openChat(ScheduledTask task) async {
    try {
      final thread = await widget.workspace.scheduledAgent(
        location: task.sessionLocation ?? task.worktree ?? task.project,
        kernelId: task.kernel,
        settings: task.settings,
        resumeId: task.sessionId,
      );
      if (mounted) widget.onOpenAgent(thread);
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.toString())));
      }
    }
  }

  Widget _clock(double size, Color color) => SvgPicture.asset(
    scheduleCronIcon,
    width: size,
    height: size,
    colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
  );

  Widget _taskRow(ScheduledTask task) {
    final l10n = context.l10n;
    final scheduler = widget.scheduler;
    final running = scheduler.running(task.id);
    final path = task.worktree ?? task.project;
    final agent =
        widget.workspace.kernels
            .where((k) => k.id == task.kernel)
            .firstOrNull
            ?.label ??
        task.kernel;
    final preview = task.script.isEmpty ? task.prompt : '\$ ${task.script}';
    return SettingsCard(
      key: ValueKey(task.id),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (running)
                    const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    _clock(
                      16,
                      task.enabled ? AppColors.accent : AppColors.textFaint,
                    ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Tooltip(
                      message: task.name,
                      child: Text(
                        task.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: SettingsText.label.copyWith(
                          fontWeight: FontWeight.w600,
                          color: task.enabled
                              ? AppColors.textPrimary
                              : AppColors.textMuted,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: l10n.scheduledRunNow,
                    icon: const Icon(Codicons.play),
                    onPressed: running
                        ? null
                        : () => unawaited(scheduler.run(task)),
                  ),
                  IconButton(
                    tooltip: l10n.scheduledEdit,
                    icon: const Icon(Codicons.edit),
                    onPressed: running
                        ? null
                        : () => setState(() => _editing = task),
                  ),
                  IconButton(
                    tooltip: l10n.scheduledDelete,
                    icon: const Icon(Codicons.trash),
                    onPressed: running ? null : () => unawaited(_delete(task)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: SettingsSwitch(
                      semanticLabel: task.name,
                      value: task.enabled,
                      onChanged: (v) =>
                          unawaited(scheduler.setEnabled(task, v)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: SettingsColors.hover,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      child: Text(
                        scheduleLabel(task.schedule, l10n),
                        style: SettingsText.description.copyWith(
                          color: AppColors.text,
                        ),
                      ),
                    ),
                  ),
                  Tooltip(
                    message: path,
                    child: Text(
                      '$agent · $path',
                      style: SettingsText.description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              if (preview != task.name) ...[
                const SizedBox(height: 8),
                Text(
                  preview,
                  style: task.script.isEmpty
                      ? SettingsText.label
                      : SettingsText.path,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
              if (task.error case final error?) ...[
                const SizedBox(height: 8),
                SelectableText(
                  error,
                  style: SettingsText.description.copyWith(
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Wrap(
            spacing: 16,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '${l10n.scheduledNextRun}  ${_date(context, task.nextRun)}',
                style: SettingsText.description,
              ),
              Text(
                '${l10n.scheduledLastRun}  ${_date(context, task.lastRun)}',
                style: SettingsText.description,
              ),
              if (task.sessionId != null)
                IdeButton(
                  secondary: true,
                  icon: Codicons.commentDiscussion,
                  label: l10n.scheduledOpenChat,
                  onPressed: () => unawaited(_openChat(task)),
                ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.scheduler,
    builder: (context, _) {
      final l10n = context.l10n;
      final scheduler = widget.scheduler;
      final tasks = scheduler.tasks;
      final editing = _creating || _editing != null;
      return IconButtonTheme(
        data: IconButtonThemeData(
          style: IconButton.styleFrom(
            foregroundColor: AppColors.textMuted,
            iconSize: 16,
            padding: EdgeInsets.zero,
            minimumSize: const Size.square(30),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
        ),
        child: WorkspaceWidthBuilder(
          builder: (context, side, width) => Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                  widget.titleBarInset.clamp(side, double.infinity),
                  WorkspacePageMetrics.topPadding,
                  side,
                  WorkspacePageMetrics.headerBottomGap,
                ),
                child: Row(
                  children: [
                    ?widget.leading,
                    if (widget.leading != null) const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _creating
                            ? l10n.scheduledCreate
                            : _editing?.name ?? l10n.scheduledTitle,
                        style: SettingsText.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (!editing)
                      IdeButton(
                        label: l10n.scheduledCreate,
                        icon: Codicons.add,
                        radius: 8,
                        onPressed: scheduler.ready
                            ? () => setState(() => _creating = true)
                            : null,
                      ),
                    const SizedBox(width: 6),
                    IconButton(
                      onPressed: widget.onClose,
                      tooltip: l10n.scheduledClose,
                      icon: const Icon(Codicons.close),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: editing
                    ? Padding(
                        padding: EdgeInsets.symmetric(horizontal: side),
                        child: _TaskEditor(
                          key: ValueKey(_editing?.id ?? 'new'),
                          workspace: widget.workspace,
                          task: _editing,
                          onCancel: _closeEditor,
                          onSave: (task) async {
                            await scheduler.save(task);
                            if (mounted) _closeEditor();
                          },
                        ),
                      )
                    : !scheduler.ready
                    ? const Center(child: CircularProgressIndicator())
                    : Column(
                        children: [
                          Padding(
                            padding: EdgeInsets.fromLTRB(side, 0, side, 14),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                l10n.scheduledRuntimeHint,
                                style: SettingsText.description,
                              ),
                            ),
                          ),
                          Expanded(
                            child: tasks.isEmpty
                                ? Center(
                                    child: Padding(
                                      padding: EdgeInsets.symmetric(
                                        horizontal: side,
                                      ),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          _clock(28, AppColors.textFaint),
                                          const SizedBox(height: 10),
                                          Text(
                                            l10n.scheduledEmpty,
                                            textAlign: TextAlign.center,
                                            style: SettingsText.description,
                                          ),
                                        ],
                                      ),
                                    ),
                                  )
                                : ListView.separated(
                                    padding: EdgeInsets.fromLTRB(
                                      side,
                                      0,
                                      side,
                                      20,
                                    ),
                                    itemCount: tasks.length,
                                    separatorBuilder: (_, _) =>
                                        const SizedBox(height: 10),
                                    itemBuilder: (_, i) => _taskRow(tasks[i]),
                                  ),
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _TaskEditor extends StatefulWidget {
  const _TaskEditor({
    super.key,
    required this.workspace,
    required this.task,
    required this.onCancel,
    required this.onSave,
  });
  final Workspace workspace;
  final ScheduledTask? task;
  final VoidCallback onCancel;
  final Future<void> Function(ScheduledTask) onSave;
  @override
  State<_TaskEditor> createState() => _TaskEditorState();
}

class _TaskEditorState extends State<_TaskEditor> {
  late final _name = TextEditingController(text: widget.task?.name ?? '');
  late final _prompt = TextEditingController(text: widget.task?.prompt ?? '');
  late final _script = TextEditingController(text: widget.task?.script ?? '');
  late String _kernel =
      widget.task?.kernel ?? widget.workspace.kernels.first.id;
  late String? _project =
      widget.task?.project ??
      widget.workspace.current?.project.path ??
      widget.workspace.projects.firstOrNull?.path;
  late String? _host = _project == null
      ? null
      : RemoteLocation.hostOf(_project!);
  late String? _worktree = widget.task?.worktree;
  late bool _newWorktree = widget.task?.newWorktree ?? false;
  late bool _reuse = widget.task?.reuse ?? false;
  late String? _sessionId = widget.task?.sessionId;
  late String? _sessionLocation = widget.task?.sessionLocation;
  late Set<int> _days = {
    ...?widget.task?.schedule.days,
    if (widget.task?.schedule.kind != TaskScheduleKind.calendar) ...[
      1,
      2,
      3,
      4,
      5,
    ],
  };
  late TimeOfDay _time = TimeOfDay(
    hour: widget.task?.schedule.kind == TaskScheduleKind.calendar
        ? widget.task!.schedule.hour
        : 9,
    minute: widget.task?.schedule.minute ?? 0,
  );
  late TaskScheduleKind _scheduleKind =
      widget.task?.schedule.kind ?? TaskScheduleKind.calendar;
  late int _intervalUnit = switch (widget.task?.schedule.intervalMinutes) {
    final int minutes when minutes % 1440 == 0 => 1440,
    final int minutes when minutes % 60 == 0 => 60,
    _ => 1,
  };
  late final _interval = TextEditingController(
    text: ((widget.task?.schedule.intervalMinutes ?? 30) ~/ _intervalUnit)
        .toString(),
  );
  late final _cron = TextEditingController(
    text: widget.task?.schedule.cronExpression ?? '0 9 * * 1-5',
  );

  TaskSchedule? get _schedule {
    try {
      return switch (_scheduleKind) {
        TaskScheduleKind.calendar => TaskSchedule(
          hour: _time.hour,
          minute: _time.minute,
          days: _days,
        ),
        TaskScheduleKind.interval => TaskSchedule.interval(
          minutes: (int.tryParse(_interval.text.trim()) ?? 0) * _intervalUnit,
        ),
        TaskScheduleKind.cron => TaskSchedule.cron(_cron.text),
      };
    } on ArgumentError {
      return null;
    } on FormatException {
      return null;
    }
  }

  ChatSession? _preview;
  bool _loading = true;
  bool _picking = false;
  bool _saving = false;
  String? _error;
  List<String> _worktrees = [];
  int _generation = 0;
  Completer<void>? _cancelConfiguration;

  @override
  void initState() {
    super.initState();
    widget.workspace.addListener(_changed);
    unawaited(_configure(widget.task?.settings ?? const {}));
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _disposePreview() {
    _cancelConfiguration?.complete();
    _cancelConfiguration = null;
    final old = _preview;
    _preview = null;
    if (old != null) {
      old.removeListener(_changed);
      old.detach();
      old.dispose();
    }
  }

  Future<void> _configure([Map<String, String> settings = const {}]) async {
    final generation = ++_generation;
    _disposePreview();
    _loading = true;
    _picking = false;
    _error = null;
    if (mounted) setState(() {});
    final descriptor = widget.workspace.kernels
        .where((k) => k.id == _kernel)
        .firstOrNull;
    final project = _project;
    if (project == null || descriptor == null) {
      setState(() => _loading = false);
      return;
    }
    final preview = ChatSession(
      kernel: descriptor,
      kernels: widget.workspace.kernels,
      kernelContext: KernelContext(
        cwd: _worktree ?? project,
        settings: settings,
      ),
      historyCount: 0,
    );
    _preview = preview;
    final cancel = _cancelConfiguration = Completer<void>();
    preview.addListener(_changed);
    preview.attach();
    try {
      await applyTaskSettings(preview, settings, cancelled: cancel.future);
    } on Object catch (error) {
      if (mounted && generation == _generation) _error = error.toString();
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  String? get _selectableSessionId {
    final id = _sessionId;
    if (id == null) return null;
    return widget.workspace.threads.any(
          (thread) =>
              thread.id == id &&
              thread.kernel.id == _kernel &&
              thread.project.path ==
                  (_sessionLocation ?? _worktree ?? _project) &&
              thread.archived,
        )
        ? null
        : id;
  }

  void _resetSession() {
    _sessionId = null;
    _sessionLocation = null;
  }

  Future<void> _pick(
    KernelChoiceKind kind,
    KernelOption option,
    void Function(KernelOption) select, {
    bool toggle = false,
  }) async {
    final preview = _preview;
    if (preview == null || _picking) return;
    final generation = _generation;
    setState(() {
      _picking = true;
      _error = null;
    });
    try {
      final model = preview.models?.selected.id ?? '';
      final enabled =
          preview
              .modelSettings(model)
              .where((s) => s.kind == kind)
              .firstOrNull
              ?.selected ==
          null;
      select(option);
      await waitForTaskSession(
        preview,
        () => toggle
            ? (preview
                          .modelSettings(model)
                          .where((s) => s.kind == kind)
                          .firstOrNull
                          ?.selected !=
                      null) ==
                  enabled
            : preview.selected(kind) == option.id,
        cancelled: _cancelConfiguration?.future,
      );
    } on Object catch (error) {
      if (mounted && generation == _generation) _error = error.toString();
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _picking = false);
      }
    }
  }

  Future<void> _loadWorktrees() async {
    final project = _project;
    if (project == null) return;
    try {
      final items = await taskGitService(project).worktrees();
      if (!mounted || project != _project) return;
      setState(
        () => _worktrees = [
          for (final item in items)
            if (!item.bare) RemoteLocation.of(_host, item.path),
        ],
      );
    } on Object catch (error) {
      if (mounted && project == _project) {
        setState(() => _error = error.toString());
      }
    }
  }

  Future<void> _save() async {
    final preview = _preview;
    final schedule = _schedule;
    if (preview == null ||
        _loading ||
        _picking ||
        schedule == null ||
        !_hasMessage ||
        _project == null) {
      return;
    }
    setState(() => _saving = true);
    try {
      final settings = {
        if (preview.models != null) 'model': preview.models!.selected.id,
        if (preview.modes != null) 'mode': preview.modes!.selected.id,
        if (preview.permissions != null)
          'permission': preview.permissions!.selected.id,
        for (final setting in preview.modelSettings(
          preview.models?.selected.id ?? '',
        ))
          setting.kind!.name: ?preview.selected(setting.kind!),
      };
      await widget.onSave(
        ScheduledTask(
          id: widget.task?.id ?? ChatSession.newTurnId(),
          name: _name.text.trim().isEmpty
              ? (_prompt.text.trim().isEmpty
                        ? _script.text.trim()
                        : _prompt.text.trim())
                    .split('\n')
                    .first
              : _name.text.trim(),
          prompt: _prompt.text.trim(),
          script: _script.text.trim(),
          kernel: _kernel,
          project: _project!,
          worktree: _newWorktree ? null : _worktree,
          newWorktree: _newWorktree,
          reuse: _reuse,
          settings: settings,
          schedule: schedule,
          enabled: widget.task?.enabled ?? true,
          sessionId: _reuse ? _selectableSessionId : null,
          sessionLocation: _reuse && _selectableSessionId != null
              ? _sessionLocation
              : null,
          lastRun: widget.task?.lastRun,
        ),
      );
    } on Object catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  bool get _hasMessage =>
      _prompt.text.trim().isNotEmpty || _script.text.trim().isNotEmpty;

  Widget _field(String label, Widget child) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: SettingsText.heading),
        const SizedBox(height: 6),
        child,
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final workspace = widget.workspace;
    final hosts = <String>{
      ...workspace.sshServers.keys,
      for (final project in workspace.projects) ?project.host,
      ?_host,
    };
    final projects = <String>{
      for (final project in workspace.projects)
        if (project.host == _host) project.path,
      if (_project != null && RemoteLocation.hostOf(_project!) == _host)
        _project!,
    };
    final preview = _preview;
    final mode = preview?.modes;
    final permission = preview?.permissions;
    final models = preview?.models;
    final selectedSessionId = _selectableSessionId;
    final schedule = _schedule;
    final sessions = workspace.threads.where(
      (t) =>
          !t.archived &&
          t.project.path == (_worktree ?? _project) &&
          t.kernel.id == _kernel &&
          t.id != null,
    );
    Widget choice(KernelChoiceKind kind, KernelChoice value) => ComposerPicker(
      options: [
        for (final option in value.options)
          kind == KernelChoiceKind.permission
              ? localizedKernelOption(l10n, _kernel, kind, option)
              : option,
      ],
      selected: kind == KernelChoiceKind.permission
          ? localizedKernelOption(l10n, _kernel, kind, value.selected)
          : value.selected,
      onSelected: (option) => unawaited(_pick(kind, option, value.onSelected)),
    );
    final config = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _field(
          l10n.scheduledAgent,
          DropdownButtonFormField<String>(
            initialValue: workspace.kernels.any((k) => k.id == _kernel)
                ? _kernel
                : null,
            isExpanded: true,
            items: [
              for (final kernel in workspace.kernels)
                DropdownMenuItem(value: kernel.id, child: Text(kernel.label)),
            ],
            onChanged: (v) {
              if (v == null) return;
              _kernel = v;
              _resetSession();
              unawaited(_configure());
            },
          ),
        ),
        if (_loading) const LinearProgressIndicator(),
        if (preview != null)
          IgnorePointer(
            ignoring: _loading || _picking,
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (mode != null) choice(KernelChoiceKind.mode, mode),
                if (permission != null)
                  choice(KernelChoiceKind.permission, permission),
                if (models != null) choice(KernelChoiceKind.model, models),
                for (final setting in preview.modelSettings(
                  models?.selected.id ?? '',
                ))
                  if (setting.toggle)
                    FilterChip(
                      label: Text(setting.options.first.label),
                      selected: setting.selected != null,
                      onSelected: (_) => unawaited(
                        _pick(
                          setting.kind!,
                          setting.options.first,
                          setting.onSelected,
                          toggle: true,
                        ),
                      ),
                    )
                  else
                    ComposerPicker(
                      options: setting.options,
                      selected: setting.selected ?? setting.options.first,
                      onSelected: (option) => unawaited(
                        _pick(setting.kind!, option, setting.onSelected),
                      ),
                    ),
              ],
            ),
          ),
        const SizedBox(height: 16),
        _field(
          l10n.scheduledHost,
          DropdownButtonFormField<String>(
            key: ValueKey('host-$_host'),
            initialValue: _host ?? '',
            isExpanded: true,
            items: [
              DropdownMenuItem(value: '', child: Text(l10n.scheduledLocalHost)),
              for (final host in hosts)
                DropdownMenuItem(
                  value: host,
                  child: Text(workspace.hostLabel(host)),
                ),
            ],
            onChanged: (v) {
              _host = v == '' ? null : v;
              _project = workspace.projects
                  .where((p) => p.host == _host)
                  .firstOrNull
                  ?.path;
              _worktree = null;
              _worktrees = [];
              _resetSession();
              unawaited(_configure());
            },
          ),
        ),
        _field(
          l10n.scheduledProject,
          DropdownButtonFormField<String>(
            key: ValueKey('project-$_project'),
            initialValue: _project,
            isExpanded: true,
            hint: Text(l10n.scheduledOpenProjectHint),
            items: [
              for (final path in projects)
                DropdownMenuItem(
                  value: path,
                  child: Text(
                    Project.at(path).name,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (v) {
              _project = v;
              _worktree = null;
              _worktrees = [];
              _resetSession();
              unawaited(_configure());
            },
          ),
        ),
        _field(
          l10n.scheduledWorkspace,
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<bool>(
                key: ValueKey('worktree-$_newWorktree'),
                isExpanded: true,
                initialValue: _newWorktree,
                items: [
                  DropdownMenuItem(
                    value: false,
                    child: Text(l10n.scheduledExistingWorktree),
                  ),
                  DropdownMenuItem(
                    value: true,
                    child: Text(l10n.scheduledNewWorktree),
                  ),
                ],
                onChanged: (v) {
                  setState(() {
                    _newWorktree = v ?? false;
                    _worktree = null;
                    _resetSession();
                  });
                  unawaited(_configure());
                },
              ),
              if (!_newWorktree) const SizedBox(height: 6),
              if (!_newWorktree)
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<String>(
                        key: ValueKey('tree-$_worktree'),
                        initialValue: _worktree ?? _project,
                        isExpanded: true,
                        items: [
                          for (final path in <String>{
                            ?_project,
                            ?_worktree,
                            ..._worktrees,
                          })
                            DropdownMenuItem(
                              value: path,
                              child: Text(
                                Project.at(path).name,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: (v) {
                          _worktree = v == _project ? null : v;
                          _resetSession();
                          unawaited(_configure());
                        },
                      ),
                    ),
                    IconButton(
                      onPressed: _project == null ? null : _loadWorktrees,
                      tooltip: l10n.scheduledLoadWorktrees,
                      icon: const Icon(Codicons.refresh),
                    ),
                  ],
                ),
              if (_newWorktree)
                Text(
                  l10n.scheduledNewWorktreeHint,
                  style: SettingsText.description,
                ),
            ],
          ),
        ),
        _field(
          l10n.scheduledSession,
          Column(
            children: [
              DropdownButtonFormField<bool>(
                key: ValueKey('reuse-$_reuse'),
                isExpanded: true,
                initialValue: _reuse,
                items: [
                  DropdownMenuItem(
                    value: false,
                    child: Text(l10n.scheduledFreshSession),
                  ),
                  DropdownMenuItem(
                    value: true,
                    child: Text(l10n.scheduledReuseSession),
                  ),
                ],
                onChanged: (v) => setState(() {
                  _reuse = v ?? false;
                  _resetSession();
                }),
              ),
              if (_reuse && !_newWorktree) const SizedBox(height: 6),
              if (_reuse && !_newWorktree)
                DropdownButtonFormField<String>(
                  key: ValueKey('session-$selectedSessionId'),
                  initialValue: selectedSessionId ?? '',
                  isExpanded: true,
                  items: [
                    DropdownMenuItem(
                      value: '',
                      child: Text(l10n.scheduledAutomaticSession),
                    ),
                    for (final thread in sessions)
                      DropdownMenuItem(
                        value: thread.id,
                        child: Text(
                          thread.localizedTitle(l10n),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    if (selectedSessionId != null &&
                        !sessions.any((t) => t.id == selectedSessionId))
                      DropdownMenuItem(
                        value: selectedSessionId,
                        child: Text(selectedSessionId),
                      ),
                  ],
                  onChanged: (v) => setState(() {
                    _sessionId = v == '' ? null : v;
                    _sessionLocation = _worktree ?? _project;
                  }),
                ),
            ],
          ),
        ),
        _field(
          l10n.scheduledSchedule,
          DropdownButtonFormField<TaskScheduleKind>(
            key: const ValueKey('scheduled-schedule-kind'),
            isExpanded: true,
            initialValue: _scheduleKind,
            items: [
              DropdownMenuItem(
                value: TaskScheduleKind.calendar,
                child: Text(l10n.scheduledCalendar),
              ),
              DropdownMenuItem(
                value: TaskScheduleKind.interval,
                child: Text(l10n.scheduledInterval),
              ),
              DropdownMenuItem(
                value: TaskScheduleKind.cron,
                child: Text(l10n.scheduledCron),
              ),
            ],
            onChanged: (value) {
              if (value != null) setState(() => _scheduleKind = value);
            },
          ),
        ),
        if (_scheduleKind == TaskScheduleKind.calendar) ...[
          _field(
            l10n.scheduledDays,
            DropdownButtonFormField<String>(
              isExpanded: true,
              key: ValueKey(_days.toList()..sort()),
              initialValue: _days.length == 7
                  ? 'daily'
                  : _days.length == 5 &&
                        !_days.contains(6) &&
                        !_days.contains(7)
                  ? 'weekdays'
                  : 'custom',
              items: [
                DropdownMenuItem(
                  value: 'daily',
                  child: Text(l10n.scheduledDaily),
                ),
                DropdownMenuItem(
                  value: 'weekdays',
                  child: Text(l10n.scheduledWeekdays),
                ),
                DropdownMenuItem(
                  value: 'custom',
                  child: Text(l10n.scheduledCustomDays),
                ),
              ],
              onChanged: (v) => setState(
                () => _days = v == 'daily'
                    ? {1, 2, 3, 4, 5, 6, 7}
                    : v == 'weekdays'
                    ? {1, 2, 3, 4, 5}
                    : {..._days},
              ),
            ),
          ),
          Wrap(
            spacing: 4,
            children: [
              for (var day = 1; day <= 7; day++)
                FilterChip(
                  label: Text(
                    MaterialLocalizations.of(context).narrowWeekdays[day % 7],
                  ),
                  selected: _days.contains(day),
                  onSelected: (v) => setState(() {
                    if (v) {
                      _days.add(day);
                    } else {
                      _days.remove(day);
                    }
                  }),
                ),
            ],
          ),
          _field(
            l10n.scheduledTime,
            OutlinedButton.icon(
              onPressed: () async {
                final time = await showTimePicker(
                  context: context,
                  initialTime: _time,
                );
                if (mounted && time != null) setState(() => _time = time);
              },
              icon: const Icon(Codicons.clock, size: 15),
              label: Text(_time.format(context)),
            ),
          ),
        ],
        if (_scheduleKind == TaskScheduleKind.interval) ...[
          _field(
            l10n.scheduledInterval,
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('scheduled-interval'),
                    controller: _interval,
                    keyboardType: TextInputType.number,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      errorText: schedule == null
                          ? l10n.scheduledIntervalError
                          : null,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: DropdownButtonFormField<int>(
                    key: const ValueKey('scheduled-interval-unit'),
                    isExpanded: true,
                    initialValue: _intervalUnit,
                    items: [
                      DropdownMenuItem(
                        value: 1,
                        child: Text(l10n.scheduledMinutes),
                      ),
                      DropdownMenuItem(
                        value: 60,
                        child: Text(l10n.scheduledHours),
                      ),
                      DropdownMenuItem(
                        value: 1440,
                        child: Text(l10n.scheduledIntervalDays),
                      ),
                    ],
                    onChanged: (value) {
                      if (value != null) setState(() => _intervalUnit = value);
                    },
                  ),
                ),
              ],
            ),
          ),
          Text(l10n.scheduledIntervalHint, style: SettingsText.description),
        ],
        if (_scheduleKind == TaskScheduleKind.cron) ...[
          _field(
            l10n.scheduledCron,
            TextField(
              key: const ValueKey('scheduled-cron'),
              controller: _cron,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: '*/30 * * * *',
                errorText: schedule == null ? l10n.scheduledCronError : null,
              ),
            ),
          ),
          Text(l10n.scheduledCronHint, style: SettingsText.description),
        ],
        if (schedule != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(
              '${l10n.scheduledNextRun}: ${_date(context, schedule.nextAfter(DateTime.now()))}',
              key: const ValueKey('scheduled-next-preview'),
              style: SettingsText.description.copyWith(color: AppColors.text),
            ),
          ),
      ],
    );
    final prompt = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _field(l10n.scheduledName, TextField(controller: _name)),
        Text(l10n.scheduledPrompt, style: SettingsText.heading),
        const SizedBox(height: 6),
        Expanded(
          child: TextField(
            key: const ValueKey('scheduled-prompt'),
            controller: _prompt,
            expands: true,
            maxLines: null,
            minLines: null,
            textAlignVertical: TextAlignVertical.top,
            onChanged: (_) => setState(() {}),
          ),
        ),
        const SizedBox(height: 6),
        Text(l10n.scheduledPromptHint, style: SettingsText.description),
        const SizedBox(height: 16),
        Text(l10n.scheduledScript, style: SettingsText.heading),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey('scheduled-script'),
          controller: _script,
          minLines: 2,
          maxLines: 4,
          onChanged: (_) => setState(() {}),
          style: SettingsText.path,
        ),
        const SizedBox(height: 6),
        Text(l10n.scheduledScriptHint, style: SettingsText.description),
      ],
    );
    final theme = Theme.of(context);
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: BorderSide(color: SettingsColors.stroke),
    );
    final controls = SettingsCard(
      children: [Padding(padding: const EdgeInsets.all(14), child: config)],
    );
    return Theme(
      data: theme.copyWith(
        textTheme: theme.textTheme.copyWith(
          titleMedium: SettingsText.label,
          bodyLarge: SettingsText.label,
        ),
        inputDecorationTheme: theme.inputDecorationTheme.copyWith(
          isDense: true,
          filled: true,
          fillColor: AppColors.conversationSurface,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 11,
          ),
          border: border,
          enabledBorder: border,
          disabledBorder: border,
          focusedBorder: border.copyWith(
            borderSide: BorderSide(color: AppColors.accent),
          ),
          hintStyle: SettingsText.description,
          errorMaxLines: 4,
        ),
        chipTheme: theme.chipTheme.copyWith(
          labelStyle: SettingsText.description,
          showCheckmark: false,
          selectedColor: AppColors.accent.withValues(alpha: .18),
          side: BorderSide(color: SettingsColors.stroke),
          shape: const StadiumBorder(),
        ),
      ),
      child: Column(
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide = constraints.maxWidth >= 700;
                final form = SizedBox(
                  height: wide && constraints.maxHeight > 510
                      ? constraints.maxHeight - 16
                      : 494,
                  child: prompt,
                );
                return wide
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: SingleChildScrollView(
                              primary: false,
                              padding: const EdgeInsets.only(bottom: 16),
                              child: form,
                            ),
                          ),
                          const SizedBox(width: 20),
                          SizedBox(
                            width: 320,
                            child: SingleChildScrollView(
                              primary: false,
                              padding: const EdgeInsets.only(bottom: 16),
                              child: controls,
                            ),
                          ),
                        ],
                      )
                    : ListView(
                        padding: const EdgeInsets.only(bottom: 16),
                        children: [controls, const SizedBox(height: 16), form],
                      );
              },
            ),
          ),
          if (_error != null)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 100),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(8),
                child: SelectableText(
                  _error!,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            ),
          Divider(height: 1, color: SettingsColors.divider),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final hint = Text(
                  l10n.scheduledRuntimeHint,
                  style: SettingsText.description,
                );
                final actions = Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: _saving ? null : widget.onCancel,
                      child: Text(l10n.scheduledCancel),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        textStyle: const TextStyle(fontSize: 13),
                      ),
                      onPressed:
                          _saving ||
                              _loading ||
                              _picking ||
                              _error != null ||
                              _preview == null ||
                              schedule == null ||
                              !_hasMessage
                          ? null
                          : _save,
                      child: Text(l10n.scheduledSave),
                    ),
                  ],
                );
                return constraints.maxWidth < 520
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [hint, const SizedBox(height: 8), actions],
                      )
                    : Row(
                        children: [
                          Expanded(child: hint),
                          const SizedBox(width: 12),
                          actions,
                        ],
                      );
              },
            ),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    widget.workspace.removeListener(_changed);
    _generation++;
    _disposePreview();
    _name.dispose();
    _prompt.dispose();
    _script.dispose();
    _interval.dispose();
    _cron.dispose();
    super.dispose();
  }
}

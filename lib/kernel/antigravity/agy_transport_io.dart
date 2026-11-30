import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart'
    show AgentPaths, ForeignBrief, SessionStore, newUuid;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../acp/acp_connection.dart';
import '../acp/mcp_endpoint.dart';
import '../acp/mcp_http_server.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_environment.dart';
import '../claude_code/control_channel.dart';
import 'acp_to_claude.dart';
import 'agy_context.dart';
import 'agy_runtime.dart';
import 'agy_runtime_io.dart' show LocalAgyRuntime;
import 'agy_search_log.dart';
import 'handoff.dart';
import '../../swarm/swarm_watcher.dart';

/// A session on Google's Antigravity CLI (`agy acp`), spoken to as Claude
/// Code is: what agy does turned into what the CLI prints (stream-json),
/// what the kernel asks into ACP. The conversation is kept as Claude Code
/// keeps its own (the session's jsonl, its tools as Claude Code's), so the
/// chat reads it back as any, and a model of another upstream goes on with
/// it; agy's own session is noted beside it (`antigravity-session`), with
/// the last message it saw: what came after, it is told as it takes the
/// conversation up again ([handoffReminder]).
///
/// agy is started on the first message, not as the conversation opens, and
/// ended once idle a while; started again, it resumes its session.
class AgyTransport implements ClaudeCodeTransport {
  AgyTransport._(
    this.launch,
    this._runtime,
    this._store,
    this._environment,
    this._brainDir,
  ) {
    _setLocalMode(launch.permissionMode ?? 'default');
    _model = launch.model;
    _effort = launch.effort;
    _sdkServers = [...launch.sdkServers];
    if (_syncLine case final line?) {
      _agySession = line.session;
      _synced = line.synced;
      _handedOff = line.handedOff;
      _used = line.used;
      _size = line.size;
    }
    _running[_store.sessionId] = this;
  }

  /// Those open, by the conversation's session id.
  static final Map<String, AgyTransport> _running = {};

  /// Deletes what agy keeps of the conversation [sessionId] (Claude Code's
  /// session, kept under [configDir]), its process ended first: each
  /// session of agy's its file notes. The file itself is left to delete.
  static Future<void> forget(
    String sessionId,
    String configDir, {
    AgyRuntime? runtime,
  }) async {
    await _running[sessionId]?._end();
    final ids = <String>{};
    final projects = Directory('$configDir/projects');
    if (projects.existsSync()) {
      for (final project in projects.listSync().whereType<Directory>()) {
        final file = File('${project.path}/$sessionId.jsonl');
        if (!file.existsSync()) continue;
        for (final line in await file.readAsLines()) {
          if (!line.contains('"$syncType"')) continue;
          try {
            if (jsonDecode(line) case {
              'type': syncType,
              'agySessionId': final String id,
            }) {
              ids.add(id);
            }
          } on FormatException {
            // Cut short: no id in it.
          }
        }
      }
    }
    runtime ??= AgyRuntime.local;
    for (final id in ids) {
      await runtime.deleteSession(id);
    }
  }

  /// Closes it, and waits a while for agy to be gone: its files are let
  /// go of then.
  Future<void> _end() async {
    final gone = _connection?.exited;
    close();
    try {
      await gone?.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      // Deleted all the same: what it holds goes once it ends.
    }
  }

  final ClaudeLaunch launch;
  final AgyRuntime _runtime;
  final SessionStore _store;
  final Map<String, String> _environment;
  final String? _brainDir;

  static Future<ClaudeCodeTransport> start(
    ClaudeLaunch launch, {
    AgyRuntime? runtime,
    @visibleForTesting String? brainDir,
  }) async {
    if (!Directory(launch.cwd).existsSync()) {
      throw ClaudeFolderGone(launch.cwd);
    }
    runtime ??= AgyRuntime.local;
    if (await runtime.version() == null) {
      throw const ClaudeUnavailable(
        'Antigravity is not installed',
        detail: 'Install it in Settings → Models → Antigravity.',
      );
    }
    final base = await ClaudeEnvironment.of();
    final environment = {...base, ...ClaudeEnvironment.stateDirectory(base)};
    final id = launch.resume ?? newUuid();
    final file = AgentPaths.from(environment).sessionFile(launch.cwd, id);
    final store = launch.resume != null && File(file).existsSync()
        ? SessionStore.resume(
            sessionId: id,
            cwd: launch.cwd,
            file: file,
            persist: launch.persist,
          )
        : SessionStore(
            sessionId: id,
            cwd: launch.cwd,
            file: launch.persist ? file : null,
          );
    // Booted while the user writes, for the first message to go at once.
    runtime.warm();
    return AgyTransport._(
      launch,
      runtime,
      store,
      environment,
      brainDir ??
          (runtime is LocalAgyRuntime
              ? p.join(runtime.home, 'antigravity-cli', 'brain')
              : null),
    );
  }

  /// What the kernel reads: asynchronous, as a process's output is.
  final StreamController<Map<String, Object?>> _out =
      StreamController.broadcast();

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<void> get exited => _out.done;

  void _emit(Map<String, Object?> message) {
    if (!_out.isClosed) {
      _out.add({...message, 'session_id': _store.sessionId});
    }
  }

  /// What this asks the kernel: tools' approvals, the edit watch's hooks,
  /// the app's MCP servers.
  late final ControlChannel _kernel = ControlChannel(_emit);

  String _mode = 'default';
  String _modeBeforePlan = 'default';
  String _acpMode = 'default';
  String? _requestedAcpMode;
  Future<void>? _modeSync;
  String? _model;
  String? _effort;
  List<String> _sdkServers = const [];

  /// The hooks the kernel has called back (`initialize`'s), by event.
  Map<String, Object?> _hooks = const {};

  // --- What the kernel says ------------------------------------------------------

  @override
  void write(Map<String, Object?> message) {
    if (_closed) return;
    switch (message['type']) {
      case 'control_request':
        unawaited(
          _control(
            message['request_id'] as String,
            (message['request'] as Map).cast<String, Object?>(),
          ),
        );
      case 'control_response':
        _kernel.receive(message);
      case 'user':
        if (_queue.isEmpty && _steer(message)) return;
        _queue.add(message);
        _next();
    }
  }

  void _respond(String id, [Map<String, Object?> payload = const {}]) => _emit({
    'type': 'control_response',
    'response': {'subtype': 'success', 'request_id': id, 'response': payload},
  });

  void _refuse(String id, String error) => _emit({
    'type': 'control_response',
    'response': {'subtype': 'error', 'request_id': id, 'error': error},
  });

  Future<void> _control(String id, Map<String, Object?> request) async {
    switch (request['subtype']) {
      case 'initialize':
        _hooks = (request['hooks'] as Map? ?? const {}).cast<String, Object?>();
        if (request['sdkMcpServers'] case final List<Object?> servers) {
          _sdkServers = [for (final name in servers) '$name'];
        }
        _respond(id, {
          'commands': _commandList,
          'models': const [],
          'current_permission_mode': _mode,
        });
      case 'set_model':
        _model = switch (request['model']) {
          final String model when model.isNotEmpty && model != 'default' =>
            model,
          _ => _model,
        };
        _respond(id);
        unawaited(_applyOption('model', _model));
      case 'apply_flag_settings':
        final settings = request['settings'] as Map? ?? const {};
        if (settings['effortLevel'] case final String effort) {
          _effort = effort;
          unawaited(_applyOption('thought_level', _effort));
        }
        _respond(id);
      case 'get_settings':
        _respond(id, {
          'applied': {'model': _model, 'effort': _effort},
        });
      case 'set_permission_mode':
        _setLocalMode(request['mode'] as String? ?? _mode);
        await _syncMode();
        _respond(id, {'mode': _mode});
      case 'interrupt':
        _respond(id);
        _interrupt();
      case 'rename_session':
        final title = '${request['title'] ?? ''}'.trim();
        if (title.isEmpty) {
          _refuse(id, 'A title is required');
          return;
        }
        _store.note({'type': 'custom-title', 'customTitle': title});
        _respond(id);
        _emit({
          'type': 'system',
          'subtype': 'session_title_changed',
          'title': title,
        });
      case 'get_context_usage':
        _respond(id, _contextUsage());
      case 'rewind_conversation':
        _respond(id, await _rewind(request));
      case 'mcp_status':
        _respond(id, {'mcpServers': const []});
      case 'cancel_async_message':
        final uuid = request['message_uuid'];
        final queued = _queue.indexWhere((m) => m['uuid'] == uuid);
        if (queued >= 0) {
          _queue.removeAt(queued);
          _emit({
            'type': 'command_lifecycle',
            'command_uuid': uuid,
            'state': 'cancelled',
          });
        }
        _respond(id, {'cancelled': queued >= 0});
      default:
        _refuse(id, 'Not supported on Antigravity');
    }
  }

  // --- Turns -----------------------------------------------------------------------

  /// Messages waiting for the turn running to end (as the user would have
  /// them, or the turn not yet prompted; see [_steer]).
  final List<Map<String, Object?>> _queue = [];
  _Turn? _turn;

  void _next() {
    if (_turn != null || _queue.isEmpty || _closed) return;
    unawaited(_run(_queue.removeAt(0)));
  }

  static List<Map<String, Object?>> _contentOf(Map<String, Object?> message) =>
      ((message['message'] as Map?)?['content'] as List? ?? [])
          .whereType<Map<Object?, Object?>>()
          .map((block) => block.cast<String, Object?>())
          .toList();

  /// The user's message [uuid] kept, and told as taken up.
  void _takeUp(
    String uuid,
    List<Map<String, Object?>> content, {
    bool localOnly = false,
  }) {
    final entry = _store.append({
      'type': 'user',
      'message': {'role': 'user', 'content': content},
      'uuid': uuid,
      if (localOnly) 'agyLocalOnly': true,
    });
    _emit({
      'type': 'user',
      'message': entry['message'],
      'parent_tool_use_id': null,
      'uuid': uuid,
      'isReplay': true,
      'timestamp': entry['timestamp'],
    });
    _emit({
      'type': 'command_lifecycle',
      'command_uuid': uuid,
      'state': 'started',
    });
  }

  /// Folds [message] into the turn running, where the user would have it
  /// so (`priority` next or now, as the CLI folds one in between its tool
  /// calls): agy takes a prompt sent mid-turn in, ending the one before at
  /// once, the turn going on in the new one's. Not while a question or an
  /// approval waits on the user.
  bool _steer(Map<String, Object?> message) {
    final turn = _turn;
    final connection = _connection;
    final session = _agySession;
    if (message['priority'] case 'next' || 'now') {
    } else {
      return false;
    }
    if (turn == null ||
        turn.cancelled ||
        turn.prompt == null ||
        !_open ||
        connection == null ||
        session == null ||
        _asked.isNotEmpty ||
        _queuedUpdates > 0 ||
        turn.finishing ||
        turn.compacting ||
        turn.calls.any((id) => _calls[id]?.acp.running ?? false)) {
      return false;
    }
    final uuid = message['uuid'] as String? ?? newUuid();
    final content = _contentOf(message);
    if (_slash(content)?.name case 'plan' || 'compact') return false;
    _closeOpen();
    _takeUp(uuid, content);
    turn
      ..begun = DateTime.now()
      ..prompt = _prompt(connection, session, _acpPrompt(content));
    return true;
  }

  void _drainSteering() {
    if (_queue.isNotEmpty && _steer(_queue.first)) _queue.removeAt(0);
  }

  Future<void> _run(Map<String, Object?> message) async {
    final uuid = message['uuid'] as String? ?? newUuid();
    final turn = _turn = _Turn(uuid);
    _idleTimer?.cancel();
    final content = _contentOf(message);
    final slash = _slash(content);
    turn.compacting = slash?.name == 'compact';
    turn.planning = slash?.name == 'plan';
    final beforeUsed = _used;
    final barePlan =
        turn.planning &&
        slash!.args.isEmpty &&
        !content.any((block) => block['type'] == 'image');
    if (turn.planning) _setLocalMode('plan');
    _emit({
      'type': 'system',
      'subtype': 'init',
      'cwd': launch.cwd,
      'model': _model,
      'effort': _effort,
      'permissionMode': _mode,
      'tools': const <String>[],
    });
    _emit({
      'type': 'system',
      'subtype': 'session_state_changed',
      'state': 'running',
    });
    // What agy has not seen: the conversation as it was before this.
    final before = [
      for (final entry in _store.chain)
        if (entry['agyLocalOnly'] != true) entry,
    ];
    _takeUp(uuid, content, localOnly: barePlan);
    if (turn.planning) {
      _emit({'type': 'system', 'subtype': 'status', 'permissionMode': 'plan'});
    }
    if (barePlan) {
      await _syncMode();
      _endTurn(turn, interrupted: turn.cancelled, localOnly: true);
      return;
    }
    if (turn.compacting) {
      _emit({'type': 'system', 'subtype': 'status', 'status': 'compacting'});
    }
    String? error;
    String? stopReason;
    var priorCheckpoints = 0;
    var checked = DateTime.now();
    final watchdog = Timer.periodic(checkEvery, (_) {
      final now = DateTime.now();
      // Woken from sleep: the time asleep is not agy's silence.
      final slept = now.difference(checked) > checkEvery + _sleepTolerance;
      checked = now;
      if (slept || _waiting(turn)) {
        turn.heard = now;
        return;
      }
      if (now.difference(turn.heard) < stallAfter) return;
      turn.stalled = true;
      _interrupt();
      _dropConnection();
    });
    try {
      final session = await _session();
      await _syncMode();
      final connection = _connection;
      final log = _searchLog ??= _sessionSearchLog(session);
      await log?.refresh();
      log?.discardResults();
      priorCheckpoints = log?.checkpointCount ?? 0;
      final transcript = turn.compacting
          ? null
          : await _writeHandoff(session, before);
      if (_closed ||
          turn.cancelled ||
          connection == null ||
          !identical(connection, _connection)) {
        throw const AcpError(AcpError.closedCode, 'Antigravity stopped');
      }
      final handoff = turn.compacting
          ? null
          : handoffReminder(
              before,
              syncedUuid: _synced,
              transcriptFile: transcript,
              sessionFile: _store.file,
            );
      if (handoff != null) _handedOff += agyTokens(handoff);
      turn.prompt = _prompt(
        connection,
        session,
        _acpPrompt(content, handoff: handoff),
      );
      // Ended by one the user folded in ([_steer]): on in that one.
      while (true) {
        final prompt = turn.prompt!;
        final response = await prompt;
        await _updates;
        if (response is Map<String, Object?>) _usageOf(response['usage']);
        if (!identical(prompt, turn.prompt)) continue;
        turn.finishing = true;
        if (response is AcpError) throw response;
        stopReason = (response as Map)['stopReason'] as String?;
        break;
      }
    } on AgyUnavailable catch (unavailable) {
      error = unavailable.signIn
          ? 'Sign in to Antigravity in Settings → Models → Antigravity.'
          : '$unavailable';
    } on AcpError catch (failure) {
      error = turn.stalled
          ? 'Antigravity stopped answering, and was restarted.'
          : failure.closed && turn.cancelled
          ? null
          : _said(failure.message, failure.data);
      if (failure.closed) _dropConnection();
    } finally {
      watchdog.cancel();
    }
    turn.finishing = true;
    await _updates;
    _closeOpen();
    var interrupted = turn.cancelled || stopReason == 'cancelled';
    _settleCalls(interrupted: interrupted || error != null);
    var compacted = false;
    if (!interrupted && error == null && !_closed) {
      await _presentPlan(turn);
      await _searchLog?.refresh();
      if (!turn.cancelled && !_closed) {
        final log = _searchLog;
        if (log != null && log.checkpointCount > priorCheckpoints) {
          _recordCompaction(turn, beforeUsed, log.lastCheckpoint);
          compacted = true;
        } else if (turn.compacting && !turn.emittedText) {
          _recordCompaction(turn, beforeUsed, null);
          compacted = true;
        }
      }
    }
    if (_closed) return;
    interrupted |= turn.cancelled;
    if (interrupted) {
      _appendUser('[Request interrupted by user]');
    }
    if (error == null && _agySession != null && _open) {
      _synced = _store.leaf;
      _store.note({
        'type': syncType,
        'agySessionId': _agySession,
        'syncedUuid': _synced,
        'handedOff': _handedOff,
        'used': ?_used,
        'size': ?_size,
      });
    }
    if (turn.compacting) {
      _emit({'type': 'system', 'subtype': 'status', 'status': null});
    }
    _endTurn(
      turn,
      interrupted: interrupted,
      error: error,
      localOnly: turn.compacting && compacted && !turn.emittedText,
    );
  }

  Future<Object> _prompt(
    AcpConnection connection,
    String session,
    List<Map<String, Object?>> content,
  ) async {
    try {
      return await connection.request('session/prompt', {
        'sessionId': session,
        'prompt': content,
      });
    } on AcpError catch (error) {
      // A replacement prompt can finish while the previous response is pending.
      return error;
    }
  }

  void _endTurn(
    _Turn turn, {
    required bool interrupted,
    String? error,
    bool localOnly = false,
  }) {
    _turn = null;
    if (_closed) return;
    final size = _size;
    _emit({
      'type': 'result',
      'subtype': interrupted || error != null
          ? 'error_during_execution'
          : 'success',
      'is_error': error != null,
      'result': ?error,
      'duration_ms': DateTime.now().difference(turn.begun).inMilliseconds,
      'usage': {
        'input_tokens': localOnly ? 0 : turn.inputTokens ?? _used ?? 0,
        'output_tokens': localOnly ? 0 : turn.outputTokens ?? 0,
        'cache_read_input_tokens': localOnly ? 0 : turn.cacheRead,
        'cache_creation_input_tokens': localOnly ? 0 : turn.cacheWrite,
        'reasoning_tokens': localOnly ? 0 : turn.thought,
      },
      if (_model case final model?)
        'modelUsage': {
          model: {'contextWindow': ?size},
        },
    });
    _emit({
      'type': 'system',
      'subtype': 'session_state_changed',
      'state': 'idle',
    });
    _idleSoon();
    _next();
  }

  static ({int index, String name, String args})? _slash(
    List<Map<String, Object?>> content,
  ) {
    for (var index = content.length - 1; index >= 0; index--) {
      final block = content[index];
      if (block case {'type': 'text', 'text': final String text}) {
        final trimmed = text.trim();
        if (trimmed.isEmpty || trimmed.startsWith('<system-reminder>')) {
          continue;
        }
        final command = RegExp(r'^/([\w-]+)(?:\s+([\s\S]*))?$')
            .firstMatch(trimmed);
        if (command == null) return null;
        return (
          index: index,
          name: command[1]!.toLowerCase(),
          args: command[2] ?? '',
        );
      }
    }
    return null;
  }

  /// ACP dispatches slash commands only when they start the prompt.
  static List<Map<String, Object?>> _acpPrompt(
    List<Map<String, Object?>> content, {
    String? handoff,
  }) {
    final slash = _slash(content);
    if (slash == null) {
      return [
        if (handoff != null) {'type': 'text', 'text': handoff},
        for (final block in content) ?_acpBlock(block),
      ];
    }
    return [
      {
        'type': 'text',
        'text': (content[slash.index]['text'] as String).trimLeft(),
      },
      if (handoff != null) {'type': 'text', 'text': '\n$handoff'},
      for (final (index, block) in content.indexed)
        if (index != slash.index)
          if (_acpBlock(block) case final mapped?)
            if (mapped['text'] case final String text) ...[
              if (slash.name != 'compact' ||
                  !text.trimLeft().startsWith('<system-reminder>'))
                {'type': 'text', 'text': '\n$text'},
            ] else
              mapped,
    ];
  }

  static Map<String, Object?>? _acpBlock(Map<String, Object?> block) =>
      switch (block) {
        {'type': 'text', 'text': final String text} => {
          'type': 'text',
          'text': text,
        },
        {
          'type': 'image',
          'source': {
            'type': 'base64',
            'media_type': final String type,
            'data': final String data,
          },
        } =>
          {'type': 'image', 'mimeType': type, 'data': data},
        _ => null,
      };

  Future<String?> _writeHandoff(
    String session,
    List<Map<String, Object?>> before,
  ) async {
    final directory = _brainSession(session);
    if (directory == null || !launch.persist) return null;
    final transcript = handoffTranscript(before, syncedUuid: _synced);
    if (transcript == null) return null;
    try {
      final scratch = await Directory(p.join(directory, 'scratch'))
          .create(recursive: true);
      final file = await File(p.join(scratch.path, 'handoff-${newUuid()}.md'))
          .writeAsString(transcript);
      return file.path;
    } on FileSystemException {
      return null;
    }
  }

  void _recordCompaction(_Turn turn, int? beforeUsed, String? summary) {
    final trigger = turn.compacting ? 'manual' : 'auto';
    final previous = beforeUsed ?? turn.compactInput;
    _handedOff = 0;
    int? afterUsed;
    if (summary != null && previous != null && previous > 0) {
      final categories = _contextUsage()['categories'] as List;
      final base = categories
          .whereType<Map>()
          .where((item) => item['kind'] == 'used' && item['name'] != 'Messages')
          .fold<int>(0, (total, item) => total + (item['tokens'] as int));
      final estimated = base + agyTokens(summary);
      if (estimated < previous) _used = afterUsed = estimated;
    }
    String? uuid;
    if (summary != null) {
      final boundary = _store.append({
        'type': 'system',
        'subtype': 'compact_boundary',
        'content': 'Conversation compacted',
        'isMeta': false,
        'level': 'info',
        'parentUuid': null,
        'logicalParentUuid': _store.leaf,
        'compactMetadata': {
          'trigger': trigger,
          'preTokens': ?previous,
          'contextWindow': ?_size,
        },
      });
      uuid = boundary['uuid'] as String?;
      _store.append({
        'type': 'user',
        'message': {'role': 'user', 'content': summary},
        'isCompactSummary': true,
        'isVisibleInTranscriptOnly': true,
      });
    }
    _emit({
      'type': 'system',
      'subtype': 'compact_boundary',
      'uuid': uuid ?? newUuid(),
      'compact_metadata': {
        'trigger': trigger,
        'pre_tokens': ?previous,
        'post_tokens': ?afterUsed,
        'context_window': ?_size,
      },
    });
  }

  static String _said(String message, Object? data) => switch (data) {
    final String detail when detail.isNotEmpty => '$message: $detail',
    {'details': final String detail} when detail.isNotEmpty =>
      '$message: $detail',
    _ => message,
  };

  /// How long a turn goes without a word from agy, nothing waited on,
  /// before it is taken to hang: Google's models take a minute or two at
  /// times, retrying when busy, saying nothing meanwhile.
  @visibleForTesting
  static Duration stallAfter = const Duration(minutes: 15);

  /// How often a turn's silence is checked.
  @visibleForTesting
  static Duration checkEvery = const Duration(minutes: 1);

  /// A check this much later than due: the machine slept in between.
  static const _sleepTolerance = Duration(seconds: 10);

  /// How long agy has to end a turn cancelled, before its process is
  /// ended (a known fault of agy's: a cancel not heard).
  @visibleForTesting
  static Duration cancelGrace = const Duration(seconds: 15);

  /// Whether agy's silence in [turn] is a wait, not a hang: on the user
  /// (an approval), on a tool running (a long command; with no limit, as
  /// a build or tests may take long), on one of the app's MCP servers.
  bool _waiting(_Turn turn) =>
      _asked.isNotEmpty ||
      _mcpOpen > 0 ||
      turn.calls.any((id) => _calls[id]?.acp.running ?? false);

  void _interrupt() {
    final turn = _turn;
    if (turn == null || turn.cancelled) return;
    turn.cancelled = true;
    for (final asked in [..._asked.values]) {
      if (!asked.isCompleted) asked.complete(null);
    }
    _asked.clear();
    if (_agySession case final session?) {
      _connection?.notify('session/cancel', {'sessionId': session});
    }
    Timer(cancelGrace, () {
      if (identical(_turn, turn)) _dropConnection();
    });
  }

  Future<Map<String, Object?>> _rewind(Map<String, Object?> request) async {
    final target = request['target_message_uuid'] as String?;
    if (target == null) return {'rewound': false, 'error': 'No message given'};
    if (_turn case final turn?) {
      if (request['interrupt_if_running'] != true) {
        return {'rewound': false, 'error': 'A turn is running'};
      }
      _interrupt();
      while (identical(_turn, turn)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    if (!_store.rewindTo(target)) {
      return {'rewound': false, 'error': 'Message not found: $target'};
    }
    // agy saw what is rewound: it starts over, told the rest.
    if (_synced != null && !_onChain(_synced!)) {
      _synced = null;
      _agySession = null;
      _handedOff = 0;
      _used = null;
    }
    return {'rewound': true};
  }

  bool _onChain(String uuid) => _store.chain.any((e) => e['uuid'] == uuid);

  // --- agy -------------------------------------------------------------------------

  /// How the session is noted beside the conversation.
  static const syncType = 'antigravity-session';

  /// The last note of agy's session in the conversation's file.
  ({String session, String? synced, int handedOff, int? used, int? size})?
  get _syncLine {
    for (final entry in _store.extras.reversed) {
      if (entry case {'type': syncType, 'agySessionId': final String id}) {
        return (
          session: id,
          synced: entry['syncedUuid'] as String?,
          handedOff: (entry['handedOff'] as num?)?.toInt() ?? 0,
          used: (entry['used'] as num?)?.toInt(),
          size: (entry['size'] as num?)?.toInt(),
        );
      }
    }
    return null;
  }

  AcpConnection? _connection;
  Future<String>? _starting;

  /// agy's session; the last message of the conversation it saw.
  String? _agySession;
  String? _synced;

  /// What its session was told of turns on other models, in tokens as
  /// estimated ([agyTokens]): for what fills its context to be told.
  int _handedOff = 0;

  /// The instructions and skills its session was told as it started; the
  /// user's as they are now, for one resumed.
  ForeignBrief? _toldBrief;

  /// Whether [_agySession] is open on [_connection].
  bool _open = false;

  final List<McpEndpoint> _endpoints = [];
  SwarmWatcher? _swarmWatcher;
  DateTime? _agyProcessStartedAt;

  /// agy's session, on an agy started (or resumed) for it.
  Future<String> _session() {
    if (_open && _connection?.done == false && _agySession != null) {
      return Future.value(_agySession);
    }
    return _starting ??= _startSession().whenComplete(() => _starting = null);
  }

  Future<String> _startSession() async {
    _dropConnection();
    final processStartedAt = DateTime.now();
    final transport = await _runtime.start(launch.cwd);
    _agyProcessStartedAt = processStartedAt;
    if (_closed || _turn?.cancelled == true) {
      transport.close();
      throw const AcpError(AcpError.closedCode, 'Antigravity stopped');
    }
    late final AcpConnection connection;
    connection = _connection = AcpConnection(
      transport,
      onRequest: (method, params) => _agentRequest(connection, method, params),
      onNotification: (method, params) =>
          _notification(connection, method, params),
    );
    unawaited(
      connection.exited.then((_) {
        if (identical(_connection, connection)) _dropConnection();
      }),
    );
    final hello = await connection.request('initialize', agyHello);
    _commandsOf(hello);
    final base = <String, Object?>{
      'cwd': launch.cwd,
      'mcpServers': await _mcpServers(),
      if (launch.directories.isNotEmpty)
        'additionalDirectories': launch.directories,
    };
    Map<String, Object?>? sessionInfo;
    if ((_agySession, _synced) case (final id?, final synced?)
        when _onChain(synced)) {
      try {
        sessionInfo = await connection.request('session/resume', {
          ...base,
          'sessionId': id,
        });
        _commandsOf(sessionInfo);
      } on AcpError catch (error) {
        if (error.closed) rethrow;
        // Gone (deleted, another account's): a new one, told all of it.
      }
    }
    if (sessionInfo == null) {
      final started = await connection.request('session/new', {
        ...base,
        '_meta': {
          'antigravity': {
            'systemPrompt': {'append': _appendedPrompt()},
          },
        },
      });
      sessionInfo = started;
      _agySession = started['sessionId'] as String?;
      _searchLog = null;
      _calls.clear();
      _childParents.clear();
      _synced = null;
      _handedOff = 0;
      _used = null;
      _commandsOf(started);
      if (_agySession == null) {
        throw const AcpError(-32603, 'Antigravity started no session');
      }
    }
    if (sessionInfo['modes'] case {'currentModeId': final String mode}) {
      _acpMode = mode;
    }
    while (_earlyUpdates.isNotEmpty) {
      final (session, update) = _earlyUpdates.removeAt(0);
      if (session == _agySession) await _handleUpdate(update);
    }
    _open = true;
    _watchSwarm();
    await _applyOption('model', _model);
    await _applyOption('thought_level', _effort);
    return _agySession!;
  }

  /// What agy is told past its own prompt, as the session starts: how the
  /// chat cites code and draws Markdown, the workspace's instructions, and
  /// the user's rules, auto memory, and skills as Claude Code has them.
  String _appendedPrompt() => [
    ClaudeLaunch.appendedSystemPrompt,
    if (launch.instructions case final text? when text.isNotEmpty) text,
    ?(_toldBrief = _brief()).text,
    'Notes from BaoCode, the app you run in, come in <system-reminder> '
        'tags in the user\'s messages: take them in, without mentioning '
        'them to the user. One may tell you what was said and done in this '
        'conversation with another model while you were not in it.',
  ].join('\n\n');

  ForeignBrief _brief({bool prepareAutoMemory = true}) {
    try {
      return ForeignBrief.of(
        environment: _environment,
        cwd: launch.cwd,
        additional: launch.directories,
        readAdditional: launch.folderInstructions,
        flagSettings: launch.settings,
        prepareAutoMemory: prepareAutoMemory,
      );
    } on Object {
      return const ForeignBrief();
    }
  }

  void _setLocalMode(String mode) {
    if (mode != 'plan') _modeBeforePlan = mode;
    _mode = mode;
  }

  Future<void> _syncMode() {
    final previous = _modeSync ?? Future<void>.value();
    late final Future<void> next;
    next = previous
        .then((_) async {
          final connection = _connection;
          final session = _agySession;
          final target = _mode == 'plan' ? 'plan' : 'default';
          if (!_open ||
              connection == null ||
              session == null ||
              target == _acpMode) {
            return;
          }
          _requestedAcpMode = target;
          try {
            await connection.request('session/set_mode', {
              'sessionId': session,
              'modeId': target,
            });
            if (identical(connection, _connection)) _acpMode = target;
          } on AcpError {
            // Older builds may only apply the local permission checks.
          } finally {
            _requestedAcpMode = null;
          }
        })
        .whenComplete(() {
          if (identical(_modeSync, next)) _modeSync = null;
        });
    return _modeSync = next;
  }

  void _onModeUpdate(String mode) {
    _acpMode = mode;
    if (!_open ||
        _requestedAcpMode != null ||
        (mode == 'plan') == (_mode == 'plan')) {
      return;
    }
    _setLocalMode(mode == 'plan' ? 'plan' : _modeBeforePlan);
    _emit({'type': 'system', 'subtype': 'status', 'permissionMode': _mode});
  }

  Future<void> _applyOption(String id, String? value) async {
    final connection = _connection;
    final session = _agySession;
    if (value == null || connection == null || session == null || !_open) {
      return;
    }
    try {
      await connection.request('session/set_config_option', {
        'sessionId': session,
        'configId': id,
        'value': value,
      });
    } on AcpError {
      // Not one agy has (a level the model lacks): its own stays.
    }
  }

  /// The app's own MCP servers, served to agy over HTTP on this machine:
  /// each message to them asked of the kernel (`mcp_message`), as the
  /// CLI asks it.
  Future<List<Map<String, Object?>>> _mcpServers() async {
    if (_endpoints.isEmpty) {
      for (final name in _sdkServers) {
        _endpoints.add(
          await McpHttpServer.start((message) => _mcp(name, message)),
        );
      }
    }
    return [
      for (final (i, endpoint) in _endpoints.indexed)
        {
          'type': 'http',
          'name': _sdkServers[i],
          'url': '${endpoint.url}',
          'headers': [
            for (final MapEntry(:key, :value) in endpoint.headers.entries)
              {'name': key, 'value': value},
          ],
        },
    ];
  }

  Future<Map<String, Object?>?> _mcp(
    String server,
    Map<String, Object?> message,
  ) async {
    _mcpOpen++;
    try {
      final response = await _kernel.request('mcp_message', {
        'server_name': server,
        'message': message,
      }, const Duration(hours: 1));
      if (!message.containsKey('id')) return null;
      final answer = (response['mcp_response'] as Map?)
          ?.cast<String, Object?>();
      _noteMcpResult(server, message, answer);
      return answer;
    } finally {
      _mcpOpen--;
    }
  }

  /// Messages to the app's MCP servers not answered yet.
  int _mcpOpen = 0;

  /// What a tool of [server]'s answered, kept for its call to show: agy
  /// tells none of it. Its message names no call, so the first of that
  /// tool's not answered yet takes it; not one of a subagent's (another
  /// conversation of agy's), whose calls are not this session's.
  void _noteMcpResult(
    String server,
    Map<String, Object?> message,
    Map<String, Object?>? answer,
  ) {
    if (message['method'] != 'tools/call') return;
    if (answer?['result'] case final Map<Object?, Object?> result) {
      final params = message['params'] as Map? ?? const {};
      final meta = params['_meta'] as Map? ?? const {};
      final conversation = meta['antigravity.google/conversation_id'];
      if (conversation != null && conversation != _agySession) return;
      final name = 'mcp__${server}__${params['name']}';
      final call = _calls.values
          .where(
            (c) => c.parent == null && c.told && !c.done && c.mcpResult == null,
          )
          .where((c) => c.name == name)
          .firstOrNull;
      call?.mcpResult = result.cast();
    }
  }

  void _watchSwarm() {
    final brain = _brainDir;
    final session = _agySession;
    if (brain == null || session == null) return;
    if (_swarmWatcher?.swarmId == session) {
      _swarmWatcher!.updateActiveSince(_agyProcessStartedAt ?? DateTime.now());
      _swarmWatcher!.checkNow();
      return;
    }
    _swarmWatcher?.dispose();
    _swarmWatcher = SwarmWatcher(
      brainDir: brain,
      swarmId: session,
      activeSince: _agyProcessStartedAt ?? DateTime.now(),
      onSnapshot: (snapshot) => _emit({
        'type': 'system',
        'subtype': 'swarm_update',
        'swarm': snapshot.toJson(),
      }),
    )..startAsync();
  }

  /// Ends agy's process: the session stays agy's, resumed on the next.
  void _dropConnection() {
    final connection = _connection;
    _connection = null;
    _open = false;
    _acpMode = 'default';
    _earlyUpdates.clear();
    connection?.close();
  }

  // --- Ended when idle -------------------------------------------------------------

  Timer? _idleTimer;

  /// How long agy is kept once a turn is over: its process is big.
  static const idleFor = Duration(minutes: 10);

  void _idleSoon() {
    _idleTimer?.cancel();
    _idleTimer = Timer(idleFor, () {
      // Commands it left running in the background keep it.
      if (_turn != null ||
          _calls.values.any((c) => c.parent == null && c.acp.running)) {
        _idleSoon();
        return;
      }
      _dropConnection();
    });
  }

  // --- What agy asks ---------------------------------------------------------------

  final Map<String, Completer<Map<String, Object?>?>> _asked = {};

  /// Rules the user gave to allow a tool from now on ("always allow").
  final List<({String tool, String? content})> _allowed = [];

  Future<Object?> _agentRequest(
    AcpConnection connection,
    String method,
    Map<String, Object?> params,
  ) async {
    final turn = _turn;
    await _updates;
    final foreign =
        params['sessionId'] != null && params['sessionId'] != _agySession;
    bool active() =>
        identical(connection, _connection) &&
        identical(turn, _turn) &&
        turn?.cancelled == false &&
        !turn!.finishing;
    if (method == 'elicitation/create') {
      if (!active() || foreign) return const {'action': 'cancel'};
      return _elicit(params);
    }
    if (method != 'session/request_permission') {
      throw AcpError(-32601, 'Method not found: $method');
    }
    final options = [
      for (final option in params['options'] as List? ?? const [])
        if (option is Map) option.cast<String, Object?>(),
    ];
    String? optionOf(String kind) => options
        .where((option) => option['kind'] == kind)
        .map((option) => option['optionId'] as String?)
        .firstOrNull;
    final allow = optionOf('allow_once') ?? optionOf('allow_always');
    final reject = optionOf('reject_once') ?? optionOf('reject_always');
    Map<String, Object?> selected(String? id) => id == null
        ? const {
            'outcome': {'outcome': 'cancelled'},
          }
        : {
            'outcome': {'outcome': 'selected', 'optionId': id},
          };
    if (!active() || foreign) return selected(null);
    final update = (params['toolCall'] as Map?)?.cast<String, Object?>();
    // Not a tool to approve: a question (a subagent's), its options the
    // answers.
    if (update?['toolCallId'] case final String id
        when id.startsWith('interaction_')) {
      if (_turn?.cancelled != false) return selected(null);
      final labels = {
        for (final option in options)
          if (option['optionId'] case final String id)
            '${option['name'] ?? id}': id,
      };
      final question = '${update!['title'] ?? 'Choose an option.'}';
      _closeOpen();
      final answer = await _canUseTool({
        'tool_name': 'AskUserQuestion',
        'input': {
          'questions': [
            {
              'question': question,
              'header': '',
              'options': [
                for (final label in labels.keys)
                  {'label': label, 'description': ''},
              ],
              'multiSelect': false,
            },
          ],
        },
        'tool_use_id': claudeToolId(id),
        'permission_suggestions': const [],
      });
      final picked = switch (answer?['updatedInput']) {
        {'answers': final Map<Object?, Object?> answers} => answers[question],
        _ => null,
      };
      return selected(labels[picked]);
    }
    final call = update == null ? null : _toolCall(update);
    if (call == null) return selected(null);
    if (call.parent == null) _closeOpen();
    _tell(call);
    final allowed = await _allows(call);
    if (!active()) return selected(null);
    if (!allowed) return selected(reject);
    // An edit allowed: the edit watch told before it lands.
    if (call.parent == null &&
        call.edits &&
        !call.preHooked &&
        _brainArtifact(call) == null) {
      call.preHooked = true;
      await _hook('PreToolUse', call);
    }
    return selected(active() ? allow : null);
  }

  /// Whether [call] may go ahead: as the mode says, else as the user does.
  Future<bool> _allows(_Call call) async {
    final input = call.input;
    if (call.edits && (_brainArtifact(call) != null || _isAutoMemory(call))) {
      return true;
    }
    if (_mode == 'plan' &&
        (call.edits || call.acp.kind == 'delete' || call.acp.kind == 'move')) {
      return false;
    }
    if (_mode == 'bypassPermissions') return true;
    if (call.edits && (_mode == 'acceptEdits' || _mode == 'auto')) return true;
    if (call.acp.kind case 'read' || 'search' || 'fetch' || 'think') {
      return true;
    }
    final command = input['command'] as String?;
    for (final rule in _allowed) {
      if (rule.tool != call.name) continue;
      final content = rule.content;
      if (content == null) return true;
      if (command == null) continue;
      if (content == command) return true;
      if (content.endsWith(':*') &&
          command.startsWith(content.substring(0, content.length - 2))) {
        return true;
      }
    }
    final answer = await _canUseTool({
      'tool_name': call.name,
      'input': input,
      'tool_use_id': call.claudeId,
      'permission_suggestions': [
        if (call.name == 'Bash' && command != null)
          {
            'type': 'addRules',
            'rules': [
              {'toolName': 'Bash', 'ruleContent': command},
            ],
            'behavior': 'allow',
            'destination': 'session',
          }
        else if (call.edits)
          {'type': 'setMode', 'mode': 'acceptEdits', 'destination': 'session'},
      ],
    });
    if (answer == null || answer['behavior'] != 'allow') {
      if (call.parent == null && call.edits) {
        await _hook('PermissionDenied', call);
      }
      return false;
    }
    for (final raw in answer['updatedPermissions'] as List? ?? const []) {
      if (raw is! Map) continue;
      switch (raw['type']) {
        case 'setMode':
          if (raw['mode'] case final String mode) {
            _setLocalMode(mode);
            unawaited(_syncMode());
          }
        case 'addRules' || 'replaceRules' when raw['behavior'] == 'allow':
          for (final rule in raw['rules'] as List? ?? const []) {
            if (rule case {'toolName': final String tool}) {
              _allowed.add((
                tool: tool,
                content: rule['ruleContent'] as String?,
              ));
            }
          }
      }
    }
    return true;
  }

  String? _brainArtifact(_Call call) {
    final brain = _brainDir;
    final session = _agySession;
    final path =
        call.input['file_path'] as String? ??
        call.acp.diff?.path ??
        call.acp.path;
    if (brain == null || session == null || path == null || path.isEmpty) {
      return null;
    }
    final target = _realPath(p.normalize(p.absolute(launch.cwd, path)));
    final dir = _brainSession(session);
    return dir != null && p.isWithin(dir, target) ? target : null;
  }

  bool _isPlanArtifact(String path) {
    final name = p.basename(path).toLowerCase();
    final directory = p.dirname(path);
    return name.length > 3 &&
        name.endsWith('.md') &&
        name != 'task.md' &&
        name != 'walkthrough.md' &&
        directory == _realPath(p.join(_brainDir!, _agySession!));
  }

  bool _showsPlan(_Call call) =>
      _mode == 'plan' || _turn?.planning == true || call.requestsFeedback;

  /// Whether [call] writes inside the project's auto memory folder, which
  /// the agent may always update without prompting.
  bool _isAutoMemory(_Call call) {
    final dir = (_toldBrief ??= _brief(prepareAutoMemory: false)).autoMemoryDir;
    if (dir == null) return false;
    final target =
        call.input['file_path'] as String? ??
        call.acp.diff?.path ??
        call.acp.path;
    if (target == null || target.isEmpty) return false;
    final normalizedDir = p.normalize(dir);
    final normalizedTarget = p.normalize(
      p.isAbsolute(target) ? target : p.join(launch.cwd, target),
    );
    return p.isWithin(_realPath(normalizedDir), _realPath(normalizedTarget));
  }

  static String _realPath(String path) {
    try {
      return File(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      final parent = p.dirname(path);
      return parent == path
          ? path
          : p.join(_realPath(parent), p.basename(path));
    }
  }

  int _requests = 0;

  /// Asks the kernel `can_use_tool` [request], as the CLI does: its answer
  /// (`behavior`, `updatedInput`, …), null for the turn cancelled first.
  Future<Map<String, Object?>?> _canUseTool(
    Map<String, Object?> request,
  ) async {
    final requestId = 'agy-perm-${++_requests}';
    final asked = _asked[requestId] = Completer();
    unawaited(
      _kernel
          .request('can_use_tool', request, const Duration(days: 1))
          .then<void>(
            (answer) {
              if (!asked.isCompleted) asked.complete(answer);
            },
            onError: (Object _) {
              if (!asked.isCompleted) asked.complete(null);
            },
          ),
    );
    final answer = await asked.future;
    _asked.remove(requestId);
    return answer;
  }

  /// A form agy asks the user to fill in (its ask_question's), put to them
  /// as Claude Code's AskUserQuestion; what they picked given back as the
  /// form has it.
  Future<Map<String, Object?>> _elicit(Map<String, Object?> params) async {
    final form = AgyQuestionForm.of(params['requestedSchema']);
    if (_turn?.cancelled != false) return const {'action': 'cancel'};
    if (form == null) return const {'action': 'decline'};
    final toolCallId = params['toolCallId'];
    if (toolCallId is! String || _childConversation(toolCallId) == null) {
      _closeOpen();
    }
    final call = switch (toolCallId) {
      final String id => _calls[id],
      _ => null,
    };
    if (call != null) _tell(call);
    final answer = await _canUseTool({
      'tool_name': 'AskUserQuestion',
      'input': {'questions': form.questions},
      'tool_use_id': call?.claudeId ?? claudeToolId('ask_${_requests + 1}'),
      'permission_suggestions': const [],
    });
    if (answer == null) return const {'action': 'cancel'};
    if (answer['behavior'] != 'allow') return const {'action': 'decline'};
    final given = switch (answer['updatedInput']) {
      {'answers': final Map<Object?, Object?> answers} => answers,
      _ => const <Object?, Object?>{},
    };
    final answers = {
      for (final MapEntry(:key, :value) in given.entries) '$key': '$value',
    };
    call?.answers = answers;
    return {'action': 'accept', 'content': form.content(answers)};
  }

  /// Calls back the kernel's hooks of [event] for [call], as Claude Code
  /// does, each once the one before is answered.
  Future<void> _hook(String event, _Call call) async {
    for (final raw in _hooks[event] as List? ?? const []) {
      final matcher = (raw as Map).cast<String, Object?>();
      final pattern = matcher['matcher'] as String? ?? '';
      if (pattern.isNotEmpty &&
          !RegExp('^(?:$pattern)\$').hasMatch(call.name)) {
        continue;
      }
      for (final callback in matcher['hookCallbackIds'] as List? ?? const []) {
        try {
          await _kernel.request('hook_callback', {
            'callback_id': callback,
            'input': {
              'hook_event_name': event,
              'tool_name': call.name,
              'tool_input': call.input,
              'tool_use_id': call.claudeId,
            },
            'tool_use_id': call.claudeId,
          }, const Duration(seconds: 15));
        } on ControlError {
          // The edit goes on all the same.
        }
      }
    }
  }

  // --- What agy tells ---------------------------------------------------------------

  Future<void> _updates = Future<void>.value();
  int _queuedUpdates = 0;
  final List<(Object?, Map<String, Object?>)> _earlyUpdates = [];

  void _notification(
    AcpConnection connection,
    String method,
    Map<String, Object?> params,
  ) {
    if (_closed ||
        method != 'session/update' ||
        !identical(connection, _connection)) {
      return;
    }
    final update = (params['update'] as Map?)?.cast<String, Object?>();
    if (update == null) return;
    final session = params['sessionId'];
    if (!_open) {
      if (update['sessionUpdate']
          case 'available_commands_update' || 'current_mode_update') {
        _earlyUpdates.add((session, update));
      }
      return;
    }
    if (session != _agySession) return;
    _turn?.heard = DateTime.now();
    _queuedUpdates++;
    _updates = _updates.then((_) async {
      try {
        if (!_closed && identical(connection, _connection)) {
          await _handleUpdate(update);
        }
      } finally {
        _queuedUpdates--;
      }
      if (update['sessionUpdate'] == 'tool_call_update') _drainSteering();
    });
  }

  Future<void> _handleUpdate(Map<String, Object?> update) async {
    switch (update['sessionUpdate']) {
      case 'agent_message_chunk':
        final text = _text(update['content']);
        if (text.trim().isNotEmpty) _turn?.emittedText = true;
        _chunk(_BlockKind.text, text);
      case 'agent_thought_chunk':
        _chunk(_BlockKind.thinking, _text(update['content']));
      case 'tool_call' || 'tool_call_update':
        final call = _toolCall(update);
        if (call == null) return;
        if (call.parent == null) _closeOpen();
        await _progress(call);
      case 'plan':
        _closeOpen();
        _todos(update);
      case 'current_mode_update':
        if ((update['currentModeId'] ?? update['modeId'])
            case final String mode) {
          _onModeUpdate(mode);
        }
      case 'usage_update':
        _usageOf(update);
      case 'session_info_update':
        if (update['title'] case final String said) {
          final title = withoutReminders(said);
          // agy does not learn of renames, so it keeps sending its own title
          // on resume: only name an untitled session (matching bao_agent).
          if (title.isNotEmpty && _store.title == null) {
            _store.note({'type': 'ai-title', 'aiTitle': title});
            _emit({
              'type': 'system',
              'subtype': 'session_title_changed',
              'title': title,
            });
          }
        }
      case 'available_commands_update':
        _commandsOf(update);
    }
  }

  static String _text(Object? content) => switch (content) {
    {'type': 'text', 'text': final String text} => text,
    _ => '',
  };

  int? _used;
  int? _size;

  Map<String, Object?> _contextUsage() => agyContextUsage(
    used: _used ?? 0,
    size: _size ?? launch.autocompact ?? 0,
    brief: _toldBrief ??= _brief(prepareAutoMemory: false),
    chain: _store.chain,
    handedOff: _handedOff,
  );

  void _usageOf(Object? usage) {
    if (usage is! Map) return;
    final beforeUsed = _used;
    final beforeSize = _size;
    final turn = _turn;
    if (usage['used'] case final num used when used > 0 || _used == null) {
      if (turn?.compacting == true) {
        turn!.compactInput ??= used.toInt();
      } else {
        _used = used.toInt();
      }
    }
    if (usage['size'] case final num size when size > 0) {
      _size = size.toInt();
    }
    if (_used != beforeUsed || _size != beforeSize) {
      _emit({
        'type': 'system',
        'subtype': 'context_usage',
        'usage': _contextUsage(),
      });
    }
    // A prompt's, added up: a turn the user folded a message into is
    // told in two prompts or more (see [_steer]).
    if (turn == null) return;
    if (usage['inputTokens'] case final num input) {
      turn.inputTokens = (turn.inputTokens ?? 0) + input.toInt();
    }
    if (usage['outputTokens'] case final num output) {
      turn.outputTokens = (turn.outputTokens ?? 0) + output.toInt();
    }
    if (usage['cachedReadTokens'] case final num read) {
      turn.cacheRead += read.toInt();
    }
    if (usage['cachedWriteTokens'] case final num written) {
      turn.cacheWrite += written.toInt();
    }
    if (usage['thoughtTokens'] case final num thought) {
      turn.thought += thought.toInt();
    }
  }

  static const _builtInCommands = {
    'plan': 'Create a step-by-step plan before implementing',
    'goal': 'Run autonomously until the stated goal is verified',
    'compact': 'Summarize conversation history to free context window',
    'schedule': 'Run a recurring cron task or one-shot timer',
    'browser': 'Browse the web or interact with shared browser tabs',
    'grill-me': 'Align on design decisions through a short interview',
    'teamwork': 'Run a coordinated team of subagents on a larger task',
    'learn': 'Save a correction or workflow pattern for future tasks',
    'boost': 'Deep planning, multiple perspectives, and rigorous checks',
  };
  static final _cachedCommands = Expando<List<Map<String, Object?>>>();
  List<Map<String, Object?>>? _commands;

  List<Map<String, Object?>> get _commandList {
    final commands =
        _commands ??
        _cachedCommands[_runtime] ??
        [
          for (final entry in _builtInCommands.entries)
            {'name': entry.key, 'description': entry.value, 'builtin': true},
        ];
    final byName = {for (final command in commands) command['name']: command};
    byName.putIfAbsent(
      'plan',
      () => {
        'name': 'plan',
        'description': _builtInCommands['plan'],
        'builtin': true,
      },
    );
    final brief = _toldBrief ??= _brief(prepareAutoMemory: false);
    for (final skill in brief.skills) {
      final name = skill.name.trim();
      if (name.isEmpty || name.toLowerCase() == 'swarm') continue;
      byName.putIfAbsent(name, () {
        final description = skill.text.trim();
        final prefix = '- $name:';
        final withoutName = description.startsWith(prefix)
            ? description.substring(prefix.length).trim()
            : description;
        final path = withoutName.lastIndexOf(' (');
        return {
          'name': name,
          'description': path > 0 && withoutName.endsWith(')')
              ? withoutName.substring(0, path)
              : withoutName,
          'builtin': false,
        };
      });
    }
    return byName.values.toList();
  }

  void _commandsOf(Map<String, Object?> said) {
    final commands = said['availableCommands'];
    if (commands is! List) return;
    final parsed = <String, Map<String, Object?>>{};
    for (final command in commands) {
      if (command case {'name': final String raw}) {
        final trimmed = raw.trim();
        final name = trimmed.startsWith('/') ? trimmed.substring(1) : trimmed;
        if (name.isEmpty || name.toLowerCase() == 'swarm') continue;
        parsed.putIfAbsent(
          name,
          () => {
            'name': name,
            'description': '${command['description'] ?? ''}',
            'argumentHint': switch (command['input']) {
              {'hint': final String hint} => hint,
              _ => '',
            },
            'builtin': true,
          },
        );
      }
    }
    if (parsed.isEmpty) return;
    final catalog = parsed.values.toList();
    if (jsonEncode(catalog) == jsonEncode(_commands)) return;
    _commands = catalog;
    _cachedCommands[_runtime] = [
      for (final command in catalog)
        if (_builtInCommands.containsKey(command['name'])) command,
    ];
    if (_cachedCommands[_runtime]!.isEmpty) _cachedCommands[_runtime] = null;
    _emit({
      'type': 'system',
      'subtype': 'commands_changed',
      'commands': _commandList,
    });
  }

  // --- Text and thoughts ----------------------------------------------------------

  _Block? _block;
  int _messages = 0;

  String _messageId() =>
      'msg_agy_${_store.sessionId.substring(0, 8)}_'
      '${DateTime.now().microsecondsSinceEpoch}_${++_messages}';

  void _event(Map<String, Object?> event) => _emit({
    'type': 'stream_event',
    'event': event,
    'parent_tool_use_id': null,
  });

  void _chunk(_BlockKind kind, String text) {
    if (text.isEmpty) return;
    var block = _block;
    if (block == null || block.kind != kind) {
      _closeOpen();
      block = _block = _Block(kind, _messageId());
      _emit({'type': 'system', 'subtype': 'status', 'status': 'requesting'});
      _event({
        'type': 'message_start',
        'message': {'id': block.id, 'role': 'assistant', 'model': _model},
      });
      _event({
        'type': 'content_block_start',
        'index': 0,
        'content_block': kind == _BlockKind.text
            ? const {'type': 'text', 'text': ''}
            : const {'type': 'thinking', 'thinking': ''},
      });
    }
    block.text.write(text);
    _event({
      'type': 'content_block_delta',
      'index': 0,
      'delta': kind == _BlockKind.text
          ? {'type': 'text_delta', 'text': text}
          : {'type': 'thinking_delta', 'thinking': text},
    });
  }

  /// Ends the text or thought being written: the text kept, the thought
  /// shown only (unsigned, a thought would be turned away by Anthropic's
  /// API as the conversation goes on there).
  void _closeOpen() {
    final block = _block;
    if (block == null) return;
    _block = null;
    _event({'type': 'content_block_stop', 'index': 0});
    _event({'type': 'message_stop'});
    final text = '${block.text}';
    if (block.kind == _BlockKind.thinking) {
      _emit({
        'type': 'assistant',
        'message': _message(block.id, [
          {'type': 'thinking', 'thinking': text, 'signature': ''},
        ]),
        'parent_tool_use_id': null,
        'uuid': newUuid(),
      });
      return;
    }
    _assistant(block.id, [
      {'type': 'text', 'text': text},
    ]);
  }

  Map<String, Object?> _message(
    String id,
    List<Map<String, Object?>> content,
  ) => {
    'id': id,
    'type': 'message',
    'role': 'assistant',
    'model': _model ?? 'antigravity',
    'content': content,
    'stop_reason': null,
    'stop_sequence': null,
    'usage': const {'input_tokens': 0, 'output_tokens': 0},
  };

  /// An answer's block, kept and told.
  void _assistant(
    String id,
    List<Map<String, Object?>> content, {
    String? parent,
    bool? planArtifact,
  }) {
    if (parent != null) {
      _emit({
        'type': 'assistant',
        'message': _message(id, content),
        'parent_tool_use_id': parent,
        'uuid': newUuid(),
      });
      return;
    }
    final entry = _store.append({
      'type': 'assistant',
      'message': _message(id, content),
      'planArtifact': ?planArtifact,
    });
    _emit({
      'type': 'assistant',
      'message': entry['message'],
      'parent_tool_use_id': null,
      'uuid': entry['uuid'],
      'planArtifact': ?planArtifact,
    });
  }

  void _appendUser(String text) => _store.append({
    'type': 'user',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': text},
      ],
    },
  });

  // --- Tool calls -----------------------------------------------------------------

  final Map<String, _Call> _calls = {};
  final Map<String, String> _childParents = {};
  AgySearchLog? _searchLog;

  String? _brainSession(String session) {
    final brain = _brainDir;
    if (brain == null ||
        session.isEmpty ||
        p.basename(session) != session ||
        session == '..') {
      return null;
    }
    final directory = _realPath(p.join(brain, session));
    return p.isWithin(_realPath(brain), directory) ? directory : null;
  }

  AgySearchLog? _sessionSearchLog(String session) {
    final directory = _brainSession(session);
    return directory == null
        ? null
        : AgySearchLog(p.join(directory, '.system_generated'));
  }

  static final _childIdInOutput = RegExp(
    r'conversation(?: id|Id)\s*[:=]\s*([0-9a-fA-F-]{36})',
    caseSensitive: false,
  );

  static final _childPrefix = RegExp(
    r'^([a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12})[:/_]',
  );

  String? _childConversation(String id) {
    final session = _childPrefix.firstMatch(id)?.group(1);
    return session == _agySession ? null : session;
  }

  String _childParent(String conversation) =>
      _childParents.putIfAbsent(conversation, () {
        final unbound = _calls.values.where(
          (call) =>
              call.parent == null &&
              call.name == 'Agent' &&
              call.acp.running &&
              !_childParents.containsValue(call.claudeId),
        );
        return unbound.length == 1
            ? unbound.single.claudeId
            : 'subagent:$conversation';
      });

  _Call? _toolCall(Map<String, Object?> update) {
    final id = update['toolCallId'];
    if (id is! String) return null;
    final call = _calls.putIfAbsent(id, () {
      final child = _childConversation(id);
      return _Call(
        AcpToolCall(id),
        parent: child == null ? null : _childParent(child),
      );
    });
    if (!call.done && call.parent == null) _turn?.calls.add(id);
    call.acp.merge(update);
    if (call.acp.input['ArtifactMetadata'] case {'RequestFeedback': true}) {
      call.requestsFeedback = true;
    }
    return call;
  }

  /// [call] as it goes: told once it is known what it does (an edit once
  /// its change is), its result once done.
  Future<void> _progress(_Call call) async {
    if (!call.told &&
        (!call.edits || call.acp.diff != null || !call.acp.running)) {
      _tell(call);
    }
    if (call.told && !call.acp.running && !call.done) await _finish(call);
  }

  void _tell(_Call call) {
    if (call.told) return;
    final use = claudeToolUse(call.acp, servers: _sdkServers);
    call
      ..told = true
      ..name = use.name
      ..input = use.input;
    final artifact = call.edits && call.parent == null
        ? _brainArtifact(call)
        : null;
    _assistant(
      _messageId(),
      [
        {
          'type': 'tool_use',
          'id': call.claudeId,
          'name': use.name,
          'input': use.input,
        },
      ],
      parent: call.parent,
      planArtifact: artifact == null
          ? null
          : _isPlanArtifact(artifact) && _showsPlan(call),
    );
  }

  Future<void> _finish(_Call call) async {
    final connection = _connection;
    final turn = _turn;
    final log = _searchLog;
    if (log != null &&
        call.parent == null &&
        call.name == 'WebSearch' &&
        !call.acp.failed &&
        (call.acp.output ?? '').isEmpty) {
      final query = call.input['query'] as String? ?? '';
      final recovered = await log.recover(
        query,
        () =>
            !_closed &&
            identical(connection, _connection) &&
            turn?.cancelled != true,
      );
      if (recovered != null) call.acp.rawOutput = recovered;
    }
    if (_closed || !identical(connection, _connection)) return;
    String? fileText;
    final artifact = call.edits && call.parent == null
        ? _brainArtifact(call)
        : null;
    final path = artifact ?? (call.edits ? call.acp.diff?.path : null);
    if (path != null) {
      try {
        fileText = await File(path).readAsString();
      } on Object {
        // Gone, or not text: the patch numbered from its start.
      }
    }
    if (_closed || !identical(connection, _connection)) return;
    call.done = true;
    final result = claudeToolResult(
      call.acp,
      call.name,
      fileText: fileText,
      answers: call.answers,
      mcpResult: call.mcpResult,
    );
    if (call.parent == null && call.name == 'Agent') {
      final data = call.acp.rawOutput;
      final child =
          (data is Map
              ? data['conversationId'] ?? data['conversation_id']
              : null) ??
          _childIdInOutput.firstMatch(call.acp.output ?? '')?.group(1);
      if (child is String && child.isNotEmpty) {
        _childParents[child] = call.claudeId;
      }
    }
    _result(
      call,
      result.content,
      isError: result.isError,
      structured: result.structured,
    );
    if (call.parent == null && call.edits && artifact == null) {
      unawaited(
        _hook(call.acp.failed ? 'PostToolUseFailure' : 'PostToolUse', call),
      );
    }
    if (turn != null &&
        artifact != null &&
        !call.acp.failed &&
        _isPlanArtifact(artifact) &&
        _showsPlan(call)) {
      final raw = call.acp.input;
      final content =
          fileText ??
          raw['Content'] as String? ??
          raw['CodeContent'] as String? ??
          call.acp.diff?.newText;
      if (turn.planPath != artifact) turn.planContent = null;
      turn.planPath = artifact;
      final previous = turn.planContent;
      final old = (raw['Target'] ?? raw['TargetContent']) as String?;
      turn.planContent =
          content ??
          (previous != null && old != null && old.isNotEmpty
              ? previous.replaceFirst(
                  old,
                  '${raw['Replacement'] ?? raw['ReplacementContent'] ?? ''}',
                )
              : previous);
    }
  }

  Future<void> _presentPlan(_Turn turn) async {
    final path = turn.planPath;
    if (path == null || _closed) return;
    final input = <String, Object?>{
      'planFilePath': path,
      'plan': ?turn.planContent,
    };
    final call = _Call(AcpToolCall('exit_plan_${turn.uuid}'));
    _assistant(_messageId(), [
      {
        'type': 'tool_use',
        'id': call.claudeId,
        'name': 'ExitPlanMode',
        'input': input,
      },
    ]);
    final reply = await _canUseTool({
      'tool_name': 'ExitPlanMode',
      'input': input,
      'tool_use_id': call.claudeId,
      'permission_suggestions': const [],
    });
    _result(
      call,
      reply?['message'] ?? 'Plan presented for review.',
      isError: true,
    );
  }

  /// [content] is text, or Claude's blocks (an MCP tool's image).
  void _result(
    _Call call,
    Object content, {
    bool isError = false,
    Map<String, Object?>? structured,
  }) {
    final message = {
      'role': 'user',
      'content': [
        {
          'type': 'tool_result',
          'tool_use_id': call.claudeId,
          'content': content,
          if (isError) 'is_error': true,
        },
      ],
    };
    final entry = call.parent == null
        ? _store.append({
            'type': 'user',
            'message': message,
            'toolUseResult': ?structured,
          })
        : null;
    _emit({
      'type': 'user',
      'message': message,
      'parent_tool_use_id': call.parent,
      'uuid': entry?['uuid'] ?? newUuid(),
      'tool_use_result': ?structured,
    });
  }

  /// The turn is over: the calls told and not done are answered, for the
  /// conversation to stay whole (each call its result); [interrupted], as
  /// stopped.
  void _settleCalls({required bool interrupted}) {
    for (final call in _calls.values) {
      if (!call.told || call.done) continue;
      if (!interrupted && call.acp.running) continue;
      call.done = true;
      _result(
        call,
        interrupted
            ? 'The user interrupted this tool call.'
            : call.acp.output ?? '(no output)',
        isError: interrupted,
      );
    }
    if (interrupted) _calls.clear();
  }

  int _plans = 0;

  void _todos(Map<String, Object?> update) {
    final call = _Call(AcpToolCall('plan_${++_plans}'))
      ..told = true
      ..done = true
      ..name = 'TodoWrite'
      ..input = claudeTodos(update);
    _assistant(_messageId(), [
      {
        'type': 'tool_use',
        'id': call.claudeId,
        'name': call.name,
        'input': call.input,
      },
    ]);
    _result(
      call,
      'Todos have been modified successfully.',
      structured: {'newTodos': call.input['todos']},
    );
  }

  // --- Closing --------------------------------------------------------------------

  bool _closed = false;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    if (identical(_running[_store.sessionId], this)) {
      _running.remove(_store.sessionId);
    }
    _idleTimer?.cancel();
    _interrupt();
    _swarmWatcher?.dispose();
    _swarmWatcher = null;
    _dropConnection();
    _kernel.failAll('Antigravity stopped');
    for (final endpoint in _endpoints) {
      unawaited(endpoint.close());
    }
    _endpoints.clear();
    if (_out.isClosed) return;
    _out
      ..add(ClaudeExit.message(0, ''))
      ..close();
  }
}

class _Turn {
  _Turn(this.uuid);

  final String uuid;

  /// When its last message was taken up (one folded in, see
  /// AgyTransport._steer): the kernel's turn from there.
  DateTime begun = DateTime.now();
  DateTime heard = DateTime.now();
  bool cancelled = false;
  bool stalled = false;
  bool planning = false;
  bool finishing = false;
  bool compacting = false;
  bool emittedText = false;
  int? compactInput;
  String? planPath;
  String? planContent;

  /// The prompt it waits on: the last sent.
  Future<Object>? prompt;

  /// The tool calls agy made in it, by id.
  final Set<String> calls = {};
  int? inputTokens;
  int? outputTokens;
  int cacheRead = 0;
  int cacheWrite = 0;
  int thought = 0;
}

enum _BlockKind { text, thinking }

class _Block {
  _Block(this.kind, this.id);

  final _BlockKind kind;
  final String id;
  final StringBuffer text = StringBuffer();
}

/// A tool call of agy's, and what it was told as.
class _Call {
  _Call(this.acp, {this.parent}) : claudeId = claudeToolId(acp.id);

  final AcpToolCall acp;
  final String claudeId;
  final String? parent;

  /// Told as a tool_use; answered with its result.
  bool told = false;
  bool done = false;
  bool preHooked = false;
  bool requestsFeedback = false;
  String name = '';
  Map<String, Object?> input = const {};

  /// For a question asked: what the user answered, by the question.
  Map<String, String>? answers;

  /// For a tool of the app's MCP servers: what it answered (`result`).
  Map<String, Object?>? mcpResult;

  /// Whether it changes a file.
  bool get edits => acp.kind == 'edit' || name == 'Edit' || name == 'Write';
}

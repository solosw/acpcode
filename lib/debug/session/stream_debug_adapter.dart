/*---------------------------------------------------------------------------------------------
 *  Copyright (c) Microsoft Corporation. All rights reserved.
 *  Licensed under the MIT License. See License.txt in the project root for license information.
 *--------------------------------------------------------------------------------------------*/

// Debug adapters reached directly rather than through the extension host:
// an executable speaking DAP on its stdio, or a DAP server on a socket.
// For tests against real adapters (lldb-dap, js-debug's DAP server) and
// for tools; extensions' adapters come through the extension host, which
// starts them itself.
//
// Ported from VS Code 08d4889f9ec4a1685d257b9b95de036c8e1ce1e5 (1.135.0):
// src/vs/workbench/contrib/debug/node/debugAdapter.ts
// (`ExecutableDebugAdapter`, `SocketDebugAdapter`).
//
// Deviations: no `runtime`/`program` resolution from contributions; the
// command line is given as it is to run.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../common/debug_types.dart';
import 'dap_framing.dart';
import 'debug_adapter.dart';

/// A debug adapter as a process with DAP on its stdin/stdout.
final class StdioDebugAdapterTransport extends EmitterDebugAdapterTransport {
  StdioDebugAdapterTransport(
    this.executable,
    this.arguments, {
    this.workingDirectory,
    this.environment,
    this.onStderr,
  });

  final String executable;
  final List<String> arguments;
  final String? workingDirectory;
  final Map<String, String>? environment;

  /// The adapter's stderr, as it comes (for a log).
  final void Function(String text)? onStderr;

  Process? _process;
  Future<void>? _starting;
  Future<void>? _stopping;
  bool _disposed = false;
  StreamSubscription<List<int>>? _stdout;
  StreamSubscription<String>? _stderr;

  /// The process id, once started.
  int? get pid => _process?.pid;

  @override
  Future<void> start() => _starting ??= _start();

  Future<void> _start() async {
    if (_disposed || _stopping != null) throw const DebugCancelledError();
    final Process process;
    try {
      process = await Process.start(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        environment: environment,
      );
    } on ProcessException catch (e) {
      fireError(e);
      rethrow;
    }
    _process = process;
    unawaited(process.stdin.done.catchError((Object error) {
      if (!_disposed && _stopping == null) fireError(error);
    }));
    final reader = DapMessageReader(
      onMessage: acceptMessage,
      onError: fireError,
    );
    _stdout = process.stdout.listen(reader.add);
    _stderr = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((text) => onStderr?.call(text));
    unawaited(
      process.exitCode.then((code) {
        if (identical(_process, process)) {
          _process = null;
          fireExit(code);
        }
      }),
    );
    if (_disposed || _stopping != null) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      throw const DebugCancelledError();
    }
  }

  @override
  void send(Json message) {
    final process = _process;
    if (process == null) return;
    try {
      process.stdin.add(encodeDapMessage(message));
    } on Object catch (e) {
      fireError(e);
    }
  }

  @override
  Future<void> stop() => _stopping ??= _stop();

  Future<void> _stop() async {
    try {
      await _starting;
    } on Object {
      // start() reports a failed or cancelled spawn.
    }
    final process = _process;
    if (process == null) return;
    // A full pipe can block close, so the exit deadline covers stdin too.
    process.stdin.close().ignore();
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_stdout?.cancel());
    unawaited(_stderr?.cancel());
    _process?.kill(ProcessSignal.sigkill);
    _process = null;
    super.dispose();
  }
}

/// A debug adapter listening on a socket (`DebugAdapterServer`).
final class SocketDebugAdapterTransport extends EmitterDebugAdapterTransport {
  SocketDebugAdapterTransport(this.host, this.port);

  final String host;
  final int port;
  Socket? _socket;
  bool _stopped = false;

  @override
  Future<void> start() async {
    if (_stopped) throw const DebugCancelledError();
    final socket = await Socket.connect(host, port, timeout: const Duration(seconds: 10));
    // A peer can reset the write side after disconnect, independently of
    // the read stream and even after the session has been disposed.
    unawaited(socket.done.then<void>((_) {}, onError: (Object error) {
      if (!_stopped && identical(_socket, socket)) fireError(error);
    }));
    if (_stopped) {
      socket.destroy();
      throw const DebugCancelledError();
    }
    _socket = socket;
    final reader = DapMessageReader(
      onMessage: acceptMessage,
      onError: fireError,
    );
    socket.listen(
      reader.add,
      onError: fireError,
      onDone: () {
        if (identical(_socket, socket)) {
          _socket = null;
          fireExit(0);
        }
      },
    );
  }

  @override
  void send(Json message) {
    try {
      _socket?.add(encodeDapMessage(message));
    } on Object catch (e) {
      fireError(e);
    }
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    final socket = _socket;
    _socket = null;
    try {
      await socket?.close().timeout(const Duration(seconds: 2));
    } finally {
      socket?.destroy();
    }
  }

  @override
  void dispose() {
    _stopped = true;
    _socket?.destroy();
    _socket = null;
    super.dispose();
  }
}

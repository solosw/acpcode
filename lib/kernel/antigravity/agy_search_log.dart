import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Recovers search_web output that Antigravity can omit from ACP.
class AgySearchLog {
  AgySearchLog(this.directory);

  final String directory;
  Future<void>? _reading;
  int _offset = 0;
  int checkpointCount = 0;
  String? lastCheckpoint;
  final _calls = Queue<({String name, String? query})>();
  final _results =
      <({int? step, String? query, String text, bool truncated})>[];

  static final _query = RegExp(
    r'^The search for "(.+)" returned the following summary:',
  );
  static final _timestamp = RegExp(
    r'^(?:Created|Completed) At:\s*\d{4}-\d{2}-\d{2}T',
  );

  static String _clean(String text) => const LineSplitter()
      .convert(text)
      .skipWhile(
        (line) => line.trim().isEmpty || _timestamp.hasMatch(line.trim()),
      )
      .join('\n')
      .trim();

  void discardResults() => _results.clear();

  void _ingest(Object? record) {
    switch (record) {
      case {'type': 'PLANNER_RESPONSE', 'tool_calls': final List calls}:
        for (final call in calls) {
          if (call case {'name': final String name}) {
            final args = call['args'];
            final query = args is Map ? args['Query'] ?? args['query'] : null;
            _calls.add((
              name: name,
              query: query is String ? query.trim() : null,
            ));
          }
        }
      case {'type': 'CHECKPOINT', 'content': final String text}
          when text.trim().isNotEmpty:
        checkpointCount++;
        lastCheckpoint = text;
      case {'type': 'GENERIC', 'content': final String raw}:
        final call = _calls.isEmpty ? null : _calls.removeFirst();
        final text = _clean(raw);
        final query = _query.firstMatch(text)?.group(1)?.trim();
        if (call?.name != 'search_web' && query == null) return;
        final fields = record['truncated_fields'];
        final step = record['step_index'];
        _results.add((
          step: step is int && step >= 0 ? step : null,
          query: query ?? call?.query,
          text: text,
          truncated: fields is List && fields.contains('content'),
        ));
    }
  }

  /// Reads appended bytes and keeps an incomplete line for the next read.
  Future<void> refresh() =>
      _reading ??= _read().whenComplete(() => _reading = null);

  Future<void> _read() async {
    final file = File(p.join(directory, 'logs', 'transcript.jsonl'));
    try {
      final size = await file.length();
      if (size < _offset) {
        _offset = 0;
        checkpointCount = 0;
        lastCheckpoint = null;
        _calls.clear();
        _results.clear();
      }
      if (size == _offset) return;
      final line = <int>[];
      await for (final bytes in file.openRead(_offset, size)) {
        for (final byte in bytes) {
          if (byte != 10) {
            line.add(byte);
            continue;
          }
          try {
            _ingest(jsonDecode(utf8.decode(line, allowMalformed: true)));
          } on FormatException {
            // Skip malformed complete records.
          }
          _offset += line.length + 1;
          line.clear();
        }
      }
      if (line.isNotEmpty) {
        try {
          _ingest(jsonDecode(utf8.decode(line, allowMalformed: true)));
          _offset += line.length;
        } on FormatException {
          // The writer has yet to finish the record.
        }
      }
    } on FileSystemException {
      // The writer may not have opened the transcript yet.
    }
  }

  Future<String?> recover(String query, bool Function() active) async {
    final wanted = query.trim();
    bool matches(
      ({int? step, String? query, String text, bool truncated}) result,
    ) => wanted.isEmpty || result.query == wanted;
    await refresh();
    if (!active()) return null;
    var index = _results.indexWhere(matches);
    if (index < 0) {
      // ACP may report completion before the transcript writer flushes.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      if (!active()) return null;
      await refresh();
      if (!active()) return null;
      index = _results.indexWhere(matches);
    }
    if (index < 0) return null;
    final result = _results.removeAt(index);
    if (result.truncated && result.step != null) {
      final file = File(
        p.join(directory, 'steps', '${result.step}', 'output.txt'),
      );
      try {
        if (await file.length() <= 128 * 1024) {
          final complete = _clean(await file.readAsString());
          if (complete.isNotEmpty) return complete;
        }
      } on FileSystemException {
        // Use the available transcript excerpt.
      } on FormatException {
        // Use the available transcript excerpt.
      }
    }
    return result.text;
  }
}

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:toml/toml.dart';
import 'package:yaml/yaml.dart';

import '../debug/common/debug_types.dart' show Json;

/// Read local manifests and conventional entry points off the UI isolate.
/// Never invoke project tools or follow links while discovering targets.
Future<List<Json>> discoverDebugConfigurations(String root) =>
    Isolate.run(() => _Discovery(root).scan());

class _Discovery {
  _Discovery(this.root);
  final String root;
  final _targets = <String, Json>{};
  int _directories = 0;
  int _reads = 0;

  List<Json> scan() {
    _project('');
    for (final group in ['apps', 'packages', 'services']) {
      for (final name in _list(group, directories: true).take(24)) {
        _project('$group/$name');
      }
    }
    return _targets.values.toList();
  }

  // A manifest may name arbitrary paths. Only accept plain relative paths
  // inside this workspace, including after launch-variable substitution.
  bool _exists(String path, {bool directory = false}) {
    if (path.isEmpty) return directory;
    if (path.contains(r'\') ||
        path.contains(':') ||
        path.contains(r'${') ||
        path.contains(RegExp(r'[\x00-\x1f]'))) {
      return false;
    }
    var current = root;
    final parts = path.split('/');
    for (final part in parts) {
      if (part.isEmpty || part == '..' || part == '.') return false;
      current = p.join(current, part);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type != FileSystemEntityType.directory &&
          type != FileSystemEntityType.file) {
        return false;
      }
    }
    return directory
        ? Directory(current).existsSync()
        : File(current).existsSync();
  }

  List<String> _list(String path, {bool directories = false}) {
    if (_directories >= 128 || !_exists(path, directory: true)) return [];
    _directories++;
    try {
      final entries = Directory(p.join(root, path))
          .listSync(followLinks: false);
      return [
        for (final entry in entries)
          if ((directories ? entry is Directory : entry is File) &&
              !p.basename(entry.path).startsWith('.'))
            p.basename(entry.path),
      ]..sort();
    } on FileSystemException {
      return [];
    }
  }

  String _read(String path) {
    if (_reads >= 192 || !_exists(path)) return '';
    _reads++;
    try {
      final file = File(p.join(root, path));
      if (file.lengthSync() > 256 * 1024) return '';
      return file.readAsStringSync();
    } on FileSystemException {
      return '';
    } on FormatException {
      return '';
    }
  }

  void _project(String dir) {
    if (_targets.length >= 48 || !_exists(dir, directory: true)) return;
    final prefix = dir.isEmpty ? '' : '$dir/';
    bool has(String file) => _exists('$prefix$file');
    String read(String file) => _read('$prefix$file');
    String path(String file) => [
      r'${workspaceFolder}',
      if (dir.isNotEmpty) dir,
      if (file.isNotEmpty) file,
    ].join('/');
    void add(
      String type,
      String label,
      String? program, [
      Json extra = const {},
    ]) {
      if (_targets.length >= 48) return;
      final name = dir.isEmpty ? label : '$label ($dir)';
      _targets[name] = {
        'name': name,
        'type': type,
        'request': 'launch',
        'cwd': path(''),
        if (program != null) 'program': path(program),
        ...extra,
      };
    }

    if (has('pubspec.yaml')) {
      final pub = _manifest(read('pubspec.yaml'), loadYaml);
      final dependencies = pub['dependencies'];
      final flutter =
          dependencies is Map &&
          dependencies['flutter'] is Map &&
          dependencies['flutter']['sdk'] == 'flutter';
      if (flutter) {
        final desktop = Platform.operatingSystem;
        final files = _list('${prefix}lib');
        final entry = RegExp(r'^main[_-][\w-]+\.dart$');
        for (final file in ['main.dart', ...files.where(entry.hasMatch)]) {
          if (file.endsWith('_test.dart') || !has('lib/$file')) continue;
          if (_exists('$prefix$desktop', directory: true)) {
            add('flutter', 'Flutter · $desktop · $file', 'lib/$file', {
              'toolArgs': ['-d', desktop],
            });
          }
          add('flutter', 'Flutter · $file', 'lib/$file');
        }
      } else if (has('lib/main.dart')) {
        add('dart', 'Dart · lib/main.dart', 'lib/main.dart');
      }
      for (final file in _list(
        '${prefix}bin',
      ).where((f) => f.endsWith('.dart'))) {
        if (!file.endsWith('_test.dart') && has('bin/$file')) {
          add('dart', 'Dart · bin/$file', 'bin/$file');
        }
      }
    }

    if (has('manage.py') && read('manage.py').contains('django')) {
      add('debugpy', 'Django · runserver', 'manage.py', {
        'args': ['runserver', '--noreload'],
        'django': true,
      });
    }
    for (final file in [
      'main.py',
      'app.py',
      'server.py',
      'src/main.py',
      'src/app.py',
      'app/main.py',
      '__main__.py',
    ]) {
      if (!has(file)) continue;
      final match = RegExp(
        r'^\s*(\w+)\s*=\s*FastAPI\s*\(',
        multiLine: true,
      ).firstMatch(read(file));
      if (match != null) {
        final module = p.posix.withoutExtension(file).replaceAll('/', '.');
        add('debugpy', 'FastAPI · $file', null, {
          'module': 'uvicorn',
          'args': ['$module:${match[1]}'],
        });
      } else {
        add('debugpy', 'Python · $file', file);
      }
    }

    if (has('go.mod') ||
        has('main.go') ||
        _exists('${prefix}cmd', directory: true)) {
      void go(String folder) {
        final main = folder.isEmpty ? 'main.go' : '$folder/main.go';
        if (!RegExp(
          r'^\s*package\s+main\b',
          multiLine: true,
        ).hasMatch(read(main))) {
          return;
        }
        add('go', 'Go · $main', folder, {'mode': 'debug'});
      }

      go('');
      for (final name in _list('${prefix}cmd', directories: true).take(96)) {
        go('cmd/$name');
      }
    }

    if (has('package.json')) {
      final package = _manifest(read('package.json'), jsonDecode);
      final scripts = package['scripts'];
      final candidates = <String>{};
      final nodeFile = RegExp(r'\.[cm]?[jt]s$');
      if (scripts is Map) {
        for (final script in ['start', 'dev']) {
          final value = scripts[script];
          if (value is! String || value.trim().isEmpty) continue;
          final direct = RegExp(r'^node\s+([\w./-]+)$')
              .firstMatch(value.trim())
              ?.group(1);
          if (direct != null && nodeFile.hasMatch(direct)) {
            final file = p.posix.normalize(direct);
            if (has(file)) add('pwa-node', 'Node.js · $file', file);
          } else {
            add('pwa-node', 'Node.js · npm run $script', null, {
              'runtimeExecutable': 'npm',
              'runtimeArgs': ['run', script],
            });
          }
        }
      }
      if (package['main'] case final String main) {
        candidates.add(p.posix.normalize(main));
      }
      for (final base in [
        'index',
        'server',
        'app',
        'main',
        'src/index',
        'src/server',
        'src/main',
        'src/app',
      ]) {
        for (final ext in ['js', 'ts', 'mjs', 'cjs', 'mts', 'cts']) {
          candidates.add('$base.$ext');
        }
      }
      for (final file in candidates) {
        if (nodeFile.hasMatch(file) && has(file)) {
          add('pwa-node', 'Node.js · $file', file);
        }
      }
    }

    void java(String folder, int depth) {
      if (_reads >= 192 || _directories >= 128 || _targets.length >= 48) return;
      for (final file in _list(
        '$prefix$folder',
      ).where((f) => f.endsWith('.java'))) {
        if (_reads >= 192 || _targets.length >= 48) return;
        final source = folder.isEmpty ? file : '$folder/$file';
        final text = read(source);
        if (RegExp(r'\bstatic\s+void\s+main\s*\(').hasMatch(text)) {
          add('java', 'Java · $source', source);
        }
      }
      if (depth > 0) {
        for (final child in _list('$prefix$folder', directories: true)) {
          java('$folder/$child', depth - 1);
        }
      }
    }

    if (has('Main.java') || has('Application.java')) java('', 0);
    if (_exists('${prefix}src/main/java', directory: true)) {
      java('src/main/java', 8);
    } else if (has('src/Main.java')) {
      java('src', 0);
    }

    void binary(String language, String file) {
      if (Platform.isWindows) file += '.exe';
      if (has(file) &&
          (Platform.isWindows ||
              (FileStat.statSync(p.join(root, dir, file)).mode & 0x49) != 0)) {
        add('lldb', '$language · $file', file);
      }
    }

    if (has('Cargo.toml')) {
      final cargo = _manifest(
        read('Cargo.toml'),
        (s) => TomlDocument.parse(s).toMap(),
      );
      final package = cargo['package'];
      final bins = cargo['bin'];
      final names = {
        if (package is Map && package['name'] is String)
          package['name'] as String,
        if (bins is List)
          for (final bin in bins)
            if (bin is Map && bin['name'] is String) bin['name'] as String,
        for (final file in _list('${prefix}src/bin'))
          if (file.endsWith('.rs')) p.basenameWithoutExtension(file),
      };
      for (final name in names) {
        if (RegExp(r'^[\w-]+$').hasMatch(name)) {
          binary('Rust', 'target/debug/$name');
        }
      }
    }
    if (has('CMakeLists.txt')) {
      final targets = RegExp(
        r'^\s*add_executable\s*\(\s*([\w.-]+)\s',
        multiLine: true,
        caseSensitive: false,
      );
      for (final match in targets.allMatches(read('CMakeLists.txt')).take(96)) {
        for (final build in [
          'build',
          'build/Debug',
          'build/bin',
          'cmake-build-debug',
          'out/build/debug',
        ]) {
          binary('C/C++', '$build/${match[1]}');
        }
      }
    }
  }

  Map _manifest(String text, Object? Function(String) parse) {
    try {
      final data = parse(text);
      if (data is Map) return data;
    } on Object {
      // An unfinished manifest must not hide the other projects.
    }
    return const {};
  }
}

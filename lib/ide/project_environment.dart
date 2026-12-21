import 'dart:io';

import 'package:path/path.dart' as p;

/// Local project paths shared by the language and debug adapters. Discovery
/// only reads the filesystem. Callers decide whether a tool may be executed.
class ProjectEnvironment {
  const ProjectEnvironment._({
    required this.root,
    this.python,
    this.venv,
    this.typescript,
    this.dart,
    this.flutter,
    this.compileCommands,
  });

  final String root;
  final String? python;
  final String? venv;
  final String? typescript;
  final String? dart;
  final String? flutter;
  final String? compileCommands;

  static const pythonMarkers = [
    'pyproject.toml',
    'setup.py',
    'setup.cfg',
    'pyrightconfig.json',
    'requirements.txt',
    'Pipfile',
    'poetry.lock',
    'uv.lock',
    '.venv',
    'venv',
  ];

  static const compilationDatabases = [
    'compile_commands.json',
    'build/compile_commands.json',
    'out/compile_commands.json',
    'cmake-build-debug/compile_commands.json',
    'cmake-build-release/compile_commands.json',
  ];

  /// Find the nearest project for [file] without walking above the workspace.
  static Future<ProjectEnvironment> resolve(String root, {String? file}) async {
    root = p.normalize(p.absolute(root));
    final path = file == null ? null : p.normalize(file);
    if (path == null || !p.isWithin(root, path)) return forFolder(root, root);
    final markers = switch (p.extension(path).toLowerCase()) {
      '.py' || '.pyw' || '.pyi' => pythonMarkers,
      '.js' ||
      '.ts' ||
      '.jsx' ||
      '.tsx' ||
      '.mjs' ||
      '.cjs' ||
      '.mts' ||
      '.cts' ||
      '.vue' => const ['package.json', 'tsconfig.json', 'jsconfig.json'],
      '.dart' => const ['pubspec.yaml'],
      '.go' => const ['go.mod', 'go.work'],
      '.rs' => const ['Cargo.toml'],
      '.java' || '.kt' => const [
        'pom.xml',
        'build.gradle',
        'build.gradle.kts',
        'settings.gradle',
        'settings.gradle.kts',
      ],
      '.c' ||
      '.cpp' ||
      '.cc' ||
      '.cxx' ||
      '.h' ||
      '.hpp' => const [...compilationDatabases, 'CMakeLists.txt', 'Makefile'],
      _ => const [
        'pyproject.toml',
        'package.json',
        'pubspec.yaml',
        'Cargo.toml',
        'go.mod',
        'pom.xml',
        'CMakeLists.txt',
      ],
    };
    var folder = p.dirname(path);
    while (!p.equals(folder, root)) {
      for (final marker in markers) {
        if (await FileSystemEntity.type(p.join(folder, marker)) !=
            FileSystemEntityType.notFound) {
          return forFolder(root, folder);
        }
      }
      folder = p.dirname(folder);
    }
    return forFolder(root, root);
  }

  /// A server may already have chosen a folder from its own root markers.
  /// Search up to [workspace] for hoisted tools, nearest first. Preserve the
  /// interpreter symlink so that Python recognizes the virtual environment.
  static Future<ProjectEnvironment> forFolder(
    String workspace,
    String folder,
  ) async {
    final roots = [folder];
    while (p.isWithin(workspace, roots.last)) {
      roots.add(p.dirname(roots.last));
    }
    final dartName = Platform.isWindows ? 'dart.exe' : 'dart';
    final flutterName = Platform.isWindows ? 'flutter.bat' : 'flutter';
    final (python, tsserver, flutter, dart, database) = await (
      _firstFile(roots, [
        for (final name in ['.venv', 'venv'])
          if (Platform.isWindows)
            '$name/Scripts/python.exe'
          else ...[
            '$name/bin/python',
            '$name/bin/python3',
          ],
      ]),
      _firstFile(roots, ['node_modules/typescript/lib/tsserver.js']),
      _firstFile(roots, [
        '.fvm/flutter_sdk/bin/$flutterName',
        '.flutter/bin/$flutterName',
      ]),
      _firstFile(roots, [
        '.fvm/flutter_sdk/bin/cache/dart-sdk/bin/$dartName',
        '.fvm/flutter_sdk/bin/${Platform.isWindows ? "dart.bat" : "dart"}',
        '.dart-sdk/bin/$dartName',
        '.flutter/bin/cache/dart-sdk/bin/$dartName',
      ]),
      _firstFile(roots, compilationDatabases),
    ).wait;
    return ProjectEnvironment._(
      root: folder,
      python: python,
      venv: python == null ? null : p.dirname(p.dirname(python)),
      typescript: tsserver == null ? null : p.dirname(tsserver),
      dart: dart,
      flutter: flutter,
      compileCommands: database == null ? null : p.dirname(database),
    );
  }

  static Future<String?> _firstFile(
    List<String> roots,
    List<String> candidates,
  ) async {
    for (final folder in roots) {
      for (final relative in candidates) {
        final path = p.normalize(p.join(folder, relative));
        if (await File(path).exists()) return path;
      }
    }
    return null;
  }
}

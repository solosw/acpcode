import 'package:path/path.dart' as p;

import '../../../settings/jsonc.dart';
import '../catalog/lsp_catalog_overlay.dart';
import 'lsp_files.dart';

/// The user's `lsp.json` (`User/lsp.json` in the app's data folder, see
/// `DataDirectory.lspSettingsFile`): servers and languages that override or
/// extend the bundled catalog and language packs (see README.md). Comments
/// and trailing commas are fine, as in the other settings files. A missing
/// file changes nothing; entries that do not validate are reported, not
/// fatal.
class LspUserSettings implements LspCatalogOverlay {
  LspUserSettings(this.path, {LspFiles? files})
    : _files = files ?? LspFiles.local();

  /// `lsp.json` in [dataDirectory].
  LspUserSettings.inDirectory(String dataDirectory, {LspFiles? files})
    : this(p.join(dataDirectory, fileName), files: files);

  static const fileName = 'lsp.json';

  final String path;
  final LspFiles _files;

  /// Only the user's settings can authorize project executables, never a pack.
  Set<String> _trustedToolchainRoots = const {};
  bool _autoInstall = true;
  bool get autoInstall => _autoInstall;
  String? _javaDebugJar;
  String? get javaDebugJar => _javaDebugJar;

  bool trustsToolchain(String root) =>
      _trustedToolchainRoots.any((path) => p.equals(path, root));

  @override
  String get name => path;

  @override
  Future<LspCatalogPatch> read() async {
    final text = await _files.readString(path);
    _autoInstall = true;
    _javaDebugJar = null;
    _trustedToolchainRoots = const {};
    if (text == null || text.trim().isEmpty) return const LspCatalogPatch();
    final errors = <JsoncParseError>[];
    final json = parseJsonc(text, errors: errors);
    if (errors.isNotEmpty) {
      _autoInstall = false;
      return LspCatalogPatch(
        problems: [
          LspCatalogProblem(
            path,
            'invalid JSON: ${errors.first.describe(text)}',
          ),
        ],
      );
    }
    final problems = <LspCatalogProblem>[];
    if (json is! Map) {
      _autoInstall = false;
    } else if (json.containsKey('autoInstallTools')) {
      final enabled = json.remove('autoInstallTools');
      _autoInstall = enabled == true;
      if (enabled is! bool) {
        problems.add(
          LspCatalogProblem(path, 'autoInstallTools must be a boolean'),
        );
      }
    }
    if (json is Map && json.containsKey('javaDebugJar')) {
      final jar = json.remove('javaDebugJar');
      if (jar is String && p.isAbsolute(jar) && p.extension(jar) == '.jar') {
        _javaDebugJar = jar;
      } else {
        problems.add(
          LspCatalogProblem(path, 'javaDebugJar must be an absolute .jar path'),
        );
      }
    }
    if (json is Map && json.containsKey('trustedToolchainRoots')) {
      final roots = json.remove('trustedToolchainRoots');
      if (roots is List &&
          roots.every((root) => root is String && p.isAbsolute(root))) {
        _trustedToolchainRoots = roots.cast<String>().toSet();
      } else {
        problems.add(
          LspCatalogProblem(
            path,
            'trustedToolchainRoots must be a list of absolute paths',
          ),
        );
      }
    }
    final patch = lspCatalogPatchFromJson(path, json);
    if (problems.isEmpty) return patch;
    return LspCatalogPatch(
      languages: patch.languages,
      servers: patch.servers,
      problems: [...patch.problems, ...problems],
    );
  }
}

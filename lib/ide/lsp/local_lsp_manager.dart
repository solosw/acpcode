import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../debug_tools.dart';
import '../managed_runtimes.dart';
import '../project_environment.dart';
import 'catalog/bundled_lsp_catalog.dart';
import 'catalog/standard_lsp.dart';
import 'jdt_language_tools.dart';
import 'lsp_client.dart';
import 'lsp_manager.dart';
import 'lsp_protocol.dart';
import 'lsp_server_definition.dart';
import 'packs/lsp_user_settings.dart';

/// Only desktop-local projects may inspect this machine's toolchains.
class LocalLspManager extends LspManager {
  LocalLspManager(
    String root,
    this._catalog,
    LspServerProvider provider, {
    super.startProcess,
    this.runtimes,
  }) : super(root, _catalog, provider);

  final ManagedRuntimes? runtimes;
  final LoadingLspCatalog _catalog;
  bool get _autoInstall => _bundled.overlays.whereType<LspUserSettings>().every(
    (settings) => settings.autoInstall,
  );
  bool? _lastAutoInstall;
  BundledLspCatalog get _bundled => _catalog.loaded as BundledLspCatalog;
  Future<List<String>>? _python;
  final _jdtServers = <String>{};
  String? _configuredJar;

  @override
  void reloadCatalog() {
    if (isShutDown) return;
    _python = null;
    // Keep active Java sessions alive across unrelated lsp.json edits.
    final jar = _jarSetting;
    invalidateServers({
      'pyright',
      'basedpyright',
      'dart',
      'typescript-language-server',
      'vtsls',
      'clangd',
      if (jar != _configuredJar) ..._jdtServers,
      if (_lastAutoInstall != _autoInstall) ..._tools.keys,
    });
    _lastAutoInstall = _autoInstall;
    _configuredJar = jar;
    super.reloadCatalog();
  }

  @override
  List<String> languageRootMarkers(LspLanguage language) {
    if (_bundled.hasRootOverride(language.id)) return language.rootMarkers;
    if (language.id == 'python') return ProjectEnvironment.pythonMarkers;
    if (language.rootMarkers.isEmpty &&
        (language.id == 'cpp' || language.id == 'c')) {
      return const [...ProjectEnvironment.compilationDatabases, '.clangd'];
    }
    return language.rootMarkers;
  }

  @override
  FutureOr<List<String>> serversFor(LspLanguage language) {
    if (language.id != 'python' || _bundled.hasServerOverride('python')) {
      return language.servers;
    }
    return _python ??= _pythonServers(language);
  }

  // Helix lists several alternative type checkers. Start only the first
  // installed one, falling back to the preferred server on a fresh machine.
  Future<List<String>> _pythonServers(LspLanguage language) async {
    String? preferred;
    for (final id in {'basedpyright', 'pyright', ...language.servers}) {
      final definition = catalog.server(id);
      if (definition == null || id == 'ruff') continue;
      preferred ??= id;
      try {
        if (await provider.locate(definition) is LspServerFound) {
          preferred = id;
          break;
        }
      } on Exception {
        // A failed lookup is reported by the normal start path if selected.
      }
    }
    return [?preferred, if (language.servers.contains('ruff')) 'ruff'];
  }

  // Only these bundled server/command/package triples may trigger a download.
  // A pack or a custom command must never choose the installation source.
  static const _tools = {
    'basedpyright': ('basedpyright-langserver', 'basedpyright', 'python3'),
    'pyright': ('pyright-langserver', 'pyright', 'node'),
    'ruff': ('ruff', 'ruff', null),
    'gopls': ('gopls', 'gopls', 'go'),
    'clangd': ('clangd', 'clangd', null),
    'rust-analyzer': ('rust-analyzer', 'rust-analyzer', null),
    'jdtls': ('jdtls', 'jdtls', 'java'),
    'typescript-language-server': (
      'typescript-language-server',
      'typescript-language-server',
      'node',
    ),
    'vtsls': ('vtsls', 'vtsls', 'node'),
    'vuels': ('vue-language-server', 'vue-language-server', 'node'),
    'vscode-html-language-server': (
      'vscode-html-language-server',
      'html-lsp',
      'node',
    ),
    'vscode-css-language-server': (
      'vscode-css-language-server',
      'css-lsp',
      'node',
    ),
    'vscode-json-language-server': (
      'vscode-json-language-server',
      'json-lsp',
      'node',
    ),
    'yaml-language-server': (
      'yaml-language-server',
      'yaml-language-server',
      'node',
    ),
    'bash-language-server': (
      'bash-language-server',
      'bash-language-server',
      'node',
    ),
  };

  @override
  Future<Map<String, String>> prepareServer(
    LspServerDefinition definition,
    LspServerLocation location,
    void Function(String message) installing,
  ) async {
    final managed = runtimes;
    final tool = _tools[definition.id.split('#').first];
    if (managed == null || tool == null) return const {};
    final (command, package, runtime) = tool;
    if (command != definition.command || package != definition.masonPackage) {
      return const {};
    }
    final missing = location is LspServerMissing;
    if (missing && (!_autoInstall || location.package != package)) {
      return const {};
    }
    if (missing) installing('Preparing $package…');
    final env = await managed.ensure({
      if (_autoInstall &&
          runtime != null &&
          (missing || runtime != 'python3') &&
          !(runtime == 'java' &&
              definition.environment.containsKey('JAVA_HOME')))
        runtime,
      if (missing && runtime == 'node') 'npm',
    });
    if (missing && !isShutDown && _autoInstall) {
      await provider.install(package, onProgress: installing);
    }
    return {
      'PATH': ?env['PATH'] ?? env['Path'],
      if (runtime == 'java') 'JAVA_HOME': ?env['JAVA_HOME'],
    };
  }

  @override
  Future<LspServerDefinition> configureServer(
    LspServerDefinition definition,
    String folder,
  ) async {
    if (!p.equals(root, folder) && !p.isWithin(root, folder)) {
      return definition.id.split('#').first == 'vtsls'
          ? projectServer(definition, folder, trusted: false)
          : definition;
    }
    final jdt = isJdtLanguageServer(definition);
    if (jdt) {
      _jdtServers.add(definition.id.split('#').first);
      _configuredJar = _jarSetting;
    }
    return projectServer(
      definition,
      folder,
      workspace: root,
      javaDebugJar: jdt ? await _javaDebugJar() : null,
      trusted: trustProjectTools(folder),
    );
  }

  // A JDT bundle executes during initialize, even before a user starts a
  // debug session. Never discover it from project files or follow a link in.
  String? get _jarSetting => _bundled.overlays
      .whereType<LspUserSettings>()
      .map((settings) => settings.javaDebugJar)
      .nonNulls
      .firstOrNull;

  String? _managedJar;

  Future<String?> _javaDebugJar() async {
    final jar = _jarSetting ?? _managedJar;
    if (jar == null || p.isWithin(root, jar)) return null;
    try {
      final workspace = await Directory(root).resolveSymbolicLinks();
      final file = File(jar);
      if (!await file.exists()) return null;
      final path = await file.resolveSymbolicLinks();
      if (!p.isWithin(workspace, path) && p.extension(path) == '.jar') {
        return path;
      }
    } on FileSystemException {
      // Missing or inaccessible debug tools must not prevent Java editing.
    }
    return null;
  }

  Future<LspClient> javaDebugClient(String file, {DebugTools? tools}) async {
    var client = await attachedJdtClient(file);
    if (client != null &&
        tools != null &&
        _jarSetting == null &&
        _autoInstall) {
      final path = await tools.javaDebug();
      if (!isShutDown && _jarSetting == null && _autoInstall) {
        _managedJar = path;
        final jar = await _javaDebugJar();
        final loaded = client.definition.initializationOptions?['bundles'];
        if (jar != null && (loaded is! List || !loaded.contains(jar))) {
          client = await attachedJdtClient(file, restart: client);
        }
      }
    }
    if (client == null) {
      throw StateError(
        'Open a Java source file with JDT LS running before debugging.',
      );
    }
    final jar = await _javaDebugJar();
    final bundles = client.definition.initializationOptions?['bundles'];
    if (jar == null || bundles is! List || !bundles.contains(jar)) {
      throw StateError(
        'Set javaDebugJar in User/lsp.json to the absolute path of the java-debug plugin JAR outside the workspace.',
      );
    }
    return client;
  }

  @override
  bool trustProjectTools(String folder) {
    return (p.equals(root, folder) || p.isWithin(root, folder)) &&
        _bundled.overlays.whereType<LspUserSettings>().any(
          (s) => s.trustsToolchain(root),
        );
  }
}

/// Fill only settings the user hasn't set. A Python interpreter, a tsserver
/// module or an SDK can execute code, even when just opening a source file.
Future<LspServerDefinition> projectServer(
  LspServerDefinition server,
  String folder, {
  required bool trusted,
  String? workspace,
  String? javaDebugJar,
}) async {
  final id = isJdtLanguageServer(server) ? 'jdtls' : server.id.split('#').first;
  Future<ProjectEnvironment> resolve() =>
      ProjectEnvironment.forFolder(workspace ?? folder, folder);
  var command = server.command;
  var args = server.args;
  var environment = server.environment;
  var settings = server.settings;
  var options = server.initializationOptions;
  switch (id) {
    case 'jdtls':
      if (javaDebugJar == null) return server;
      final bundles = options?['bundles'];
      options = {
        ...?options,
        'bundles': {
          if (bundles is List) ...bundles.whereType<String>(),
          javaDebugJar,
        }.toList(),
      };
    case 'pyright':
    case 'basedpyright':
      final project = await resolve();
      final python = settings?['python'];
      final explicit =
          settings?.containsKey('python.pythonPath') == true ||
          python is Map &&
              (python.containsKey('pythonPath') ||
                  python.containsKey('venvPath')) ||
          environment.containsKey('VIRTUAL_ENV');
      final src = p.join(folder, 'src');
      final paths = [
        if (await Directory(src).exists()) src,
        if (!trusted && !explicit && project.venv != null)
          ...await _sitePackages(project.venv!),
      ];
      final section = id == 'pyright' ? 'python' : 'basedpyright';
      if (paths.isNotEmpty &&
          settings?.containsKey('$section.analysis') != true &&
          settings?.containsKey('$section.analysis.extraPaths') != true) {
        settings = _defaults(settings, {
          section: {
            'analysis': {'extraPaths': paths},
          },
        });
      }
      if (trusted && !explicit && project.python != null) {
        settings = _defaults(settings, {
          'python': {
            'pythonPath': project.python,
            if (project.venv != null) 'venvPath': p.dirname(project.venv!),
          },
        });
        if (project.venv != null) {
          environment = {...environment, 'VIRTUAL_ENV': project.venv!};
        }
      }
    case 'typescript-language-server':
    case 'vtsls':
      if (!trusted) {
        if (id != 'vtsls') return server;
        // Helix enables autoUseWorkspaceTsdk in both configuration channels.
        const safe = {
          'vtsls': {'autoUseWorkspaceTsdk': false},
        };
        settings = _defaults(safe, settings ?? const {});
        options = _defaults(safe, options ?? const {});
        break;
      }
      final sdk = (await resolve()).typescript;
      if (sdk == null) return server;
      if (id == 'typescript-language-server') {
        options = _defaults(options, {
          'tsserver': {'path': p.join(sdk, 'tsserver.js')},
        });
      } else {
        settings = _defaults(settings, {
          'typescript': {'tsdk': sdk},
        });
      }
    case 'dart':
      if (!trusted || command != 'dart') return server;
      final project = await resolve();
      if (project.dart != null) command = project.dart!;
      if (project.flutter != null) {
        environment = {
          'FLUTTER_ROOT': p.dirname(p.dirname(project.flutter!)),
          ...environment,
        };
      }
    case 'clangd':
      if (args.any(
            (arg) => RegExp(r'^--?compile-commands-dir(=|$)').hasMatch(arg),
          ) ||
          options?.containsKey('compilationDatabasePath') == true) {
        return server;
      }
      final database = (await resolve()).compileCommands;
      if (database != null) {
        args = [...args, '--compile-commands-dir=$database'];
      }
    default:
      return server;
  }
  return LspServerDefinition(
    id: server.id,
    command: command,
    args: args,
    environment: environment,
    initializationOptions: options,
    settings: settings,
    rootMarkers: server.rootMarkers,
    masonPackage: server.masonPackage,
    requiredRoot: server.requiredRoot,
    onlyFeatures: server.onlyFeatures,
    exceptFeatures: server.exceptFeatures,
  );
}

JsonMap _defaults(JsonMap? current, JsonMap defaults) {
  final result = {...defaults, ...?current};
  for (final key in defaults.keys) {
    if (current?[key] case final Map existing) {
      if (defaults[key] case final JsonMap nested) {
        result[key] = _defaults(existing.cast<String, Object?>(), nested);
      }
    }
  }
  return result;
}

Future<List<String>> _sitePackages(String venv) async {
  final lib = Directory(p.join(venv, Platform.isWindows ? 'Lib' : 'lib'));
  if (!await lib.exists()) return const [];
  final folders = Platform.isWindows
      ? [lib]
      : await lib
            .list()
            .where((entry) => p.basename(entry.path).startsWith('python3.'))
            .toList();
  return [
    for (final folder in folders)
      if (await Directory(p.join(folder.path, 'site-packages')).exists())
        p.join(folder.path, 'site-packages'),
  ];
}

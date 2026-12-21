import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../platform/data_dir.dart';
import '../../../settings/jsonc_file.dart';
import '../../managed_runtimes.dart';
import '../install/mason_registry.dart';
import '../install/mason_server_provider.dart';
import '../local_lsp_manager.dart';
import '../lsp_server_definition.dart';
import '../packs/language_packs.dart';
import '../packs/lsp_user_settings.dart';
import 'bundled_lsp_catalog.dart';
import 'standard_lsp.dart';

LocalLspManager createManager(
  String root,
  LoadingLspCatalog catalog,
  LspServerProvider provider,
) =>
    LocalLspManager(root, catalog, provider, runtimes: ManagedRuntimes.current);

Future<StandardLsp> loadStandardLsp({AssetBundle? bundle}) async {
  final dataDirectory = DataDirectory.current;
  final packs = LanguagePackRegistry.instance;
  final catalog = BundledLspCatalog(
    bundle: bundle,
    overlays: [
      packs.catalogOverlay,
      LspUserSettings(dataDirectory.lspSettingsFile),
    ],
  );
  await catalog.load();
  // Loaded again as the user's lsp.json changes on disk, one load after
  // another.
  final changes = ValueNotifier(0);
  final settings = JsoncFile(dataDirectory.lspSettingsFile);
  await settings.load();
  var reloading = Future<void>.value();
  settings
    ..addListener(() {
      reloading = reloading.then((_) async {
        try {
          await catalog.load();
          changes.value++;
        } on Object catch (error) {
          debugPrint('lsp.json not loaded again: $error');
        }
      });
    })
    ..watch();
  final runtimes = ManagedRuntimes.current;
  return StandardLsp(
    catalog: catalog,
    provider: MasonServerProvider(
      registry: await loadMasonRegistry(bundle: bundle),
      installRoot: dataDirectory.serversDir,
      environment: () async => {
        ...await runtimes.environment(),
        'npm_config_ignore_scripts': 'true',
      },
    ),
    packs: packs,
    dataDirectory: dataDirectory.path,
    changes: changes,
  );
}

import 'dart:convert';

import 'package:bao_remote/lsp.dart';
import 'package:flutter/services.dart';

export 'package:bao_remote/lsp.dart' show MasonPackage, MasonRegistry;

/// The registry bundled as [MasonRegistry.assetPath].
Future<MasonRegistry> loadMasonRegistry({AssetBundle? bundle}) async {
  final registry = MasonRegistry.fromJson(
    jsonDecode(await (bundle ?? rootBundle).loadString(MasonRegistry.assetPath))
        as Map<String, Object?>,
  );
  // This generated entry points at rotating snapshots and an unversioned
  // Lombok agent. Eclipse published the same build as a milestone.
  final source = registry['jdtls']?.source;
  if (source?['id'] == 'pkg:generic/eclipse/eclipse.jdt.ls@v1.61.0') {
    for (final target in source!['download'] as List) {
      target['files'] = {
        'jdtls.tar.gz':
            'https://download.eclipse.org/jdtls/milestones/1.61.0/'
            'jdt-language-server-1.61.0-202609031315.tar.gz',
      };
    }
  }
  return registry;
}

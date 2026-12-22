import 'dart:io';

import 'package:bao_remote/lsp_install.dart';

/// Downloads the pinned artifact from a mirror first, then from its publisher.
Future<void> downloadIdeTool({
  required Downloader downloader,
  required Uri official,
  required Uri? mirror,
  required String destination,
  required Future<void> Function() verify,
}) async {
  if (mirror != null) {
    try {
      await downloader.download(mirror, destination);
      await verify();
      return;
    } on Exception {
      final file = File(destination);
      if (await file.exists()) await file.delete();
    }
  }
  await downloader.download(official, destination);
  await verify();
}

HttpDownloader ideToolDownloader() => HttpDownloader(
  client: () => HttpClient()..connectionTimeout = const Duration(seconds: 12),
);

@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:baocode/ide/lsp/catalog/standard_lsp.dart';
import 'package:baocode/ide/lsp/language_features.dart';
import 'package:baocode/ide/lsp/lsp_process.dart';
import 'package:baocode/ide/lsp/lsp_protocol.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../../fixtures/lsp/fake_lsp.dart';

class _LiveNetwork extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'standard Fast IDE installs Node, npm and TypeScript on first open',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final temp = await Directory.systemTemp.createTemp(
          'baocode-managed-lsp',
        );
        final old = DataDirectory.current;
        DataDirectory.current = DataDirectory(p.join(temp.path, 'data'));
        ClaudeEnvironment.use({
          ...Platform.environment,
          'PATH': '/usr/bin:/bin',
          'npm_config_cache': p.join(temp.path, 'npm-cache'),
        });
        final root = await Directory(p.join(temp.path, 'project')).create();
        final main = File(p.join(root.path, 'main.ts'));
        const source = 'const answer = 42;\nconsole.log(answer);\n';
        await main.writeAsString(source);
        final manager = standardLspManager(root.path);
        try {
          manager.openDocument(main.path, source);
          await until(
            () => switch (manager.statusFor(main.path).firstOrNull?.state) {
              LanguageServerState.running ||
              LanguageServerState.failed ||
              LanguageServerState.missing => true,
              _ => false,
            },
            timeout: const Duration(minutes: 5),
          );
          final status = manager.statusFor(main.path).single;
          expect(
            status.state,
            LanguageServerState.running,
            reason: status.message,
          );
          final locations = await manager.definition(
            main.path,
            const LspPosition(1, 13),
          );
          expect(locations, isNotEmpty);
          expect(await root.list().map((e) => e.path).toList(), [main.path]);
        } finally {
          await manager.shutdown();
          await stopLspProcesses();
          DataDirectory.current = old;
          await temp.delete(recursive: true);
        }
      }, _LiveNetwork());
    },
    timeout: const Timeout(Duration(minutes: 6)),
    skip: Platform.environment['BAOCODE_TEST_MANAGED_LSP'] != '1',
  );
}

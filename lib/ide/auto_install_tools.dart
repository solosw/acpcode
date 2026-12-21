import '../platform/data_dir.dart';
import 'lsp/packs/lsp_user_settings.dart';

/// Debugging can start before the language catalog has loaded.
Future<bool> autoInstallTools() async {
  final settings = LspUserSettings(DataDirectory.current.lspSettingsFile);
  await settings.read();
  return settings.autoInstall;
}

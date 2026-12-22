import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/lsp_install.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'tool_download.dart';

/// Private, versioned adapters shared by local workspaces. Only called after
/// workspace trust, when the selected interpreter or PATH lacks an adapter.
final class DebugTools {
  DebugTools(
    String root,
    this.notify, {
    Downloader? downloader,
    CommandRunner? runner,
  }) : root = p.normalize(p.absolute(root)),
       _downloader = downloader ?? ideToolDownloader(),
       _runner = runner ?? const ProcessCommandRunner();

  final String root;
  final void Function(String) notify;
  final Downloader _downloader;
  final CommandRunner _runner;
  static final _installs = <String, Future<String>>{};

  Future<String> _ensure(
    String package,
    String entry,
    Future<void> Function(String) install,
  ) {
    final target = p.join(root, package);
    return _installs[target] ??= _install(target, entry, install).whenComplete(
      () {
        _installs.remove(target);
      },
    );
  }

  Future<String> _install(
    String target,
    String entry,
    Future<void> Function(String) install,
  ) async {
    final file = File(p.join(target, entry));
    if (await file.exists()) return file.path;
    final name = p.basename(target);
    notify('Installing $name…');
    await Directory(root).create(recursive: true);
    final staging = await Directory(root).createTemp('.$name-');
    try {
      await install(staging.path);
      if (!await File(p.join(staging.path, entry)).exists()) {
        throw StateError('Missing $entry');
      }
      if (!await file.exists()) {
        final old = Directory(target);
        if (await old.exists()) await old.delete(recursive: true);
        await staging.rename(target);
      }
      return file.path;
    } on Object catch (error) {
      throw StateError('Installing $name failed: $error');
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
  }

  Future<void> _archive(
    String directory,
    String url,
    String checksum, {
    bool sha512Integrity = false,
  }) async {
    final uri = Uri.parse(url);
    final name = uri.pathSegments.last;
    final archive = File(
      p.join(directory, name.endsWith('.whl') ? 'debugpy.zip' : name),
    );
    final mirror = switch (uri.host) {
      'files.pythonhosted.org' => uri.replace(
        host: 'pypi.tuna.tsinghua.edu.cn',
      ),
      'github.com' => Uri.tryParse(
        Platform.environment['BAOCODE_JS_DEBUG_DOWNLOAD_URL'] ?? '',
      ),
      _ => null,
    };
    await downloadIdeTool(
      downloader: _downloader,
      official: uri,
      mirror: mirror?.scheme == 'https' && mirror!.host.isNotEmpty
          ? mirror
          : null,
      destination: archive.path,
      verify: () async {
        final digest = await (sha512Integrity ? sha512 : sha256)
            .bind(archive.openRead())
            .single;
        final actual = sha512Integrity
            ? base64.encode(digest.bytes)
            : digest.toString();
        if (actual != checksum) {
          throw FormatException('Checksum mismatch for $url');
        }
      },
    );
    await unpackDownload(archive.path, runner: _runner);
  }

  Future<String> jsDebug() => _ensure(
    'js-debug-1.140.1',
    p.join('js-debug', 'src', 'dapDebugServer.js'),
    (dir) => _archive(
      dir,
      'https://github.com/microsoft/vscode-js-debug/releases/download/v1.140.1/js-debug-dap-v1.140.1.tar.gz',
      'tWXMriUEX7gtOKVAVHO8qqoGso+7HY4439vUZCmBVBhRbqLz4nIJAdSHSwU5Hl8ddBc2D7n4GZuxtDKX2/E8yw==',
      sha512Integrity: true,
    ),
  );

  static const _javaPackage = 'java-debug-0.60.0';
  static const _javaJar = 'com.microsoft.java.debug.plugin.jar';

  String get javaDebugPath => p.join(root, _javaPackage, _javaJar);

  /// JDT LS only needs the OSGi bundle. Never install the VS Code extension.
  Future<String> javaDebug() => _ensure(_javaPackage, _javaJar, (dir) async {
    final vsix = await Directory(p.join(dir, 'vsix')).create();
    await _archive(
      vsix.path,
      'https://open-vsx.org/api/vscjava/vscode-java-debug/0.60.0/file/vscjava.vscode-java-debug-0.60.0.vsix',
      'f09ebe358a7b08b3c17b21b8d8207b0649acad120eb6f1604dc4f15379f59d66',
    );
    final plugin = File(
      p.join(
        vsix.path,
        'extension',
        'server',
        'com.microsoft.java.debug.plugin-0.53.2.jar',
      ),
    );
    await plugin.rename(p.join(dir, _javaJar));
    await vsix.delete(recursive: true);
  });

  Future<String> delve(String go, Map<String, String> environment) => _ensure(
    'delve-1.27.2',
    Platform.isWindows ? 'dlv.exe' : 'dlv',
    (dir) async {
      final result = await _runner.run(
        go,
        ['install', 'github.com/go-delve/delve/cmd/dlv@v1.27.2'],
        workingDirectory: dir,
        environment: {
          ...environment,
          'GOBIN': dir,
          'GOWORK': 'off',
          'GOFLAGS': '',
          'GOPROXY':
              environment['GOPROXY'] ??
              'https://goproxy.cn|https://proxy.golang.org,direct',
        },
      );
      if (result.exitCode != 0) throw StateError(result.stderr);
    },
  );

  /// Run the adapter directory directly with the target interpreter. debugpy
  /// bootstraps its own imports, without a project install or PYTHONPATH edit.
  Future<String?> debugpy(
    String python,
    String cwd,
    Map<String, String> environment,
  ) async {
    final probe = await Process.start(
      python,
      [
        '-B',
        '-c',
        'import importlib.util,sys; '
            'sys.exit(0 if importlib.util.find_spec("debugpy") else '
            '42 if sys.version_info >= (3,10) else '
            '41 if sys.version_info >= (3,8) else 40)',
      ],
      workingDirectory: cwd,
      environment: environment,
    );
    probe.stdin.close().ignore();
    probe.stdout.drain<void>().ignore();
    probe.stderr.drain<void>().ignore();
    final code = await probe.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        probe.kill(ProcessSignal.sigkill);
        throw StateError('Timed out checking debugpy in $python');
      },
    );
    if (code == 0) return null;
    if (code == 40) {
      throw StateError(
        'Automatic debugpy installation requires Python 3.8 or newer.',
      );
    }
    if (code != 41 && code != 42) {
      throw StateError('Cannot check debugpy in $python (exit $code)');
    }
    // debugpy 1.8.22 requires Python 3.10. Older projects still use 3.8/3.9.
    final (name, url, checksum) = code == 42
        ? (
            'debugpy-1.8.22',
            'https://files.pythonhosted.org/packages/56/3d/c7dc9f35bc9e22cdb53679f844bee40fd5cff871862f60595869a433400d/debugpy-1.8.22-py2.py3-none-any.whl',
            'a9e9d3550e15ca479c59333e90845029190531f0cacfedab3b815a57bd913947',
          )
        : (
            'debugpy-1.8.19',
            'https://files.pythonhosted.org/packages/25/3e/e27078370414ef35fafad2c06d182110073daaeb5d3bf734b0b1eeefe452/debugpy-1.8.19-py2.py3-none-any.whl',
            '360ffd231a780abbc414ba0f005dad409e71c78637efe8f2bd75837132a41d38',
          );
    final file = await _ensure(
      name,
      p.join('debugpy', 'adapter', '__main__.py'),
      (dir) => _archive(dir, url, checksum),
    );
    return p.dirname(file);
  }
}

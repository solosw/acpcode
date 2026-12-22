import 'dart:io';
import 'dart:isolate';

import 'package:bao_remote/lsp_install.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../kernel/claude_code/claude_environment.dart';
import '../platform/data_dir.dart';
import 'tool_download.dart';

export 'auto_install_tools.dart' show autoInstallTools;

/// Portable toolchains for local IDE processes. Never changes the login shell
/// environment or installs into the workspace.
class ManagedRuntimes {
  ManagedRuntimes({
    required String root,
    this._env,
    Downloader? downloader,
    this._runner = const ProcessCommandRunner(),
  }) : root = p.normalize(p.absolute(root)),
       _downloader = downloader ?? ideToolDownloader();

  static ManagedRuntimes get current => ManagedRuntimes(
    root: p.join(DataDirectory.current.serversDir, '.runtimes'),
  );

  final String root;
  final Map<String, String>? _env;
  final Downloader _downloader;
  final CommandRunner _runner;
  static final _installs = <String, Future<void>>{};
  late final _locator = MasonServerProvider(
    registry: MasonRegistry(const []),
    installRoot: root,
  );

  Future<String?> which(String command, Map<String, String> env) async {
    final path = await _locator.which(command, env);
    if (path == null || (command != 'python3' && command != 'python')) {
      return path;
    }
    // The Store alias and Apple's developer-tools stub can open an install
    // dialog on a fresh machine. Neither is a usable Python interpreter.
    if (Platform.isWindows &&
        p.basename(p.dirname(path)).toLowerCase() == 'windowsapps') {
      return null;
    }
    if (Platform.isMacOS && path == '/usr/bin/python3') {
      final selected = await _runner.run('/usr/bin/xcode-select', ['-p']);
      if (selected.exitCode != 0 ||
          !await File(p.join(selected.stdout.trim(), 'usr', 'bin', 'python3'))
              .exists()) {
        return null;
      }
    }
    return path;
  }

  /// Include already installed runtimes without starting or awaiting installs.
  Future<Map<String, String>> environment() => ensure(const {});

  /// Download only missing requested commands. Append to PATH so that adding
  /// npm never supersedes a user's existing Node.js.
  Future<Map<String, String>> ensure(Set<String> tools) async {
    final env = Map.of(_env ?? await ClaudeEnvironment.of());
    final platform = _locator.platform;
    final key = env.containsKey('PATH') || !env.containsKey('Path')
        ? 'PATH'
        : 'Path';
    final separator = platform.isWindows ? ';' : ':';
    for (final runtime in [_Runtime.node, _Runtime.python, _Runtime.go]) {
      final release = runtime.release(platform);
      final target = release == null ? null : p.join(root, release.name);
      final cached = target != null && await _complete(runtime, target);
      var needed = false;
      for (final command in runtime.commands) {
        if (!cached && !tools.contains(command)) continue;
        if (await which(command, env) == null) {
          needed = true;
          break;
        }
      }
      if (!needed) continue;
      if (target == null || release == null) {
        throw UnsupportedError(
          'No portable ${runtime.name} for ${platform.targets.first}',
        );
      }
      if (!cached) {
        await _ensureInstalled(runtime, release, target);
      }
      final bin = runtime.bin(target);
      final path = env[key] ?? '';
      if (!path.split(separator).contains(bin)) {
        env[key] = path.isEmpty
            ? bin
            : runtime == _Runtime.python
            ? '$bin$separator$path'
            : '$path$separator$bin';
      }
    }
    final homeKey = platform.isWindows
        ? env.keys
                  .where((key) => key.toUpperCase() == 'JAVA_HOME')
                  .firstOrNull ??
              'JAVA_HOME'
        : 'JAVA_HOME';
    // The launcher treats even an invalid explicit JAVA_HOME as authoritative.
    if ((env[homeKey] ?? '').isEmpty) {
      final path = env[key] ?? '';
      final dirs = path.isEmpty ? <String>[] : path.split(separator);
      final home = await _javaHome(env, dirs, install: tools.contains('java'));
      if (home != null) {
        env[homeKey] = home;
        // An older Java or Apple's stub may already be on PATH.
        final bin = p.join(home, 'bin');
        if (!dirs.contains(bin) ||
            p.dirname(await which('java', env) ?? '') != bin) {
          env[key] = [bin, ...dirs.where((dir) => dir != bin)].join(separator);
        }
      }
    }
    return env;
  }

  Future<void> _ensureInstalled(
    _Runtime runtime,
    _Release release,
    String target,
  ) =>
      _installs[target] ??= _install(runtime, release, target).whenComplete(() {
        _installs.remove(target);
      });

  // Inspect JDK metadata without running a PATH shim, a project's java or the
  // macOS launcher that prompts the user to install a JDK.
  Future<String?> _javaHome(
    Map<String, String> env,
    List<String> dirs, {
    required bool install,
  }) async {
    for (final dir in dirs) {
      if (!p.isAbsolute(dir) ||
          (Platform.isMacOS && p.equals(dir, '/usr/bin'))) {
        continue;
      }
      final file = File(p.join(dir, Platform.isWindows ? 'java.exe' : 'java'));
      if (!await file.exists()) continue;
      try {
        final home = p.dirname(p.dirname(await file.resolveSymbolicLinks()));
        if (await _jdk(home)) return home;
      } on FileSystemException {
        continue;
      }
    }
    if (Platform.isMacOS) {
      final prefixes = {
        if (env['HOMEBREW_PREFIX'] case final prefix? when p.isAbsolute(prefix))
          prefix,
        if (_env == null) ...['/opt/homebrew', '/usr/local'],
      };
      for (final prefix in prefixes) {
        for (final formula in ['openjdk@21', 'openjdk', 'openjdk@25']) {
          final home = p.join(
            prefix,
            'opt',
            formula,
            'libexec',
            'openjdk.jdk',
            'Contents',
            'Home',
          );
          if (await _jdk(home)) return home;
        }
      }
      // JDK bundles registered with macOS need not be linked onto PATH.
      for (final base in [
        if (_env == null) '/Library',
        if (env['HOME'] case final home? when p.isAbsolute(home))
          p.join(home, 'Library'),
      ]) {
        final bundles = Directory(p.join(base, 'Java', 'JavaVirtualMachines'));
        if (!await bundles.exists()) continue;
        try {
          await for (final entry in bundles.list(followLinks: false)) {
            final home = _jdkHome(entry.path);
            if (await _jdk(home)) return home;
          }
        } on FileSystemException {
          continue;
        }
      }
    }
    final release = _Runtime.java.release(_locator.platform);
    if (release == null) {
      if (install) throw UnsupportedError('No portable JDK for this platform');
      return null;
    }
    final target = p.join(root, release.name);
    if (!await _complete(_Runtime.java, target)) {
      if (!install) return null;
      await _ensureInstalled(_Runtime.java, release, target);
    }
    return _jdkHome(target);
  }

  String _jdkHome(String directory) =>
      Platform.isMacOS ? p.join(directory, 'Contents', 'Home') : directory;

  Future<bool> _jdk(String home) async {
    final release = File(p.join(home, 'release'));
    if (!await release.exists()) return false;
    try {
      final version = RegExp(
        r'^JAVA_VERSION="(\d+)(?:[.\-+"]|$)',
        multiLine: true,
      ).firstMatch(await release.readAsString())?.group(1);
      if (version == null || int.parse(version) < jdtlsJavaVersion) {
        return false;
      }
    } on IOException {
      return false;
    } on FormatException {
      return false;
    }
    return _hasCommands(_Runtime.java, home);
  }

  Future<bool> _complete(_Runtime runtime, String directory) =>
      runtime == _Runtime.java
      ? _jdk(_jdkHome(directory))
      : _hasCommands(runtime, directory);

  Future<bool> _hasCommands(_Runtime runtime, String directory) async {
    final env = {'PATH': runtime.bin(directory)};
    for (final command in runtime.commands) {
      if (await _locator.which(command, env) == null) return false;
    }
    return true;
  }

  Future<void> _install(
    _Runtime runtime,
    _Release release,
    String target,
  ) async {
    // Another caller may have finished while this one checked the user's PATH.
    if (await _complete(runtime, target)) return;
    final rootDir = await Directory(root).create(recursive: true);
    final stage = await rootDir.createTemp('.stage-');
    try {
      final archive = p.join(
        stage.path,
        release.zip ? 'runtime.zip' : 'runtime.tar.gz',
      );
      await downloadIdeTool(
        downloader: _downloader,
        official: release.url,
        mirror: release.mirrorUrl,
        destination: archive,
        verify: () async {
          final digest = await Isolate.run(
            () async =>
                (await sha256.bind(File(archive).openRead()).single).toString(),
          );
          if (digest != release.digest) {
            throw LspInstallException('SHA-256 mismatch for ${release.name}');
          }
        },
      );

      if (Platform.isWindows) {
        await unpackDownload(archive, runner: _runner);
      } else {
        // Stream large SDKs to disk and preserve modes and relative symlinks.
        final result = await _runner.run(
          Platform.isMacOS ? '/usr/bin/tar' : '/bin/tar',
          ['-xzf', archive, '-C', stage.path],
          workingDirectory: stage.path,
        );
        if (result.exitCode != 0) {
          throw LspInstallException(
            'Could not unpack ${release.name}',
            detail: result.stderr,
          );
        }
      }
      final unpacked = p.join(stage.path, switch (runtime) {
        _Runtime.node => release.name,
        _Runtime.java => 'jdk-21.0.13.1+2',
        _ => runtime.name,
      });
      if (Platform.isWindows && runtime == _Runtime.python) {
        final alias = p.join(unpacked, 'python3.exe');
        if (!await File(alias).exists()) {
          await File(p.join(unpacked, 'python.exe')).copy(alias);
        }
      }
      if (!await _complete(runtime, unpacked)) {
        throw LspInstallException('Incomplete runtime: ${release.name}');
      }
      final destination = Directory(target);
      if (await destination.exists()) {
        if (await _complete(runtime, target)) return;
        await destination.rename(p.join(stage.path, 'incomplete'));
      }
      try {
        await Directory(unpacked).rename(target);
      } on FileSystemException {
        // A different process may have published the same release first.
        if (!await _complete(runtime, target)) rethrow;
      }
    } finally {
      await stage.delete(recursive: true);
    }
  }
}

enum _Runtime {
  node(['node', 'npm']),
  python(['python3']),
  go(['go']),
  java(['java', 'javac']);

  const _Runtime(this.commands);
  final List<String> commands;

  String bin(String directory) =>
      Platform.isWindows && (this == node || this == python)
      ? directory
      : p.join(directory, 'bin');

  _Release? release(MasonPlatform platform) {
    if (platform.libc == 'musl' && this != go) return null;
    // Temurin 21 publishes only x64 for Windows, also supported on Windows on Arm.
    final host = this == java && platform.isWindows && platform.arch == 'arm64'
        ? 'win-x64'
        : '${platform.os}-${platform.arch}';
    final digest = _checksums[this]![host];
    if (digest == null) return null;
    final windows = platform.isWindows;
    switch (this) {
      case node:
        return _Release(
          'https://nodejs.org/dist/v24.24.0',
          'node-v24.24.0-$host',
          digest,
          mirror:
              'https://mirrors.tuna.tsinghua.edu.cn/nodejs-release/v24.24.0',
          zip: windows,
        );
      case python:
        final arch = platform.arch == 'x64' ? 'x86_64' : 'aarch64';
        final os = windows
            ? 'pc-windows-msvc'
            : platform.os == 'darwin'
            ? 'apple-darwin'
            : 'unknown-linux-gnu';
        return _Release(
          'https://github.com/astral-sh/python-build-standalone/releases/download/20261215',
          'cpython-3.13.18+20261215-$arch-$os-install_only_stripped',
          digest,
          mirror: 'https://mirrors.ustc.edu.cn/github-release/astral-sh/python-build-standalone/20261215',
        );
      case java:
        final os = switch (platform.os) {
          'darwin' => 'mac',
          'win' => 'windows',
          _ => 'linux',
        };
        final arch = host.endsWith('arm64') ? 'aarch64' : 'x64';
        return _Release(
          'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2',
          'OpenJDK21U-jdk_${arch}_${os}_hotspot_21.0.13.1_2',
          digest,
          mirror:
              'https://mirrors.tuna.tsinghua.edu.cn/Adoptium/21/jdk/$arch/$os',
          zip: windows,
        );
      case go:
        final os = windows ? 'windows' : platform.os;
        final arch = platform.arch == 'x64' ? 'amd64' : 'arm64';
        return _Release(
          'https://go.dev/dl',
          'go1.27.5.$os-$arch',
          digest,
          mirror: 'https://golang.google.cn/dl',
          zip: windows,
        );
    }
  }
}

class _Release {
  const _Release(
    this.base,
    this.name,
    this.digest, {
    required this.mirror,
    this.zip = false,
  });
  final String mirror;
  final String base;
  final String name;
  final String digest;
  final bool zip;

  String get _file => '${Uri.encodeComponent(name)}.${zip ? 'zip' : 'tar.gz'}';
  Uri get url => Uri.parse('$base/$_file');
  Uri get mirrorUrl => Uri.parse('$mirror/$_file');
}

// SHA-256 from Node's SHASUMS256.txt, Astral and Adoptium release asset digests
// and go.dev/dl/?mode=json. Update these together with the release names.
const _checksums = {
  _Runtime.node: {
    'darwin-arm64':
        'a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14',
    'darwin-x64':
        '584e8ea7a28ae61bd74d550c23883026b6febf7c0def35588a0ff62128875272',
    'linux-arm64':
        'b6f6681e3560e4d61ffbcd6686e25640624276f4b6b28015647bbeee0fb9a5a8',
    'linux-x64':
        'dde10a3a9dc4b3a942ecd0aef322dd9ed3ad869eebe7988cfba8101efd6ea937',
    'win-arm64':
        'e182bd1026a6811c5ef22d8380dcc0bbb78006f752ee911f830f9b418e0da22f',
    'win-x64':
        '97cde0e6f2bfc44422cdb37ea507ca06f257b8bd70852ee532d44684e46561fc',
  },
  _Runtime.python: {
    'darwin-arm64':
        'd48c41b0e03bb060c3a87e18b00e4b1947671fb0286fa6c9066e1637f40c82c8',
    'darwin-x64':
        'f42a1c210e73a27dcbecb5bafc0ef6733b5d9f2606c73fc714ecef3e3428cfc0',
    'linux-arm64':
        '6ba18019c976442543df14609e3c8d32943a85dff417900cea3fc9290a61748d',
    'linux-x64':
        'ff74eb4cbfedf13968cb04545b4626bbcd1c05bf976f7dbaa625cb5143ef44b7',
    'win-arm64':
        '5c4f730b340221d5513ca9f6490d85e987b7ea295287534bd03a5b4712e0b6db',
    'win-x64':
        '8eeb270d51cc9cd544cb6c314719f170b251859b61016ec7915494d016ef5932',
  },
  _Runtime.java: {
    'darwin-arm64':
        '48067f2b7c958ed104a9d8a5749be7d25220b0a356b4d2d1bcfaab3e16ad0b14',
    'darwin-x64':
        '1b5eff1741bb83d32e2e19aade71452bb42e40f047c01d3e178d438304c9a26d',
    'linux-arm64':
        '8c72816a6b308842d5ed1f13e5826b69c567da4784f7238d7e800efa71fe54b1',
    'linux-x64':
        'bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e',
    'win-x64':
        'bbebea1469996b276683c9299c227b294f85c847039c82633218186a4ad4fbf2',
  },
  _Runtime.go: {
    'darwin-arm64':
        'fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0',
    'darwin-x64':
        '830cfc7aa9cac957f03908131bee2a0e0e5d5b22f1596e2b5dcdd8740e1ee597',
    'linux-arm64':
        '6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb',
    'linux-x64':
        '174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91',
    'win-arm64':
        'b7e41817ec8dac63a69df507c489b0ea4d958e7fd14fd16e2cf3656b14abf2ef',
    'win-x64':
        'd32fac0b088b92c35df5c230fd5e8a71f3b68c5196c5c53dd349cbcb989e1847',
  },
};

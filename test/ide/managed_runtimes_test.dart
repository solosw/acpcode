import 'dart:async';
import 'dart:io';

import 'package:bao_remote/lsp_install.dart';
import 'package:baocode/ide/lsp/install/mason_registry.dart'
    show loadMasonRegistry;
import 'package:baocode/ide/managed_runtimes.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Flutter's test binding substitutes HTTP 400. Only opt-in smoke tests use this.
class _LiveNetwork extends HttpOverrides {}

class _Download implements Downloader {
  final requests = <Uri>[];
  final started = Completer<void>();
  final finish = Completer<void>();

  @override
  Future<void> download(
    Uri url,
    String destination, {
    void Function(int received, int? total)? onProgress,
  }) async {
    requests.add(url);
    await File(destination).writeAsString('corrupt archive');
    if (!started.isCompleted) started.complete();
    await finish.future;
  }
}

Future<void> _executable(String bin, String tool) async {
  final ext = !Platform.isWindows
      ? ''
      : tool == 'npm'
      ? '.cmd'
      : '.exe';
  final file = await File(p.join(bin, '$tool$ext')).create(recursive: true);
  if (!Platform.isWindows) {
    await makeExecutable(
      [file.path],
      runner: const ProcessCommandRunner(),
      windows: false,
    );
  }
}

Future<void> _jdk(String home, String version) async {
  for (final tool in ['java', 'javac']) {
    await _executable(p.join(home, 'bin'), tool);
  }
  await File(p.join(home, 'release')).writeAsString('JAVA_VERSION="$version"');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late String root;
  late String userBin;
  late _Download network;
  late Map<String, String> env;
  ManagedRuntimes runtimes() =>
      ManagedRuntimes(root: root, env: env, downloader: network);

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('managed runtimes ');
    root = p.join(temp.path, 'cache');
    userBin = p.join(temp.path, 'user bin');
    env = {'PATH': userBin, 'HOME': temp.path};
    network = _Download();
  });
  tearDown(() => temp.delete(recursive: true));

  test('empty cache and existing tools leave PATH and disk alone', () async {
    network.finish.complete();
    expect(await runtimes().environment(), env);
    const tools = {'node', 'npm', 'python3', 'go'};
    for (final tool in tools) {
      await _executable(userBin, tool);
    }
    final result = await runtimes().ensure(tools);
    expect(result, env);
    expect(result, isNot(same(env)));
    expect(network.requests, isEmpty);
    expect(await Directory(root).exists(), isFalse);
  });

  test('only exposes a complete cache, after existing tools', () async {
    network.finish.complete();
    final platform = MasonServerProvider.currentPlatform();
    final node = p.join(root, 'node-v24.24.0-${platform.os}-${platform.arch}');
    final bin = Platform.isWindows ? node : p.join(node, 'bin');
    await _executable(bin, 'node');
    expect(await runtimes().environment(), env);
    await _executable(userBin, 'node');
    expect(await runtimes().ensure({'node'}), env);
    await _executable(bin, 'npm');
    final expected = {
      ...env,
      'PATH': [userBin, bin].join(Platform.isWindows ? ';' : ':'),
    };
    expect(await runtimes().environment(), expected);
    expect(await runtimes().ensure({'npm'}), expected);
    expect(p.dirname((await runtimes().which('node', expected))!), userBin);
    expect(p.dirname((await runtimes().which('npm', expected))!), bin);
    expect(env['PATH'], userBin);
    await _executable(userBin, 'npm');
    expect(await runtimes().environment(), env);
    expect(network.requests, isEmpty);
  });

  test('node and npm share a download, reject bad SHA-256 and retry', () async {
    final mismatch = throwsA(
      isA<LspInstallException>().having(
        (error) => error.message,
        'message',
        contains('SHA-256'),
      ),
    );
    final first = expectLater(runtimes().ensure({'node'}), mismatch);
    await network.started.future;
    final second = expectLater(runtimes().ensure({'npm'}), mismatch);
    expect(await runtimes().environment(), env);
    network.finish.complete();
    await Future.wait([first, second]);
    expect(network.requests.map((uri) => uri.host), [
      'mirrors.tuna.tsinghua.edu.cn',
      'nodejs.org',
    ]);
    expect(await Directory(root).list().toList(), isEmpty);
    await expectLater(runtimes().ensure({'npm'}), mismatch);
    expect(network.requests, hasLength(4));
    expect(await Directory(root).list().toList(), isEmpty);
  });

  test('local JDT LS install uses only the pinned Eclipse milestone', () async {
    final registry = await loadMasonRegistry();
    for (final os in ['darwin', 'linux', 'win']) {
      final plan = MasonInstallPlan.of(
        registry['jdtls']!,
        MasonPlatform(os, 'x64'),
      );
      expect(plan.runtimes, ['java']);
      expect(plan.downloads.single.path, 'jdtls.tar.gz');
      expect(
        plan.downloads.single.url.toString(),
        'https://download.eclipse.org/jdtls/milestones/1.61.0/jdt-language-server-1.61.0-202609031315.tar.gz',
      );
    }
  });

  test('an explicit JAVA_HOME takes precedence even when invalid', () async {
    network.finish.complete();
    env['JAVA_HOME'] = p.join(temp.path, 'configured');
    expect(await runtimes().ensure({'java'}), env);
    expect(await runtimes().environment(), env);
    expect(network.requests, isEmpty);
  });

  test('finds a JDK 21+ after an old JDK without executing either', () async {
    network.finish.complete();
    final old = p.join(temp.path, 'jdk17');
    final home = p.join(temp.path, 'jdk25');
    await _jdk(old, '17.0.10');
    await _jdk(home, '25');
    env['PATH'] = [
      p.join(old, 'bin'),
      p.join(home, 'bin'),
    ].join(Platform.isWindows ? ';' : ':');
    final result = await runtimes().ensure({'java'});
    final resolved = await Directory(home).resolveSymbolicLinks();
    expect(result['JAVA_HOME'], resolved);
    expect(
      p.dirname((await runtimes().which('java', result))!),
      p.join(resolved, 'bin'),
    );
    expect(network.requests, isEmpty);
    expect(await Directory(root).exists(), isFalse);
  });

  test('Homebrew JDK wins over the macOS launcher stub', () async {
    network.finish.complete();
    env['PATH'] = '/usr/bin';
    env['HOMEBREW_PREFIX'] = temp.path;
    final home = p.join(
      temp.path,
      'opt/openjdk@21/libexec/openjdk.jdk/Contents/Home',
    );
    await _jdk(home, '21.0.12');
    final installed = await runtimes().ensure({'java'});
    expect(installed['JAVA_HOME'], home);
    expect(installed['PATH'], '$home/bin:/usr/bin');
    expect(await runtimes().environment(), installed);
    expect(network.requests, isEmpty);
  }, skip: !Platform.isMacOS);

  for (final (tool, version) in [
    ('node', 'v24.24.0'),
    ('python3', '3.13.18'),
    ('go', 'go1.27.5'),
    ('java', '21.0.13.1'),
  ]) {
    test(
      '$tool uses its pinned archive and reuses a populated cache',
      () async {
        network.finish.complete();
        env.remove('PATH');
        await expectLater(
          runtimes().ensure({tool}),
          throwsA(
            isA<LspInstallException>().having(
              (error) => error.message,
              'message',
              contains('SHA-256'),
            ),
          ),
        );
        expect(network.requests, hasLength(2));
        final [mirror, uri] = network.requests;
        expect(mirror.scheme, 'https');
        expect(mirror.pathSegments.last, uri.pathSegments.last);
        expect(mirror.host, switch (tool) {
          'node' || 'java' => 'mirrors.tuna.tsinghua.edu.cn',
          'python3' => 'mirrors.ustc.edu.cn',
          _ => 'golang.google.cn',
        });
        expect(uri.scheme, 'https');
        expect(uri.host, switch (tool) {
          'node' => 'nodejs.org',
          'python3' || 'java' => 'github.com',
          _ => 'go.dev',
        });
        final name = uri.pathSegments.last.replaceFirst(
          RegExp(r'\.(tar\.gz|zip)$'),
          '',
        );
        expect(name, contains(version));
        final dir = p.join(root, name);
        if (tool == 'java') {
          expect(uri.pathSegments, contains('jdk-21.0.13.1+2'));
          final home = Platform.isMacOS ? p.join(dir, 'Contents', 'Home') : dir;
          await _jdk(home, '17.0.10');
          expect(await runtimes().environment(), env);
          await _jdk(home, version);
          final expected = {
            ...env,
            'JAVA_HOME': home,
            'PATH': p.join(home, 'bin'),
          };
          expect(await runtimes().environment(), expected);
          expect(await runtimes().ensure({tool}), expected);
          expect(network.requests, hasLength(2));
          return;
        }
        final bin = Platform.isWindows && tool != 'go'
            ? dir
            : p.join(dir, 'bin');
        await _executable(bin, tool);
        if (tool == 'node') await _executable(bin, 'npm');
        final expected = {...env, 'PATH': bin};
        expect(await runtimes().environment(), expected);
        expect(await runtimes().ensure({tool}), expected);
        expect(network.requests, hasLength(2));
      },
    );

    test(
      'real $tool archive installs and runs in isolation',
      () async {
        env = {
          'HOME': temp.path,
          'PATH': '',
          'USERPROFILE': temp.path,
          'npm_config_cache': p.join(temp.path, 'npm-cache'),
        };
        final installed = await ManagedRuntimes(
          root: root,
          env: env,
          downloader: HttpDownloader(
            client: () => _LiveNetwork().createHttpClient(null),
          ),
        ).ensure({tool});
        final bin = installed['PATH']!;
        expect(p.isWithin(root, bin), isTrue);
        final command = p.join(bin, Platform.isWindows ? '$tool.exe' : tool);
        final result = await Process.run(
          command,
          [tool == 'go' ? 'version' : '--version'],
          environment: installed,
          includeParentEnvironment: false,
          workingDirectory: temp.path,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
        expect(result.stdout, contains(version));
        if (tool == 'node') {
          final npm = await Process.run(
            p.join(bin, Platform.isWindows ? 'npm.cmd' : 'npm'),
            ['--version'],
            environment: installed,
            includeParentEnvironment: false,
            runInShell: Platform.isWindows,
            workingDirectory: temp.path,
          );
          expect(npm.exitCode, 0, reason: npm.stderr.toString());
          expect(npm.stdout, matches(r'^\d+\.\d+\.\d+'));
        }
        network.finish.complete();
        expect(await runtimes().environment(), installed);
        expect(await runtimes().ensure({tool}), installed);
        expect(network.requests, isEmpty);
        expect(await Directory(root).list().length, 1);
      },
      skip: Platform.environment['BAOCODE_RUNTIME_SMOKE'] != '1',
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}

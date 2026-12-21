import 'dart:io';

import 'package:bao_remote/lsp_install.dart';
import 'package:baocode/ide/debug_tools.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Network extends HttpOverrides {}

class _CorruptDownload implements Downloader {
  int requests = 0;
  @override
  Future<void> download(
    Uri url,
    String destination, {
    void Function(int, int?)? onProgress,
  }) async {
    requests++;
    await File(destination).writeAsString('broken');
  }
}

class _Go implements CommandRunner {
  int calls = 0;
  @override
  Future<CommandResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    calls++;
    expect(executable, 'go');
    expect(arguments, ['install', 'github.com/go-delve/delve/cmd/dlv@v1.27.2']);
    expect(environment!['GOBIN'], workingDirectory);
    expect(environment['GOWORK'], 'off');
    expect(environment['GOFLAGS'], isEmpty);
    await File(
      p.join(workingDirectory!, Platform.isWindows ? 'dlv.exe' : 'dlv'),
    ).writeAsString('adapter');
    return const CommandResult(0);
  }
}

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('fast ide adapters ');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'corrupt js-debug archives are rejected before unpacking, and retried',
    () async {
      final downloader = _CorruptDownload();
      final tools = DebugTools(root.path, (_) {}, downloader: downloader);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          tools.jsDebug(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('Checksum mismatch'),
            ),
          ),
        );
        expect(await root.list().toList(), isEmpty);
      }
      expect(downloader.requests, 2);
    },
  );

  test(
    'two workspaces share one private Delve install and reuse the cache',
    () async {
      final runner = _Go();
      final messages = <String>[];
      Future<String> install() => DebugTools(
        root.path,
        messages.add,
        runner: runner,
      ).delve('go', const {'GOBIN': 'outside', 'GOFLAGS': '-mod=vendor'});
      final files = await Future.wait([install(), install()]);
      expect(files.first, files.last);
      expect(p.isWithin(root.path, files.first), isTrue);
      expect(await File(files.first).readAsString(), 'adapter');
      expect(await install(), files.first);
      expect(messages, hasLength(1));
      expect(runner.calls, 1);
    },
  );

  test(
    'Java debug rejects an unverified VSIX and reuses the absolute cached JAR',
    () async {
      final downloader = _CorruptDownload();
      final tools = DebugTools(
        p.relative(root.path),
        (_) {},
        downloader: downloader,
      );
      final jar = File(tools.javaDebugPath);
      expect(p.isAbsolute(jar.path), isTrue);
      expect(p.isWithin(root.path, jar.path), isTrue);
      expect(await root.list().toList(), isEmpty);
      await expectLater(
        tools.javaDebug(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Checksum mismatch'),
          ),
        ),
      );
      expect(await root.list().toList(), isEmpty);
      await jar.create(recursive: true);
      expect(await tools.javaDebug(), jar.path);
      expect(downloader.requests, 1);
    },
  );

  final skipReal =
      Platform.environment['BAOCODE_TEST_MANAGED_DEBUG'] == null ||
      Platform.isWindows;
  DebugTools realTools() => DebugTools(
    root.path,
    (_) {},
    downloader: HttpDownloader(client: () => _Network().createHttpClient(null)),
  );
  const timeout = Timeout(Duration(minutes: 4));
  test(
    'real private Java debug install',
    () async {
      final tools = realTools();
      final jar = File(await tools.javaDebug());
      expect(jar.path, tools.javaDebugPath);
      expect(await jar.parent.list().map((e) => e.path).toList(), [jar.path]);
      final unpacked = await Directory(p.join(root.path, 'bundle')).create();
      await extractZip(await jar.readAsBytes(), unpacked.path);
      final manifest = await File(
        p.join(unpacked.path, 'META-INF', 'MANIFEST.MF'),
      ).readAsString();
      expect(
        manifest,
        contains('Bundle-SymbolicName: com.microsoft.java.debug.plugin'),
      );
    },
    skip: skipReal,
    timeout: timeout,
  );
  test(
    'real private js-debug install',
    () async {
      final js = await realTools().jsDebug();
      expect(await File(js).length(), greaterThan(0));
    },
    skip: skipReal,
    timeout: timeout,
  );
  test(
    'real private Delve install',
    () async {
      final go = await realTools().delve('go', Platform.environment);
      final version = await Process.run(go, ['version']);
      expect(version.stdout, contains('1.27.2'));
    },
    skip: skipReal,
    timeout: timeout,
  );
  test(
    'real private debugpy install',
    () async {
      final tools = realTools();
      final venv = p.join(root.path, 'venv');
      final python = p.join(venv, 'bin', 'python');
      final setup = await Process.run('python3', [
        '-m',
        'venv',
        '--without-pip',
        venv,
      ]);
      expect(setup.exitCode, 0, reason: setup.stderr.toString());
      final env = Platform.environment;
      final adapter = await tools.debugpy(python, root.path, env);
      expect(adapter, isNotNull);
      expect(await tools.debugpy(python, root.path, env), adapter);
      final check = await Process.run(python, [adapter!, '--help']);
      expect(check.exitCode, 0, reason: check.stderr.toString());
      final unchanged = await Process.run(python, [
        '-c',
        'import importlib.util; assert importlib.util.find_spec("debugpy") is None',
      ]);
      expect(unchanged.exitCode, 0);
    },
    skip: skipReal,
    timeout: timeout,
  );
}

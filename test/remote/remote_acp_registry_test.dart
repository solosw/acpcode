@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bao_remote/client.dart';
import 'package:baocode/kernel/acp/acp_agent.dart';
import 'package:baocode/kernel/acp_registry.dart';
import 'package:baocode/network/network_proxy_io.dart';
import 'package:baocode/network/proxy_settings.dart';
import 'package:baocode/remote/remote_acp_registry.dart';
import 'package:baocode/remote/ssh_host.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'remote_harness.dart';

class _Process implements RemoteProcess {
  _Process(this.code);
  final int code;
  @override
  int get pid => 1;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => Stream.value('secret-output'.codeUnits);
  @override
  Future<int> get exitCode async => code;
  @override
  String? get exitReason => null;
  @override
  void write(List<int> bytes) {}
  @override
  Future<void> closeStdin() async {}
  @override
  void kill({bool force = false}) {}
}

class _Client extends RemoteClient {
  _Client(RemoteClient original) : super(original.peer) {
    hello = original.hello;
  }
  final calls =
      <({String command, List<String> args, Map<String, String>? env})>[];
  bool failInstall = false;
  bool failForward = false;
  bool missingRuntime = false;
  @override
  Future<RemoteProcess> start(
    String executable,
    List<String> arguments, {
    String? cwd,
    Map<String, String>? environment,
    bool login = true,
    String? role,
    String? serverId,
  }) async {
    calls.add((command: executable, args: arguments, env: environment));
    if (missingRuntime) throw StateError('Runtime missing');
    return _Process(failInstall && arguments.first != '--version' ? 1 : 0);
  }

  @override
  Future<RemoteForward> forward(
    int localPort, {
    String localHost = '127.0.0.1',
    int? remotePort,
  }) {
    if (failForward) throw StateError('Forwarding unavailable');
    return super.forward(
      localPort,
      localHost: localHost,
      remotePort: remotePort,
    );
  }
}

class _UploadClient extends RemoteClient {
  _UploadClient(RemoteClient client) : super(client.peer) {
    hello = client.hello;
  }

  bool interrupt = false;

  @override
  Future<void> appendBytes(
    String root,
    String path,
    int offset,
    List<int> bytes,
  ) async {
    if (interrupt && offset > 0) throw StateError('Upload interrupted');
    await super.appendBytes(root, path, offset, bytes);
  }
}

class _Binary extends AcpRegistry {
  _Binary({this.testCache});
  final Directory? testCache;

  @override
  Directory get cacheDirectory => testCache ?? super.cacheDirectory;

  @override
  Future<Uint8List> downloadBinary(
    AcpInstallPlan plan, {
    void Function(int, int?)? onProgress,
  }) async => Uint8List.fromList([1, 2, 3]);

  final plans = <AcpInstallPlan>[];
  bool missingCommand = false;
  @override
  Future<List<String>> unpackBinary(
    AcpInstallPlan plan,
    Directory directory, {
    Uint8List? bytes,
  }) async {
    plans.add(plan);
    final file = File(
      p.join(directory.path, missingCommand ? 'other' : 'agent'),
    );
    await file.writeAsString('#!/bin/sh\necho remote-binary\n');
    return [file.path];
  }
}

const _entry = AcpRegistryEntry(
  id: 'example',
  name: 'Example',
  description: 'ACP',
  version: '1',
  distribution: {
    'npx': {
      'package': '@example/agent@1.2.3',
      'args': ['--acp'],
    },
  },
);

void main() {
  late RemoteHarness harness;
  late NetworkProxy previous;
  setUp(() async {
    harness = await RemoteHarness.start();
    previous = NetworkProxy.instance;
    NetworkProxy.instance = NetworkProxy(
      system: () async => const ProxyRoute.direct(),
      environment: () async => {},
    );
  });
  tearDown(() async {
    NetworkProxy.instance = previous;
    await harness.close();
  });

  test('npm prepares remotely with temporary proxy, returned launch has no proxy token', () async {
    final client = _Client(harness.client);
    final registry = RemoteAcpRegistry(client);
    final config = await registry.install(_entry);
    expect(client.calls.map((c) => c.command), ['npm', 'node', 'npx', 'npm']);
    final call = client.calls.last;
    expect(call.args, [
      'exec',
      '--yes',
      '--package',
      '@example/agent@1.2.3',
      '--',
      'node',
      '-e',
      'process.exit(0)',
    ]);
    final proxy = Uri.parse(call.env!['HTTPS_PROXY']!);
    expect(proxy.userInfo, startsWith('baocode:'));
    expect(call.env!['ALL_PROXY'], isEmpty);
    expect(call.env!['npm_config_proxy'], proxy.toString());
    expect(config.command, 'npx');
    expect(config.arguments, ['-y', '@example/agent@1.2.3', '--acp']);
    expect(config.environment, isEmpty);
    await expectLater(
      Socket.connect('127.0.0.1', proxy.port),
      throwsA(isA<SocketException>()),
    );
  });

  test('server network mode does not forward or inject local proxy', () async {
    final client = _Client(harness.client)..failForward = true;
    await RemoteAcpRegistry(client, useNetworkSettings: false).install(_entry);
    expect(client.calls.every((c) => c.env == null), isTrue);
    expect(harness.sent.join(), isNot(contains('tcp/listen')));
  });

  test(
    'installation failure cleans tunnel and does not expose script output',
    () async {
      final client = _Client(harness.client)..failInstall = true;
      await expectLater(
        RemoteAcpRegistry(client).install(_entry),
        throwsA(
          isA<StateError>().having(
            (e) => e.toString(),
            'diagnostic',
            isNot(contains('secret-output')),
          ),
        ),
      );
      final proxy = Uri.parse(client.calls.last.env!['HTTPS_PROXY']!);
      await expectLater(
        Socket.connect('127.0.0.1', proxy.port),
        throwsA(isA<SocketException>()),
      );
    },
  );

  test(
    'unavailable tunnel or runtime never proceeds with installation',
    () async {
      final client = _Client(harness.client)..failForward = true;
      await expectLater(
        RemoteAcpRegistry(client).install(_entry),
        throwsStateError,
      );
      expect(client.calls, hasLength(3));
      client.calls.clear();
      client.missingRuntime = true;
      await expectLater(
        RemoteAcpRegistry(client).install(_entry),
        throwsStateError,
      );
      expect(client.calls, hasLength(1));
    },
  );

  test('selects Windows and musl builds using the server hello', () {
    final client = _Client(harness.client);
    final hello = client.hello!.toJson();
    final registry = RemoteAcpRegistry(client);
    const entry = AcpRegistryEntry(
      id: 'platforms',
      name: 'Platforms',
      description: '',
      version: '1',
      distribution: {
        'binary': {
          'windows-aarch64': {
            'archive': 'https://example.com/windows.zip',
            'cmd': './agent.exe',
          },
          'linux-x86_64-musl': {
            'archive': 'https://example.com/musl.tgz',
            'cmd': './agent',
          },
          'linux-x86_64': {
            'archive': 'https://example.com/gnu.tgz',
            'cmd': './agent',
          },
        },
      },
    );
    for (final pair in const [
      (RemotePlatform('win', 'arm64'), 'windows-aarch64'),
      (RemotePlatform('linux', 'x64', libc: 'musl'), 'linux-x86_64-musl'),
      (RemotePlatform('linux', 'x64', libc: 'gnu'), 'linux-x86_64'),
    ]) {
      client.hello = RemoteHello.fromJson({
        ...hello,
        'platform': pair.$1.toJson(),
      });
      expect(registry.launchPlan(entry)?.platform, pair.$2);
    }
  });

  test(
    'SSH connection deploys the matching cached build and launch reuses it',
    () async {
      final cache = await Directory.systemTemp.createTemp(
        'acp-package-cache-test-',
      );
      addTearDown(() => cache.delete(recursive: true));
      final local = _Binary(testCache: cache);
      final connector = MemoryConnector(harness.dataDir.path);
      final hosts = SshHosts(connect: connector.call);
      addTearDown(hosts.closeAll);
      final target = RemoteAcpRegistry(harness.client).platform;
      final entry = AcpRegistryEntry(
        id: 'synced-agent',
        name: 'Synced',
        description: '',
        version: '1',
        distribution: {
          'binary': {
            target: {
              'archive': 'https://example.com/remote.tgz',
              'cmd': 'agent',
            },
            'windows-x86_64': {
              'archive': 'https://example.com/other.zip',
              'cmd': './agent.exe',
            },
          },
        },
      );
      final config = await local.cache(entry);
      final host = hosts['dev'];
      final updates = <int>[];
      host.addListener(() {
        updates.addAll(host.acpUploads.map((upload) => upload.percent));
      });
      final synced = Completer<void>();
      hosts.onConnect = (name, client) {
        final registry = RemoteAcpRegistry(client, local: local, host: host);
        synced.complete(
          registry.sync([config], name, onError: (error) => fail('$error')),
        );
      };
      final client = await host.ready;
      final registry = RemoteAcpRegistry(client, local: local, host: host);
      final running = await registry.resolve(entry);
      await synced.future;
      expect(local.plans.map((plan) => plan.platform), [target]);
      expect(updates, [0, 100]);
      expect(host.acpUploads, isEmpty);
      expect(
        await File(running.command).readAsString(),
        contains('remote-binary'),
      );
      expect(p.isAbsolute(running.command), isTrue);
      final project = await Directory(p.join(harness.dataDir.path, 'project'))
          .create();
      final result = await client.run(
        running.command,
        running.arguments,
        cwd: project.path,
      );
      expect(result.exitCode, 0);
      expect(result.stdout.trim(), 'remote-binary');
      updates.clear();
      expect((await registry.resolve(entry)).command, running.command);
      expect(updates, isEmpty);
      expect(local.plans, hasLength(1));
      await File(running.command).delete();
      final repaired = await registry.resolve(entry);
      expect(repaired.command, isNot(running.command));
      expect(await File(repaired.command).exists(), isTrue);
      expect((await registry.resolve(entry)).command, repaired.command);
      expect(local.plans, hasLength(2));
    },
  );

  test(
    'runner sync reports only uploaded bytes and launches offline',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'acp-runner-cache-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final local = _Binary(testCache: directory);
      final hosts = SshHosts(
        connect: MemoryConnector(harness.dataDir.path).call,
      );
      addTearDown(hosts.closeAll);
      final host = hosts['dev'];
      final client = _UploadClient(await host.ready);
      final registry = RemoteAcpRegistry(client, local: local, host: host);
      final uploads = <AcpUploadProgress?>[];
      host.addListener(() => uploads.add(host.acpUploads.singleOrNull));
      const chunk = 1 << 20;

      Future<String> syncVersion(
        String version, {
        bool interrupt = false,
      }) async {
        final entry = AcpRegistryEntry(
          id: _entry.id,
          name: _entry.name,
          description: _entry.description,
          version: version,
          distribution: _entry.distribution,
        );
        final plan = entry.runnerPlan!;
        final cache = local.cachedRunner(plan);
        await cache.create(recursive: true);
        await Directory(p.join(cache.path, '_cacache')).create();
        final payload = Uint8List(2 * chunk + 5)..[0] = int.parse(version);
        await File(p.join(cache.path, '_cacache', 'payload'))
            .writeAsBytes(payload);
        await File(p.join(cache.path, AcpRegistry.runnerReady)).create();
        await File(p.join(cache.path, 'native-only')).writeAsString('excluded');
        if (interrupt) {
          client.interrupt = true;
          await expectLater(
            registry.resolve(entry),
            throwsA(
              isA<StateError>().having(
                (error) => error.message,
                'message',
                'Upload interrupted',
              ),
            ),
          );
          client.interrupt = false;
          expect(uploads.map((upload) => upload?.sent), [0, chunk, null]);
          expect(host.acpUploads, isEmpty);
          uploads.clear();
        }
        await registry.sync(
          [
            AcpAgentConfig(
              id: entry.id,
              label: entry.name,
              command: '',
              registry: entry,
            ),
          ],
          'dev',
          onError: (error) => fail('$error'),
        );
        expect(uploads.map((upload) => upload?.sent), [
          0,
          chunk,
          2 * chunk,
          payload.length,
          null,
        ]);
        expect(
          uploads.whereType<AcpUploadProgress>().map((upload) => upload.size),
          everyElement(payload.length),
        );
        expect(
          uploads.whereType<AcpUploadProgress>().map((upload) => upload.agent),
          everyElement(entry.name),
        );
        expect(host.acpUploads, isEmpty);
        uploads.clear();
        await cache.delete(recursive: true);
        final result = await registry.resolve(entry);
        expect(uploads, isEmpty);
        expect(result.command, 'npx');
        expect(result.arguments.first, '--offline');
        final destination =
            result.arguments[result.arguments.indexOf('--cache') + 1];
        expect(
          await File(p.join(destination, '_cacache', 'payload')).readAsBytes(),
          payload,
        );
        expect(
          await File(p.join(destination, 'native-only')).exists(),
          isFalse,
        );
        return destination;
      }

      final first = await syncVersion('1', interrupt: true);
      final second = await syncVersion('2');
      expect(first, isNot(second));
      expect(await Directory(first).exists(), isTrue);
    },
  );

  test(
    'binary chooses remote architecture, uploads privately, never launches it',
    () async {
      final local = _Binary();
      final registry = RemoteAcpRegistry(harness.client, local: local);
      final entry = AcpRegistryEntry(
        id: 'binary',
        name: 'Binary',
        description: '',
        version: '1',
        distribution: {
          'binary': {
            registry.platform: {
              'archive': 'https://example.com/agent.tgz',
              'cmd': './agent',
            },
          },
        },
      );
      final config = await registry.install(entry);
      expect(local.plans.single.source, 'https://example.com/agent.tgz');
      expect(
        p.isWithin(
          p.join(harness.dataDir.path, 'acp-agents', 'binary'),
          config.command,
        ),
        isTrue,
      );
      expect(
        await File(config.command).readAsString(),
        contains('remote-binary'),
      );
      expect((await File(config.command).stat()).mode & 0x1ff, 0x1c0); // 0700
      expect(
        harness.sent.join(),
        isNot(contains('"executable":"${config.command}"')),
      );
      expect(config.command, isNot(contains('baocode-acp-upload-')));
      local.missingCommand = true;
      final before = Directory(p.dirname(p.dirname(config.command)))
          .listSync()
          .length;
      await expectLater(
        registry.install(entry),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        Directory(p.dirname(p.dirname(config.command))).listSync(),
        hasLength(before),
      );
    },
  );
}

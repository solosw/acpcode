@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/client.dart';
import 'package:bao_remote/local.dart' show ClaudeEnvironment;
import 'package:baocode/kernel/acp/acp_agent.dart';
import 'package:baocode/kernel/acp_agents.dart';
import 'package:baocode/kernel/acp_registry.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/plugins/kernel_plugin_manager.dart';
import 'package:baocode/kernel/plugins/kernel_plugin_manager_io.dart';
import 'package:baocode/kernel/plugins/plugin_claude_transport.dart';
import 'package:baocode/kernel/plugins/plugin_runtime_assets.dart';
import 'package:baocode/kernel/plugins/plugin_runtime_assets_io.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/remote/remote_claude.dart';
import 'package:baocode/remote/remote_location.dart';
import 'package:baocode/remote/remote_plugin_host.dart';
import 'package:baocode/remote/remote_skills.dart';
import 'package:baocode/remote/ssh_host.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'remote_harness.dart';

void main() {
  final bun = Platform.environment['BAOCODE_BUN_PATH'];
  const plugin = KernelPluginManager.genericAcpId;
  late Directory temp;
  late UserSettings settings;
  late AcpAgents agents;
  late IoKernelPluginManager manager;
  late IoPluginRuntimeAssets assets;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('acp-ssh-');
    settings = UserSettings(p.join(temp.path, 'settings.json'));
    agents = AcpAgents(settings);
    final kernelsDir = p.join(temp.path, 'kernels');
    assets = IoPluginRuntimeAssets(
      kernelsDir: kernelsDir,
      environment: {
        PluginRuntimeAssets.envOverrideKey: p.absolute('assets/kernel_host'),
      },
    );
    manager = IoKernelPluginManager(
      secrets: MemorySecretStore(),
      kernelsDir: kernelsDir,
      dataDir: p.join(temp.path, 'data'),
      logsDir: p.join(temp.path, 'logs'),
      acpAgents: agents,
      runtimeAssets: assets,
      environment: () async => {'HOME': temp.path},
    );
    await manager.initialize();
  });

  tearDown(() async {
    await manager.disposeAll();
    manager.dispose();
    agents.dispose();
    settings.dispose();
    temp.deleteSync(recursive: true);
  });

  test(
    'legacy desktop commands and variables are not SSH configurations',
    () async {
      const local = AcpAgentConfig(
        id: 'legacy',
        label: 'Legacy',
        command: 'local-command',
        environment: {'TEST_SCOPE': 'desktop-only'},
      );
      await agents.save([local]);
      expect(manager.genericAcpAgentId, 'legacy');
      expect(manager.genericAcpAgentsForHost('dev'), isEmpty);
      expect(
        () => manager.genericAcpConfigForHost(local, 'dev'),
        throwsStateError,
      );
    },
  );

  test('remote registry resolution does not inherit desktop overrides', () {
    const agent = AcpAgentConfig(
      id: 'registry',
      label: 'Registry',
      command: '/desktop/command',
      arguments: ['--desktop-only'],
      environment: {'TEST_SCOPE': 'desktop-only'},
      skillsDirectory: '/desktop/skills',
      rulesDirectory: '/desktop/rules',
      registry: AcpRegistryEntry(
        id: 'registry',
        name: 'Registry',
        description: '',
        version: '1.0.0',
        distribution: {},
      ),
    );
    final remote = manager.genericAcpConfigForHost(agent, 'dev');
    expect(remote.registry, same(agent.registry));
    expect(remote.command, isEmpty);
    expect(remote.arguments, isEmpty);
    expect(remote.environment, isEmpty);
    expect(remote.skillsDirectory, isEmpty);
    expect(remote.rulesDirectory, isEmpty);
  });

  test('only configured Agents participate in each host default', () async {
    await agents.save(const [
      AcpAgentConfig(
        id: 'local',
        label: 'Local',
        command: 'local',
        hostScoped: true,
      ),
      AcpAgentConfig(
        id: 'remote',
        label: 'Remote',
        command: '',
        hostConfigurations: {
          'dev': AcpAgentConfig(id: 'nested', label: 'Dev', command: 'acp'),
        },
      ),
    ]);
    expect(manager.genericAcpAgentId, 'local');
    expect(manager.genericAcpAgentIdForHost('dev'), 'remote');
    expect(manager.genericAcpAgentsForHost('other'), isEmpty);
    expect(manager.genericAcpAgentIdForHost('other'), isNull);
    await manager.install(const BundledPluginSource(plugin));
    await manager.updateConfig(plugin, {'agentId': 'local'});
    expect(manager.genericAcpAgentIdForHost('dev'), 'remote');
    expect(manager.genericAcpAgentIdForHost('other'), isNull);
  });

  test(
    'Generic ACP runs on the SSH server and resumes in the remote workspace',
    () async {
      final previousManager = KernelPluginManager.current;
      final previousSkills = RemoteSkillsSetting.current;
      final home = Directory(p.join(temp.path, 'home'))..createSync();
      final project = Directory(p.join(home.path, 'remote project'))
        ..createSync();
      final cwd = project.resolveSymbolicLinksSync();
      File(p.join(cwd, 'input.txt')).writeAsStringSync('remote file');
      final script = File(p.join(home.path, 'agent.js'))
        ..writeAsStringSync(_agent);
      ClaudeEnvironment.use({
        'HOME': home.path,
        'BAOCODE_BUN_PATH': bun!,
        'PATH': '/usr/bin:/bin',
      });
      RemoteSkillsSetting.current = () => false;
      final server = await RemoteHarness.start();
      final hosts = SshHosts(
        connect: (target, {onProgress}) async {
          expect(target.text, 'dev');
          return SshConnection.over(target, server.client);
        },
      );
      final bridge = RemotePluginHost(
        hosts: hosts,
        manager: () => manager,
        runtimeAssets: assets,
        dataDir: p.join(temp.path, 'desktop'),
        proxyEnvironment: (_) async => {},
      );
      manager.remoteBridge = bridge;
      KernelPluginManager.current = manager;
      addTearDown(() async {
        KernelPluginManager.current = previousManager;
        RemoteSkillsSetting.current = previousSkills;
        ClaudeEnvironment.use(null);
        await manager.disposeAll();
        await bridge.dispose();
        await hosts.closeAll();
        await server.close();
      });
      expect((await server.client.pluginStatus())['runtimeReady'], isTrue);
      await agents.save([
        AcpAgentConfig(
          id: 'agent',
          label: 'Agent',
          command: 'invalid-local-command',
          hostConfigurations: {
            'dev': AcpAgentConfig(
              id: 'agent',
              label: 'Agent',
              command: bun,
              arguments: [script.path, 'ssh arg'],
              environment: const {'ACP_TEST_HOST': 'dev'},
            ),
          },
        ),
      ]);
      await manager.install(const BundledPluginSource(plugin));
      await manager.updateConfig(plugin, {
        'command': 'old-desktop-command',
        'environment': '{"TEST_SCOPE":"desktop-only"}',
      });
      final location = RemoteLocation.of('dev', cwd);
      await expectLater(
        bridge.startTransport('other', plugin, ClaudeLaunch(cwd: location)),
        throwsA(isA<ClaudeUnavailable>()),
      );
      for (final resume in [false, true]) {
        final transport = await startClaude(
          ClaudeLaunch(
            cwd: location,
            pluginId: plugin,
            model: resume ? genericAcpModelId('agent', 'shared') : null,
            resume: 'ssh-acp-session',
            directories: [
              RemoteLocation.of('dev', home.path),
              'ssh://other/private',
            ],
          ),
        ) as PluginClaudeTransport;
        try {
          expect(transport.isRemote, isTrue);
          expect(transport.launch.cwd, cwd);
          expect(transport.launch.directories, [home.path]);
          final done = transport.messages.firstWhere(
            (message) => message['type'] == 'result',
          );
          transport.write({
            'type': 'user',
            'uuid': resume ? 'u2' : 'u1',
            'message': {
              'role': 'user',
              'content': [
                {'type': 'text', 'text': 'go'},
              ],
            },
          });
          final result = await done.timeout(const Duration(seconds: 20));
          expect(result['is_error'], isNot(true), reason: '$result');
          final output = jsonDecode(
            File(p.join(cwd, 'output.json')).readAsStringSync(),
          );
          expect(output, [
            resume ? 'session/load' : 'session/new',
            cwd,
            cwd,
            'remote file',
            'ssh arg',
            'dev',
          ]);
          expect(
            manager.cachedAcpModelsOf('agent', host: 'dev').single.id,
            'shared',
          );
          expect(manager.cachedAcpModelsOf('agent'), isEmpty);
        } finally {
          transport.close();
          await transport.exited;
        }
        final raw = await server.client.claudeReadRaw(cwd, 'ssh-acp-session');
        expect(raw?.text, contains('"agentId":"agent"'));
        await manager.updateConfig(plugin, {'args': '["desktop-arg"]'});
      }
      await manager.refreshPluginModels(plugin, cwd: location);
      expect(manager.modelLoadError(plugin, host: 'dev'), isNull);
      expect(
        manager.cachedAcpModelsOf('agent', host: 'dev').single.id,
        'shared',
      );
      expect(manager.cachedAcpModelsOf('agent'), isEmpty);
      final writes = server.sent
          .where((line) => line.contains(RemoteProtocol.pluginWrite))
          .join();
      expect(writes, contains('ssh arg'));
      expect(writes, isNot(contains('invalid-local-command')));
      expect(writes, isNot(contains('old-desktop-command')));
      expect(writes, isNot(contains('desktop-only')));
      expect(writes, isNot(contains('desktop-arg')));
      expect(
        server.sent.any((line) => line.contains(RemoteProtocol.pluginStart)),
        isTrue,
      );
    },
    skip: bun == null || !File(bun).existsSync()
        ? 'Set BAOCODE_BUN_PATH to exercise the bundled plugin.'
        : false,
  );
}

const _agent = r'''
import { createInterface } from 'node:readline';
const send = msg => console.log(JSON.stringify({ jsonrpc: '2.0', ...msg }));
let opened, cwd, prompt, file, terminal;
const request = (id, method, params) => send({id, method, params: { sessionId: 'remote', ...params }});
for await (const line of createInterface({input: process.stdin})) {
  const {id, method, params, result, error} = JSON.parse(line);
  if (error) throw Error(error.message);
  if (method === 'initialize') {
    if (!params.clientCapabilities.fs.writeTextFile || !params.clientCapabilities.terminal) throw Error('ACP tools disabled');
    send({id, result: {protocolVersion: 1, agentCapabilities: {loadSession: true}}});
  } else if (method === 'session/new' || method === 'session/load') {
    opened = method;
    cwd = params.cwd;
    send({id, result: {sessionId: 'remote', models: {currentModelId: 'shared', availableModels: [{modelId:'shared', name:'Remote'}]}}});
  } else if (method === 'session/prompt') {
    prompt = id;
    request('read', 'fs/read_text_file', {path:cwd + '/input.txt'});
  } else if (id === 'read') {
    file = result.content;
    request('run', 'terminal/create', {command: '/bin/pwd', args: []});
  } else if (id === 'run') {
    terminal = result.terminalId;
    request('wait', 'terminal/wait_for_exit', {terminalId: terminal});
  } else if (id === 'wait') {
    request('out', 'terminal/output', {terminalId: terminal});
  } else if (id === 'out') {
    request('write', 'fs/write_text_file', {path: cwd + '/output.json', content: JSON.stringify([opened, cwd, result.output.trim(), file, process.argv[2], process.env.ACP_TEST_HOST])});
  } else if (id === 'write') {
    send({method:'session/update', params: {sessionId:'remote', update:{sessionUpdate:'agent_message_chunk', content:{type:'text',text:'done'}}}});
    send({id:prompt, result:{stopReason:'end_turn'}});
  } else if (id != null) send({id, result:{}});
}
''';

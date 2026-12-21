// The debugger's host in the workbench: the `debug.*` settings and `launch`
// from settings.json, the active editor and its selection, and the editor
// the workbench is asked to show.

import 'dart:convert';
import 'dart:io';

import 'package:baocode/ide/file_service.dart';

import 'package:baocode/ide/ide_debug_host.dart';
import 'package:baocode/ide/ide_workspace.dart';
import 'package:baocode/ide/lsp/lsp_protocol.dart';
import 'package:baocode/ide/terminal/pty.dart';
import 'package:baocode/ide/terminal/terminal_instance.dart';
import 'package:baocode/ide/terminal/terminal_service.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'terminal/fake_pty.dart';
import 'terminal/fake_terminal.dart';

class _RemoteFiles extends Fake implements IdeHostFiles {
  @override
  Stream<void> watchDirectory(String directory) => const Stream.empty();
}

void main() {
  late Directory dir;
  late IdeWorkspace workspace;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('debug-host');
    File(p.join(dir.path, 'main.py')).writeAsStringSync('one\ntwo three\n');
    workspace = IdeWorkspace(dir.path);
  });
  tearDown(() {
    workspace.dispose();
    dir.deleteSync(recursive: true);
  });

  test('debug consent only covers the folders shown in the dialog', () async {
    final multi = IdeWorkspace(dir.path, roots: [dir.path], gitOf: (_) => null);
    addTearDown(multi.dispose);
    var prompts = 0;
    final host = IdeDebugHost(
      workspace: multi,
      confirmHost: (_) async => ++prompts == 1,
    );
    expect(await host.requestWorkspaceTrust('Run?'), isTrue);
    expect(await host.requestWorkspaceTrust('Run?'), isTrue);
    multi.roots = [dir.path, p.join(dir.path, 'second')];
    expect(await host.requestWorkspaceTrust('Run?'), isFalse);
    expect(prompts, 2);
  });

  Future<UserSettings> settings(String json) async {
    final path = p.join(dir.path, 'settings.json');
    File(path).writeAsStringSync(json);
    final settings = UserSettings(path, debounce: Duration.zero);
    addTearDown(settings.dispose);
    await settings.load();
    return settings;
  }

  test(
    'reads debug settings as dotted keys or an object, and launch',
    () async {
      final host = IdeDebugHost(
        workspace: workspace,
        settingsFile: await settings('''{
        // As VS Code writes them.
        "debug.openDebug": "neverOpen",
        "debug.console.maximumLines": 50,
        "launch": {"configurations": [{"name": "Run", "type": "python"}]}
      }'''),
      );
      expect(host.settings().openDebug, 'neverOpen');
      expect(host.settings().repl.maximumLines, 50);
      expect(host.configurationValue('debug'), {
        'openDebug': 'neverOpen',
        'console': {'maximumLines': 50},
      });
      expect(host.userLaunchConfiguration?['configurations'], hasLength(1));
    },
  );

  group('runInTerminal', () {
    late TerminalService terminals;
    late IdeDebugHost host;
    late List<FakePty> started;

    setUp(() {
      started = [];
      terminals = TerminalService(
        root: dir.path,
        backend: fakeTerminalBackend(started),
      );
      host = IdeDebugHost(workspace: workspace)
        ..createTerminal = (config) => terminals.create(config: config);
      addTearDown(host.dispose);
      addTearDown(terminals.dispose);
    });

    test(
      'passes argv literally, merges env and waits for the process id',
      () async {
        const args = [
          '/path with spaces/python',
          r'$(echo hello); $HOME',
          '',
          'a b',
        ];
        final pid = await host.runInTerminal({
          'kind': 'integrated',
          'title': 'Python',
          'args': args,
          'cwd': '/other folder',
          'env': {'HOME': null, 'TEST': 'a b'},
        }, 'session');
        final pty = started.single;
        expect(pid, pty.pid);
        expect(pty.launch!.executable, args.first);
        expect(pty.launch!.arguments, args.skip(1));
        expect(pty.launch!.workingDirectory, '/other folder');
        expect(pty.launch!.environment, {'PATH': '/usr/bin', 'TEST': 'a b'});
        expect(terminals.active!.title, 'Python');
        pty.exit(0);
        await pumpEventQueue();
        expect(terminals.active!.waitingForKey, isTrue);
      },
    );

    test('a failed launch is returned to the adapter', () async {
      final broken = TerminalService(
        root: dir.path,
        backend: TerminalBackend(
          launch: fakeTerminalLaunch,
          start: (_) async => throw const PtyException('executable missing'),
        ),
      );
      addTearDown(broken.dispose);
      host.createTerminal = (config) => broken.create(config: config);
      await expectLater(
        host.runInTerminal({
          'args': ['missing'],
        }, 'session'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('executable missing'),
          ),
        ),
      );
      expect(broken.instances, isEmpty);
    });

    test(
      'rejects malformed, shell and external requests before launch',
      () async {
        for (final request in [
          {'args': []},
          {
            'args': ['python', null],
          },
          {
            'args': ['python'],
            'env': {'A=B': 'value'},
          },
          {
            'args': ['python'],
            'cwd': 'path\x00with null',
          },
          {
            'args': ['python'],
            'kind': 'external',
          },
          {
            'args': ['python'],
            'argsCanBeInterpretedByShell': true,
          },
        ]) {
          await expectLater(
            host.runInTerminal(request, 'session'),
            throwsA(anyOf(isA<FormatException>(), isA<UnsupportedError>())),
          );
        }
        expect(terminals.instances, isEmpty);
      },
    );

    test(
      'cannot start local terminals for a remote or disposed host',
      () async {
        final remote = IdeWorkspace(dir.path, files: _RemoteFiles());
        addTearDown(remote.dispose);
        final other = IdeDebugHost(workspace: remote)
          ..createTerminal = host.createTerminal;
        addTearDown(other.dispose);
        host.dispose();
        for (final target in [
          other,
          host,
          IdeDebugHost(workspace: workspace),
        ]) {
          await expectLater(
            target.runInTerminal({
              'args': ['python'],
            }, 'session'),
            throwsStateError,
          );
        }
        expect(terminals.instances, isEmpty);
      },
    );

    test('native PTY preserves literal shell metacharacters', () async {
      final native = TerminalService(
        root: dir.path,
        backend: const TerminalBackend(start: spawnPty),
      );
      addTearDown(native.dispose);
      final output = StringBuffer();
      host.createTerminal = (config) {
        final terminal = native.create(config: config);
        terminal.output.listen((bytes) => output.write(utf8.decode(bytes)));
        return terminal;
      };
      const literal = r'hello $(echo expanded) $HOME';
      final pid = await host.runInTerminal({
        'args': ['/usr/bin/printf', '%s', literal],
        'cwd': '',
      }, 'session');
      expect(pid, greaterThan(0));
      final terminal = native.active!;
      expect(terminal.exitCode ?? await terminal.onProcessExit.first, 0);
      expect(output.toString(), literal);
    }, skip: Platform.isWindows || !File('/usr/bin/printf').existsSync());
  });

  test('without settings, the defaults', () {
    final host = IdeDebugHost(workspace: workspace);
    expect(host.settings().openDebug, 'openOnDebugBreak');
    expect(host.userLaunchConfiguration, isNull);
  });

  test('a folder\'s project is one workspace folder; a multi-folder '
      'workspace\'s are its folders', () {
    expect(
      IdeDebugHost(workspace: workspace).workspaceFolders
          .map((folder) => (folder.name, folder.index)),
      [(p.basename(dir.path), 0)],
    );
    final first = p.join(dir.path, 'first');
    final second = p.join(dir.path, 'second');
    final multi = IdeWorkspace(
      p.join(dir.path, 'workspace'),
      roots: [first, second],
      gitOf: (_) => null,
    );
    addTearDown(multi.dispose);
    expect(
      IdeDebugHost(workspace: multi).workspaceFolders
          .map((folder) => folder.uri.fsPath()),
      [first, second],
    );
    expect(
      IdeDebugHost(workspace: IdeWorkspace(dir.path, hasFolder: false))
          .workspaceFolders,
      isEmpty,
    );
  });

  test('the active editor with its selection', () async {
    ({int start, int end})? selection = (start: 4, end: 7);
    final host = IdeDebugHost(
      workspace: workspace,
      selectionHost: () => selection,
    );
    expect(host.activeEditor, isNull);

    await workspace.open(p.join(dir.path, 'main.py'));
    var editor = host.activeEditor!;
    expect(editor.uri.fsPath(), p.join(dir.path, 'main.py'));
    expect(editor.selectedText, 'two');
    expect((editor.lineNumber, editor.column), (2, 4));
    expect(host.lastActiveWorkspaceRoot?.fsPath(), p.join(dir.path));

    // Out of its text, or none: no selection.
    selection = (start: 4, end: 99);
    editor = host.activeEditor!;
    expect(editor.selectedText, isNull);
    expect(editor.lineNumber, isNull);
    selection = null;
    expect(host.activeEditor!.selectedText, isNull);
  });

  test('opening an editor shows it, focused unless asked not to', () async {
    final shown = <(String, LspRange?, bool)>[];
    final host = IdeDebugHost(
      workspace: workspace,
      revealHost: (doc, range, {required focus}) =>
          shown.add((doc.path, range, focus)),
    );
    final path = p.join(dir.path, 'main.py');
    final uri = host.workspaceFolders.single.uri.joinPath(['main.py']);

    await host.openEditor(uri);
    expect(workspace.active?.path, path);
    expect(shown, isEmpty);

    await host.openEditor(uri, preserveFocus: false);
    expect(shown, [(path, null, true)]);
  });

  test('asks the workbench to confirm, yes without it', () async {
    expect(await IdeDebugHost(workspace: workspace).confirm('Go?'), isTrue);
    final asked = <String>[];
    final host = IdeDebugHost(
      workspace: workspace,
      confirmHost: (message) async {
        asked.add(message);
        return false;
      },
    );
    expect(await host.confirm('Go?'), isFalse);
    expect(asked, ['Go?']);
  });

  test('opens the debug view and the REPL through the workbench', () {
    final host = IdeDebugHost(workspace: workspace);
    final opened = <String>[];
    host
      ..onOpenDebugView = (() => opened.add('view'))
      ..onOpenRepl = (() => opened.add('repl'))
      ..openDebugView()
      ..openRepl();
    expect(opened, ['view', 'repl']);
  });
}

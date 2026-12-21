import 'dart:convert';
import 'dart:io';

import 'package:bao_editor/monaco/flutter/editor_surface.dart';
import 'package:baocode/base/uri.dart';
import 'package:baocode/debug/common/debug_types.dart';
import 'package:baocode/debug/service/debug_configuration_manager.dart';
import 'package:baocode/debug/service/debug_host.dart';
import 'package:baocode/debug/ui/debug_view.dart';
import 'package:baocode/ide/debug_editor_glue.dart';
import 'package:baocode/ide/file_service.dart';
import 'package:baocode/ide/ide_workbench.dart';
import 'package:baocode/ide/search/text_search.dart';
import 'package:baocode/ide/services/commands.dart';
import 'package:baocode/ide/services/debug_view.dart';
import 'package:baocode/theme/codicons.dart';
import 'package:baocode/ide/ide_workspace.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';

import '../../debug/support/fake_debug_adapter.dart';
import 'fake_files.dart';

class _Remote extends TreeFiles implements IdeHostFiles {
  _Remote(super.contents);

  @override
  Future<Uint8List> readBytes(String path) async =>
      utf8.encode(contents[path] ?? '');

  @override
  Stream<void> watchDirectory(String directory) => const Stream.empty();

  @override
  Future<IdeFileListing> listProject(String root, {int limit = 50000}) =>
      throw UnimplementedError();

  @override
  Stream<Object> searchText(String root, IdeTextQuery query) =>
      const Stream.empty();
}

void main() {
  final program = VsUri.file(inRoot('app/main.js'));
  final folder = VsUri.file(inRoot('app'));
  const files = {'app/main.js': 'let n = 1;\nconsole.log(n);\n'};
  final button = find.byIcon(Codicons.debugAlt);

  testWidgets(
    'built-in Python debugger handles glyph clicks, F9 and cancelled F5',
    (tester) async {
      await pumpWorkbench(
        tester,
        {'main.py': 'a = 1\nprint(a)\n'},
        open: ['main.py'],
        nativeEditor: true,
      );
      final state = tester.state<IdeWorkbenchState>(find.byType(IdeWorkbench));
      final debug = state.services.get<DebugViewService>();
      for (
        var i = 0;
        i < 30 && find.byType(DebugGlyphMargin).evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(button, findsOneWidget);
      await tester.pump();
      final service = debug.service!;
      expect(service.host.activeEditor?.languageId, 'python');
      expect(find.byType(DebugGlyphMargin), findsOneWidget);
      final surface = find.byType(EditorSurface);
      final view = tester.state(surface) as EditorSurfaceView;
      final line = view.glyphMarginRect(2)!;
      await tester.tapAt(tester.getTopLeft(surface) + line.center);
      await tester.pump();
      expect(service.model.getBreakpoints().single.lineNumber, 2);
      await tester.tapAt(
        tester.getTopLeft(surface) + view.caretRectAt(8)!.center,
      );
      await tester.pump();
      expect(service.host.activeEditor?.lineNumber, 2);
      await chord(tester, LogicalKeyboardKey.f9);
      expect(service.model.getBreakpoints(), isEmpty);
      await chord(tester, LogicalKeyboardKey.f5);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DebugView), findsOneWidget);
      expect(find.textContaining('Debugging executes'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(service.model.getSessions(), isEmpty);
      expect(service.configurationManager.getAllConfigurations(), isEmpty);
    },
  );

  final venv = Platform.environment['BAOCODE_TEST_DEBUGPY_VENV'];
  testWidgets('F5 starts real debugpy and F10 steps in the native editor', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('fast ide workbench ');
    final file = File(p.join(dir.path, 'main.py'))
      ..writeAsStringSync('n = 40\nn += 2\nprint(n)\n');
    Link(p.join(dir.path, '.venv')).createSync(venv!);
    final workspace = IdeWorkspace(
      dir.path,
      files: TreeFiles({file.path: file.readAsStringSync()}),
    );
    tester.view.physicalSize = const Size(1400, 800);
    tester.view.devicePixelRatio = 1;
    ClaudeEnvironment.use(Platform.environment);
    addTearDown(() {
      tester.view.reset();
      workspace.dispose();
      ClaudeEnvironment.use(null);
      dir.deleteSync(recursive: true);
    });
    await workspace.open(file.path);
    await tester.pumpWidget(
      MaterialApp(
        home: IdeWorkbench(
          workspace: workspace,
          project: Project.at(dir.path),
          visible: true,
          chat: const SizedBox(),
          onBack: () {},
          nativeEditorEnabled: true,
        ),
      ),
    );
    final state = tester.state<IdeWorkbenchState>(find.byType(IdeWorkbench));
    final view = state.services.get<DebugViewService>();
    Future<void> waitFor(bool Function() ready) async {
      for (var i = 0; i < 500 && !ready(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(
        ready(),
        isTrue,
        reason: workspace.notifications.notifications
            .map((n) => n.message)
            .join('\n'),
      );
    }

    await waitFor(() => find.byType(DebugGlyphMargin).evaluate().isNotEmpty);
    final service = view.service!;
    await waitFor(() => service.configurationManager.selectedDetected != null);
    expect(
      service.configurationManager.selectedDetected!.config['type'],
      'debugpy',
    );
    final surface = find.byType(EditorSurface);
    final editor = tester.state(surface) as EditorSurfaceView;
    await tester.tapAt(
      tester.getTopLeft(surface) + editor.glyphMarginRect(2)!.center,
    );
    await tester.pump();
    expect(service.model.getBreakpoints().single.lineNumber, 2);
    await chord(tester, LogicalKeyboardKey.f5);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('OK'));
    await tester.pump(const Duration(milliseconds: 300));
    int? line() => service.viewModel.focusedStackFrame?.range.startLineNumber;
    await waitFor(() => line() == 2);
    expect(find.byType(DebugView), findsOneWidget);
    await chord(tester, LogicalKeyboardKey.f10);
    await waitFor(() => line() == 3);
    await chord(tester, LogicalKeyboardKey.f5);
    await waitFor(() => service.model.getSessions().isEmpty);
    await tester.pump(const Duration(seconds: 1));
  }, skip: venv == null);

  testWidgets(
    'remote folders have no debug view, breakpoint or launch command',
    (tester) async {
      final fake = await createFakeDebugService();
      addTearDown(fake.service.dispose);
      await pumpWorkbench(
        tester,
        {},
        fileService: _Remote({inRoot('app/main.js'): files.values.single}),
        open: files.keys.toList(),
        debugService: fake.service,
      );
      expect(button, findsNothing);
      final state = tester.state<IdeWorkbenchState>(find.byType(IdeWorkbench));
      final commands = state.services.get<CommandService>();
      for (final id in [
        'workbench.view.debug',
        'debug.start',
        'editor.debug.action.toggleBreakpoint',
      ]) {
        expect(commands.runById(id), isFalse);
      }
      await chord(tester, LogicalKeyboardKey.f5);
      expect(find.byType(DebugView), findsNothing);
      expect(fake.factory.adapters, isEmpty);
    },
  );

  testWidgets(
    'native workbench binds the active file without creating launch.json, then steps and continues',
    (tester) async {
      final host =
          FakeDebugHost(
              folders: [
                DebugWorkspaceFolder(
                  uri: VsUri.file(inRoot('other')),
                  name: 'other',
                  index: 0,
                ),
                DebugWorkspaceFolder(uri: folder, name: 'app', index: 1),
              ],
            )
            ..editor = DebugActiveEditor(
              uri: program,
              languageId: 'javascript',
              lineNumber: 2,
            );
      final fake = await createFakeDebugService(host: host);
      final service = fake.service;
      addTearDown(service.dispose);
      VsUri? resolvedFolder;
      service.configurationManager.providers.register(
        DebugConfigurationProvider(
          type: 'fake',
          resolveDebugConfiguration: (root, config, token) async {
            resolvedFolder = root;
            return {
              ...config,
              'name': 'Current file',
              'type': 'fake',
              'request': 'launch',
              'program': r'${file}',
            };
          },
        ),
      );
      await pumpWorkbench(
        tester,
        files,
        open: files.keys.toList(),
        nativeEditor: true,
        debugService: service,
      );
      await tester.tap(button);
      await tester.pump();
      expect(find.byType(DebugView), findsOneWidget);
      await tester.tap(find.byType(EditorSurface));
      await chord(tester, LogicalKeyboardKey.f9);
      expect(service.model.getBreakpoints(uri: program).single.lineNumber, 2);
      await chord(tester, LogicalKeyboardKey.f9);
      expect(service.model.getBreakpoints(uri: program), isEmpty);
      await chord(tester, LogicalKeyboardKey.f9);
      await chord(tester, LogicalKeyboardKey.f5);
      await tester.pump(const Duration(milliseconds: 300));
      expect(host.errors, isEmpty);
      expect(fake.files.files, isEmpty);
      expect(resolvedFolder.toString(), folder.toString());
      final adapter = fake.factory.last;
      expect(adapter.launchArgs!['program'], inRoot('app/main.js'));
      expect(service.state, DebugState.stopped);
      for (final (key, shift, request) in [
        (LogicalKeyboardKey.f10, false, 'next'),
        (LogicalKeyboardKey.f11, false, 'stepIn'),
        (LogicalKeyboardKey.f11, true, 'stepOut'),
        (LogicalKeyboardKey.f5, false, 'continue'),
        (LogicalKeyboardKey.f6, false, 'pause'),
      ]) {
        await chord(tester, key, shift: shift);
        await tester.pump(const Duration(milliseconds: 300));
        expect(adapter.commands, contains(request));
      }
      expect(fake.factory.adapters, hasLength(1));
      await chord(tester, LogicalKeyboardKey.f5, shift: true);
      await tester.pump(const Duration(seconds: 1));
      expect(service.state, DebugState.inactive);
      expect(host.errors, isEmpty);
      await chord(tester, LogicalKeyboardKey.f5, control: true);
      await tester.pump(const Duration(milliseconds: 300));
      expect(fake.factory.last.launchArgs!['noDebug'], isTrue);
      expect(fake.files.files, isEmpty);
      await chord(tester, LogicalKeyboardKey.f5, shift: true);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'dropdown switches detected targets, F5 runs without writing and save persists only the selection',
    (tester) async {
      final host = FakeDebugHost()
        ..editor = DebugActiveEditor(uri: program, languageId: 'javascript');
      final fake = await createFakeDebugService(host: host);
      addTearDown(fake.service.dispose);
      final manager = fake.service.configurationManager;
      manager.discover = (_) async => [
        for (final name in ['server', 'worker'])
          {
            'name': name,
            'request': 'launch',
            'type': 'fake',
            'program': '$name.js',
          },
      ];
      await manager.refreshDetected();
      await pumpWorkbench(
        tester,
        files,
        open: files.keys.toList(),
        debugService: fake.service,
      );
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Detected · server'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Detected · worker'));
      await tester.pumpAndSettle();
      await chord(tester, LogicalKeyboardKey.f5);
      await tester.pump(const Duration(milliseconds: 300));
      expect(fake.factory.last.launchArgs!['program'], 'worker.js');
      expect(fake.files.files, isEmpty);
      await chord(tester, LogicalKeyboardKey.f5, shift: true);
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Detected · worker'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save selected configuration to launch.json'));
      await tester.pumpAndSettle();
      expect(fake.files.files.values.single, contains('worker.js'));
      expect(fake.files.files.values.single, isNot(contains('server.js')));
      expect(manager.selectedDetected, isNull);
      expect(host.errors, isEmpty);
    },
  );

  testWidgets('F5 respects the selected launch.json configuration', (
    tester,
  ) async {
    final host = FakeDebugHost()
      ..editor = DebugActiveEditor(uri: program, languageId: 'javascript');
    final fake = await createFakeDebugService(
      host: host,
      launchFiles: {
        VsUri.file('/work/app/.vscode/launch.json').toString(): jsonEncode({
          'configurations': [
            {
              'name': 'Configured',
              'request': 'launch',
              'type': 'fake',
              'program': 'configured.js',
            },
          ],
        }),
      },
    );
    addTearDown(fake.service.dispose);
    await pumpWorkbench(
      tester,
      files,
      open: files.keys.toList(),
      debugService: fake.service,
    );
    await chord(tester, LogicalKeyboardKey.f5);
    await tester.pump(const Duration(milliseconds: 300));
    expect(fake.factory.last.launchArgs!['program'], 'configured.js');
    await chord(tester, LogicalKeyboardKey.f5, shift: true);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets(
    'launch failures go to the host once and do not escape the button',
    (tester) async {
      final host = FakeDebugHost()
        ..editor = DebugActiveEditor(uri: program, languageId: 'javascript');
      final fake = await createFakeDebugService(host: host);
      addTearDown(fake.service.dispose);
      fake.service.configurationManager.providers.register(
        DebugConfigurationProvider(
          type: 'fake',
          resolveDebugConfiguration: (_, _, _) async =>
              throw StateError('no runtime'),
        ),
      );
      await pumpWorkbench(
        tester,
        files,
        open: files.keys.toList(),
        debugService: fake.service,
      );
      await chord(tester, LogicalKeyboardKey.keyD, control: true, shift: true);
      await tester.tap(find.text('Start Debugging'));
      await tester.pump();
      expect(host.errors.single, contains('no runtime'));
      expect(tester.takeException(), isNull);
    },
  );
}

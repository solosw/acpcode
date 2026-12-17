import 'package:baocode/ide/ide_input.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/remote/open_remote.dart';
import 'package:baocode/remote/remote_files.dart';
import 'package:baocode/remote/remote_host_dialog.dart';
import 'package:baocode/remote/ssh_host.dart';
import 'package:baocode/remote/ssh_host_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final openFile in [false, true]) {
    group(
      openFile ? 'Open Remote File hosts' : 'Open Remote Project hosts',
      () {
        late SshHostSettings saved;
        late SshHosts hosts;
        late SshHostSettings previous;
        late Future<List<String>> Function() previousConfigHosts;
        late Future<List<String>> Function() previousWslHosts;

        setUp(() {
          previous = SshHostSettings.instance;
          previousConfigHosts = OpenRemoteFlow.defaultConfigHosts;
          previousWslHosts = defaultWslHosts;
          defaultWslHosts = () async => [];
          saved = SshHostSettings(secrets: MemorySecretStore());
          SshHostSettings.instance = saved;
          hosts = SshHosts();
        });
        tearDown(() async {
          SshHostSettings.instance = previous;
          OpenRemoteFlow.defaultConfigHosts = previousConfigHosts;
          defaultWslHosts = previousWslHosts;
          saved.dispose();
          await hosts.closeAll();
        });

        Future<RemoteHostPickRequest> pick({
          List<String> added = const [],
          Future<List<String>> Function()? configHosts,
          List<String>? browsed,
        }) async {
          final shown = <RemoteHostPickRequest>[];
          if (openFile) {
            await OpenRemoteFileFlow(
              show: shown.add,
              browse: (request) async {
                browsed?.add(request.host);
                return null;
              },
              l10n: englishLocalizations,
              onOpen: (_) {},
              added: added,
              hosts: hosts,
              configHosts: configHosts,
            ).start();
          } else {
            await OpenRemoteFlow(
              show: shown.add,
              browse: (request) async {
                browsed?.add(request.host);
                return null;
              },
              l10n: englishLocalizations,
              onOpen: (_) {},
              added: added,
              hosts: hosts,
              configHosts: configHosts,
            ).start();
          }
          return shown.single;
        }

        List<String> labels(RemoteHostPickRequest request) => [
          for (final entry in [
            ...request.added,
            ...request.config,
            ...request.wsl,
          ])
            entry.label,
        ];

        Finder hostRow(String label) => find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.button == true &&
              widget.properties.label == label,
        );

        Future<void> showPicker(
          WidgetTester tester,
          RemoteHostPickRequest request,
        ) async {
          tester.view.physicalSize = const Size(1200, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: RemoteHostDialog(request: request, onClose: () {}),
            ),
          );
          await tester.pumpAndSettle();
        }

        testWidgets('saved hosts precede config hosts, without duplicates', (
          tester,
        ) async {
          await saved.save(const [
            SshSavedHost(host: 'saved'),
            SshSavedHost(host: 'shared'),
            SshSavedHost(host: 'saved'),
            SshSavedHost(host: 'workspace'),
          ]);
          final shown = await pick(
            added: ['workspace'],
            configHosts: () async => [
              'config',
              'shared',
              'workspace',
              'config',
            ],
          );
          expect(labels(shown), ['workspace', 'saved', 'shared', 'config']);
          expect(shown.added.map((entry) => entry.host), ['workspace']);
          expect(shown.config.map((entry) => entry.host), [
            'saved',
            'shared',
            'config',
          ]);
          expect(shown.wsl, isEmpty);
          expect(shown.knownHosts, {'workspace', 'saved', 'shared', 'config'});
          await showPicker(tester, shown);
          await tester.enterText(find.byType(IdeInputBox), 'saved');
          await tester.pump();
          expect(hostRow('saved'), findsOneWidget);
          expect(
            find.text(englishLocalizations.remoteConnectTo('saved')),
            findsNothing,
          );
        });

        testWidgets('saved hosts remain when SSH config cannot be read', (
          tester,
        ) async {
          await saved.save(const [
            SshSavedHost(host: 'saved'),
            SshSavedHost(host: 'saved'),
          ]);
          final shown = await pick(
            configHosts: () async => throw StateError('unreadable SSH config'),
          );
          expect(labels(shown), ['saved']);
          expect(shown.config.single.address, 'saved');
          await showPicker(tester, shown);
          await tester.enterText(find.byType(IdeInputBox), 'me@box:2222');
          await tester.pump();
          expect(
            hostRow(englishLocalizations.remoteConnectTo('me@box:2222')),
            findsOneWidget,
          );
        });

        test(
          'the shared default config loader also includes saved hosts',
          () async {
            await saved.save(const [SshSavedHost(host: 'saved')]);
            OpenRemoteFlow.defaultConfigHosts = () async => ['config', 'saved'];
            expect(labels(await pick()), ['saved', 'config']);
          },
        );

        testWidgets(
          'no saved hosts and unreadable config still allow a typed host',
          (tester) async {
            final browsed = <String>[];
            final shown = await pick(
              configHosts: () async =>
                  throw StateError('unreadable SSH config'),
              browsed: browsed,
            );
            expect(shown.isEmpty, isTrue);
            expect(shown.knownHosts, isEmpty);
            await showPicker(tester, shown);
            expect(
              find.text(englishLocalizations.remoteNoHosts),
              findsOneWidget,
            );
            await tester.enterText(find.byType(IdeInputBox), 'me@box:2222');
            await tester.pump();
            final direct = hostRow(
              englishLocalizations.remoteConnectTo('me@box:2222'),
            );
            expect(direct, findsOneWidget);
            await tester.tap(direct);
            await tester.pumpAndSettle();
            expect(browsed, ['me@box:2222']);
          },
        );
      },
    );
  }
}

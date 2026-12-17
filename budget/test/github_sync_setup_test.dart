import 'package:budget/struct/cloudSync.dart';
import 'package:budget/struct/databaseGlobal.dart';
import 'package:budget/struct/githubStore.dart';
import 'package:budget/widgets/githubSyncSetup.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_github.dart';

void main() {
  late FakeGitHub fake;
  late int connectedCalls;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sharedPreferences = await SharedPreferences.getInstance();
    fake = FakeGitHub();
    connectedCalls = 0;
  });

  Future<void> pumpForm(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: GitHubSyncSetupForm(
            onConnected: () async => connectedCalls++,
            client: fake.client,
            pbkdf2Iterations: 1000,
          ),
        ),
      ),
    ));
  }

  Future<void> fillAndConnect(WidgetTester tester,
      {String token = 'test-token', String passphrase = 'pass'}) async {
    await tester.enterText(
        find.byKey(const ValueKey('github-sync-repo')), 'me/data');
    await tester.enterText(
        find.byKey(const ValueKey('github-sync-token')), token);
    await tester.enterText(
        find.byKey(const ValueKey('github-sync-passphrase')), passphrase);
    await tester.tap(find.byKey(const ValueKey('github-sync-connect')));
    await tester.pumpAndSettle();
  }

  testWidgets('connecting saves the settings and calls onConnected',
      (tester) async {
    await pumpForm(tester);
    await fillAndConnect(tester);
    expect(isCloudConnected(), isTrue);
    expect(cloudRepoLabel(), 'me/data');
    expect(connectedCalls, 1);
    expect(fake.files.containsKey('cashew/check.enc'), isTrue);
  });

  testWidgets('a rejected access key shows the error and stays disconnected',
      (tester) async {
    await pumpForm(tester);
    await fillAndConnect(tester, token: 'wrong');
    expect(isCloudConnected(), isFalse);
    expect(connectedCalls, 0);
    expect(
        find.text(describeCloudError(GitHubStoreException('unauthorized', ''))),
        findsOneWidget);
  });

  testWidgets('empty fields ask the user to fill everything in',
      (tester) async {
    await pumpForm(tester);
    await tester.tap(find.byKey(const ValueKey('github-sync-connect')));
    await tester.pumpAndSettle();
    expect(find.text('Fill in all three fields. The repo looks like owner/name.'),
        findsOneWidget);
    expect(isCloudConnected(), isFalse);
  });
}

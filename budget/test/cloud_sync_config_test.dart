import 'package:budget/struct/cloudSync.dart';
import 'package:budget/struct/databaseGlobal.dart';
import 'package:budget/struct/githubStore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sharedPreferences = await SharedPreferences.getInstance();
    await clearCloudConfig();
  });

  GitHubConfig config() => GitHubConfig.parse(
      repoField: 'me/data', token: 'tok', passphrase: 'pass')!;

  test('not connected when nothing is saved', () {
    expect(isCloudConnected(), isFalse);
    expect(loadCloudConfig(), isNull);
    expect(getCloudStore(), isNull);
  });

  test('save then load round-trips every field', () async {
    await saveCloudConfig(config(), 'me/data');
    expect(isCloudConnected(), isTrue);
    final c = loadCloudConfig()!;
    expect(c.apiBase, 'https://api.github.com');
    expect(c.owner, 'me');
    expect(c.repo, 'data');
    expect(c.token, 'tok');
    expect(c.passphrase, 'pass');
    expect(cloudRepoLabel(), 'me/data');
  });

  test('stored under plain SharedPreferences keys', () async {
    await saveCloudConfig(config(), 'me/data');
    expect(sharedPreferences.getString('githubSyncRepo'), 'me/data');
    expect(sharedPreferences.getString('githubSyncToken'), 'tok');
    expect(sharedPreferences.getString('githubSyncPassphrase'), 'pass');
  });

  test('clear disconnects', () async {
    await saveCloudConfig(config(), 'me/data');
    await clearCloudConfig();
    expect(isCloudConnected(), isFalse);
    expect(getCloudStore(), isNull);
  });

  test('getCloudStore is cached until the config changes', () async {
    await saveCloudConfig(config(), 'me/data');
    final a = getCloudStore();
    expect(a, isNotNull);
    expect(identical(a, getCloudStore()), isTrue);
    await saveCloudConfig(
        GitHubConfig.parse(
            repoField: 'me/other', token: 'tok', passphrase: 'pass')!,
        'me/other');
    expect(identical(a, getCloudStore()), isFalse);
    expect(getCloudStore()!.config.repo, 'other');
  });

  test('describeCloudError gives plain text for each code', () {
    for (final code in [
      'unauthorized',
      'not_found',
      'wrong_passphrase',
      'network',
      'conflict',
      'http'
    ]) {
      final text = describeCloudError(GitHubStoreException(code, 'detail'));
      expect(text, isNotEmpty);
      expect(text, isNot(contains('GitHubStoreException')));
    }
    expect(describeCloudError(GitHubStoreException('unauthorized', '')),
        contains('access key'));
    expect(describeCloudError(GitHubStoreException('wrong_passphrase', '')),
        contains('passphrase'));
    expect(describeCloudError(Exception('boom')), contains('boom'));
  });

  test('the same cloud error is reported once until a success', () {
    markCloudSuccess();
    final e = GitHubStoreException('network', 'offline');
    expect(shouldReportCloudError(e), isTrue);
    expect(shouldReportCloudError(e), isFalse);
    expect(shouldReportCloudError(GitHubStoreException('network', 'again')),
        isFalse, reason: 'same user-facing message');
    expect(shouldReportCloudError(GitHubStoreException('unauthorized', '')),
        isTrue, reason: 'a different problem is shown');
    markCloudSuccess();
    expect(shouldReportCloudError(e), isTrue);
  });
}

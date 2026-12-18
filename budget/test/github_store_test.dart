import 'dart:convert';
import 'dart:typed_data';

import 'package:budget/struct/githubStore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/fake_github.dart';

const iterations = 1000;

GitHubStore storeFor(FakeGitHub fake,
    {String passphrase = 'pass', String token = 'test-token'}) {
  final config = GitHubConfig.parse(
      repoField: 'me/data', token: token, passphrase: passphrase)!;
  return GitHubStore(config,
      client: fake.client, pbkdf2Iterations: iterations);
}

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

Matcher storeError(String code) =>
    throwsA(isA<GitHubStoreException>().having((e) => e.code, 'code', code));

void main() {
  late FakeGitHub fake;
  setUp(() {
    fake = FakeGitHub();
  });

  group('GitHubConfig.parse', () {
    test('owner/name uses api.github.com', () {
      final c = GitHubConfig.parse(
          repoField: ' me/data ', token: 't', passphrase: 'p')!;
      expect(c.apiBase, 'https://api.github.com');
      expect(c.owner, 'me');
      expect(c.repo, 'data');
    });
    test('full URL sets apiBase', () {
      final c = GitHubConfig.parse(
          repoField: 'http://127.0.0.1:9000/me/data',
          token: 't',
          passphrase: 'p')!;
      expect(c.apiBase, 'http://127.0.0.1:9000');
      expect(c.owner, 'me');
      expect(c.repo, 'data');
    });
    test('github.com web URL is accepted', () {
      final c = GitHubConfig.parse(
          repoField: 'https://github.com/me/data',
          token: 't',
          passphrase: 'p')!;
      expect(c.apiBase, 'https://api.github.com');
      expect(c.repo, 'data');
    });
    test('malformed or empty fields give null', () {
      expect(GitHubConfig.parse(repoField: 'nope', token: 't', passphrase: 'p'),
          isNull);
      expect(GitHubConfig.parse(repoField: 'a/b', token: '', passphrase: 'p'),
          isNull);
      expect(GitHubConfig.parse(repoField: 'a/b', token: 't', passphrase: ''),
          isNull);
    });
  });

  test('verify on empty repo creates check.enc', () async {
    fake.emptyRepo = true;
    await storeFor(fake).verify();
    expect(fake.files.keys,
        containsAll(['cashew/check.enc', 'cashew/manifest.enc']));
  });

  test('verify with wrong passphrase fails and leaves check.enc alone',
      () async {
    await storeFor(fake).verify();
    final before = fake.files['cashew/check.enc'];
    await expectLater(storeFor(fake, passphrase: 'other').verify(),
        storeError('wrong_passphrase'));
    expect(fake.files['cashew/check.enc'], equals(before));
  });

  test('verify with same passphrase on second device succeeds', () async {
    await storeFor(fake).verify();
    await storeFor(fake).verify();
  });

  test('bad token gives unauthorized', () async {
    await expectLater(
        storeFor(fake, token: 'nope').verify(), storeError('unauthorized'));
  });

  test('missing repo gives not_found', () async {
    fake.repo = 'other';
    await expectLater(storeFor(fake).verify(), storeError('not_found'));
  });

  test('unreachable server gives network', () async {
    final config = GitHubConfig.parse(
        repoField: 'http://127.0.0.1:1/me/data', token: 't', passphrase: 'p')!;
    final store = GitHubStore(config,
        client: http.Client(), pbkdf2Iterations: iterations);
    await expectLater(store.list(), storeError('network'));
  });

  test('upload, list newest first, download', () async {
    final store = storeFor(fake);
    await store.verify();
    final a = await store.upload(
        name: 'a.sqlite', path: 'cashew/backups/1-a.sqlite.enc', bytes: bytes('AAAA'));
    await Future.delayed(Duration(milliseconds: 5));
    await store.upload(
        name: 'b.sqlite', path: 'cashew/backups/2-b.sqlite.enc', bytes: bytes('BBBBBB'));

    final files = await store.list();
    expect(files.map((f) => f.name), ['b.sqlite', 'a.sqlite']);
    expect(files.map((f) => f.size), ['6', '4']);
    expect(files.first.id, 'cashew/backups/2-b.sqlite.enc');
    expect(a.modifiedTime!.isUtc, isTrue);

    expect(await store.download('cashew/backups/1-a.sqlite.enc'), bytes('AAAA'));
    final stored = fake.files['cashew/backups/1-a.sqlite.enc']!;
    expect(stored.sublist(0, 5), utf8.encode('CSHW1'));
  });

  test('upload to the same path replaces the file', () async {
    final store = storeFor(fake);
    await store.verify();
    const p = 'cashew/sync/sync-a.sqlite.enc';
    final first = await store.upload(name: 'sync-a.sqlite', path: p, bytes: bytes('1'));
    await Future.delayed(Duration(milliseconds: 5));
    await store.upload(name: 'sync-a.sqlite', path: p, bytes: bytes('22'));
    final files = await store.list();
    expect(files.length, 1);
    expect(files.single.modifiedTime!.isAfter(first.modifiedTime!), isTrue);
    expect(await store.download(p), bytes('22'));
  });

  test('delete removes the file', () async {
    final store = storeFor(fake);
    await store.verify();
    await store.upload(name: 'x', path: 'cashew/backups/x.enc', bytes: bytes('x'));
    await store.delete('cashew/backups/x.enc');
    expect(await store.list(), isEmpty);
    expect(fake.files.containsKey('cashew/backups/x.enc'), isFalse);
  });

  test('download of a missing file gives not_found', () async {
    final store = storeFor(fake);
    await store.verify();
    await expectLater(store.download('cashew/backups/nope.enc'),
        storeError('not_found'));
  });

  test('no history: head commit has no parents after many writes', () async {
    final store = storeFor(fake);
    await store.verify();
    for (int i = 0; i < 5; i++) {
      await store.upload(name: 's', path: 'cashew/sync/s.enc', bytes: bytes('$i'));
    }
    expect(fake.headParents, isEmpty);
  });

  test('concurrent write from another device survives', () async {
    final a = storeFor(fake);
    final b = storeFor(fake);
    await a.verify();
    fake.beforeCommitCreate = () async {
      await b.upload(
          name: 'sync-b.sqlite',
          path: 'cashew/sync/sync-b.sqlite.enc',
          bytes: bytes('B'));
    };
    await a.upload(
        name: 'sync-a.sqlite', path: 'cashew/sync/sync-a.sqlite.enc', bytes: bytes('A'));
    final names = (await a.list()).map((f) => f.name).toSet();
    expect(names, {'sync-a.sqlite', 'sync-b.sqlite'});
    expect(await a.download('cashew/sync/sync-b.sqlite.enc'), bytes('B'));
  });

  test('list on a fresh empty repo is empty', () async {
    fake.emptyRepo = true;
    expect(await storeFor(fake).list(), isEmpty);
  });

  group('review fixes', () {
    test('browser cache on the branch head does not lose files', () async {
      final cached = GitHubStore(
          GitHubConfig.parse(
              repoField: 'me/data', token: 'test-token', passphrase: 'pass')!,
          client: BrowserCacheClient(fake.client),
          pbkdf2Iterations: iterations);
      await cached.verify();
      await cached.upload(
          name: 'db.sqlite', path: 'cashew/backups/1-db.sqlite.enc', bytes: bytes('backup'));
      await cached.upload(
          name: 'sync-a.sqlite', path: 'cashew/sync/sync-a.sqlite.enc', bytes: bytes('sync'));
      expect(fake.files.keys,
          containsAll(['cashew/backups/1-db.sqlite.enc', 'cashew/sync/sync-a.sqlite.enc']));
    });

    test('two uploads from the same device at once both survive', () async {
      final store = storeFor(fake);
      await store.verify();
      await Future.wait([
        store.upload(name: 'x', path: 'cashew/backups/x.enc', bytes: bytes('x')),
        store.upload(name: 'y', path: 'cashew/sync/y.enc', bytes: bytes('y')),
      ]);
      expect((await store.list()).map((f) => f.name).toSet(), {'x', 'y'});
    });

    test('a stale overwrite right after our write is detected and redone',
        () async {
      final store = storeFor(fake);
      await store.verify();
      fake.afterRefUpdate = () async => fake.rollbackHead();
      await store.upload(
          name: 'sync-a.sqlite', path: 'cashew/sync/sync-a.sqlite.enc', bytes: bytes('A'));
      expect(fake.files.containsKey('cashew/sync/sync-a.sqlite.enc'), isTrue);
      expect(await store.download('cashew/sync/sync-a.sqlite.enc'), bytes('A'));
    });

    test('rate limit is reported as rate_limited, not a bad key', () async {
      final store = storeFor(fake);
      await store.verify();
      fake.rateLimited = true;
      await expectLater(store.list(), storeError('rate_limited'));
    });

    test('repo with other files is refused and left untouched', () async {
      fake.emptyRepo = true;
      await fake.handle(
          'PUT',
          Uri.parse('http://x/repos/me/data/contents/notes/todo.md'),
          'Bearer test-token',
          null,
          utf8.encode(jsonEncode(
              {'message': 'init', 'content': base64Encode(utf8.encode('hi'))})));
      final before = fake.commitCount;
      await expectLater(storeFor(fake).verify(), storeError('repo_not_empty'));
      expect(fake.commitCount, before);
      expect(fake.files.keys, ['notes/todo.md']);
    });

    test('a missing branch ref (access revoked) is not_found, not empty',
        () async {
      final store = storeFor(fake);
      await store.verify();
      fake.refMissing = true;
      await expectLater(store.list(), storeError('not_found'));
    });
  });

  test('a new repo created with a README, LICENSE or .gitignore is accepted',
      () async {
    fake.emptyRepo = true;
    for (final name in ['README.md', 'LICENSE', '.gitignore']) {
      await fake.handle(
          'PUT',
          Uri.parse('http://x/repos/me/data/contents/$name'),
          'Bearer test-token',
          null,
          utf8.encode(jsonEncode(
              {'message': 'init', 'content': base64Encode(utf8.encode('x'))})));
    }
    await storeFor(fake).verify();
    expect(fake.files.keys, contains('cashew/check.enc'));
  });

  group('second review pass', () {
    test('the file list is encrypted: no names or dates in plain text',
        () async {
      final store = storeFor(fake);
      await store.verify();
      await store.upload(
          name: 'db-v46-Pixel-Phone.sqlite',
          path: 'cashew/backups/1-db.sqlite.enc',
          bytes: bytes('x'));
      for (final entry in fake.files.entries) {
        expect(utf8.decode(entry.value, allowMalformed: true),
            isNot(contains('Pixel-Phone')),
            reason: '${entry.key} leaks the device name');
      }
      expect((await store.list()).single.name, 'db-v46-Pixel-Phone.sqlite');
    });

    test('listing with the wrong passphrase reports wrong_passphrase',
        () async {
      await storeFor(fake).verify();
      await expectLater(
          storeFor(fake, passphrase: 'other').list(), storeError('wrong_passphrase'));
    });

    test('a file list written in plain text by an older version still reads',
        () async {
      final store = storeFor(fake);
      await store.verify();
      await fake.handle(
          'PUT',
          Uri.parse('http://x/repos/me/data/contents/cashew/old.enc'),
          'Bearer test-token',
          null,
          utf8.encode(jsonEncode({
            'message': 'old',
            'content': base64Encode(utf8.encode('x'))
          })));
      await fake.handle(
          'PUT',
          Uri.parse('http://x/repos/me/data/contents/cashew/manifest.json'),
          'Bearer test-token',
          null,
          utf8.encode(jsonEncode({
            'message': 'old',
            'content': base64Encode(utf8.encode(jsonEncode({
              'files': {
                'cashew/old.enc': {
                  'name': 'old.sqlite',
                  'modifiedTime': '2026-01-01T00:00:00.000Z',
                  'size': 1
                }
              }
            })))
          })));
      expect((await store.list()).map((f) => f.name), ['old.sqlite']);
    });

    test('a new repo is not set up without confirming the passphrase',
        () async {
      await expectLater(
          storeFor(fake).verify(allowSetup: false), storeError('new_repo'));
      expect(fake.commitCount, 0, reason: 'nothing written before confirming');
      await storeFor(fake).verify(allowSetup: true);
      await storeFor(fake).verify(allowSetup: false);
    });

    test('upload keeps the modified time it is given', () async {
      final store = storeFor(fake);
      await store.verify();
      final t = DateTime.utc(2026, 12, 19, 8, 30);
      await store.upload(
          name: 's', path: 'cashew/sync/s.enc', bytes: bytes('s'), modifiedTime: t);
      expect((await store.list()).single.modifiedTime, t);
    });
  });
}

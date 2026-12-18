import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:budget/struct/cashewCipher.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:http/http.dart' as http;

/// Where synced files are kept: a private GitHub repo.
class GitHubConfig {
  GitHubConfig({
    required this.apiBase,
    required this.owner,
    required this.repo,
    required this.token,
    required this.passphrase,
  });

  final String apiBase;
  final String owner;
  final String repo;
  final String token;
  final String passphrase;

  /// [repoField] is `owner/name`, a github.com URL, or (for testing against a
  /// stand-in server) `http(s)://host[:port]/owner/name`.
  static GitHubConfig? parse({
    required String repoField,
    required String token,
    required String passphrase,
  }) {
    final field = repoField.trim();
    final cleanToken = token.trim();
    if (field.isEmpty || cleanToken.isEmpty || passphrase.isEmpty) return null;

    String apiBase = 'https://api.github.com';
    List<String> parts;
    if (field.startsWith('http://') || field.startsWith('https://')) {
      final uri = Uri.tryParse(field);
      if (uri == null || uri.host.isEmpty) return null;
      if (uri.host != 'github.com' && uri.host != 'www.github.com') {
        apiBase = '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}';
      }
      parts = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    } else {
      parts = field.split('/').where((s) => s.isNotEmpty).toList();
    }
    if (parts.length != 2) return null;
    String repo = parts[1];
    if (repo.endsWith('.git')) repo = repo.substring(0, repo.length - 4);
    return GitHubConfig(
      apiBase: apiBase,
      owner: parts[0],
      repo: repo,
      token: cleanToken,
      passphrase: passphrase,
    );
  }
}

class GitHubStoreException implements Exception {
  GitHubStoreException(this.code, this.message);

  /// unauthorized | not_found | wrong_passphrase | network | conflict | http
  final String code;
  final String message;

  @override
  String toString() => "GitHubStoreException($code): $message";
}

/// File storage (list / upload / download / delete) in a private GitHub repo.
/// Every file is encrypted with the passphrase before upload. Every write is
/// a commit with no parent, so the repo only ever holds the current files.
class GitHubStore {
  GitHubStore(this.config, {http.Client? client, int pbkdf2Iterations = 210000})
      : _client = client ?? http.Client(),
        _cipher = CashewCipher(config.passphrase, iterations: pbkdf2Iterations);

  final GitHubConfig config;
  final http.Client _client;
  final CashewCipher _cipher;
  String? _branch;
  int _requestCounter = 0;
  Future<void> _writeLock = Future.value();

  /// Encrypted list of files with their names, dates and sizes.
  static const String manifestPath = 'cashew/manifest.enc';

  /// Plain-text list written by the first release; read, then removed.
  static const String legacyManifestPath = 'cashew/manifest.json';

  /// Placeholder that gives a brand-new repo its first commit.
  static const String bootstrapPath = 'cashew/README.txt';
  static const String checkPath = 'cashew/check.enc';
  static const String _checkText = 'cashew-check-v1';
  static const int _maxAttempts = 3;
  static const Duration _timeout = Duration(seconds: 90);

  String get _repoUrl => '${config.apiBase}/repos/${config.owner}/${config.repo}';

  Map<String, String> _headers({bool raw = false}) => {
        'Authorization': 'Bearer ${config.token}',
        'Accept': raw
            ? 'application/vnd.github.raw+json'
            : 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
        'Content-Type': 'application/json',
      };

  Future<http.Response> _send(String method, String path,
      {Object? body, bool raw = false}) async {
    Uri uri = Uri.parse(path.startsWith('http') ? path : '$_repoUrl$path');
    if (method == 'GET') {
      // GitHub sends max-age=60, so a browser would answer repeated reads of
      // the branch head from its cache and we would build on stale state.
      // A unique query parameter makes every read go to GitHub.
      uri = uri.replace(queryParameters: {
        ...uri.queryParameters,
        '_': '${DateTime.now().microsecondsSinceEpoch}${_requestCounter++}',
      });
    }
    final request = http.Request(method, uri)..headers.addAll(_headers(raw: raw));
    if (body != null) request.body = jsonEncode(body);
    http.Response response;
    try {
      response = await http.Response.fromStream(
          await _client.send(request).timeout(_timeout));
    } on TimeoutException {
      throw GitHubStoreException('network', 'GitHub did not respond in time');
    } on http.ClientException catch (e) {
      throw GitHubStoreException('network', 'Could not reach GitHub: ${e.message}');
    } catch (e) {
      // dart:io SocketException and friends (not importable on web)
      if (e is GitHubStoreException) rethrow;
      throw GitHubStoreException('network', 'Could not reach GitHub: $e');
    }
    if (response.statusCode == 429 ||
        (response.statusCode == 403 &&
            (response.headers['x-ratelimit-remaining'] == '0' ||
                response.body.toLowerCase().contains('rate limit')))) {
      throw GitHubStoreException('rate_limited',
          'GitHub is limiting requests for a while (${response.statusCode})');
    }
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw GitHubStoreException('unauthorized',
          'GitHub refused the access key (${response.statusCode})');
    }
    return response;
  }

  dynamic _json(http.Response r, String what) {
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw GitHubStoreException(
          'http', '$what failed (${r.statusCode}): ${r.body}');
    }
    return jsonDecode(r.body);
  }

  Future<String> _getBranch() async {
    if (_branch != null) return _branch!;
    final r = await _send('GET', '');
    if (r.statusCode == 404) {
      throw GitHubStoreException('not_found',
          'Repo ${config.owner}/${config.repo} not found, or the access key cannot see it');
    }
    _branch = _json(r, 'Reading repo')['default_branch'] as String;
    return _branch!;
  }

  /// Head commit sha, or null if the repo has no commits yet.
  Future<String?> _readHead() async {
    final branch = await _getBranch();
    final r = await _send('GET', '/git/ref/heads/$branch');
    if (r.statusCode == 409) return null; // repo has no commits yet
    if (r.statusCode == 404) {
      throw GitHubStoreException('not_found',
          'Repo ${config.owner}/${config.repo} not found, or the access key cannot see it');
    }
    return _json(r, 'Reading branch')['object']['sha'] as String;
  }

  /// Tree sha and path -> blob sha of every file at [head].
  Future<(String, Map<String, String>)> _readTree(String head) async {
    final commit = _json(await _send('GET', '/git/commits/$head'), 'Reading commit');
    final treeSha = commit['tree']['sha'] as String;
    final tree = _json(
        await _send('GET', '/git/trees/$treeSha?recursive=1'), 'Reading files');
    if (tree['truncated'] == true) {
      throw GitHubStoreException('http', 'The repo has too many files to read');
    }
    return (
      treeSha,
      {
        for (final e in tree['tree'] as List)
          if (e['type'] == 'blob') e['path'] as String: e['sha'] as String
      }
    );
  }

  Future<Map<String, String>> _readEntries(String head) async =>
      (await _readTree(head)).$2;

  Future<Uint8List> _readBlob(String sha) async {
    final r = await _send('GET', '/git/blobs/$sha', raw: true);
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw GitHubStoreException('http', 'Downloading failed (${r.statusCode})');
    }
    return r.bodyBytes;
  }

  Future<Map<String, dynamic>> _readManifest(Map<String, String> entries) async {
    final files = <String, dynamic>{};
    final legacySha = entries[legacyManifestPath];
    if (legacySha != null) {
      final legacy = jsonDecode(utf8.decode(await _readBlob(legacySha)));
      files.addAll(Map<String, dynamic>.from(legacy['files'] ?? {}));
    }
    final sha = entries[manifestPath];
    if (sha != null) {
      Uint8List plain;
      try {
        plain = await _cipher.decrypt(await _readBlob(sha));
      } on WrongPassphraseException {
        throw GitHubStoreException('wrong_passphrase',
            'This passphrase does not match the one this repo was set up with');
      } on NotCashewFileException {
        throw GitHubStoreException('http', 'The file list in the repo is damaged');
      }
      files.addAll(Map<String, dynamic>.from(
          jsonDecode(utf8.decode(plain))['files'] ?? {}));
    }
    return {'files': files};
  }

  /// A brand-new repo has no commits; the Git Data API needs one.
  Future<void> _bootstrapIfEmpty() async {
    if (await _readHead() != null) return;
    final r = await _send('PUT', '/contents/$bootstrapPath', body: {
      'message': 'Set up Cashew sync',
      'content': base64Encode(utf8.encode(
          'Cashew sync data. Everything in this folder is encrypted.\n')),
    });
    // 422: another device created it first, which is fine if a commit exists
    if (r.statusCode == 422 && await _readHead() != null) return;
    _json(r, 'Setting up repo');
  }

  /// Applies [changes] (path -> encrypted bytes, or null to delete) and the
  /// manifest edit as one parentless commit, retrying if another device
  /// moved the branch meanwhile.
  Future<void> _write(Map<String, Uint8List?> changes,
      void Function(Map<String, dynamic> files) editManifest,
      {required String message}) {
    // One write at a time from this device: two overlapping writes would
    // each build on the same head and the second would drop the first.
    final previous = _writeLock;
    final done = Completer<void>();
    _writeLock = done.future;
    return previous
        .then((_) => _writeNow(changes, editManifest, message: message))
        .whenComplete(done.complete);
  }

  Future<void> _writeNow(Map<String, Uint8List?> changes,
      void Function(Map<String, dynamic> files) editManifest,
      {required String message}) async {
    await _bootstrapIfEmpty();
    final branch = await _getBranch();
    for (int attempt = 0; attempt < _maxAttempts; attempt++) {
      final head = await _readHead();
      if (head == null) {
        await _bootstrapIfEmpty();
        continue;
      }
      final (baseTree, entries) = await _readTree(head);
      final manifest = await _readManifest(entries);
      final files = Map<String, dynamic>.from(manifest['files'] as Map);
      final ourBlobs = <String, String>{};
      editManifest(files);
      manifest['files'] = files;

      final treeEntries = <Map<String, dynamic>>[];
      for (final change in changes.entries) {
        if (change.value == null) {
          if (entries.containsKey(change.key)) {
            treeEntries.add({
              'path': change.key,
              'mode': '100644',
              'type': 'blob',
              'sha': null,
            });
          }
        } else {
          final blobSha = await _createBlob(change.value!);
          ourBlobs[change.key] = blobSha;
          treeEntries.add({
            'path': change.key,
            'mode': '100644',
            'type': 'blob',
            'sha': blobSha,
          });
        }
      }
      treeEntries.add({
        'path': manifestPath,
        'mode': '100644',
        'type': 'blob',
        'sha': await _createBlob(await _cipher
            .encrypt(Uint8List.fromList(utf8.encode(jsonEncode(manifest))))),
      });
      if (entries.containsKey(legacyManifestPath)) {
        treeEntries.add({
          'path': legacyManifestPath,
          'mode': '100644',
          'type': 'blob',
          'sha': null,
        });
      }

      final newTree = _json(
          await _send('POST', '/git/trees',
              body: {'base_tree': baseTree, 'tree': treeEntries}),
          'Saving files')['sha'] as String;
      final commit = _json(
          await _send('POST', '/git/commits',
              body: {'message': message, 'tree': newTree, 'parents': []}),
          'Saving files')['sha'] as String;

      // Another device wrote since we read: rebuild on top of its files.
      if (await _readHead() != head) continue;

      _json(
          await _send('PATCH', '/git/refs/heads/$branch',
              body: {'sha': commit, 'force': true}),
          'Saving files');

      // If another device force-moved the branch right after us, make sure
      // our change is still there; if not, write it again on top of theirs.
      final after = await _readHead();
      if (after == commit || after == null) return;
      final now = await _readEntries(after);
      final kept = changes.entries.every((c) => c.value == null
          ? !now.containsKey(c.key)
          : now[c.key] == ourBlobs[c.key]);
      if (kept) return;
    }
    throw GitHubStoreException(
        'conflict', 'Another device kept writing at the same time, try again');
  }

  Future<String> _createBlob(Uint8List bytes) async {
    return _json(
        await _send('POST', '/git/blobs',
            body: {'content': base64Encode(bytes), 'encoding': 'base64'}),
        'Uploading')['sha'] as String;
  }

  /// Checks the repo and access key work, and that the passphrase matches the
  /// one this repo was set up with (setting it up if it is the first device).
  ///
  /// With [allowSetup] false, a repo that was never set up is not touched and
  /// `new_repo` is thrown, so the caller can confirm the passphrase first.
  Future<void> verify({bool allowSetup = true}) async {
    await _getBranch();
    final head = await _readHead();
    final entries = head == null ? <String, String>{} : await _readEntries(head);
    final checkSha = entries[checkPath];
    if (checkSha != null) {
      try {
        final plain = await _cipher.decrypt(await _readBlob(checkSha));
        if (utf8.decode(plain) == _checkText) return;
      } on WrongPassphraseException {
        // fall through
      } on NotCashewFileException {
        // fall through
      }
      throw GitHubStoreException('wrong_passphrase',
          'This passphrase does not match the one this repo was set up with');
    }
    // Every write replaces the branch history, so never take over a repo
    // that holds anything other than Cashew's own files.
    const starterFiles = {'README.md', 'LICENSE', '.gitignore'};
    if (entries.keys.any((path) =>
        !path.startsWith('cashew/') && !starterFiles.contains(path))) {
      throw GitHubStoreException('repo_not_empty',
          'That repo already has other files. Use a new, empty private repo.');
    }
    if (!allowSetup) {
      throw GitHubStoreException(
          'new_repo', 'This repo has not been set up for Cashew yet');
    }
    await _bootstrapIfEmpty();
    final encrypted =
        await _cipher.encrypt(Uint8List.fromList(utf8.encode(_checkText)));
    await _write({checkPath: encrypted}, (_) {}, message: 'Set up Cashew sync');
  }

  Future<List<drive.File>> list() async {
    final head = await _readHead();
    if (head == null) return [];
    final entries = await _readEntries(head);
    final files = (await _readManifest(entries))['files'] as Map;
    final result = <drive.File>[];
    files.forEach((path, info) {
      if (!entries.containsKey(path)) return;
      result.add(drive.File(
        id: path as String,
        name: info['name'] as String?,
        modifiedTime: DateTime.tryParse(info['modifiedTime'] ?? '')?.toUtc(),
        size: (info['size'] ?? 0).toString(),
      ));
    });
    result.sort((a, b) => (b.modifiedTime ?? DateTime(0))
        .compareTo(a.modifiedTime ?? DateTime(0)));
    return result;
  }

  Future<drive.File> upload({
    required String name,
    required String path,
    required Uint8List bytes,
    DateTime? modifiedTime,
  }) async {
    final encrypted = await _cipher.encrypt(bytes);
    final modified = (modifiedTime ?? DateTime.now()).toUtc();
    await _write({path: encrypted}, (files) {
      files[path] = {
        'name': name,
        'modifiedTime': modified.toIso8601String(),
        'size': bytes.length,
      };
    }, message: 'Update $name');
    return drive.File(
      id: path,
      name: name,
      modifiedTime: modified,
      size: bytes.length.toString(),
    );
  }

  Future<Uint8List> download(String id) async {
    final head = await _readHead();
    final sha = head == null ? null : (await _readEntries(head))[id];
    if (sha == null) {
      throw GitHubStoreException('not_found', 'That file no longer exists');
    }
    try {
      return await _cipher.decrypt(await _readBlob(sha));
    } on WrongPassphraseException {
      throw GitHubStoreException('wrong_passphrase',
          'Could not decrypt the file: wrong passphrase, or it was altered');
    } on NotCashewFileException {
      throw GitHubStoreException('wrong_passphrase', 'Not an encrypted Cashew file');
    }
  }

  Future<void> delete(String id) async {
    await _write({id: null}, (files) => files.remove(id),
        message: 'Delete ${id.split('/').last}');
  }
}

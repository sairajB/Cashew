// In-memory stand-in for the parts of the GitHub REST API that GitHubStore
// uses. Usable in-process (as an http.Client) or over HTTP (HttpServer, with
// CORS so a browser build of the app can talk to it).
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Commit {
  _Commit(this.tree, this.parents);
  final String tree;
  final List<String> parents;
}

class FakeGitHub {
  FakeGitHub({this.token = 'test-token'});

  final String token;
  String owner = 'me';
  String repo = 'data';
  String branch = 'main';

  /// When true the repo has no commits yet (like a freshly created repo).
  bool emptyRepo = false;

  /// Called (once per set) right before a commit object is created: lets a
  /// test simulate another device writing in the middle of a write.
  Future<void> Function()? beforeCommitCreate;

  /// Called (once per set) right after the branch is moved by a PATCH.
  Future<void> Function()? afterRefUpdate;

  /// Answer every request with a GitHub rate-limit 403.
  bool rateLimited = false;

  /// The branch ref answers 404 (access to the repo was revoked).
  bool refMissing = false;

  int commitCount = 0;
  final Map<String, Uint8List> _blobs = {};
  final Map<String, Map<String, String>> _trees = {}; // path -> blob sha
  final Map<String, _Commit> _commits = {};
  String? _head;
  String? _previousHead;

  /// Moves the branch back to where it was before the last PATCH, like a
  /// stale force-push from another device.
  void rollbackHead() => _head = _previousHead;

  HttpServer? _server;
  final Random _random = Random(7);

  String _newSha() =>
      List.generate(40, (_) => _random.nextInt(16).toRadixString(16)).join();

  /// Starts an HTTP server (port 0 = any free port).
  static Future<FakeGitHub> start(
      {int port = 0, String token = 'test-token'}) async {
    final fake = FakeGitHub(token: token);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    fake._server = server;
    server.listen((req) async {
      final body = await req.fold<List<int>>([], (a, b) => a..addAll(b));
      final res = await fake.handle(
        req.method,
        req.uri,
        req.headers.value('authorization'),
        req.headers.value('accept'),
        body,
      );
      req.response.statusCode = res.status;
      req.response.headers.set('Access-Control-Allow-Origin', '*');
      req.response.headers.set('Access-Control-Allow-Headers', '*');
      req.response.headers
          .set('Access-Control-Allow-Methods', 'GET,POST,PATCH,PUT,DELETE');
      req.response.headers.set('Content-Type', res.contentType);
      res.headers.forEach(req.response.headers.set);
      req.response.add(res.body);
      await req.response.close();
    });
    return fake;
  }

  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server!.port}');

  Future<void> close() async => _server?.close(force: true);

  /// In-process client, no sockets needed.
  http.Client get client => MockClient((request) async {
        final res = await handle(
          request.method,
          request.url,
          request.headers['Authorization'] ?? request.headers['authorization'],
          request.headers['Accept'] ?? request.headers['accept'],
          request.bodyBytes,
        );
        return http.Response.bytes(res.body, res.status,
            headers: {'content-type': res.contentType, ...res.headers});
      });

  /// Current files on the branch.
  Map<String, Uint8List> get files {
    if (_head == null) return {};
    final tree = _trees[_commits[_head]!.tree]!;
    return {for (final e in tree.entries) e.key: _blobs[e.value]!};
  }

  List<String> get headParents =>
      _head == null ? [] : _commits[_head]!.parents;

  Future<_Res> handle(String method, Uri uri, String? auth, String? accept,
      List<int> bodyBytes) async {
    if (method == 'OPTIONS') return _Res(204, '');
    if (rateLimited) {
      return _Res.json(403, {
        'message': 'API rate limit exceeded for user.',
      }, headers: {
        'x-ratelimit-remaining': '0',
        'x-ratelimit-reset': '1999999999',
      });
    }
    if (auth != 'Bearer $token') {
      return _Res.json(401, {'message': 'Bad credentials'});
    }
    final segs = uri.pathSegments;
    if (segs.length < 3 ||
        segs[0] != 'repos' ||
        segs[1] != owner ||
        segs[2] != repo) {
      return _Res.json(404, {'message': 'Not Found'});
    }
    final rest = segs.sublist(3);
    final body = bodyBytes.isEmpty ? null : jsonDecode(utf8.decode(bodyBytes));
    final raw = (accept ?? '').contains('raw');

    if (rest.isEmpty && method == 'GET') {
      return _Res.json(200, {'default_branch': branch, 'private': true});
    }
    if (rest.length >= 2 && rest[0] == 'git') {
      final kind = rest[1];
      if ((kind == 'ref' || kind == 'refs') &&
          rest.length == 4 &&
          rest[2] == 'heads' &&
          rest[3] == branch) {
        if (method == 'GET') {
          if (refMissing) return _Res.json(404, {'message': 'Not Found'});
          if (emptyRepo || _head == null) {
            return _Res.json(409, {'message': 'Git Repository is empty.'});
          }
          return _Res.json(200, {
            'object': {'sha': _head, 'type': 'commit'}
          });
        }
        if (method == 'PATCH') {
          final sha = body['sha'] as String;
          if (!_commits.containsKey(sha)) {
            return _Res.json(422, {'message': 'Object does not exist'});
          }
          if (body['force'] != true &&
              !_commits[sha]!.parents.contains(_head)) {
            return _Res.json(422, {'message': 'Update is not a fast forward'});
          }
          _previousHead = _head;
          _head = sha;
          final after = afterRefUpdate;
          if (after != null) {
            afterRefUpdate = null;
            await after();
          }
          return _Res.json(200, {
            'object': {'sha': sha}
          });
        }
      }
      if (kind == 'commits' && method == 'GET' && rest.length == 3) {
        final c = _commits[rest[2]];
        if (c == null) return _Res.json(404, {'message': 'Not Found'});
        return _Res.json(200, {
          'sha': rest[2],
          'tree': {'sha': c.tree},
          'parents': [
            for (final p in c.parents) {'sha': p}
          ],
        });
      }
      if (kind == 'commits' && method == 'POST') {
        final hook = beforeCommitCreate;
        if (hook != null) {
          beforeCommitCreate = null;
          await hook();
        }
        final sha = _newSha();
        _commits[sha] = _Commit(body['tree'] as String,
            List<String>.from(body['parents'] as List));
        commitCount++;
        return _Res.json(201, {'sha': sha});
      }
      if (kind == 'trees' && method == 'GET' && rest.length == 3) {
        final t = _trees[rest[2]];
        if (t == null) return _Res.json(404, {'message': 'Not Found'});
        final entries = <Map<String, dynamic>>[];
        final dirs = <String>{};
        for (final e in t.entries) {
          final parts = e.key.split('/');
          for (int i = 1; i < parts.length; i++) {
            dirs.add(parts.sublist(0, i).join('/'));
          }
          entries.add({
            'path': e.key,
            'mode': '100644',
            'type': 'blob',
            'sha': e.value,
            'size': _blobs[e.value]!.length,
          });
        }
        for (final d in dirs) {
          entries.add({'path': d, 'mode': '040000', 'type': 'tree'});
        }
        return _Res.json(200, {'tree': entries, 'truncated': false});
      }
      if (kind == 'trees' && method == 'POST') {
        final base = body['base_tree'] as String?;
        final tree = Map<String, String>.from(
            base == null ? <String, String>{} : (_trees[base] ?? {}));
        for (final e in body['tree'] as List) {
          final path = e['path'] as String;
          if (e['sha'] == null) {
            tree.remove(path);
          } else {
            if (!_blobs.containsKey(e['sha'])) {
              return _Res.json(422, {'message': 'Blob not found'});
            }
            tree[path] = e['sha'] as String;
          }
        }
        final sha = _newSha();
        _trees[sha] = tree;
        return _Res.json(201, {'sha': sha});
      }
      if (kind == 'blobs' && method == 'POST') {
        final sha = _newSha();
        _blobs[sha] = body['encoding'] == 'base64'
            ? base64Decode((body['content'] as String).replaceAll('\n', ''))
            : Uint8List.fromList(utf8.encode(body['content'] as String));
        return _Res.json(201, {'sha': sha});
      }
      if (kind == 'blobs' && method == 'GET' && rest.length == 3) {
        final b = _blobs[rest[2]];
        if (b == null) return _Res.json(404, {'message': 'Not Found'});
        if (raw) return _Res(200, b, contentType: 'application/octet-stream');
        return _Res.json(200,
            {'content': base64Encode(b), 'encoding': 'base64', 'size': b.length});
      }
    }
    if (rest.isNotEmpty && rest[0] == 'contents' && method == 'PUT') {
      final path = rest.sublist(1).join('/');
      final blobSha = _newSha();
      _blobs[blobSha] = base64Decode(body['content'] as String);
      final base = _head == null ? <String, String>{} : _trees[_commits[_head]!.tree]!;
      final tree = Map<String, String>.from(base)..[path] = blobSha;
      final treeSha = _newSha();
      _trees[treeSha] = tree;
      final commitSha = _newSha();
      _commits[commitSha] =
          _Commit(treeSha, _head == null ? [] : [_head!]);
      commitCount++;
      _head = commitSha;
      emptyRepo = false;
      return _Res.json(201, {
        'commit': {'sha': commitSha}
      });
    }
    return _Res.json(404, {'message': 'Not Found (fake): $method ${uri.path}'});
  }
}

class _Res {
  _Res(this.status, Object body,
      {this.contentType = 'text/plain', this.headers = const {}})
      : body = body is List<int> ? body : utf8.encode(body.toString());
  _Res.json(int status, Object json, {Map<String, String> headers = const {}})
      : this(status, utf8.encode(jsonEncode(json)),
            contentType: 'application/json', headers: headers);
  final int status;
  final List<int> body;
  final String contentType;
  final Map<String, String> headers;
}

/// Mimics a browser's HTTP cache: GitHub sends `max-age=60` on GET responses,
/// so a browser answers repeated GETs of the same URL from cache for 60 s.
class BrowserCacheClient extends http.BaseClient {
  BrowserCacheClient(this._inner);
  final http.Client _inner;
  final Map<String, http.Response> _cache = {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final key = '${request.url}|${request.headers['Accept']}';
    if (request.method == 'GET' && _cache.containsKey(key)) {
      final r = _cache[key]!;
      return http.StreamedResponse(Stream.value(r.bodyBytes), r.statusCode,
          headers: r.headers, request: request);
    }
    final response =
        await http.Response.fromStream(await _inner.send(request));
    if (request.method == 'GET' && response.statusCode == 200) {
      _cache[key] = response;
    }
    return http.StreamedResponse(
        Stream.value(response.bodyBytes), response.statusCode,
        headers: response.headers, request: request);
  }
}

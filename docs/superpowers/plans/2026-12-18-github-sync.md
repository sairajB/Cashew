# GitHub Sync Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Cashew web syncs devices and stores backups in an encrypted, private GitHub repo instead of Google Drive, and the fork deploys itself to GitHub Pages.

**Architecture:** A `GitHubStore` provides the four file operations Drive provided (list, upload, download, delete). It returns `drive.File` data objects, so the existing merge and backup UI barely change. Files are AES-GCM encrypted by `CashewCipher` before upload. Every write is a parentless commit that force-moves the branch, so the repo never accumulates history. The connection settings live in plain `SharedPreferences` keys, never in `appStateSettings`, so they don't end up inside backups.

**Tech Stack:** Flutter 3.19.6 / Dart 3.3, `http`, `cryptography` ^2.7.0, `googleapis` (only `drive.File` as a data class), GitHub REST (Git Data + Contents APIs), GitHub Actions + Pages.

**Spec:** `docs/superpowers/specs/2026-12-18-github-sync-design.md`

## Global Constraints

- Flutter **3.19.6** (matches lockfile: intl 0.18.1, flutter >=3.19.0). All commands run from `budget/` with that SDK.
- Repo layout: `cashew/manifest.json`, `cashew/check.enc`, `cashew/sync/sync-<clientID>.sqlite.enc`, `cashew/backups/<yyyyMMdd-HHmmss>-db-v<schema>-<device>.sqlite.enc`.
- Cipher file format: ASCII `CSHW1` | salt(16) | nonce(12) | ciphertext | mac(16). AES-256-GCM, PBKDF2-HMAC-SHA256, **210000** iterations.
- Credentials are stored in SharedPreferences keys `githubSyncRepo`, `githubSyncToken`, `githubSyncPassphrase`, never in `appStateSettings`.
- Every write is a commit with `parents: []`, then `PATCH refs/heads/<branch>` with `force: true`, retried up to **3** times on a lost race.
- Expense data never goes to the public fork.
- Gmail auto-import and Drive attachments keep their own optional Google sign-in, untouched (a builder's call that differs from the spec's "hide": those features keep working for anyone who wants them, and sync no longer depends on them).

## Review Focus

1. **Wrong passphrase on the second device.** Connect must fail with a clear "wrong passphrase" error and must never overwrite `check.enc`. Tested in Task 2.
2. **Brand-new empty private repo** (no commits; Git Data API returns 409). Connect must still work. Tested in Task 2.
3. **Access key revoked or expired (401).** Sync and backup show an error snackbar once, with no crash and no retry loop. Tested in Task 2 (store) and Task 4 (no-retry).
4. **Phone offline.** Network failure becomes `GitHubStoreException(code: 'network')`, and local data is untouched. Tested in Task 2.
5. **Both devices write at nearly the same time.** Both files survive, through the retry. Tested in Task 2.

---

### Task 1: CashewCipher

**Files:**
- Modify: `budget/pubspec.yaml` (add `cryptography: ^2.7.0`), `budget/pubspec.lock` (via `flutter pub get`)
- Create: `budget/lib/struct/cashewCipher.dart`
- Test: `budget/test/cashew_cipher_test.dart`

**Interfaces:**
- Produces: `class CashewCipher { CashewCipher(String passphrase, {int iterations = 210000}); Future<Uint8List> encrypt(Uint8List plain); Future<Uint8List> decrypt(Uint8List data); }`, `class WrongPassphraseException implements Exception`, `class NotCashewFileException implements Exception`.

- [ ] **Step 1: Write failing tests** (use `iterations: 1000` for speed)
  - `round trip`: `decrypt(encrypt(bytes)) == bytes` for 0 bytes and 3 MB of random data.
  - `header`: the first 5 bytes of the output are `utf8.encode('CSHW1')`; length == 5+16+12+plain+16.
  - `fresh salt and nonce`: encrypting the same plaintext twice gives different outputs.
  - `wrong passphrase`: decrypting with a different passphrase throws `WrongPassphraseException`.
  - `tampered`: flipping one ciphertext byte throws `WrongPassphraseException`.
  - `not ours`: `decrypt(utf8.encode('SQLite format 3'))` throws `NotCashewFileException`.
- [ ] **Step 2:** `flutter test test/cashew_cipher_test.dart` → FAIL (missing file).
- [ ] **Step 3: Implement** with `AesGcm.with256bits()` and `Pbkdf2(macAlgorithm: Hmac.sha256(), iterations:, bits: 256)`. Cache derived `SecretKey` per base64(salt) in a `Map` on the instance. A `SecretBoxAuthenticationError` becomes `WrongPassphraseException`.
- [ ] **Step 4:** Tests pass.
- [ ] **Step 5: Commit** `Add CashewCipher for encrypting synced files`.

### Task 2: Fake GitHub server + GitHubStore

**Files:**
- Create: `budget/test/support/fake_github.dart` (in-memory GitHub on `dart:io HttpServer`, with CORS headers `Access-Control-Allow-Origin: *`, `-Headers: *`, `-Methods: *` and OPTIONS → 204)
- Create: `budget/test/support/run_fake_github.dart` (`main`: start on port from args, default 9000, print `FAKE_GITHUB_READY <port>`)
- Create: `budget/lib/struct/githubStore.dart`
- Test: `budget/test/github_store_test.dart`

**Interfaces:**
- Consumes: `CashewCipher` (Task 1).
- Produces:
  - `class GitHubConfig { final String apiBase; final String owner; final String repo; final String token; final String passphrase; static GitHubConfig? parse({required String repoField, required String token, required String passphrase}); }`. `repoField` accepts `owner/name` (apiBase `https://api.github.com`) or `http(s)://host[:port]/owner/name` (apiBase = scheme+host+port; this is for the fake). Returns null if malformed.
  - `class GitHubStoreException implements Exception { final String code; final String message; }` with codes `unauthorized` (401/403), `not_found` (repo 404), `wrong_passphrase`, `network` (SocketException / ClientException / TimeoutException), `conflict` (retries exhausted), `http` (other).
  - `class GitHubStore { GitHubStore(GitHubConfig config, {http.Client? client, int pbkdf2Iterations = 210000}); Future<void> verify(); Future<List<drive.File>> list(); Future<drive.File> upload({required String name, required String path, required Uint8List bytes}); Future<Uint8List> download(String id); Future<void> delete(String id); }`. `drive.File.id` = repo path; `.name` = display name; `.modifiedTime` = UTC upload time; `.size` = plaintext length as a String. `list()` is sorted by modifiedTime, newest first.
  - Fake: `class FakeGitHub { static Future<FakeGitHub> start({int port = 0, String token = 'test-token'}); Uri get baseUri; String owner='me', repo='data'; bool emptyRepo; Map<String, Uint8List> get files; int commitCount; void Function()? beforeRefUpdate; Future<void> close(); }`. It implements GET `/repos/:o/:r` (default_branch `main`), GET/PATCH `/repos/:o/:r/git/refs/heads/main` and GET `/git/ref/heads/main` (409 when `emptyRepo`), GET `/git/commits/:sha`, GET `/git/trees/:sha?recursive=1`, POST `/git/blobs|trees|commits`, GET/PUT `/repos/:o/:r/contents/:path` (raw on `Accept: application/vnd.github.raw+json`; a PUT on an empty repo creates the first commit). A wrong `Authorization: Bearer` gives 401.

- [ ] **Step 1: Write failing tests** against `FakeGitHub.start()` with `pbkdf2Iterations: 1000`:
  - `verify on empty repo creates check.enc` (`emptyRepo = true`) → afterwards `files` contains `cashew/check.enc` and `cashew/manifest.json`.
  - `verify with wrong passphrase` → second store, different passphrase, throws code `wrong_passphrase`; `check.enc` bytes are unchanged.
  - `bad token` → code `unauthorized`.
  - `missing repo` → code `not_found`.
  - `network` → config apiBase `http://127.0.0.1:1` → code `network`.
  - `upload/list/download` → upload two files; `list()` returns both with names, sizes, newest first; `download(id)` equals the original bytes; the stored bytes start with `CSHW1`.
  - `overwrite same path` → upload twice to `cashew/sync/sync-a.sqlite.enc` → `list()` has one entry with the later modifiedTime.
  - `delete` → removed from `list()` and `files`.
  - `no history` → after 5 uploads, the head commit has no parents (`fake.headParents` is empty).
  - `concurrent write survives` → set `beforeRefUpdate` to perform, once, a second store's upload of `cashew/sync/sync-b.sqlite.enc`; then upload `sync-a` with the first store → both paths are in `list()`.
- [ ] **Step 2:** `flutter test test/github_store_test.dart` → FAIL.
- [ ] **Step 3: Implement GitHubStore.** Headers: `Authorization: Bearer <token>`, `Accept: application/vnd.github+json`, `X-GitHub-Api-Version: 2022-11-28`. The default branch is read once from GET repo. The write algorithm (shared by upload and delete):

```
for attempt in 1..3:
  head = GET ref (409/404 → bootstrap via contents PUT of manifest, then continue)
  tree = GET commit(head).tree ; entries = GET tree recursive
  manifest = read cashew/manifest.json (missing → {"files":{}})
  apply change to manifest + build tree entries (new blob shas / sha:null for delete)
  newTree = POST trees {base_tree: tree, tree: entries}
  commit  = POST commits {message, tree:newTree, parents: []}
  if GET ref != head: continue          # someone wrote meanwhile; rebuild on theirs
  PATCH ref {sha: commit, force: true}
  return
throw GitHubStoreException('conflict')
```

  `verify()`: GET repo (404 → `not_found`). Then if `cashew/check.enc` exists, decrypt it and expect the text `cashew-check-v1` (a failure → `wrong_passphrase`); otherwise write it.
- [ ] **Step 4:** Tests pass.
- [ ] **Step 5: Commit** `Add encrypted GitHub file store with fake GitHub for tests`.

### Task 3: Connection settings

**Files:**
- Create: `budget/lib/struct/cloudSync.dart`
- Test: `budget/test/cloud_sync_config_test.dart`

**Interfaces:**
- Consumes: `GitHubConfig`, `GitHubStore` (Task 2); the global `sharedPreferences` (`lib/struct/settings.dart`).
- Produces: `GitHubConfig? loadCloudConfig()`, `Future<void> saveCloudConfig(GitHubConfig c, String repoField)`, `Future<void> clearCloudConfig()`, `bool isCloudConnected()`, `GitHubStore? getCloudStore()` (cached per config), `String cloudRepoLabel()` (the repoField as typed), `String describeCloudError(Object e)` (user-facing text per code; English, plain).

- [ ] **Step 1: Failing tests** with `SharedPreferences.setMockInitialValues({})`: `isCloudConnected()` is false when empty; true after save; false after clear; save → load round-trips every field; `getCloudStore()` returns the same instance twice and null when cleared.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS.
- [ ] **Step 5: Commit** `Add GitHub sync connection settings`.

### Task 4: Backups on GitHub

**Files:**
- Modify: `budget/lib/widgets/accountAndBackup.dart` (`createBackup`, `createBackupInBackground`, `deleteRecentBackups`, `deleteBackup`, `loadBackup`, `getDriveFiles`, `BackupManagement` state, `saveDriveFileToDevice`, `signInAndSync`)

**Interfaces:**
- Consumes: Task 3 functions, `GitHubStore`.
- Produces (signatures that later tasks call):
  - `Future<void> createBackup(context, {bool? silentBackup, bool deleteOldBackups = false, String? clientIDForSync})`, unchanged.
  - `Future<void> deleteBackup(GitHubStore store, String fileId)`.
  - `Future<void> loadBackup(BuildContext context, GitHubStore store, drive.File file)`.
  - `Future<(GitHubStore?, List<drive.File>?)> getDriveFiles()`.
  - `Future<bool> saveDriveFileToDevice({required BuildContext boxContext, required GitHubStore driveApi, required drive.File file})` (keep the param name `driveApi` to limit churn, or rename at every call site).
  - `Future<bool> signInAndSync(BuildContext context, {required dynamic Function() next})` now: if `!isCloudConnected()` → return false; otherwise syncData → createBackupInBackground.

- [ ] **Step 1:** Swap each `drive.DriveApi` use for `getCloudStore()`. Sync uploads go to path `cashew/sync/${getCurrentDeviceSyncBackupFileName(clientIDForSync:)}.enc` with that name. Backups go to `cashew/backups/<yyyyMMdd-HHmmss UTC>-db-v$schemaVersionGlobal-${getCurrentDeviceName()}.sqlite.enc`, with name `db-v$schemaVersionGlobal-${getCurrentDeviceName()}.sqlite`.
- [ ] **Step 2:** Replace the `googleUser`/`signInGoogle` gates in these functions with `isCloudConnected()`. Replace `DetailedApiRequestError 401 → refreshGoogleSignIn()` with `openSnackbar(describeCloudError(e))` and return: no retry, no recursion (this is Review Focus 3).
- [ ] **Step 3:** `flutter analyze lib/widgets/accountAndBackup.dart` → no new errors.
- [ ] **Step 4: Commit** `Store backups in GitHub instead of Google Drive`.

### Task 5: Sync on GitHub

**Files:**
- Modify: `budget/lib/struct/syncClient.dart`, `budget/lib/widgets/navigationFramework.dart` (lines ~305-345, ~466), `budget/lib/widgets/pullDownToRefreshSync.dart:15-20`

**Interfaces:**
- Consumes: Task 3 and Task 4 signatures.

- [ ] **Step 1:** In `createSyncBackup` and `_syncData`, use `getCloudStore()`. Gate on `isCloudConnected()` instead of `hasSignedIn`/`googleUser`. Drop the web-only `!entireAppLoaded && webForceLoginPopupOnLaunch` early return, since there is no popup now; keep the `entireAppLoaded` guard only for `createBackupInBackground`. `createSyncBackup` calls `createBackup(null, silentBackup: true, deleteOldBackups: true, clientIDForSync: clientID)`, which overwrites the same path, so drop the list-and-delete step.
- [ ] **Step 2:** `navigationFramework.dart`: the auto-sync listener condition becomes `runningCloudFunctions == false && isCloudConnected()`. In `runAllCloudFunctions`'s catch, a `GitHubStoreException` → snackbar via `describeCloudError`; remove the `refreshGoogleSignIn` retry path for it. `runForceSignIn` stays (it only acts if a Google sign-in ever happened).
- [ ] **Step 3:** `pullDownToRefreshSync.dart`: replace `appStateSettings["hasSignedIn"] != false && ... && googleUser != null` with `isCloudConnected() && appStateSettings["backupSync"] == true`.
- [ ] **Step 4:** `flutter analyze` → no new errors (compare with the baseline count recorded before Task 4).
- [ ] **Step 5: Commit** `Sync devices through GitHub instead of Google Drive`.

### Task 6: Sync setup screen

**Files:**
- Create: `budget/lib/widgets/githubSyncSetup.dart`
- Modify: `budget/lib/pages/accountsPage.dart` (not-connected and connected header, ~lines 40-200), `budget/lib/widgets/accountAndBackup.dart` (`GoogleAccountLoginButton` build), `budget/lib/pages/onBoardingPage.dart:455-480`
- Test: `budget/test/github_sync_setup_test.dart`

**Interfaces:**
- Consumes: `GitHubConfig.parse`, `GitHubStore.verify`, `saveCloudConfig`, `clearCloudConfig`, `describeCloudError`, `signInAndSync`.
- Produces: `class GitHubSyncSetupForm extends StatefulWidget { const GitHubSyncSetupForm({super.key, required this.onConnected}); final Future<void> Function() onConnected; }`.

- [ ] **Step 1: Failing widget test**, using `FakeGitHub` and `SharedPreferences` mock. Pump the form, enter `"${fake.baseUri}/me/data"`, `test-token`, and `pass`, then tap `Connect` → `isCloudConnected()` is true and `onConnected` was called once. A second test uses the wrong token → the text `describeCloudError(unauthorized)` is shown and the device is not connected. (If `appStateSettings`/`easy_localization` dependencies make the widget untestable in isolation, the form takes plain `String` labels and the test covers just the form.)
- [ ] **Step 2:** FAIL.
- [ ] **Step 3: Implement the form.** It has three `TextField`s: "Private repo (owner/name)"; "Access key" (obscured, with helper text "Fine-grained token with Contents: read & write on this repo only"); and "Passphrase" (obscured, with helper text "Use the same passphrase on every device. It can't be recovered."). There's a `Connect` button with a spinner while busy, and error text below it.
- [ ] **Step 4: Wire it in.**
  - `accountsPage.dart`: when `!isCloudConnected()`, show the form; its `onConnected` calls `signInAndSync`, then refreshes. When connected, show a cloud icon, the title "GitHub sync", `cloudRepoLabel()` as the subtitle, and a `Disconnect` button that calls `clearCloudConfig()`, then refreshes (the rest of the page stays as it is).
  - `GoogleAccountLoginButton`: shows the label "Sync" with `Icons.cloud_sync_rounded`/`_outlined` and always opens `AccountsPage`, with no Google login.
  - Onboarding: the Google button opens `AccountsPage`.
- [ ] **Step 5:** The tests and `flutter analyze` pass.
- [ ] **Step 6: Commit** `Replace Google sign-in with GitHub sync setup`.

### Task 7: GitHub Pages deploy

**Files:**
- Create: `.github/workflows/deploy-pages.yml`
- Delete: `.github/workflows/firebase-hosting-pull-request.yml`

- [ ] **Step 1:** The workflow runs on push to `main` and on `workflow_dispatch`. It has `permissions: contents: read, pages: write, id-token: write`, uses `subosito/flutter-action@v2` (`flutter-version: 3.19.6`, `channel: stable`), runs `flutter pub get` and `flutter build web --release --base-href /Cashew/` with working-directory `budget`, then `actions/upload-pages-artifact@v3` (path `budget/build/web`) and `actions/deploy-pages@v4`.
- [ ] **Step 2:** Local check: `flutter build web --release --base-href /Cashew/` succeeds.
- [ ] **Step 3: Commit** `Deploy web app to GitHub Pages`.

### Task 8: End-to-end check (two "devices")

- [ ] **Step 1:** `dart run test/support/run_fake_github.dart 9000` → prints `FAKE_GITHUB_READY 9000`.
- [ ] **Step 2:** Build with `--base-href /` and serve `build/web` on port 8081. Device A is `http://localhost:8081`, and device B is `http://127.0.0.1:8081` (different origins, so separate storage).
- [ ] **Step 3:** On both, Sync setup gets `http://127.0.0.1:9000/me/data`, `test-token`, and `pass`. On A, add the transaction "E2E coffee 4.50". On B, pull to refresh or tap sync → "E2E coffee" appears.
- [ ] **Step 4:** On B, tap Backup now → it shows in A's backup list. On A, restore it → the app reloads with the data.
- [ ] **Step 5:** On B, enter the wrong passphrase → the error appears and B is not connected.

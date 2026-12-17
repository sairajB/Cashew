// The GitHub sync connection for this device. Kept in plain SharedPreferences
// keys (not appStateSettings) so it is never written into backups.
import 'package:budget/struct/databaseGlobal.dart';
import 'package:budget/struct/githubStore.dart';

const String _repoKey = 'githubSyncRepo';
const String _tokenKey = 'githubSyncToken';
const String _passphraseKey = 'githubSyncPassphrase';

GitHubStore? _cachedStore;
String? _cachedFor;

GitHubConfig? loadCloudConfig() {
  final repo = sharedPreferences.getString(_repoKey);
  final token = sharedPreferences.getString(_tokenKey);
  final passphrase = sharedPreferences.getString(_passphraseKey);
  if (repo == null || token == null || passphrase == null) return null;
  return GitHubConfig.parse(
      repoField: repo, token: token, passphrase: passphrase);
}

Future<void> saveCloudConfig(GitHubConfig config, String repoField) async {
  await sharedPreferences.setString(_repoKey, repoField.trim());
  await sharedPreferences.setString(_tokenKey, config.token);
  await sharedPreferences.setString(_passphraseKey, config.passphrase);
}

Future<void> clearCloudConfig() async {
  await sharedPreferences.remove(_repoKey);
  await sharedPreferences.remove(_tokenKey);
  await sharedPreferences.remove(_passphraseKey);
  _cachedStore = null;
  _cachedFor = null;
}

bool isCloudConnected() => loadCloudConfig() != null;

GitHubStore? getCloudStore() {
  final config = loadCloudConfig();
  if (config == null) {
    _cachedStore = null;
    _cachedFor = null;
    return null;
  }
  final key = [
    config.apiBase,
    config.owner,
    config.repo,
    config.token,
    config.passphrase
  ].join('\u0000');
  if (_cachedStore == null || _cachedFor != key) {
    _cachedStore = GitHubStore(config);
    _cachedFor = key;
  }
  return _cachedStore;
}

/// The repo as the user typed it, e.g. "me/cashew-data".
String cloudRepoLabel() => sharedPreferences.getString(_repoKey) ?? '';

String describeCloudError(Object e) {
  if (e is GitHubStoreException) {
    switch (e.code) {
      case 'unauthorized':
        return 'GitHub rejected the access key. It may have expired: create a new one and enter it in Sync setup.';
      case 'not_found':
        return 'Could not find that repo. Check the name, and that the access key has access to it.';
      case 'wrong_passphrase':
        return 'Wrong passphrase. Use the same passphrase as on your other devices.';
      case 'network':
        return 'Could not reach GitHub. Check your internet connection and try again.';
      case 'rate_limited':
        return 'GitHub is limiting how often this device can sync. It will work again in a few minutes.';
      case 'repo_not_empty':
        return 'That repo already has other files in it. Create a new, empty private repo for Cashew.';
      case 'conflict':
        return 'Another device was syncing at the same moment. Try again.';
      default:
        return 'Sync with GitHub failed: ${e.message}';
    }
  }
  return 'Sync failed: $e';
}

String? _lastReportedCloudError;

/// Automatic syncs run on every change; show a given problem once, not on
/// every attempt, until a sync succeeds again.
bool shouldReportCloudError(Object e) {
  final message = describeCloudError(e);
  if (message == _lastReportedCloudError) return false;
  _lastReportedCloudError = message;
  return true;
}

void markCloudSuccess() => _lastReportedCloudError = null;

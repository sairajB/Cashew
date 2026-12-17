import 'package:budget/struct/cloudSync.dart';
import 'package:budget/struct/githubStore.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

/// Connects this device to the private GitHub repo used for sync and backups.
class GitHubSyncSetupForm extends StatefulWidget {
  const GitHubSyncSetupForm({
    super.key,
    required this.onConnected,
    this.client,
    this.pbkdf2Iterations = 210000,
  });

  final Future<void> Function() onConnected;

  /// For tests only.
  final http.Client? client;
  final int pbkdf2Iterations;

  @override
  State<GitHubSyncSetupForm> createState() => _GitHubSyncSetupFormState();
}

class _GitHubSyncSetupFormState extends State<GitHubSyncSetupForm> {
  final TextEditingController _repo = TextEditingController();
  final TextEditingController _token = TextEditingController();
  final TextEditingController _passphrase = TextEditingController();
  bool _busy = false;
  bool _showSecrets = false;
  String? _error;

  @override
  void dispose() {
    _repo.dispose();
    _token.dispose();
    _passphrase.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final config = GitHubConfig.parse(
      repoField: _repo.text,
      token: _token.text,
      passphrase: _passphrase.text,
    );
    if (config == null) {
      setState(() =>
          _error = 'Fill in all three fields. The repo looks like owner/name.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await GitHubStore(config,
              client: widget.client, pbkdf2Iterations: widget.pbkdf2Iterations)
          .verify();
      await saveCloudConfig(config, _repo.text);
      if (!mounted) return;
      setState(() => _busy = false);
      await widget.onConnected();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = describeCloudError(e);
      });
    }
  }

  InputDecoration _decoration(String label, String helper) => InputDecoration(
        labelText: label,
        helperText: helper,
        helperMaxLines: 3,
        border: const OutlineInputBorder(),
      );

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 480),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Sync with GitHub',
                style: Theme.of(context).textTheme.titleLarge,
                textAlign: TextAlign.center),
            const SizedBox(height: 6),
            Text(
              'Your data is encrypted with your passphrase, then stored in a private GitHub repo. Enter the same details on each device.',
              style: Theme.of(context).textTheme.bodyMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 18),
            TextField(
              key: const ValueKey('github-sync-repo'),
              controller: _repo,
              enabled: !_busy,
              autocorrect: false,
              decoration: _decoration('Private repo',
                  'owner/name, e.g. yourname/cashew-data'),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('github-sync-token'),
              controller: _token,
              enabled: !_busy,
              autocorrect: false,
              obscureText: !_showSecrets,
              decoration: _decoration('Access key',
                  'Fine-grained token with Contents: read & write on this repo only'),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('github-sync-passphrase'),
              controller: _passphrase,
              enabled: !_busy,
              autocorrect: false,
              obscureText: !_showSecrets,
              decoration: _decoration('Passphrase',
                  "Use the same passphrase on every device. It can't be recovered."),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _showSecrets,
              onChanged: (v) => setState(() => _showSecrets = v ?? false),
              title: const Text('Show access key and passphrase'),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                  textAlign: TextAlign.center,
                ),
              ),
            FilledButton(
              key: const ValueKey('github-sync-connect'),
              onPressed: _busy ? null : _connect,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: _busy
                    ? const SizedBox(
                        height: 20,
                        width: 20,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('Connect'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

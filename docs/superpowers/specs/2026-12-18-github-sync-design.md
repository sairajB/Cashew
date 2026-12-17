# Google-free sync and backups (GitHub storage) — design

## Why
The owner uses the Cashew web app on a phone and a laptop. Sync and backups go
through Google sign-in, which on the web keeps expiring or asking you to sign in
again, so sync quietly stops. Goal: the two devices stay in sync, and backups keep
working, with no Google sign-in.

## Goals
- Sync between devices on the owner's own build of the web app, without Google.
- Backups (create, list, restore, delete, "keep last N", auto backups) without Google.
- Data encrypted before it leaves the device.
- The app is built and hosted for free from the fork (GitHub Pages), with no local
  tooling needed.

## Non-goals
- Gmail auto-import of transactions and Drive photo attachments (these need
  Google; they are hidden in this build).
- Shared budgets (Firebase), which are left as-is and unused.
- Changing how Cashew merges data. Its existing merge logic is kept unchanged.

## Anti-goals
- Expense data ever landing in the public fork, or anywhere unencrypted.
- Sync silently failing. Errors must show the same "syncing failed" popup as today.

## Approaches considered
1. **Private GitHub repo (chosen by owner).** No new account; reuses the owner's
   GitHub. Costs: an access key stored on each device; repo history needs keeping
   small.
2. **Cloudflare Worker + R2.** Clean overwrite semantics, but needs a new account
   and setup.
3. **Manual export/import of backup files.** Already exists; that is the friction
   the owner wants gone.

## How today's sync works (kept)
Each device uploads its whole SQLite DB as `sync-<clientID>.sqlite` to a hidden
Drive folder. Other devices download each file newer than the last time they
synced with that client, and merge rows modified since then (`syncClient.dart`).
Backups are `db-v<schema>-<device>.sqlite` files in the same folder
(`accountAndBackup.dart`). Drive is used only as a file store: list, upload,
download, delete, with modified times.

## Design
- **`GitHubStore`** (new, `lib/struct/githubStore.dart`) gives the file-store
  operations the code needs: `list()` → files with id, name, modifiedTime, size;
  `upload(name, bytes, {replaceId})`; `download(id)`; `delete(id)`. It returns
  `drive.File` objects (googleapis' plain data class) so the existing UI and merge
  code keep working with few changes.
- **Storage layout** in the private repo, on its default branch:
  `cashew/manifest.json` (id → name, modifiedTime, size), `cashew/check.enc`
  (passphrase check), `cashew/sync/sync-<clientID>.sqlite.enc`,
  `cashew/backups/<timestamp>-db-v<schema>-<device>.sqlite.enc`.
- **No history growth:** every write builds the new tree (blob → tree) and commits
  it with **no parent**, then force-moves the branch. So the repo only ever holds
  the current files and old blobs become unreachable. To handle two devices
  writing at once: after writing, read the branch back. If our commit is not the
  head, rebuild from the new head and retry (up to 3 times).
- **Encryption:** AES-256-GCM, key from PBKDF2-HMAC-SHA256 (passphrase, random
  16-byte salt per file, 210k iterations), via the `cryptography` package (uses
  Web Crypto in the browser). File format: `CSHW1` | salt(16) | nonce(12) |
  ciphertext | mac(16). Derived keys are cached per salt for the session.
- **Settings → Sync setup** replaces "Sign in with Google": fields for repo
  (`owner/name`), access token (fine-grained, contents read/write on that one repo),
  and passphrase. "Connect" checks the repo can be reached, then creates or
  verifies `check.enc` (wrong passphrase → clear error). The values are saved in
  the app's local settings on that device. "Disconnect" clears them. Once
  connected, the same sync and backup screens and settings as today appear.
- **Signed-in state:** `hasSignedIn` now means "GitHub storage connected". The
  places that checked `googleUser` check `isCloudConnected()` instead. The sidebar
  and settings button shows "Sync" with a cloud icon.
- **Sync** runs at the same points as today (app open, after changes when "sync
  every change" is on, pull-to-refresh, manual). Modified times come from the
  manifest.
- **Hosting:** a GitHub Actions workflow on the fork builds
  `flutter build web --base-href /Cashew/` and deploys to GitHub Pages on each push
  to `main`. The upstream Firebase preview workflow is removed.

## Migrating the owner's data (one time)
The new site has its own browser storage. On the official site: export a backup
file (Settings → Backup → export). On the new site: import it, then connect Sync
setup on both devices.

## Constraints
- The fork is public: only code goes there. Data goes to a separate **private** repo.
- api.github.com allows browser requests (CORS) with a token.
- The blob API reads files up to 100 MB; Cashew databases are a few MB.

## Left to the builder
Exact UI copy and layout of Sync setup; how retries and backoff are tuned; how
Gmail and attachment entry points are hidden.

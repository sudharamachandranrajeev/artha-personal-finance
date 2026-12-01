# How Artha keeps your money data safe

Plain-English first, technical detail after each part. To report a security problem, open a
private security advisory on GitHub rather than a public issue.

## In short

- Your books are encrypted on every device. Without the key, the database file is unreadable.
- The key is kept in your system's own keychain, not in a file.
- Sync is optional. When it is on, data is encrypted before it leaves the device, and the server
  cannot read it.
- AI help is optional and off by default. Nothing is sent to a cloud AI until you have seen and
  approved the exact text.
- Statement files are read on the device. Readers make no network calls.

## On the device

**What it means for you:** if someone copies the Artha database off your computer or phone, they
get scrambled bytes.

**Technical detail:**

- The database is SQLite3MultipleCiphers (bundled through the `sqlite3` build hook, see
  `pubspec.yaml`), opened with a random 256-bit key.
- The key lives in the platform keychain through `flutter_secure_storage`: Android Keystore,
  Windows Credential Manager (DPAPI), or libsecret on Linux. It is never written to disk by
  Artha.
- An optional app lock PIN is hashed with Argon2id and a random salt.
- Receipts (photos and PDFs attached to a transaction) are stored as separate files, encrypted
  with XChaCha20-Poly1305 under a key derived (HKDF-SHA256) from the database key. The receipt's
  id is bound in as associated data, and a SHA-256 of the original is checked on opening, so a
  swapped or damaged file is refused. They are decrypted in memory to show them, never written
  out in clear.
- Receipt files never sync and never leave the device that added them. Only a small record syncs
  (end-to-end encrypted like every other row): which device holds it, its name, size and type.
  Other devices show "Saved on <device>" instead of opening it.

## Sync

**What it means for you:** the sync server, even if it is hacked, holds only scrambled data.
Only your devices, with your password or recovery key, can read it. If you lose both, nobody can
recover the data.

**Technical detail (from `brahma_core/security/crypto.dart`):**

```text
password --Argon2id--> master --HKDF--> auth secret (server login)
                                   \--> key-encryption key, which wraps a random data key
recovery key -----------------------------> also wraps the same data key
data key --XChaCha20-Poly1305--> every change before upload
```

- Argon2id at OWASP's minimum profile (19 MiB, 2 passes). Sync passwords must be at least 12
  characters.
- The server sees account metadata, change sizes and timing, not balances, payees or amounts.
- Use HTTPS to reach the server. A private Tailscale address with HTTPS is the documented setup.

## Importing statements

**What it means for you:** a statement file cannot make Artha run programs, reach the internet,
or read other files.

**Technical detail:**

- Readers are pure Dart. They run no shell commands and open no network connections.
- XML (camt, xlsx, ods) is parsed by `package:xml`, which does not fetch external entities or
  DTDs.
- Zip parts are capped at 50 MB each, so a "zip bomb" is refused. The sheet path inside an xlsx
  must not contain `..`.
- The HTML table reader is a single linear pass. A test feeds it 200,000 unclosed tags and
  checks that it finishes quickly.
- Parsing runs in a background isolate, so a hostile file can at worst fail its own import.
- Nothing is imported when a check fails. The user sees why.

### From Paperless-ngx

**What it means for you:** Artha talks only to the Paperless server you enter, and only when you
press **From Paperless**. Your token stays in this device's keychain.

**Technical detail (`lib/modules/finance/import/paperless.dart`):**

- HTTPS is required. Plain `http://` is allowed only for this machine and Tailscale addresses
  (100.64.0.0/10, `*.ts.net`), where WireGuard already encrypts the traffic.
- Addresses with a user name, password, `?` or `#` part are refused.
- Redirects are not followed, and "next page" links are followed only on the same server, so
  the token cannot be sent anywhere else.
- Downloads stop at 20 MB. The file name from the server is used for display only, never as a
  path. The file then goes through the same readers and checks as a file you pick.

## AI providers

**What it means for you:** AI is off until you switch it on. With a local model (Ollama) your
data never leaves the machine. With a cloud model, you see exactly what will be sent and approve
it each time. AI can only suggest; you decide.

**Technical detail (`lib/modules/finance/ai`):**

- Providers: local Ollama; cloud APIs (Claude, OpenAI, Gemini, OpenRouter, custom compatible
  endpoints) with an API key kept in the keychain; desktop subscription tools (Claude Code, Codex
  CLI, Antigravity CLI).
- Cloud requests show a preview the user approves before sending.
- Subscription tools run with the narrowest mode each offers (no tools, read-only, or plan
  mode), in an empty temporary folder, with the prompt on standard input. Codex's read-only mode
  can still read files on disk; the README FAQ says so.
- An activity log records counts only (when, which provider, how many items), never content.

## Network calls Artha makes on its own

- Exchange rates, and public UK rates and headlines for Insights. These can be switched off in
  **Settings → News and rates**. Nothing about you is sent.
- Update checks against this repository's GitHub releases.
- Your own Paperless-ngx server, only when you press **From Paperless** on the import screen.

## Development practice

- Tests use made-up data only. Real statements never enter the repository.
- Every push is scanned for secrets (gitleaks) and personal data, and reviewed for injection,
  unsafe file handling and unexpected network calls.

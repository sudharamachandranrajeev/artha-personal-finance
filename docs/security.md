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
- A receipt's file is deleted at once when you remove it on the device that holds it. When the
  receipt is removed on another device, or its transaction is deleted, the file is kept for 30
  days in case the transaction comes back (Undo, or a newer edit from another device). A synced
  record can only name a file by a plain id, so it cannot point outside the receipts folder.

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

- Readers are pure Dart and open no network connections. The only programs Artha starts while
  importing are the text-recognition engines for scans (below), with fixed arguments and no shell.
- XML (camt, xlsx, ods) is parsed by `package:xml`, which does not fetch external entities or
  DTDs.
- Zip parts are capped at 50 MB each, so a "zip bomb" is refused. The sheet path inside an xlsx
  must not contain `..`.
- The HTML table reader is a single linear pass. A test feeds it 200,000 unclosed tags and
  checks that it finishes quickly.
- Parsing runs in a background isolate, so a hostile file can at worst fail its own import.
- Nothing is imported when a check fails. The user sees why.

### Scanned statements and photos

**What it means for you:** a scan or photo is read on your own device. The picture is not sent
anywhere and is not saved to disk. A scan imports only when its printed balances add up, so a
misread figure cannot slip into your books.

**Technical detail (`lib/modules/finance/import/ocr.dart`):**

- Each platform's own text recognition: Windows' built-in `Windows.Media.Ocr`, Google ML Kit's
  bundled Latin model on Android, and tesseract on Linux. None downloads models or calls a server.
- Pictures go to the engine in memory: base64 on Windows PowerShell's stdin, a PGM on tesseract's
  stdin, NV21 bytes to ML Kit. No temporary image files.
- Windows PowerShell is started by its full path under `%SystemRoot%`, never from `PATH`, with a
  fixed script; the picture is data, never code. tesseract is run without a shell.
- ML Kit's usage-metrics transport (`TransportBackendDiscovery`) is removed from the Android
  manifest, so it uploads nothing. Recognition runs on the phone either way.
- A page is read at 300 dpi, or smaller if that would make a side over 4,000 pixels, so a PDF
  that declares a giant page cannot exhaust memory. A scan over 40 pages is refused.
- tesseract is run from the system's own install (`/usr/bin`, `/usr/local/bin`, NixOS's system
  profile) before `PATH`, so a program dropped in a user folder on `PATH` is not run instead.
- Scans have no "I have checked it" override: unlike a text PDF without balances, a scan imports
  only when every printed figure agrees with the rows. Figures the engine was unsure of, or that
  Artha corrected (O read for 0, a pound sign read as E, a figure split at its commas), are
  listed for the user to check.
- A scan must print an opening balance and a closing balance. Without them its first rows, or
  rows it missed at the end, have nothing to be checked against, so it is refused.
- Any PDF, scanned or not: a row counts as checked only when a printed figure pins it. Opening
  plus rows against the closing, or both money-in and money-out totals, pin every row. Otherwise
  consecutive balances pin the rows between them, a printed opening pins the rows before the
  first balance (an opening worked back from them would "agree" whatever they say), and rows
  after the last balance are unchecked. The user must confirm unchecked rows before importing; a
  merged batch is verified only when every statement in it is.

### Shared with Artha (Android)

**What it means for you:** a file another app shares with Artha is read straight into Artha's
memory for the import screen. It is not copied to storage, and another app cannot use a share to
change or read Artha's own files.

**Technical detail (`MainActivity.kt`, `lib/modules/finance/ui/share_intake.dart`):**

- Artha's own code receives `SEND` and `SEND_MULTIPLE`; no third-party plugin is involved. The
  files are read from their `content://` addresses on one background thread, at most 24 files of
  20 MB each and 50 MB in all, and handed to Dart as bytes. Running out of memory refuses the
  share, not the app. Malformed shares are ignored, and a share is not delivered again when Artha
  is reopened from Recents or restored.
- The sending app's file name is only a label: it is cut to a plain name and never used as a
  path. This blocks the "Dirty Stream" attack, where a crafted name such as
  `../shared_prefs/x` makes an app overwrite its own files.
- `file://` addresses, another user's providers (`0@authority`) and Artha's own providers
  (looked up by owner, not by name) are refused, so a share cannot make Artha read its private
  files.
- The import screen opens behind the app lock like everything else.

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

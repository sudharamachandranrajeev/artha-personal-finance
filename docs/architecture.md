# How Artha is built

This page is for developers and curious users. It explains where your data lives, how a bank
statement becomes entries in your books, and how devices stay in step. For the security side,
see [security.md](security.md).

## The big picture

```mermaid
flowchart TB
    subgraph Device["Each device (Windows, Linux, Android)"]
        UI["Screens<br/>lib/modules/finance/ui"] --> Ledger["Ledger<br/>double-entry rules"]
        Import["Statement import<br/>lib/modules/finance/import"] --> Ledger
        Insights["Insights and forecast<br/>lib/modules/finance/insights"] --> Ledger
        AI["AI suggestions (optional)<br/>lib/modules/finance/ai"] -.drafts only.-> UI
        Ledger --> DB[("Encrypted database<br/>SQLite3MultipleCiphers")]
        DB --> Outbox["Change outbox<br/>brahma_core"]
    end
    Outbox -->|"encrypted changes"| Server[("Sync server<br/>(optional)")]
    Server -->|"encrypted changes"| Outbox
```

- **One code base.** Flutter for every platform. Shared plumbing (keys, database opening, sync,
  updates, settings cards) comes from `brahma_core` in the Brahma life suite repository.
- **Books first.** Every money movement is a double-entry transaction: postings that add to zero.
  The `Ledger` class (`lib/modules/finance/domain/ledger.dart`) refuses anything that does not
  balance. Screens, import and AI all go through it.
- **Offline first.** The device database is the source of truth. Sync is optional and only moves
  encrypted changes between your own devices.

## Folders

| Folder | What lives there |
|---|---|
| `lib/app` | Start-up, session (keys and database), settings, onboarding |
| `lib/db` | Drift tables and the generated database code |
| `lib/modules/finance/domain` | Accounts, entries, postings, the ledger rules |
| `lib/modules/finance/import` | Statement readers and the import service |
| `lib/modules/finance/reports` | Balance sheet, income statement, monthly flows |
| `lib/modules/finance/insights` | Metrics, risk checks, recurring detection, the 90-day forecast |
| `lib/modules/finance/ai` | Optional AI providers and suggestion helpers |
| `lib/modules/finance/ui` | Screens and widgets |
| `test/` | Unit and integration tests, all with made-up data |

## From a statement to your books

```mermaid
flowchart LR
    F["File"] --> D["Decode<br/>(encoding, zip)"]
    D --> R["Reader<br/>(per format)"]
    R --> G{"Gates"}
    G -->|"problem"| Stop["Stop and explain"]
    G -->|"unclear"| Ask["Ask the user"]
    G -->|"clear"| P["Plan<br/>(match, dedupe, tie-out)"]
    P --> Review["Review screen"]
    Review --> C["Commit<br/>(one batch)"]
```

1. **Decode.** `decodeStatement` handles UTF-8, UTF-16 (with or without a byte-order mark) and
   Windows-1252. `readZip` opens `.xlsx`, `.ods` and zipped statements, with a 50 MB cap per part.
2. **Read.** One reader per format, each returning a `ParsedStatement` (lines, balances, checks,
   warnings, problems):

   | Format | Reader |
   |---|---|
   | CSV, TSV, Excel, ODS, HTML tables | `csv_statement.dart` with `spreadsheet.dart` for the sheet formats |
   | OFX, QFX, QIF | `ofx_qif.dart` |
   | camt.053 / 052 / 054 | `camt.dart` |
   | MT940 / MT942 | `mt940.dart` |
   | Text PDFs | `pdf_text.dart` (words and positions) and `pdf_statement.dart` (the table) |

   Readers run in a background isolate (`background.dart`), so the screen stays smooth on large
   files.
3. **Gates.** A statement is stopped, not guessed, when something does not add up:
   - the running balance breaks on any row (the first broken row is named);
   - opening balance plus lines does not equal the closing balance (camt, MT940, PDF);
   - an amount or date on a transaction row cannot be read;
   - dates such as 03/04/2026 could be day-first or month-first and nothing in the file settles
     it (the user is asked);
   - more than one currency is in a single-currency file.
4. **Plan.** `ImportService.planFor` matches lines against what is already in the books: the
   same bank reference, the same date and amount (each existing entry used once, so two real
   £3.50 coffees stay two), transfers between your own accounts, and entries you typed by hand.
   It also checks that the account balance after the import would equal the statement's
   closing balance.
5. **Commit.** `Ledger.saveEntries` writes every new entry in one database transaction and one
   batch. 10,000 rows commit in about a second on a desktop.

The proof lives in `test/import_roundtrip_test.dart`. Made-up ledgers are written in every
format, read back, and must match to the penny, in order. Overlapping files in mixed formats must
add nothing twice.

## Sync

- Every change stamps a hybrid logical clock and goes into an outbox (`brahma_core`).
- With sync on, the outbox is encrypted on the device and sent to the user's own sync server
  (PocketBase, at home or on a rented server reached over Tailscale). The server stores and
  forwards ciphertext only.
- Other devices pull, decrypt and merge. The newest change wins per row; when two devices
  edit the same row at once, the other version is kept so nothing is silently lost.

## The forecast

`forecastCash` (`lib/modules/finance/insights/forecast.dart`) projects liquid money for the next
90 days:

- Recurring payments and income are placed on their own schedule.
- One-off items the user planned are added on their dates.
- Spending that is not on a schedule is spread evenly.
- Income that is not on a schedule is also spread evenly. It is taken from the lowest recent
  month, so the forecast never counts on more than the worst month brought in.

## AI (optional)

AI helpers suggest; they never change the books by themselves. Every suggestion is a draft the
user applies or ignores, and the ledger rules still apply. Details of what is sent, and when, are
in [security.md](security.md#ai-providers).

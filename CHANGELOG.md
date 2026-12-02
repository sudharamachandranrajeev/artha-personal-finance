# Changelog

## 0.2.0-beta.23

- **Security**: "Share to Artha" is now handled by Artha's own Android code. Shared files are read
  into memory only, and a sending app can no longer use a crafted file name to overwrite Artha's
  files (the "Dirty Stream" flaw in the sharing plugin, which is removed). Found in review before
  release; no released version had it.
- **Security**: a scan must print an opening and a closing balance to import, so a misread first
  row cannot shift a worked-out opening balance and still pass. Giant PDF pages are read at a
  capped size, scans over 40 pages are refused, and tesseract runs from the system install first.
- Any PDF: rows no printed balance or total checks (before the first balance when no opening is
  printed, or after the last one when no closing is) are now named as unchecked, and you confirm
  them before importing. Several statements imported together count
  as checked only when each one is.
- Receipts: a deleted transaction's receipt file is kept 30 days, so Undo or a newer edit from
  another device brings it back intact. Receipt records from sync can only name files inside the
  receipts folder.
- **Scanned statements and photos**: import a scanned PDF, or photos of a paper statement's pages.
  Artha reads them on the device (Windows' built-in text recognition, ML Kit on Android,
  tesseract on Linux) and imports a scan only when its printed balances add up. Rows it was unsure
  of are listed to check against the paper. The Linux installer now offers tesseract.
- Scans: a figure that text recognition splits at its commas ("1" "4," "785.28") is joined back
  and listed to check. New round-trip proof: random multi-page PDF statements read back exactly,
  and their scans are exact whenever they pass the balance check.
- **Drop statements on the window** (Windows, Linux) to import them, or **share them to Artha**
  from another app on Android (a banking app, Files, an e-mail attachment). Several PDFs at once
  import as one period, as with the picker.
- **Receipts on transactions**: open a transaction and choose **Attach receipt** to add a photo
  or PDF. The file stays on that device, encrypted like the books, and never syncs. Your other
  devices list it with "Saved on <device name>" so you know where to look. Removing a receipt or
  its transaction deletes the file.

## 0.2.0-beta.22

- The Transactions list and each account's page scroll smoothly with thousands of entries: they
  now build only the days on screen. Keys typed in the search box no longer act as review shortcuts.
- The trial balance (Reports, and the AI books check) is about 4 times faster with big books.
- Reviewing is quicker and safer. Swipe an entry right to mark it reviewed, or left to choose
  its category. On a keyboard, **C** sets the category of the current entry. Marking reviewed,
  setting a category and deleting a transaction now show **Undo**; **Ctrl+Z** works too.
- **From Paperless** on the import screen pulls a statement straight from your own Paperless-ngx
  server. Connect once with the server address and an API token (Paperless → My Profile), pick
  the tag your statements carry, then choose a statement from the list, newest first. The token
  stays in the device's keychain, and Artha insists on HTTPS outside your own machine and
  Tailscale.
- When a statement checks out against its own balances and needs no decisions, the **Import**
  button now sits at the top of the review, so long statements need no scrolling. On desktop,
  **Ctrl+Enter** imports.
- Faster with big books. With 50,000 entries the home screen's figures load in about 1 second
  instead of 4, and investments, Insights and balances are 3 to 10 times faster. The database
  gains covering indexes when the app updates; no data changes, and sync carries on from where
  it was.
- The 90-day forecast now counts irregular income (freelance work, tips, refunds). It uses your
  lowest recent month, less what your regular income explains, so it never counts on more than
  your worst month brought in.
- CSV and spreadsheet statements with German, French, Spanish, Italian or Dutch column names
  (Datum, Betrag, Saldo, Verwendungszweck, Montant, Importe and others) are now recognised.
  Files with headings Artha does not know are read from their content, decimal commas included.
- New round-trip test: made-up ledgers are written in every format, read back, and must match to
  the penny and in order. Overlapping files in mixed formats add nothing twice.
- PDF statements from Indian banks and card issuers are now read: Narration, Withdrawal Amt.,
  Deposit Amt., Closing Balance and Value Dt columns, lakh amounts (1,25,000.00), and card
  statements that say "Credit Card No." or "Minimum Amount Due".
- PDF dates such as 03/04/2026 are no longer assumed to be day-first. Artha reads every date on
  the statement; if none settles it and the statement is not in pounds, rupees or euros, it asks.
- New import formats: Excel (.xlsx), LibreOffice (.ods), ISO 20022 XML (camt.053/052/054),
  MT940/MT942, bank "Excel" downloads that are really web pages, and OFX or QIF inside a zip.
  camt and MT940 statements are checked against their own opening and closing balances.
- Statement import is stricter. It now stops and tells you, instead of guessing:
  - when the dates could be day-first or month-first (is 03/04 3 April or 4 March?). You pick once.
  - when a running balance does not add up, naming the first row that breaks.
  - when a row has a date or amount Artha cannot read, or the file mixes currencies.
  - when the statement's closing balance does not match your books after the import. You can
    tick to import anyway.
- Fixed: a bank reusing a reference number (such as cheque "000000") no longer drops a
  different payment as a duplicate.
- Fixed: minus signs written as dashes (−, –), "Dr."/"Cr" and DR/CR columns now set the sign.
- OFX and QIF files with several accounts: you pick which one goes into the account. Investment
  sections are left out.
- CSV: the separator is chosen from most of the lines; spaces around quoted fields are fine.
- PDF: Indian lakh grouping (1,23,456.78), ₹/Rs/INR and European amounts (1.234,56) are read.
- Files in UTF-16 (Excel "Unicode text") and Windows-1252 are read correctly.
- Two-digit years such as '45 are read as 2045, not 1945.
- Faster imports: a 10,000-row statement now saves in about a second (was over five), and matching
  it against an already-imported file takes a fraction of a second (was seven). Files are read in
  the background, so the screen never freezes.
- Android: the file picker no longer greys out OFX and QIF files.
- OFX and QIF files pick the right account from their account number, as PDFs already did.
- An Excel or zip file gets a clear message instead of a confusing error.

## 0.2.0-beta.21

- Google subscriptions now go through Antigravity (`agy`) instead of Gemini CLI: Google no longer
  lets personal accounts sign in to Gemini CLI. It runs in plan mode with only an empty folder as
  its workspace. If you had picked Google (Gemini CLI), Artha switches it to Antigravity.

## 0.2.0-beta.20

- AI activity (Settings → AI help): a list of when AI was asked, by which provider, how many
  suggestions came back and how many you applied. It keeps counts only, never what was sent,
  stays on this device, and keeps the last 200. **Clear** empties it.

## 0.2.0-beta.19

- AI help can now use more providers. With your own API key: Claude, OpenAI, Google Gemini,
  OpenRouter or any OpenAI-format service (DeepSeek, Groq, Mistral, LM Studio...), with a
  **Load models** list. With a subscription, on Windows and Linux: Claude Pro or Max through
  Claude Code, ChatGPT Plus or Pro through Codex, and Google through Gemini CLI. Every provider
  except the local model shows what will be sent and waits for **Send**.

## 0.2.0-beta.18

- AI help (optional, Settings → AI help): choose no AI, a local Ollama model, or Claude with your
  own key, per device. Claude shows exactly what will be sent and waits for Send. AI only
  suggests; you apply and can undo.
- Check my books: exact checks for broken entries, the trial balance, statement mismatches
  (graded by size, age and kind) and missing exchange rates, with leads for each gap: an entry the
  size of the gap, a payment recorded twice, or one dated just after the statement. AI can explain
  the findings and point to entries.
- Month-end list: review queue empty, a statement balance in the last 35 days for each bank and
  card account, books add up.
- Suggest with AI (To review): category suggestions to tick and apply, with Undo.
- Suggest rules with AI (Rules): proposed rules are kept only when your past filing backs them.
- Add from words (Transactions): a sentence fills the new-transaction form; nothing saves until Save.
- Ask AI (Import → Columns): AI says which CSV column holds what for unusual files; the normal
  reader and review still check every row.
- Samriddhi link: when both apps sync through the same server, Artha shares a monthly money
  summary with Samriddhi and shows "Investments, from Samriddhi" on Insights. Synced data
  upgrades once on first start (schema 4).

## 0.2.0-beta.17

- Windows: builds again with the newest Visual Studio compiler. 0.2.0-beta.16 was never
  published because its Windows build failed; everything listed under it ships here.

## 0.2.0-beta.16

- Spending check (Insights): fixed-cost ratio, new or dearer subscriptions, lifestyle
  inflation (spending growth against income growth), your categories against the ONS
  household averages (Family Spending FYE 2025, Table A1), fixed costs against a year ago, and
  "Cut this" cards with the yearly saving. Every figure shows its formula, inputs, data dates
  and healthy range with its source; rules of thumb are marked "convention".
- Emergency cushion (dashboard): months of essential spending your cash covers against your
  target (3, 6, 9 or 12 months; default 6), what is still needed, and a note from the live Bank
  Rate and inflation figures.
- This week (dashboard): spend this week and month, spend per day left against your budgets,
  top payees, bills in the next 7 days and one next step.
- Data freshness: each account shows how old its latest entry is, and the dashboard nudges you
  to import a statement after 35 days (change it there). Pensions and property only show the
  age.
- Forecast: a "Day by day" calendar of your projected balance, with bill days and the lowest
  day marked.
- Fixed: the ISA allowance counted opening balances, ISA-to-ISA transfers and interest as
  money paid in. It now counts only new money paid in this tax year, and warns if you really
  go over.
- Fixed: the cash ISA limit is not falling to £12,000 (Budget 2026 dropped it). The tip now
  explains the savings tax rise to 24/44/49% from 6 April 2027.

## 0.2.0-beta.15

- Phones get new navigation: a floating dock that scrolls through every screen (the "More"
  sheet is gone) and a side panel listing them all with what each is for. Swipe right on any
  page, or tap the dock's menu button, to open it; Back closes it.

## 0.2.0-beta.14

- Plan one-offs: add a payment or receipt you expect once (car insurance, a tax bill, a bonus)
  from the dashboard's "Next 90 days" → "Plan a one-off". It goes into the forecast on its date,
  shows as a dot on the line and is listed under the chart; tap it to edit or delete. One planned
  for today counts from tomorrow; past ones drop out. Ask Artha also sees them, as dated
  rounded amounts without their names.
- Sync: after updating, each device downloads the other devices' changes again once, so items an
  older version skipped (recurring items from 0.2.0-beta.12, planned one-offs) arrive. Update
  every device: older versions leave one-offs out until they update.

## 0.2.0-beta.13

- Insights: "The world this week" shows the live Bank of England Bank Rate and ONS inflation,
  quick tips that fit your accounts (inflation against your savings, the next rate decision, the
  31 January Self Assessment deadline, the cash ISA limit falling to £12,000 in April 2027,
  Premium Bonds, deposit protection) and the headlines most relevant to you, ranked by what you
  hold or owe, from the Bank of England, FCA, HMRC, MoneySavingExpert and BBC Business. Only
  public pages are downloaded, at most every 6 hours when you open Insights; nothing about you is
  sent. Switch it off in Settings → News and rates.
- Risk and safest plan: four questions set how much risk you are comfortable with, your
  finances set how much you can take, and the lower one is your level. Risk checks (thin
  emergency fund, debt at 10%+, cash above the £120,000 FSCS limit at one bank, savings losing to
  inflation, one holding above 20%, crypto above 10%), three stress tests (income stops, markets
  fall, rates rise 1 point) and a safety-first plan: spend less than you earn, clear expensive
  debt, one month in cash, the employer pension match, a 3-6 month emergency fund, money for 1-5
  years, then a global index fund for 5+ years. Each step lists the lowest-risk options first
  with current UK best-buy rates, dated.
- Ask Artha: ask a money question in the app and get a short, sourced answer from Claude with web
  search, using your own Anthropic API key (Settings → Ask Artha; billed to your Anthropic
  account). The key stays in the system keychain, never in the database or sync. Each question
  sends a rounded summary (no payees, account names or numbers) which you can read under the eye
  icon. Questions can also start from a tip, a headline, a risk check or a plan step. If Claude
  declines a request, the API retries it on a fallback model.

## 0.2.0-beta.12

- Review queue: imported entries wait under Transactions → "To review" until you have looked at
  them, and the dashboard says how many. Tick several to set their category or mark them
  reviewed in one go; on a keyboard, arrows move, R marks the current one, Space selects and
  Enter opens it. Saving an entry in the editor also marks it reviewed.
- Payee renaming: a rule can give a payee a tidier name ("AMZN MKTP UK*2X4" → Amazon), with or
  without a category. Imports apply it, and the rules page applies it to what is already
  recorded; the bank's own text moves to the memo, so search and rules still find it.
- Bills and subscriptions page (dashboard → Upcoming bills → Manage, or Insights): add a monthly
  (or weekly, quarterly, yearly) subscription by hand and it shows in Upcoming bills and the
  forecast straight away. Edit or delete your own, hide spotted ones that are not really bills,
  or edit a spotted one to keep it as your own. A fixed price that changed is flagged, and the
  new price is the one expected.
- The database moves to schema 2 (review flag, rename rules, recurring items); existing data is
  kept.

## 0.2.0-beta.11

- Cash-flow forecast on the dashboard: spendable money day by day for the next 90 days, from
  recurring pay and bills on their schedule plus everyday spending spread evenly. It shows the
  lowest point and warns when money would run short; one-off income is left out, so it errs low.
- Make a rule from an import row: the rule icon beside a new row's category saves "first word →
  that category", and the other new rows it catches are filed straight away.
- Fixes: overdue bills said "Due in N days"; monthly recurring amounts were counted 1.4% high.

## 0.2.0-beta.10

- Categorisation rules: Import → rules lists text to look for and the category it files into,
  tried top to bottom before learned history. Add, edit, reorder and delete them, and sort
  every uncategorised entry that matches in one go. Spending rules only catch money out and
  income rules only money in.

## 0.2.0-beta.9

- Overlapping imports no longer double-count: a statement row that matches an entry already
  imported from another file (a CSV export and the PDF for the same month, say) is linked to it
  instead of copied, matching the same day first and then up to three days apart. "Keep
  separate" on a matched row adds it as a new entry instead.
- Add a standalone Linux installer with authenticated release downloads, checksum checks,
  dependency setup for Ubuntu/Debian, Fedora, Arch and Omarchy, and safe updates and removal.
- Add beginner installation and quick-start guides, plus a browser feasibility and Hetzner
  hosting assessment.

## 0.2.0-beta.6

- Lloyds credit card statements import: the card-ending column, a second "date entered", payments
  listed before purchases and a statement that prints only its date are all read, and the card is
  recognised by its last four digits rather than the bank's payment account.

## 0.2.0-beta.5

- Statements can arrive month by month, in any order, or all at once: choose several PDFs in
  one go and Artha merges them, orders them, checks each opens where the one before closed and
  reports any month that is missing. Every balance a statement prints is kept as a check, so an
  account's page shows whether the ledger agrees with each statement and where it first stops
  agreeing. An earlier statement imported later moves the opening balance back to its start.

## 0.2.0-beta.4

- Import PDF statements from UK banks and card issuers. Artha reads the transaction table by its
  column headings, recognises the account from its sort code and account number (or card
  digits), and creates the account when none matches. Every row is checked against the
  statement's own running balance, opening and closing balances and totals; a statement that
  does not add up is not imported. Scanned PDFs without text are refused.

## 0.2.0-beta.3

- Buttons have depth: a soft shadow (an accent glow on filled ones) that lifts on hover and
  sinks on press, with a light sheen from the top edge.
- Monthly budgets per expense category (Dashboard > Budgets): spending this month against each
  limit, with what is left or how far over.
- Upcoming bills on the Dashboard: each recurring payment's next expected date, soonest first.
  The upcoming-bills total no longer counts recurring income.

## 0.2.0-beta.2

- Add motion: pages slide and fade forwards when opened, tabs fade in when switched,
  page cards fade up in a short stagger, and loading states cross-fade to content.
  All of it stops when the system asks for reduced motion.

## 0.2.0-beta.1

- Pair devices from Settings with a QR code or link and a matching verification code.
  New devices can join a signed-in account without entering its password.
- Use the shared Brahma core for encrypted storage, sync, account management and common UI.
- Share the pinned PocketBase version and checksums between local startup and Docker builds.
- Require live sync tests and a sync-server container build before packaging a release.
- Redesigned the interface after the paper-soft indigo reference (docs/ui-design-map.md):
  grey canvas, borderless white cards, Inter type, indigo and sky accents, pill buttons,
  mock-style dashboard (hero, net-worth chart card with pill badge, savings progress and
  banner, activity and stats cards), account tiles and grouped transaction rows.
- Theme manager in Settings > Appearance: Indigo Paper (the reference), Emerald Classic,
  Ocean and Rose palettes, each with light and dark renderings, plus System/Light/Dark
  mode. The choice is kept per device and applies live.

## 0.1.0-beta.1

First test build for Linux, Windows and Android.

- Double-entry ledger in any mix of currencies, with a base currency for totals.
- Accounts of every kind: current, savings, cards, loans, ISAs, pensions, property, holdings.
- Spending, income, transfers (across currencies at the bank's rate), buys and sells.
- Statement import (CSV, OFX, QIF) with duplicate and transfer matching, and
  statement balances tallied against the ledger.
- Dashboard, reports (balance sheet, income statement, trial balance, cash flow),
  portfolio with allocation targets, and insights that learn from feedback.
- Daily ECB exchange rates (can be turned off).
- Encrypted on the device (SQLite3MultipleCiphers, key in the system keychain).
- Optional sync through your own PocketBase server, end-to-end encrypted, with a
  recovery key.
- Hints on every screen, which can be hidden and brought back in Settings.

import 'dart:convert';
import 'dart:io';

import 'package:brahma_core/brahma_core.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../../../db/database.dart';
import '../ai/csv_map.dart';
import '../domain/accounting.dart';
import '../domain/ledger.dart';
import '../import/background.dart';
import '../import/camt.dart';
import '../import/csv_statement.dart';
import '../import/mt940.dart';
import '../import/import_service.dart';
import '../import/paperless.dart';
import '../import/pdf_statement.dart';
import '../import/pdf_text.dart';
import '../import/spreadsheet.dart';
import '../import/statement.dart';
import '../insights/categorizer.dart';
import 'accounts_page.dart';
import 'ai_settings.dart' show aiProviderProvider, approveSend, askWithProgress;
import 'common.dart';
import 'paperless_dialogs.dart';
import 'rules_page.dart';

/// Larger files are almost certainly not a bank statement.
const _maxBytes = 20 * 1024 * 1024;

/// A statement file handed in from outside the picker: dropped on the
/// window, shared from another app, or downloaded from Paperless.
typedef IncomingFile = ({String name, Uint8List bytes});

/// Reads files from disk for import, refusing any over the size limit.
Future<List<IncomingFile>> readIncoming(Iterable<({String name, String path})> files) async {
  final out = <IncomingFile>[];
  for (final f in files) {
    final file = File(f.path);
    if (await file.length() > _maxBytes) {
      throw StatementFormatException('${f.name} is over 20 MB; it is not a statement');
    }
    out.add((name: f.name, bytes: await file.readAsBytes()));
  }
  return out;
}

class ImportPage extends ConsumerStatefulWidget {
  const ImportPage({super.key, this.incoming});

  /// Files to read straight away (shared or dropped).
  final List<IncomingFile>? incoming;

  @override
  ConsumerState<ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends ConsumerState<ImportPage> {
  String? _accountId;
  String? _fileName, _text, _ext;

  /// A PDF statement once read; the account can change without reading again.
  ParsedStatement? _pdf;

  /// How the account was chosen for a PDF: recognised, or new.
  String? _recognised;

  /// Rows of a spreadsheet file (Excel, OpenDocument), read in place of
  /// CSV text.
  List<List<String>>? _sheet;

  /// The user confirmed a statement that prints no figures to check against.
  bool _confirmed = false;

  /// The statement was read from a scan or photo; it imports only when the
  /// balances printed on it agree with the rows read.
  bool _scanned = false;

  /// Rows text recognition was unsure of, to check by eye.
  List<String> _unsure = const [];

  /// The user saw that balances differ and imports anyway.
  bool _acceptDiff = false;
  List<List<String>>? _csv;
  CsvMapping? _mapping;
  ImportPlan? _plan;
  ImportResult? _result;
  bool _busy = false;

  String get _prefKey => 'import.csv.$_accountId';

  /// A file is being dragged over the window.
  bool _dragging = false;

  static final _desktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  @override
  void initState() {
    super.initState();
    final incoming = widget.incoming;
    if (incoming != null) WidgetsBinding.instance.addPostFrameCallback((_) => _load(incoming));
  }

  Future<void> _dropped(DropDoneDetails d) async {
    setState(() => _dragging = false);
    if (_busy || d.files.isEmpty) return;
    List<IncomingFile>? files;
    await guarded(
      context,
      () async => files = await readIncoming([for (final f in d.files) (name: f.name, path: f.path)]),
    );
    if (files != null && mounted) await _load(files!);
  }

  Future<void> _pick() async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: 'Choose statements (select several PDFs to import a whole period)',
      // Android greys out extensions it has no MIME type for (OFX, QIF), so
      // it shows every file; the format is read from the content anyway.
      type: Platform.isAndroid ? FileType.any : FileType.custom,
      allowedExtensions: Platform.isAndroid
          ? null
          : const [
              'pdf', 'csv', 'tsv', 'txt', 'ofx', 'qfx', 'qif', 'xlsx', 'ods', 'xls', 'htm', 'html', //
              'xml', 'sta', '940', 'mt940', 'zip', 'jpg', 'jpeg', 'png', 'webp', 'heic',
            ],
    );
    if (picked.isEmpty || !mounted) return;
    final files = <IncomingFile>[];
    for (final f in picked) {
      final size = await f.length();
      final bytes = size != null && size > _maxBytes ? null : await f.readAsBytes();
      if (!mounted) return;
      if (bytes == null || bytes.length > _maxBytes) {
        return showError(context, StatementFormatException('${f.name} is over 20 MB; it is not a statement'));
      }
      files.add((name: f.name, bytes: bytes));
    }
    await _load(files);
  }

  /// A statement from Paperless-ngx: connect (once), pick, download, load.
  Future<void> _fromPaperless({bool setUp = false}) async {
    final conn = await paperlessConnection(context, ref, setUp: setUp);
    if (conn == null || !mounted) return;
    final client = conn.client;
    try {
      List<PaperlessDocument>? docs;
      setState(() => _busy = true);
      await guarded(context, () async => docs = await client.documents(conn.tag));
      if (mounted) setState(() => _busy = false);
      if (docs == null || !mounted) return;
      final doc = await pickPaperlessDocument(context, docs!, onSettings: () => _fromPaperless(setUp: true));
      if (doc == null || !mounted) return;
      Uint8List? bytes;
      setState(() => _busy = true);
      await guarded(context, () async => bytes = await client.download(doc.id));
      if (mounted) setState(() => _busy = false);
      if (bytes == null || !mounted) return;
      await _load([(name: doc.fileName, bytes: bytes!)]);
    } finally {
      client.close();
    }
  }

  /// Reads statement files, whichever way they arrived.
  Future<void> _load(List<IncomingFile> files) async {
    if (files.isEmpty || !mounted) return;
    String extOf(String name) => name.contains('.') ? name.split('.').last.toLowerCase() : '';
    bool isPdf(IncomingFile x) =>
        extOf(x.name) == 'pdf' || (x.bytes.length > 4 && latin1.decode(x.bytes.sublist(0, 5)) == '%PDF-');
    bool isPhoto(IncomingFile x) => const {'jpg', 'jpeg', 'png', 'webp', 'heic'}.contains(extOf(x.name));
    bool paged(IncomingFile x) => isPdf(x) || isPhoto(x);
    if (files.length > 1 && !files.every(paged)) {
      return showError(
        context,
        StatementFormatException(
          'Select several PDF statements or photos of one statement\'s pages, or one CSV, OFX or QIF file',
        ),
      );
    }
    final (:name, :bytes) = files.first;
    final ext = extOf(name);
    if (paged(files.first)) {
      setState(() {
        final photos = files.where(isPhoto).length;
        _fileName = files.length == 1
            ? name
            : photos == files.length
            ? '$photos photos'
            : '${files.length} PDF statements';
        _ext = 'pdf';
        _text = null;
        _csv = null;
        _mapping = null;
        _plan = null;
        _result = null;
        _pdf = null;
        _recognised = null;
        _confirmed = false;
        _acceptDiff = false;
        _scanned = false;
        _unsure = const [];
        _busy = true;
      });
      await guarded(context, () async {
        final ocr = platformOcr();
        // Photos are the pages of one statement, in the order chosen; each
        // PDF is a statement of its own.
        final photoLines = <PdfLine>[];
        for (final (i, f) in files.where(isPhoto).indexed) {
          for (final l in await readPhotoLines(f.bytes, ocr)) {
            photoLines.add(PdfLine(i + 1, l.words, scanned: true));
          }
        }
        final sources = <({String name, Uint8List? data, List<PdfLine>? lines})>[
          if (photoLines.isNotEmpty) (name: name, data: null, lines: photoLines),
          for (final f in files.where(isPdf)) (name: f.name, data: f.bytes, lines: null),
        ];
        final parsed = <ParsedStatement>[];
        final unsure = <String>[];
        for (final (name: fileName, :data, :lines) in sources) {
          try {
            final pdfLines = lines ?? await readPdfLines(data!, ocr: ocr);
            if (pdfLines.any((l) => l.scanned)) {
              _scanned = true;
              unsure.addAll([
                for (final u in unsureLines(pdfLines)) sources.length > 1 ? '$fileName, $u' : u,
              ]);
            }
            ParsedStatement st;
            try {
              st = await pdfInBackground(pdfLines);
            } on AmbiguousDatesException catch (e) {
              final order = await _askDateOrder(e.sample);
              if (order == null) throw StatementFormatException('Import cancelled');
              st = await pdfInBackground(pdfLines, order: order);
            }
            if (st.lines.isEmpty) throw StatementFormatException('No transactions found');
            parsed.add(st);
          } on StatementFormatException catch (e) {
            throw StatementFormatException(files.length == 1 ? e.message : '$fileName: ${e.message}');
          }
        }
        final st = mergeStatements(parsed);
        setState(() {
          _pdf = st;
          _unsure = unsure;
        });
        await _planPdf(recognise: true);
      });
      if (mounted) setState(() => _busy = false);
      return;
    }
    if (isLegacyOffice(bytes)) {
      return showError(
        context,
        StatementFormatException(
          '$name is an old-style Excel file (.xls). Open it in Excel or LibreOffice and save it '
          'as .xlsx or CSV, then import that.',
        ),
      );
    }
    var text = '';
    var inner = name;
    List<List<String>>? sheet;
    if (isZip(bytes)) {
      ZipContent? content;
      await guarded(context, () async => content = await zipInBackground(bytes));
      switch (content) {
        case SheetRows(:final rows):
          sheet = rows;
        case ZippedText(name: final n, text: final t):
          text = t;
          inner = n;
        case null:
          return;
      }
    } else {
      text = await decodeInBackground(bytes);
    }
    if (!mounted) return;
    setState(() {
      _fileName = name;
      _ext = inner.contains('.') ? extOf(inner) : ext;
      _sheet = sheet;
      _pdf = null;
      _recognised = null;
      _text = text;
      _csv = null;
      _mapping = null;
      _plan = null;
      _result = null;
    });
    await _read();
  }

  /// Parses the file: CSV shows the column mapping first; OFX/QIF go straight
  /// to the review.
  Future<void> _read() async {
    final text = _text, accountId = _accountId;
    if (text == null || accountId == null) return;
    final scale = currencyInfo(_account!.commodityId).scale;
    await guarded(context, () async {
      if (_sheet == null && looksLikeCamt(text)) {
        final st = await _pickStatement(await camtInBackground(text, scale));
        if (st != null) await _reviewRecognised(st);
      } else if (_sheet == null && looksLikeMt940(text)) {
        final st = await _pickStatement(await mt940InBackground(text, scale));
        if (st != null) await _reviewRecognised(st);
      } else if (_sheet == null && (_ext == 'ofx' || _ext == 'qfx' || text.toUpperCase().contains('<OFX>'))) {
        final st = await _pickStatement(await ofxInBackground(text, scale));
        if (st != null) await _reviewRecognised(st);
      } else if (_sheet == null && (_ext == 'qif' || text.trimLeft().startsWith('!'))) {
        List<ParsedStatement> all;
        try {
          all = await qifInBackground(text, scale);
        } on AmbiguousDatesException catch (e) {
          final order = await _askDateOrder(e.sample);
          if (order == null) return;
          all = await qifInBackground(text, scale, order: order);
        }
        final st = await _pickStatement(all);
        if (st != null) await _reviewRecognised(st);
      } else {
        final rows =
            _sheet ??
            (looksLikeHtmlTable(text) ? await htmlRowsInBackground(text) : await csvRowsInBackground(text));
        final saved = await ref.read(sessionProvider).ledger.pref<Map<String, Object?>?>(_prefKey, null);
        var mapping = saved == null ? null : CsvMapping.fromJson(saved);
        final width = rows.fold(0, (w, r) => r.length > w ? r.length : w);
        if (mapping == null || mapping.date >= width || mapping.headerRow >= rows.length) {
          mapping = CsvMapping.guess(rows);
        }
        if (mapping == null) {
          if (await ref.read(aiProviderProvider.future) == null) {
            throw StatementFormatException(
              'Could not find a date column. Is this a bank statement? '
              'Turning on AI help in Settings lets Artha read unusual layouts.',
            );
          }
          await _aiColumns(rows);
          return;
        }
        if (!mapping.dateOrderConfirmed) {
          final m = mapping;
          final sample = rows
              .skip(m.headerRow + 1)
              .map((r) => m.date < r.length ? r[m.date].trim() : '')
              .firstWhere(
                (d) => parseDate(d, DateOrder.dmy) != parseDate(d, DateOrder.mdy),
                orElse: () => '',
              );
          final order = sample.isEmpty ? null : await _askDateOrder(sample);
          if (order != null) {
            m
              ..dateOrder = order
              ..dateOrderConfirmed = true;
          }
        }
        setState(() {
          _csv = rows;
          _mapping = mapping;
        });
      }
    });
  }

  /// "Is 03/04/2026 3 April or 4 March?" Null when the user cancels.
  Future<DateOrder?> _askDateOrder(String sample) {
    String reading(DateOrder o) {
      final d = parseDate(sample, o);
      return d == null ? '?' : niceDate(d);
    }

    return showDialog<DateOrder>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Which date format?'),
        content: Text(
          'The dates in this file could be day-first or month-first, and Artha will not guess. '
          'How should "$sample" be read?',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(context, DateOrder.dmy),
            child: Text(reading(DateOrder.dmy)),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(context, DateOrder.mdy),
            child: Text(reading(DateOrder.mdy)),
          ),
        ],
      ),
    );
  }

  /// One statement from a file that may hold several accounts. With more
  /// than one, the user picks which goes into the chosen account.
  Future<ParsedStatement?> _pickStatement(List<ParsedStatement> all) async {
    if (all.length == 1) return all.single;
    final cur = _account!.commodityId;
    String name(ParsedStatement st) => [
      if (st.institution != null) st.institution!,
      if (st.accountNumber != null) 'account ${st.accountNumber}',
      if (st.isCard) 'card',
    ].join(' · ');
    return showDialog<ParsedStatement>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('This file holds ${all.length} accounts. Which one goes into ${_account!.name}?'),
        children: [
          for (final (i, st) in all.indexed)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, st),
              child: ListTile(
                title: Text(name(st).isEmpty ? 'Account ${i + 1}' : name(st)),
                subtitle: Text(
                  '${st.lines.length} transactions'
                  '${st.lines.isEmpty ? '' : ', ${niceDate(st.lines.first.date)} to ${niceDate(st.lines.last.date)}'}'
                  '${st.currency != null && st.currency != cur ? ' · in ${st.currency}' : ''}',
                ),
              ),
            ),
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 8, 24, 0),
            child: Text('Import the file again for each of the other accounts.'),
          ),
        ],
      ),
    );
  }

  /// Asks the AI provider which column holds what. The answer only fills
  /// the Columns card; the user checks it and taps Read statement.
  Future<void> _aiColumns(List<List<String>> rows) async {
    final ai = await ref.read(aiProviderProvider.future);
    if (!mounted) return;
    if (ai == null) return showMessage(context, 'Turn on AI help in Settings first.');
    final brief = csvMapBrief(rows);
    if (ai.needsApproval && !await approveSend(context, ai, brief)) return;
    if (!mounted) return;
    final CsvMapping? mapping;
    try {
      mapping = await askWithProgress(context, ai, () => csvMapFromAi(ai, rows, brief));
    } catch (e) {
      if (mounted) showError(context, e);
      return;
    }
    if (!mounted) return;
    if (mapping == null) {
      return showMessage(context, '${ai.label} could not find the date and amount columns either.');
    }
    setState(() {
      _csv = rows;
      _mapping = mapping;
      _plan = null;
    });
    showMessage(context, 'Columns filled in by ${ai.label}. Check them, then tap Read statement.');
  }

  Future<void> _applyCsv() async {
    final m = _mapping!;
    if (!m.isValid) {
      return showError(
        context,
        StatementFormatException('Choose an amount column, or debit and credit columns'),
      );
    }
    final ok = await guarded(context, () async {
      final st = await csvApplyInBackground(m, _csv!, currencyInfo(_account!.commodityId).scale);
      await _review(st);
    });
    // Remember the mapping for this account, on every device.
    if (ok) await ref.read(sessionProvider).ledger.setPref(_prefKey, m.toJson());
  }

  /// Plans a read PDF into the chosen account, or with [recognise] into the
  /// account its numbers name, or a new one when none does.
  Future<void> _planPdf({bool recognise = false}) async {
    final st = _pdf!;
    final service = ImportService(ref.read(sessionProvider).ledger);
    if (recognise) {
      final matches = await service.matchAccounts(st);
      if (matches.isNotEmpty) {
        _accountId = matches.first.id;
        _recognised = 'Recognised as ${matches.first.name} from its account number.';
      } else {
        final base = ref.read(setupProvider).value ?? 'GBP';
        final plan = await service.planFor(service.newAccountFor(st, base), st, create: true);
        setState(() {
          _accountId = null;
          _recognised = null;
          _plan = plan;
        });
        return;
      }
    }
    final plan = await service.plan(_accountId!, st);
    setState(() {
      _plan = plan;
      _acceptDiff = false;
    });
  }

  /// [_review], into the account the statement's own number names when
  /// that is a different one from the account chosen.
  Future<void> _reviewRecognised(ParsedStatement st) async {
    if (st.accountNumber != null) {
      final matches = await ImportService(ref.read(sessionProvider).ledger).matchAccounts(st);
      final match = matches.where((a) => a.commodityId == _account!.commodityId).firstOrNull;
      if (match != null && match.id != _accountId) {
        setState(() {
          _accountId = match.id;
          _recognised = 'Recognised as ${match.name} from its account number.';
        });
      }
    }
    await _review(st);
  }

  Future<void> _review(ParsedStatement st) async {
    if (st.lines.isEmpty) throw StatementFormatException('No transactions found in the file');
    final plan = await ImportService(ref.read(sessionProvider).ledger).plan(_accountId!, st);
    setState(() {
      _plan = plan;
      _acceptDiff = false;
    });
  }

  Future<void> _commit() async {
    setState(() => _busy = true);
    await guarded(context, () async {
      final r = await ref.mutate((s) => ImportService(s.ledger).commit(_plan!));
      setState(() {
        _accountId = _plan!.account.id;
        _result = r;
      });
    });
    if (mounted) setState(() => _busy = false);
  }

  Account? get _account => ref.read(accountsProvider).value?.where((a) => a.id == _accountId).firstOrNull;

  @override
  Widget build(BuildContext context) {
    final list = ref.watch(accountsProvider).value ?? const <Account>[];
    final commodities = ref.watch(commoditiesProvider).value ?? const {};
    final targets = list
        .where((a) => a.isReal && !a.closed && (commodities[a.commodityId]?.isCurrency ?? true))
        .toList();
    final page = PageScaffold(
      title: 'Import statement',
      banner: 'page.import',
      actions: [
        IconButton(
          tooltip: 'Rules: categories and payee names',
          icon: const Icon(Icons.rule_outlined),
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const RulesPage())),
        ),
      ],
      children: [
        SectionCard(
          title: '1 · Account and file',
          hint: 'import.pick',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (targets.isEmpty)
                Row(
                  children: [
                    const Expanded(child: Text('Add the account this statement belongs to first.')),
                    FilledButton.tonal(
                      onPressed: () => editAccount(context, ref),
                      child: const Text('Add account'),
                    ),
                  ],
                )
              else
                AccountField(
                  accounts: targets,
                  value: _accountId,
                  onChanged: (v) => setState(() {
                    _accountId = v;
                    _plan = null;
                    _result = null;
                    _recognised = null;
                    if (_pdf != null && v != null) {
                      guarded(context, _planPdf);
                    } else if (_text != null) {
                      _read();
                    }
                  }),
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: _busy ? null : _pick,
                    icon: const Icon(Icons.upload_file),
                    label: const Text('Choose file'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _fromPaperless,
                    icon: const Icon(Icons.cloud_download_outlined),
                    label: const Text('From Paperless'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                _fileName ??
                    'PDF, CSV, Excel, OFX, QIF, camt.053 or MT940${_desktop ? ' · or drop files on this window' : ''}',
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
              if (_busy && _pdf == null && _ext == 'pdf')
                const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
              if (_recognised != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: StatusLabel(Status.good, _recognised!),
                ),
              if (_text != null && _accountId == null)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: StatusLabel(Status.info, 'Choose the account this file belongs to.'),
                ),
            ],
          ),
        ),
        if (_csv != null && _mapping != null && _result == null) _mappingCard(),
        if (_plan != null && _result == null) _reviewCard(list),
        if (_result != null) _resultCard(),
      ],
    );
    if (!_desktop) return page;
    return DropTarget(
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: _dropped,
      child: Stack(
        children: [
          page,
          if (_dragging)
            Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(
                  color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.12),
                  child: Center(
                    child: Card(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.file_download_outlined, size: 32),
                            const SizedBox(width: 12),
                            Text('Drop statements to import', style: Theme.of(context).textTheme.titleMedium),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _mappingCard() {
    final rows = _csv!, m = _mapping!;
    final width = rows.fold(0, (w, r) => r.length > w ? r.length : w);
    final header = m.headerRow >= 0 && m.headerRow < rows.length ? rows[m.headerRow] : const <String>[];
    String colName(int i) =>
        i < header.length && header[i].trim().isNotEmpty ? header[i].trim() : 'Column ${i + 1}';
    final data = rows.skip(m.headerRow + 1).take(5).toList();
    Widget column(String label, int? value, void Function(int?) set, {bool optional = true}) => SizedBox(
      width: 200,
      child: DropdownButtonFormField<int?>(
        key: ValueKey('$label/$value'),
        initialValue: value,
        isExpanded: true,
        decoration: InputDecoration(labelText: label),
        items: [
          if (optional) const DropdownMenuItem(value: null, child: Text('—')),
          for (var i = 0; i < width; i++)
            DropdownMenuItem(
              value: i,
              child: Text(colName(i), overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: (v) => setState(() {
          set(v);
          _plan = null;
        }),
      ),
    );
    return SectionCard(
      title: '2 · Columns',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text('Check that Artha read the columns right. It remembers this for the account.'),
              ),
              TextButton.icon(
                onPressed: _busy ? null : () => _aiColumns(rows),
                icon: const Icon(Icons.auto_awesome_outlined),
                label: const Text('Ask AI'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              column('Date', m.date, (v) => m.date = v ?? m.date, optional: false),
              column('Amount', m.amount, (v) => m.amount = v),
              column('Money out', m.debit, (v) => m.debit = v),
              column('Money in', m.credit, (v) => m.credit = v),
              column('Payee / description', m.payee, (v) => m.payee = v),
              column('Reference / memo', m.memo, (v) => m.memo = v),
              column('Balance', m.balance, (v) => m.balance = v),
              SizedBox(
                width: 200,
                child: DropdownButtonFormField<DateOrder>(
                  initialValue: m.dateOrder,
                  decoration: const InputDecoration(labelText: 'Date format'),
                  items: const [
                    DropdownMenuItem(value: DateOrder.dmy, child: Text('Day/Month/Year')),
                    DropdownMenuItem(value: DateOrder.mdy, child: Text('Month/Day/Year')),
                    DropdownMenuItem(value: DateOrder.ymd, child: Text('Year-Month-Day')),
                  ],
                  onChanged: (v) => setState(
                    () => m
                      ..dateOrder = v!
                      ..dateOrderConfirmed = true,
                  ),
                ),
              ),
              SizedBox(
                width: 200,
                child: DropdownButtonFormField<String>(
                  initialValue: m.decimalSeparator,
                  decoration: const InputDecoration(labelText: 'Decimal mark'),
                  items: const [
                    DropdownMenuItem(value: '.', child: Text('1,234.56')),
                    DropdownMenuItem(value: ',', child: Text('1.234,56')),
                  ],
                  onChanged: (v) => setState(() => m.decimalSeparator = v!),
                ),
              ),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Spending is listed as positive'),
            subtitle: const Text('Some card exports do this. Turn on to flip the signs.'),
            value: m.invert,
            onChanged: (v) => setState(() => m.invert = v),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              headingRowHeight: 36,
              dataRowMinHeight: 32,
              dataRowMaxHeight: 40,
              columns: [for (var i = 0; i < width; i++) DataColumn(label: Text(colName(i)))],
              rows: [
                for (final r in data)
                  DataRow(
                    cells: [
                      for (var i = 0; i < width; i++)
                        DataCell(Text(i < r.length ? r[i] : '', overflow: TextOverflow.ellipsis)),
                    ],
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(onPressed: _busy ? null : _applyCsv, child: const Text('Read statement')),
          ),
        ],
      ),
    );
  }

  /// Saves a rule from [row] (its first meaningful word and chosen category)
  /// and files the other new rows it catches.
  Future<void> _ruleFrom(ImportRow row) async {
    final words = Categorizer.tokenize(row.line.text);
    final saved = await editRule(
      context,
      ref,
      pattern: words.isEmpty ? row.line.text.trim() : words.first,
      accountId: row.categoryId == uncategorizedId ? null : row.categoryId,
    );
    final plan = _plan;
    if (!saved || plan == null || !mounted) return;
    await ImportService(ref.read(sessionProvider).ledger).reapplyRules(plan);
    if (mounted) setState(() {});
  }

  Widget _reviewCard(List<Account> list) {
    final p = _plan!;
    final cur = p.currency;
    final categories = list.where((a) => a.isCategory && !a.closed).toList()
      ..sort((a, b) => a.kind == b.kind ? a.name.compareTo(b.name) : b.kind.compareTo(a.kind));
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final toCreate =
        p.count(RowStatus.fresh) +
        p.count(RowStatus.matched) +
        p.count(RowStatus.overlap) +
        p.count(RowStatus.transfer);
    final isPdf = _pdf != null;
    // A PDF imports only when its own figures agree with the rows read, or,
    // when it prints none, once the user has checked it.
    // Nothing imports while a problem stands (rows that do not add up, an
    // unreadable row, mixed currencies, an unanswered date question).
    final blocked =
        p.statement.problems.isNotEmpty ||
        (isPdf && !p.statement.verified && (_scanned || !_confirmed)) ||
        (p.conflicts.isNotEmpty && !_acceptDiff);
    final canImport = !_busy && !blocked && !(toCreate == 0 && p.openingBalance == null);
    final importLabel = p.createsAccount ? 'Create account and import $toCreate' : 'Import $toCreate';
    // Checked against the statement's own figures, with nothing to decide:
    // the import button sits at the top, so a long statement needs no scroll.
    final ready =
        canImport && p.statement.verified && p.conflicts.isEmpty && p.count(RowStatus.duplicate) == 0;
    (Status, String) label(RowStatus s) => switch (s) {
      RowStatus.fresh => (Status.info, 'New'),
      RowStatus.duplicate => (Status.warning, 'Already imported'),
      RowStatus.matched => (Status.good, 'Matches an entry'),
      RowStatus.overlap => (Status.good, 'Already imported from another file'),
      RowStatus.transfer => (Status.good, 'Other side of a transfer'),
    };
    return CallbackShortcuts(
      // Ctrl+Enter (Cmd+Enter on a Mac) imports, as the button would.
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () {
          if (canImport) _commit();
        },
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): () {
          if (canImport) _commit();
        },
      },
      child: SectionCard(
        title: '${_csv == null ? 2 : 3} · Review',
        hint: 'import.status',
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (ready)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Row(
                  children: [
                    const Expanded(
                      child: StatusLabel(
                        Status.good,
                        'Every row checks out against the statement. Ready to import.',
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: _commit,
                      icon: const Icon(Icons.done),
                      label: Text(importLabel),
                    ),
                  ],
                ),
              ),
            if (p.createsAccount) _newAccountPanel(p),
            if (isPdf || p.statement.problems.isNotEmpty || p.statement.checks.isNotEmpty)
              _checksPanel(p.statement, isPdf: isPdf),
            for (final c in p.conflicts)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: StatusLabel(Status.warning, 'Balances do not agree. $c.'),
              ),
            if (p.conflicts.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: _acceptDiff,
                  onChanged: (v) => setState(() => _acceptDiff = v!),
                  title: const Text('I have checked this. Import anyway and fix the difference later.'),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  Chip(label: Text('${p.count(RowStatus.fresh)} new')),
                  Chip(label: Text('${p.count(RowStatus.matched)} matched')),
                  if (p.rows.any((r) => r.status == RowStatus.overlap))
                    Chip(label: Text('${p.count(RowStatus.overlap)} from another file')),
                  Chip(label: Text('${p.count(RowStatus.transfer)} transfers')),
                  Chip(
                    label: Text('${p.rows.where((r) => r.status == RowStatus.duplicate).length} duplicates'),
                  ),
                  Chip(label: Text('Net ${money(p.statement.total, cur, signed: true)}')),
                ],
              ),
            ),
            for (final w in p.statement.warnings)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: StatusLabel(Status.warning, w),
              ),
            if (p.openingBalance != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: StatusLabel(
                  Status.info,
                  'Opening balance ${money(p.openingBalance!, cur)} on ${niceDate(p.openingDate!)} will be added.',
                ),
              ),
            if (p.statement.closingBalance != null && p.statement.closingDate != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: StatusLabel(
                  Status.info,
                  'Closing balance ${money(p.statement.closingBalance!, cur)} on '
                  '${niceDate(p.statement.closingDate!)} is recorded to tally against.',
                ),
              ),
            const SizedBox(height: 8),
            const Divider(height: 1),
            for (final r in p.rows)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                child: Row(
                  children: [
                    Checkbox(
                      value: r.include && r.status != RowStatus.duplicate,
                      onChanged: r.status == RowStatus.duplicate
                          ? null
                          : (v) => setState(() => r.include = v!),
                    ),
                    SizedBox(
                      width: 92,
                      child: Text(niceDate(r.line.date), style: tabular.copyWith(fontSize: 13)),
                    ),
                    Expanded(
                      flex: 3,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (r.rename case final name? when r.status == RowStatus.fresh) ...[
                            Text(name, overflow: TextOverflow.ellipsis),
                            Text(
                              r.line.text,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: muted),
                            ),
                          ] else
                            Text(r.line.text, overflow: TextOverflow.ellipsis),
                          StatusLabel(label(r.status).$1, label(r.status).$2),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 2,
                      child: r.status == RowStatus.fresh
                          ? Row(
                              children: [
                                Expanded(
                                  child: Hint(
                                    'import.category',
                                    child: DropdownButton<String>(
                                      value: categories.any((c) => c.id == r.categoryId)
                                          ? r.categoryId
                                          : null,
                                      isExpanded: true,
                                      underline: const SizedBox.shrink(),
                                      hint: const Text('Category'),
                                      items: [
                                        for (final c in categories)
                                          DropdownMenuItem(
                                            value: c.id,
                                            child: Text(
                                              '${c.name}${r.suggestion?.categoryId == c.id ? ' ✓' : ''}',
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                      ],
                                      onChanged: (v) => setState(() => r.categoryId = v!),
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Make a rule for rows like this',
                                  icon: const Icon(Icons.rule_outlined, size: 18),
                                  onPressed: () => _ruleFrom(r),
                                ),
                              ],
                            )
                          : r.status == RowStatus.matched || r.status == RowStatus.overlap
                          ? Align(
                              alignment: Alignment.centerLeft,
                              child: Hint(
                                'import.separate',
                                child: TextButton(
                                  onPressed: () => setState(r.keepSeparate),
                                  child: const Text('Keep separate'),
                                ),
                              ),
                            )
                          : Text('—', style: TextStyle(color: muted)),
                    ),
                    SizedBox(
                      width: 110,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Amount(r.line.amount, cur, signed: true, flow: true),
                      ),
                    ),
                  ],
                ),
              ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(onPressed: () => setState(() => _plan = null), child: const Text('Back')),
                  const SizedBox(width: 8),
                  Tooltip(
                    message: 'Ctrl+Enter',
                    child: FilledButton.icon(
                      onPressed: canImport ? _commit : null,
                      icon: const Icon(Icons.done),
                      label: Text(importLabel),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _newAccountPanel(ImportPlan p) {
    final a = p.account;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StatusLabel(Status.info, 'No account has this statement\'s number yet, so Artha will create one.'),
          const SizedBox(height: 8),
          TextFormField(
            key: ValueKey(a.id),
            initialValue: a.name,
            decoration: InputDecoration(
              labelText: 'New account name',
              helperText: [subtypeOf(a.subtype).label, a.commodityId, ?a.number].join(' · '),
            ),
            onChanged: (v) {
              if (v.trim().isEmpty) return;
              _plan =
                  ImportPlan(
                      account: a.copyWith(name: v.trim()),
                      currency: p.currency,
                      statement: p.statement,
                      rows: p.rows,
                      createsAccount: true,
                    )
                    ..openingBalance = p.openingBalance
                    ..openingDate = p.openingDate;
            },
          ),
        ],
      ),
    );
  }

  /// What the statement's own figures say about the rows read from it.
  Widget _checksPanel(ParsedStatement st, {required bool isPdf}) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final c in st.checks) StatusLabel(Status.good, c),
        for (final pr in st.problems) StatusLabel(Status.critical, pr),
        if (_scanned && _unsure.isNotEmpty) ...[
          const StatusLabel(Status.warning, 'Read from a scan: check these rows against the paper'),
          for (final u in _unsure.take(20)) Text(u, style: const TextStyle(fontSize: 12)),
          if (_unsure.length > 20)
            Text('and ${_unsure.length - 20} more', style: const TextStyle(fontSize: 12)),
        ],
        if (st.problems.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              isPdf && _scanned
                  ? 'Text recognition read figures from this scan that do not add up, so Artha will not '
                        'import it. Scan it again flat and in good light, or use the bank\'s PDF, CSV or '
                        'OFX download instead.'
                  : isPdf
                  ? 'Artha read rows that do not add up to the statement\'s own figures, so it will not '
                        'import them. Use the bank\'s CSV or OFX download for this account instead.'
                  : 'Nothing is imported until this is sorted out. Check the file, or download it again '
                        'from the bank.',
            ),
          )
        else if (isPdf && st.checks.isEmpty && _scanned)
          const Text(
            'This was read from a scan or photo, and it prints no balances to check the rows against. '
            'Text recognition can misread a figure, so Artha imports a scan only when its balances agree. '
            'Use the bank\'s PDF, CSV or OFX download for this account instead.',
          )
        else if (isPdf && _scanned && !st.verified && st.problems.isEmpty)
          const Text(
            'Some rows of this scan come before any balance it prints, so nothing checks them. '
            'Text recognition can misread a figure, so Artha will not import it. '
            'Use the bank\'s PDF, CSV or OFX download for this account instead.',
          )
        else if (isPdf && !st.verified && st.problems.isEmpty)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: _confirmed,
            onChanged: (v) => setState(() => _confirmed = v!),
            title: Text(
              st.checks.isEmpty
                  ? 'This statement prints no balances to check against. I have compared the rows.'
                  : '${st.uncheckedRows == 1 ? '1 row is' : '${st.uncheckedRows} rows are'} not covered by any '
                        'balance or total the statement prints. I have compared '
                        '${st.uncheckedRows == 1 ? 'it' : 'them'} with the statement.',
            ),
          ),
      ],
    ),
  );

  Widget _resultCard() {
    final r = _result!;
    return Card(
      child: EmptyState(
        icon: Icons.task_alt,
        title: 'Imported',
        message:
            '${r.created} added, ${r.linked} linked to existing entries, ${r.merged} merged with transfers, '
            '${r.skipped} skipped.',
        actions: [
          FilledButton.tonal(
            onPressed: () => setState(() {
              _pdf = null;
              _recognised = null;
              _confirmed = false;
              _acceptDiff = false;
              _text = null;
              _fileName = null;
              _csv = null;
              _mapping = null;
              _plan = null;
              _result = null;
            }),
            child: const Text('Import another'),
          ),
          OutlinedButton(
            onPressed: () =>
                Navigator.push(context, MaterialPageRoute(builder: (_) => AccountDetailPage(_accountId!))),
            child: const Text('Open account'),
          ),
        ],
      ),
    );
  }
}

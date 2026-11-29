/// Spreadsheet statements read into rows of text, so they go through the
/// same column mapping, checks and gates as CSV:
/// * Excel .xlsx (Office Open XML),
/// * OpenDocument .ods (LibreOffice),
/// * HTML tables (many banks' ".xls" downloads are really web pages).
///
/// Also unpacks OFX/QFX files sent inside a zip. Legacy binary .xls is
/// recognised but not read.
library;

import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import 'statement.dart';

/// No real statement comes near this; a bigger unpacked part is refused so
/// a malicious zip cannot fill the memory.
const _maxPart = 50 * 1024 * 1024;

/// What a zip holds, as far as import is concerned.
sealed class ZipContent {}

class SheetRows extends ZipContent {
  SheetRows(this.rows);
  final List<List<String>> rows;
}

class ZippedText extends ZipContent {
  ZippedText(this.name, this.text);
  final String name;
  final String text;
}

bool isZip(List<int> b) => b.length > 3 && b[0] == 0x50 && b[1] == 0x4B && b[2] == 0x03 && b[3] == 0x04;

/// Old Excel 97-2003 (.xls) and other OLE2 compound files.
bool isLegacyOffice(List<int> b) =>
    b.length > 7 && b[0] == 0xD0 && b[1] == 0xCF && b[2] == 0x11 && b[3] == 0xE0 && b[4] == 0xA1;

ZipContent readZip(List<int> bytes) {
  final Archive zip;
  try {
    zip = ZipDecoder().decodeBytes(bytes);
  } on Object {
    throw StatementFormatException('This zip or Excel file is damaged');
  }
  List<int>? part(String name) {
    final f = zip.files.where((f) => f.isFile && f.name == name).firstOrNull;
    if (f == null) return null;
    if (f.size > _maxPart) throw StatementFormatException('This file is too large to be a statement');
    final data = f.content;
    if (data.length > _maxPart) throw StatementFormatException('This file is too large to be a statement');
    return data;
  }

  if (zip.files.any((f) => f.name == 'xl/workbook.xml')) return SheetRows(_xlsx(part));
  if (zip.files.any((f) => f.name == 'content.xml') &&
      utf8.decode(part('mimetype') ?? []).contains('spreadsheet')) {
    return SheetRows(_ods(utf8.decode(part('content.xml')!)));
  }
  final statements = [
    for (final f in zip.files)
      if (f.isFile && RegExp(r'\.(ofx|qfx|qif|csv|sta|940|xml)$', caseSensitive: false).hasMatch(f.name))
        f.name,
  ];
  if (statements.length == 1) return ZippedText(statements.single, decodeStatement(part(statements.single)!));
  throw StatementFormatException(
    statements.isEmpty
        ? 'This zip file holds no statement Artha can read'
        : 'This zip file holds ${statements.length} statements. Unzip it and import them one at a time.',
  );
}

XmlDocument _xml(List<int>? bytes, String what) {
  if (bytes == null) throw StatementFormatException('This Excel file has no $what');
  try {
    return XmlDocument.parse(utf8.decode(bytes));
  } on Object {
    throw StatementFormatException('This Excel file is damaged ($what)');
  }
}

Iterable<XmlElement> _all(XmlNode n, String local) =>
    n.descendants.whereType<XmlElement>().where((e) => e.localName == local);

/// The first worksheet of an .xlsx as text rows. Dates come out as
/// yyyy-mm-dd and numbers without float noise (0.30000000000000004 is 0.3).
List<List<String>> _xlsx(List<int>? Function(String) part) {
  final shared = <String>[];
  final sst = part('xl/sharedStrings.xml');
  if (sst != null) {
    for (final si in _all(_xml(sst, 'text table'), 'si')) {
      // Rich text splits a string into runs; phonetic hints (rPh) are not text.
      shared.add(
        _all(
          si,
          't',
        ).where((t) => (t.parent as XmlElement?)?.localName != 'rPh').map((t) => t.innerText).join(),
      );
    }
  }
  final wb = _xml(part('xl/workbook.xml'), 'workbook');
  final date1904 =
      _all(wb, 'workbookPr').firstOrNull?.getAttribute('date1904') == '1' ||
      _all(wb, 'workbookPr').firstOrNull?.getAttribute('date1904') == 'true';
  final firstSheet = _all(wb, 'sheet').firstOrNull;
  final relId = firstSheet?.attributes.where((a) => a.localName == 'id').firstOrNull?.value;
  var path = 'xl/worksheets/sheet1.xml';
  final rels = part('xl/_rels/workbook.xml.rels');
  if (relId != null && rels != null) {
    final target = _all(
      _xml(rels, 'links'),
      'Relationship',
    ).where((r) => r.getAttribute('Id') == relId).firstOrNull?.getAttribute('Target');
    if (target != null) {
      path = target.startsWith('/') ? target.substring(1) : 'xl/$target';
    }
  }
  if (path.contains('..')) throw StatementFormatException('This Excel file is damaged (sheet link)');

  final dateStyles = _dateStyles(part('xl/styles.xml'));
  final rows = <List<String>>[];
  for (final row in _all(_xml(part(path), 'worksheet'), 'row')) {
    final cells = <String>[];
    for (final c in row.childElements.where((e) => e.localName == 'c')) {
      final col = _column(c.getAttribute('r')) ?? cells.length;
      if (col > 1000) continue;
      while (cells.length < col) {
        cells.add('');
      }
      final type = c.getAttribute('t') ?? 'n';
      final v = c.childElements.where((e) => e.localName == 'v').firstOrNull?.innerText ?? '';
      final style = int.tryParse(c.getAttribute('s') ?? '');
      final text = switch (type) {
        's' => (int.tryParse(v) ?? -1) >= 0 && int.parse(v) < shared.length ? shared[int.parse(v)] : '',
        'inlineStr' => _all(c, 't').map((t) => t.innerText).join(),
        'str' || 'e' => v,
        'b' => v == '1' ? 'TRUE' : 'FALSE',
        'd' => v.split('T').first,
        _ when v.isEmpty => '',
        _ when style != null && dateStyles.contains(style) => _serialDate(v, date1904),
        _ => _plainNumber(v),
      };
      cells.add(text);
    }
    if (cells.any((c) => c.trim().isNotEmpty)) rows.add(cells);
  }
  return rows;
}

/// "C12" is column 2 (zero-based).
int? _column(String? ref) {
  final m = RegExp(r'^([A-Z]+)\d+$').firstMatch(ref ?? '');
  if (m == null) return null;
  var n = 0;
  for (final ch in m.group(1)!.codeUnits) {
    n = n * 26 + (ch - 64);
  }
  return n - 1;
}

/// Indexes of cell styles whose number format shows a date.
Set<int> _dateStyles(List<int>? styles) {
  if (styles == null) return const {};
  final doc = _xml(styles, 'styles');
  final custom = <int, String>{
    for (final f in _all(doc, 'numFmt'))
      int.tryParse(f.getAttribute('numFmtId') ?? '') ?? -1: f.getAttribute('formatCode') ?? '',
  };
  bool isDate(int id) {
    if ((id >= 14 && id <= 22) ||
        (id >= 45 && id <= 47) ||
        (id >= 27 && id <= 36) ||
        (id >= 50 && id <= 58)) {
      return true;
    }
    final code = custom[id];
    if (code == null) return false;
    // Drop quoted text, escapes and [colour] / [$-locale] parts before
    // looking for day, month or year letters.
    final bare = code.replaceAll(RegExp(r'"[^"]*"|\\.|\[[^\]]*\]'), '').toLowerCase();
    return RegExp('[dy]').hasMatch(bare) || (bare.contains('m') && !bare.contains('0'));
  }

  final xfs = _all(doc, 'cellXfs').firstOrNull;
  if (xfs == null) return const {};
  final out = <int>{};
  var i = 0;
  for (final xf in xfs.childElements.where((e) => e.localName == 'xf')) {
    if (isDate(int.tryParse(xf.getAttribute('numFmtId') ?? '') ?? 0)) out.add(i);
    i++;
  }
  return out;
}

/// Excel's day number as yyyy-mm-dd. Day 60 in the 1900 system is the
/// non-existent 29 Feb 1900, so later days are one less.
String _serialDate(String v, bool date1904) {
  final n = double.tryParse(v);
  if (n == null) return v;
  final days = n.floor();
  final base = date1904 ? DateTime.utc(1904, 1, 1) : DateTime.utc(1899, 12, 31);
  final d = base.add(Duration(days: date1904 ? days : (days > 59 ? days - 1 : days)));
  return '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
}

/// A stored number without binary float noise: rounded to 9 decimals and
/// trailing zeros dropped. An amount with real extra decimals then fails
/// the money reader and stops the import, rather than being rounded.
String _plainNumber(String v) {
  final n = double.tryParse(v);
  if (n == null) return v;
  if (n == n.roundToDouble() && n.abs() < 1e15) return n.toInt().toString();
  var s = n.toStringAsFixed(9);
  s = s.replaceFirst(RegExp(r'0+$'), '');
  return s.endsWith('.') ? s.substring(0, s.length - 1) : s;
}

/// The first table of an OpenDocument spreadsheet.
List<List<String>> _ods(String content) {
  final XmlDocument doc;
  try {
    doc = XmlDocument.parse(content);
  } on Object {
    throw StatementFormatException('This spreadsheet is damaged');
  }
  final table = _all(doc, 'table').firstOrNull;
  if (table == null) return const [];
  String attr(XmlElement e, String local) =>
      e.attributes.where((a) => a.localName == local).firstOrNull?.value ?? '';
  final rows = <List<String>>[];
  for (final row in _all(table, 'table-row')) {
    final cells = <String>[];
    for (final c in row.childElements.where(
      (e) => e.localName == 'table-cell' || e.localName == 'covered-table-cell',
    )) {
      final repeat = (int.tryParse(attr(c, 'number-columns-repeated')) ?? 1).clamp(1, 1000);
      final text = switch (attr(c, 'value-type')) {
        'date' => attr(c, 'date-value').split('T').first,
        'float' || 'currency' || 'percentage' => _plainNumber(attr(c, 'value')),
        _ => _all(c, 'p').map((p) => p.innerText).join(' '),
      };
      // Trailing empty cells are often repeated to the sheet's edge.
      for (var i = 0; i < repeat && cells.length < 1000; i++) {
        cells.add(text);
      }
    }
    while (cells.isNotEmpty && cells.last.trim().isEmpty) {
      cells.removeLast();
    }
    if (cells.isNotEmpty) rows.add(cells);
  }
  return rows;
}

bool looksLikeHtmlTable(String text) {
  final head = (text.length > 4000 ? text.substring(0, 4000) : text).toLowerCase();
  return (head.contains('<html') || head.contains('<table')) && text.toLowerCase().contains('<td');
}

/// The table with the most rows in an HTML page, as text rows. Works by
/// splitting on tags, in one pass, so it copes with the missing `</tr>` and
/// `</td>` that bank exports often leave out, and never slows down on odd
/// input.
List<List<String>> htmlTableRows(String html) {
  final splitTable = RegExp(r'<table\b', caseSensitive: false);
  final splitRow = RegExp(r'<tr\b', caseSensitive: false);
  final splitCell = RegExp(r'<t[dh]\b', caseSensitive: false);
  final endTable = RegExp(r'</table\s*>', caseSensitive: false);
  final endCell = RegExp(r'</t[dhr]\s*>', caseSensitive: false);
  List<List<String>> best = const [];
  for (final table in html.split(splitTable).skip(1)) {
    // Nested tables are rare in exports; the text up to the first close is
    // this table's.
    final body = table.split(endTable).first;
    final rows = <List<String>>[];
    for (final tr in body.split(splitRow).skip(1)) {
      final cells = [
        for (final td in tr.split(splitCell).skip(1))
          () {
            final open = td.indexOf('>');
            final inner = open < 0 ? '' : td.substring(open + 1);
            return _htmlText(inner.split(endCell).first);
          }(),
      ];
      if (cells.any((c) => c.isNotEmpty)) rows.add(cells);
    }
    if (rows.length > best.length) best = rows;
  }
  if (best.isEmpty) throw StatementFormatException('No table found in this web page');
  return best;
}

String _htmlText(String s) => s
    .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
    .replaceAll(RegExp(r'<[^>]*>'), '')
    .replaceAllMapped(RegExp(r'&#(x?)([0-9a-fA-F]+);'), (m) {
      final code = int.tryParse(m.group(2)!, radix: m.group(1)!.isEmpty ? 10 : 16);
      return code == null || code > 0x10FFFF ? '' : String.fromCharCode(code);
    })
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&pound;', '£')
    .replaceAll('&euro;', '€')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&amp;', '&')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

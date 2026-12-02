/// Common shape every statement parser produces.
library;

import 'dart:convert';

import 'package:brahma_core/brahma_core.dart';

class StatementLine {
  StatementLine({
    required this.date,
    required this.amount,
    this.payee = '',
    this.memo = '',
    this.ref = '',
    this.balance,
    this.currency,
  });

  /// yyyy-MM-dd
  final String date;

  /// Minor units; negative = money out of the account.
  final int amount;
  final String payee;
  final String memo;

  /// Bank's own transaction id when the format has one (OFX FITID).
  final String ref;

  /// Running balance after this line, if the statement shows one.
  final int? balance;
  final String? currency;

  String get text => [payee, memo].where((s) => s.isNotEmpty).join(' · ');
}

/// A balance the bank printed: the account held [balance] at the end of [date].
typedef BalancePoint = ({String date, int balance});

class ParsedStatement {
  ParsedStatement({
    required this.lines,
    this.currency,
    this.accountNumber,
    this.sortCode,
    this.institution,
    this.isCard = false,
    this.openingBalance,
    this.openingDate,
    this.closingBalance,
    this.closingDate,
    this.warnings = const [],
    this.checks = const [],
    this.problems = const [],
    this.checkpoints = const [],
    this.uncheckedRows = 0,
    this.uncheckedHead = 0,
  });

  /// Oldest first.
  final List<StatementLine> lines;
  final String? currency;

  /// Account number, or a card's last four digits.
  final String? accountNumber;

  /// UK sort code as 12-34-56, when the statement prints one.
  final String? sortCode;

  /// Bank or card issuer named on the statement.
  final String? institution;
  final bool isCard;

  /// Balance before the first line, when derivable.
  final int? openingBalance;

  /// The day [openingBalance] stands at (the day before the period starts).
  final String? openingDate;

  /// Balance at the end of [closingDate], when the statement states it.
  final int? closingBalance;
  final String? closingDate;
  final List<String> warnings;

  /// Figures on the statement that the rows agree with, and those they do not.
  /// Only formats that print balances or totals have any.
  final List<String> checks;
  final List<String> problems;

  /// Balances the bank printed for the account, oldest first. Imports keep
  /// them as balance checks, so the account tallies across statements.
  final List<BalancePoint> checkpoints;

  /// Rows no printed figure pins down even though others are checked: the
  /// rows up to the first printed balance when the opening balance was not
  /// printed (it is worked back from that balance, so they always "agree"),
  /// or a merged statement that has no checks of its own.
  final int uncheckedRows;

  /// Of [uncheckedRows], those before the first printed balance: a merge
  /// pins them when the worked-back opening meets the previous closing.
  final int uncheckedHead;

  /// Every row is pinned by a printed figure, and every figure agrees.
  bool get verified => checks.isNotEmpty && problems.isEmpty && uncheckedRows == 0;

  int get total => lines.fold(0, (s, l) => s + l.amount);
}

class StatementFormatException implements Exception, UserFacingError {
  StatementFormatException(this.message);
  @override
  final String message;
  @override
  String toString() => message;
}

// ---- text ----

/// Windows-1252 characters for bytes 0x80-0x9F (where it differs from
/// Latin-1): € ‚ ƒ „ … † ‡ ˆ ‰ Š ‹ Œ Ž ' ' " " • – — ˜ ™ š › œ ž Ÿ.
const _cp1252 = {
  0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E, 0x85: 0x2026, 0x86: 0x2020, //
  0x87: 0x2021, 0x88: 0x02C6, 0x89: 0x2030, 0x8A: 0x0160, 0x8B: 0x2039, 0x8C: 0x0152,
  0x8E: 0x017D, 0x91: 0x2018, 0x92: 0x2019, 0x93: 0x201C, 0x94: 0x201D, 0x95: 0x2022,
  0x96: 0x2013, 0x97: 0x2014, 0x98: 0x02DC, 0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A,
  0x9C: 0x0153, 0x9E: 0x017E, 0x9F: 0x0178,
};

/// A statement file's bytes as text: UTF-8 (with or without a byte-order
/// mark), UTF-16 (Excel's "Unicode text", with a mark or detected from its
/// zero bytes), otherwise Windows-1252 (older UK bank exports, where £ is
/// one byte).
String decodeStatement(List<int> b) {
  String utf16(int start, {required bool little}) {
    final units = <int>[];
    for (var i = start; i + 1 < b.length; i += 2) {
      units.add(little ? b[i] | (b[i + 1] << 8) : (b[i] << 8) | b[i + 1]);
    }
    return String.fromCharCodes(units);
  }

  if (b.length >= 2 && b[0] == 0xFF && b[1] == 0xFE) return utf16(2, little: true);
  if (b.length >= 2 && b[0] == 0xFE && b[1] == 0xFF) return utf16(2, little: false);
  if (b.length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) b = b.sublist(3);
  // ASCII text in UTF-16 has a zero in every other byte.
  if (b.length >= 4) {
    var even = 0, odd = 0;
    final n = b.length > 2000 ? 2000 : b.length;
    for (var i = 0; i < n; i++) {
      if (b[i] == 0) i.isEven ? even++ : odd++;
    }
    if (odd > n / 4 && even < n / 50) return utf16(0, little: true);
    if (even > n / 4 && odd < n / 50) return utf16(0, little: false);
  }
  try {
    return utf8.decode(b);
  } on FormatException {
    return String.fromCharCodes([for (final c in b) _cp1252[c] ?? c]);
  }
}

// ---- dates ----

/// The dates read both day-first and month-first: the caller must ask
/// the user and read the file again with the chosen order.
class AmbiguousDatesException implements Exception, UserFacingError {
  AmbiguousDatesException(this.sample);

  /// A date from the file whose two readings differ, as written.
  final String sample;
  @override
  String get message => 'Is $sample day-first or month-first?';
  @override
  String toString() => message;
}

const _months = {
  'jan': 1,
  'feb': 2,
  'mar': 3,
  'apr': 4,
  'may': 5,
  'jun': 6,
  'jul': 7,
  'aug': 8,
  'sep': 9,
  'oct': 10,
  'nov': 11,
  'dec': 12,
};

/// Date layouts seen in bank exports.
enum DateOrder { ymd, dmy, mdy }

String _iso(int y, int m, int d) {
  final s = '${y.toString().padLeft(4, '0')}-${m.toString().padLeft(2, '0')}-${d.toString().padLeft(2, '0')}';
  if (!isValidIsoDate(s)) throw const FormatException('no such day');
  return s;
}

int _year(String y) {
  final v = int.parse(y);
  if (y.length > 2) return v;
  // Statements are recent: '28 is 2028, not 1928. Only years well ahead of
  // now are read as last century.
  final now = DateTime.now().year % 100;
  return v <= now + 20 ? 2000 + v : 1900 + v;
}

/// Parses one date in [order] to yyyy-MM-dd, or null.
String? parseDate(String input, DateOrder order) {
  final s = input.trim().replaceAll("'", '/');
  try {
    var m = RegExp(r'^(\d{4})[-/.]?(\d{1,2})[-/.]?(\d{1,2})(?:[T ].*)?$').firstMatch(s);
    if (m != null) {
      return _iso(int.parse(m.group(1)!), int.parse(m.group(2)!), int.parse(m.group(3)!));
    }
    m = RegExp(r'^(\d{1,2})[-/. ]\s*(\d{1,2})[-/. ]\s*(\d{2,4})(?:[T ,].*)?$').firstMatch(s);
    if (m != null) {
      // Only numeric day/month triples depend on the order; ISO and
      // month-name dates parse under any order.
      if (order == DateOrder.ymd) return null;
      final a = int.parse(m.group(1)!), b = int.parse(m.group(2)!), y = _year(m.group(3)!);
      return order == DateOrder.mdy ? _iso(y, a, b) : _iso(y, b, a);
    }
    m = RegExp(r'^(\d{1,2})[-/ ]([A-Za-z]{3,9})[-/ ,]*(\d{2,4})').firstMatch(s);
    if (m != null) {
      final mon = _months[m.group(2)!.substring(0, 3).toLowerCase()];
      if (mon == null) return null;
      return _iso(_year(m.group(3)!), mon, int.parse(m.group(1)!));
    }
    m = RegExp(r'^([A-Za-z]{3,9})[ -](\d{1,2}),?[ -](\d{4})').firstMatch(s);
    if (m != null) {
      final mon = _months[m.group(1)!.substring(0, 3).toLowerCase()];
      if (mon == null) return null;
      return _iso(int.parse(m.group(3)!), mon, int.parse(m.group(2)!));
    }
  } on FormatException {
    return null;
  }
  return null;
}

/// Picks the order that parses every sample. Day-first wins ties (UK banks),
/// unless [preferMonthFirst].
DateOrder? detectDateOrder(Iterable<String> samples, {bool preferMonthFirst = false}) {
  final list = samples.where((s) => s.trim().isNotEmpty).toList();
  if (list.isEmpty) return null;
  final orders = preferMonthFirst
      ? [DateOrder.ymd, DateOrder.mdy, DateOrder.dmy]
      : [DateOrder.ymd, DateOrder.dmy, DateOrder.mdy];
  for (final o in orders) {
    if (list.every((s) => parseDate(s, o) != null)) return o;
  }
  return null;
}

/// True when the samples read as both day-first and month-first and the two
/// readings disagree (every day is 12 or less): the user must choose.
bool ambiguousDates(Iterable<String> samples) {
  final list = samples.where((s) => s.trim().isNotEmpty).toList();
  if (list.isEmpty) return false;
  final dmy = list.map((s) => parseDate(s, DateOrder.dmy)).toList();
  final mdy = list.map((s) => parseDate(s, DateOrder.mdy)).toList();
  if (dmy.contains(null) || mdy.contains(null)) return false;
  for (var i = 0; i < list.length; i++) {
    if (dmy[i] != mdy[i]) return true;
  }
  return false;
}

// ---- amounts ----

/// Minus signs other than the ASCII hyphen that exports and PDFs use.
final _minus = RegExp(r'[\u2010\u2011\u2012\u2013\u2014\u2212\uFE58\uFE63\uFF0D]', unicode: true);

/// Spaces used as thousands separators (no-break, thin, narrow no-break).
final _space = RegExp(r'[\u00A0\u2007\u2009\u202F]', unicode: true);

/// Puts an amount as written into the form [parseMinor] reads: any minus
/// sign becomes '-', odd spaces go, and "Dr."/"Cr." lose their full stop.
String cleanAmount(String v) => v
    .replaceAll(_minus, '-')
    .replaceAll(_space, ' ')
    .trim()
    .replaceFirstMapped(
      RegExp(r'(?<![A-Za-z])(dr|cr)\.?$', caseSensitive: false),
      (m) => m.group(1)!.toUpperCase(),
    );

/// [parseMinor] after [cleanAmount]: the one way every reader reads money.
int? readAmount(String v, int scale, {String decimalSeparator = '.'}) =>
    parseMinor(cleanAmount(v), scale, decimalSeparator: decimalSeparator);

// ---- refs ----

/// Stable 64-bit FNV-1a hash as hex, for content-based duplicate detection.
String stableHash(String s) {
  var h = 0xcbf29ce484222325;
  for (final c in s.codeUnits) {
    h ^= c;
    h *= 0x100000001b3; // wraps mod 2^64 on native platforms
  }
  return h.toUnsigned(64).toRadixString(16).padLeft(16, '0');
}

/// Duplicate-detection key per line. With a bank id: the id with the date
/// and amount, because banks reuse ids (cheque numbers, "000000"), so an id
/// alone would drop a different payment. Without one: a hash of date,
/// amount, text and its position among identical same-day lines (two £3
/// coffees on one day stay two).
List<String> lineRefs(List<StatementLine> lines) {
  final seen = <String, int>{};
  return [
    for (final l in lines)
      if (l.ref.isNotEmpty)
        () {
          final base = 'r:${l.ref}|${l.date}|${l.amount}';
          final n = seen.update(base, (v) => v + 1, ifAbsent: () => 0);
          return n == 0 ? base : '$base|$n';
        }()
      else
        () {
          final base = '${l.date}|${l.amount}|${l.text.toLowerCase().replaceAll(RegExp(r'\s+'), ' ')}';
          final n = seen.update(base, (v) => v + 1, ifAbsent: () => 0);
          return 'h:${stableHash('$base|$n')}';
        }(),
  ];
}

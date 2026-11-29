/// AI help for CSV statements whose columns Artha cannot place.
///
/// The provider only says which column holds what. The normal CSV reader
/// then reads every row with that mapping, the user checks it on the
/// Columns card, and the import review still checks dates, amounts and
/// running balances. A wrong answer gives a wrong-looking preview or a
/// read error, never made-up transactions.
library;

import '../import/csv_statement.dart';
import '../import/statement.dart';
import 'ai_provider.dart';

/// Rows sent: enough to see the header and a few transactions.
const csvMapRows = 12;

const csvMapSystem = '''
You read the first rows of a bank or card statement exported as CSV and say which column holds what.
Columns are numbered from 0. header_row is the row number of the column titles, or -1 when there are
none. Use -1 for any column the file does not have. Give either amount (one signed column) or debit
and credit (money out and money in as separate columns). date_order is how the dates are written.
invert is true when spending is shown as a positive amount in the amount column. decimal_separator
is "." for 1,234.56 or "," for 1.234,56.''';

const _col = {'type': 'integer'};

const csvMapSchema = <String, Object?>{
  'type': 'object',
  'additionalProperties': false,
  'required': [
    'header_row',
    'date',
    'amount',
    'debit',
    'credit',
    'payee',
    'memo',
    'balance',
    'date_order',
    'invert',
    'decimal_separator',
  ],
  'properties': {
    'header_row': _col,
    'date': _col,
    'amount': _col,
    'debit': _col,
    'credit': _col,
    'payee': _col,
    'memo': _col,
    'balance': _col,
    'date_order': {
      'type': 'string',
      'enum': ['dmy', 'mdy', 'ymd'],
    },
    'invert': {'type': 'boolean'},
    'decimal_separator': {
      'type': 'string',
      'enum': ['.', ','],
    },
  },
};

String csvMapBrief(List<List<String>> rows) {
  final b = StringBuffer()..writeln('Rows (row number: column 0 | column 1 | ...):');
  for (final (i, r) in rows.take(csvMapRows).indexed) {
    b.writeln('$i: ${r.join(' | ')}');
  }
  return b.toString().trim();
}

/// A mapping when the answer names a real date column and real amount
/// column(s); null otherwise. Out-of-range columns are treated as absent.
CsvMapping? parseCsvMap(Map<String, Object?> json, List<List<String>> rows) {
  final width = rows.fold(0, (w, r) => r.length > w ? r.length : w);
  int? col(String key) => switch (json[key]) {
    final int i when i >= 0 && i < width => i,
    _ => null,
  };
  final date = col('date');
  final header = switch (json['header_row']) {
    final int h when h >= -1 && h < rows.length && h < csvMapRows => h,
    _ => -1,
  };
  final amount = col('amount');
  final debit = amount == null ? col('debit') : null;
  final credit = amount == null ? col('credit') : null;
  final money = {amount, debit, credit}..remove(null);
  if (date == null || money.isEmpty || money.contains(date)) return null;
  return CsvMapping(
    headerRow: header,
    date: date,
    amount: amount,
    debit: debit,
    credit: credit,
    payee: col('payee'),
    memo: col('memo'),
    balance: col('balance'),
    dateOrder: DateOrder.values.firstWhere((d) => d.name == json['date_order'], orElse: () => DateOrder.dmy),
    invert: amount != null && json['invert'] == true,
    decimalSeparator: json['decimal_separator'] == ',' ? ',' : '.',
  );
}

Future<CsvMapping?> csvMapFromAi(AiProvider ai, List<List<String>> rows, String brief) async =>
    parseCsvMap(await ai.json(system: csvMapSystem, user: brief, schema: csvMapSchema), rows);

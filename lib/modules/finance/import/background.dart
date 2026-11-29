/// Statement parsing off the UI isolate, so a large file never freezes the
/// screen. Each helper is top-level: its closure captures only its own
/// arguments, which are plain data and can cross to the worker isolate.
library;

import 'dart:isolate';

import 'csv_statement.dart';
import 'ofx_qif.dart';
import 'pdf_statement.dart';
import 'pdf_text.dart';
import 'statement.dart';

Future<String> decodeInBackground(List<int> bytes) => Isolate.run(() => decodeStatement(bytes));

Future<List<List<String>>> csvRowsInBackground(String text) => Isolate.run(() => parseCsv(text));

Future<ParsedStatement> csvApplyInBackground(CsvMapping m, List<List<String>> rows, int scale) =>
    Isolate.run(() => m.apply(rows, scale));

Future<List<ParsedStatement>> ofxInBackground(String text, int scale) =>
    Isolate.run(() => parseOfxStatements(text, scale));

Future<List<ParsedStatement>> qifInBackground(String text, int scale, {DateOrder? order}) =>
    Isolate.run(() => parseQifStatements(text, scale, order: order));

Future<ParsedStatement> pdfInBackground(List<PdfLine> lines) => Isolate.run(() => parsePdfStatement(lines));

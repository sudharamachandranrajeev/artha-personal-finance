/// Positioned text from a PDF, read with PDFium. Statement parsing works on
/// these words and lines so it stays independent of the PDF library.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:pdfrx/pdfrx.dart';

import 'ocr.dart';
import 'statement.dart';

export 'ocr.dart' show OcrEngine, platformOcr;

/// One word on a page; x grows rightwards, y downwards from the page top.
class PdfWord {
  PdfWord(this.text, this.left, this.right, this.top, this.bottom, {this.confidence});
  final String text;

  /// How sure text recognition was (0-1), for words read from a scan by an
  /// engine that says; null for real PDF text.
  final double? confidence;
  final double left;
  final double right;
  final double top;
  final double bottom;
  double get height => bottom - top;
}

/// Words sharing a baseline, left to right.
class PdfLine {
  PdfLine(this.page, this.words, {this.scanned = false});
  final int page;

  /// Read from a picture by text recognition rather than from PDF text.
  final bool scanned;
  final List<PdfWord> words;
  double get top => words.map((w) => w.top).reduce((a, b) => a < b ? a : b);
  String get text => words.map((w) => w.text).join(' ');
}

/// Larger documents are not a bank statement.
const maxPdfPages = 200;

/// Pages without text are rendered at this many pixels per PDF point
/// (about 300 dpi), which text recognition reads best.
const _scanScale = 300 / 72;

/// Reading a scanned page takes about a second; a scan longer than this is
/// not one statement.
const maxScanPages = 40;

/// Reads every page's text as lines, top to bottom. Pages that are only a
/// picture (a scan) are read with [ocr] when there is one.
Future<List<PdfLine>> readPdfLines(Uint8List bytes, {OcrEngine? ocr}) async {
  await pdfrxFlutterInitialize();
  final PdfDocument doc;
  try {
    doc = await PdfDocument.openData(bytes, passwordProvider: () => null);
  } on PdfPasswordException {
    throw StatementFormatException('That PDF is password protected. Save an unprotected copy first.');
  } catch (_) {
    throw StatementFormatException('That file is not a readable PDF');
  }
  try {
    if (doc.pages.length > maxPdfPages) {
      throw StatementFormatException('That PDF has over $maxPdfPages pages; it is not a statement');
    }
    final lines = <PdfLine>[];
    var scanned = 0;
    for (final page in doc.pages) {
      final raw = await page.loadText();
      final words = raw == null ? const <PdfWord>[] : _words(raw, page.height);
      if (words.isNotEmpty) {
        lines.addAll(_lines(page.pageNumber, words));
      } else if (ocr != null) {
        if (++scanned > maxScanPages) {
          throw StatementFormatException(
            'That scan has over $maxScanPages pages; import one statement at a time',
          );
        }
        lines.addAll(await _scanPage(page, ocr));
      }
    }
    if (lines.isEmpty) {
      throw StatementFormatException(
        ocr == null
            ? 'That PDF has no text in it (a scan or photo), and this device cannot read scans. '
                  'Download the statement from online banking instead.'
            : 'No text could be read from that PDF. If it is a scan, scan it again more clearly, '
                  'or download the statement from online banking instead.',
      );
    }
    return lines;
  } finally {
    await doc.dispose();
  }
}

/// Renders a page in gray and reads it, in page points like real text. A
/// page is drawn at 300 dpi, or smaller if that would pass [maxOcrSide]: a
/// PDF can declare a page metres wide, which must not exhaust memory.
Future<List<PdfLine>> _scanPage(PdfPage page, OcrEngine ocr) async {
  final scale = min(_scanScale, maxOcrSide / max(page.width, page.height));
  final w = max(1, (page.width * scale).round()), h = max(1, (page.height * scale).round());
  final image = await page.render(
    fullWidth: w.toDouble(),
    fullHeight: h.toDouble(),
    backgroundColor: 0xFFFFFFFF,
    flags: PdfPageRenderFlags.grayscale,
  );
  if (image == null) return const [];
  final GrayImage gray;
  try {
    gray = GrayImage.fromColour(image.pixels, image.width, image.height, bgra: true);
  } finally {
    image.dispose();
  }
  final words = await ocr.read(gray);
  return scannedLines(page.pageNumber, words, 1 / scale);
}

/// Lines from recognised words, scaled from pixels to the page's units,
/// with misread figures put right where the shape is unmistakable.
List<PdfLine> scannedLines(int page, List<PdfWord> words, double scale) => [
  for (final l in _lines(page, [
    for (final w in words)
      PdfWord(
        w.text,
        w.left * scale,
        w.right * scale,
        w.top * scale,
        w.bottom * scale,
        confidence: w.confidence,
      ),
  ]))
    PdfLine(l.page, fixScannedFigures(l.words), scanned: true),
];

/// A pound sign read as a letter, sometimes swallowing a following 1.
final _poundAlone = RegExp(r'^[Ef£][l1I|]?$');

/// Text shaped like an amount once letters that look like digits are
/// read as digits: "1,2O4.5O", ",OOO.OO", "El2.50".
final _amountish = RegExp(r'^[Ef£]?-?[0-9OolI|]*([,.][0-9OolI|]+)*[.,][0-9Oo]{2}$');

/// The leading thousands of a figure that recognition split off at its
/// comma ("25," "165.34" or "1" ",887.74"), sometimes losing it ("21" "779.04").
/// The tail must be a whole group ("165.34") or grouped itself ("4,785.28"):
/// "12" next to "5.00" stays two words.
final _groupHead = RegExp(r'^[0-9]{1,3},?$');
final _groupTail = RegExp(r'^(,?[0-9]{3}|[0-9]{1,3}(,[0-9]{3})+)\.[0-9]{2}$');

/// "14785.28" -> "14,785.28".
String _grouped(String plain) {
  final dot = plain.indexOf('.');
  final whole = plain.substring(0, dot);
  final b = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) b.write(',');
    b.write(whole[i]);
  }
  return '$b${plain.substring(dot)}';
}

/// Puts right what text recognition commonly gets wrong in figures: O for
/// 0, l or I for 1, and a pound sign read as E or f. The sign is dropped
/// rather than guessed (E is also how a euro sign misreads); the statement's
/// currency comes from elsewhere on it. Words that are not figure-shaped
/// (Oct, Ltd, I) are left alone. Any slip still meets the balance check.
List<PdfWord> fixScannedFigures(List<PdfWord> words) {
  final out = <PdfWord>[];
  for (var i = 0; i < words.length; i++) {
    var w = words[i];
    final next = i + 1 < words.length ? words[i + 1] : null;
    // "El" ",OOO.OO" or "El" "12.50": one amount split at the misread sign.
    if (next != null &&
        _poundAlone.hasMatch(w.text) &&
        next.left - w.right < w.height &&
        _amountish.hasMatch('${w.text.substring(1)}${next.text}')) {
      w = PdfWord(
        w.text + next.text,
        w.left,
        next.right,
        w.top < next.top ? w.top : next.top,
        w.bottom > next.bottom ? w.bottom : next.bottom,
      );
      i++;
    }
    final t = w.text;
    if (_amountish.hasMatch(t) && t.contains(RegExp('[0-9,.]'))) {
      final fixed = t
          .replaceFirst(RegExp('^[Ef£]'), '')
          .replaceAll(RegExp('[Oo]'), '0')
          .replaceAll(RegExp('[lI|]'), '1');
      // A changed figure is unsure by construction: it is listed for the
      // user to check, and the balance check still applies.
      if (fixed != t) w = PdfWord(fixed, w.left, w.right, w.top, w.bottom, confidence: 0);
    }
    out.add(w);
  }
  // Then "1" "4," "785.28" (letters already read as digits): a grouped
  // figure split at its commas, in as many pieces as it has groups. Join the
  // pieces back to front, stepping back after each join. Columns sit far
  // apart, so only a gap narrower than the text joins two words.
  for (var i = 0; i + 1 < out.length;) {
    final w = out[i], after = out[i + 1];
    if (_groupHead.hasMatch(w.text) && _groupTail.hasMatch(after.text) && after.left - w.right < w.height) {
      out[i] = PdfWord(
        _grouped('${w.text}${after.text}'.replaceAll(',', '')),
        w.left,
        after.right,
        w.top < after.top ? w.top : after.top,
        w.bottom > after.bottom ? w.bottom : after.bottom,
        confidence: 0,
      );
      out.removeAt(i + 1);
      if (i > 0) i--;
    } else {
      i++;
    }
  }
  return out;
}

/// Reads a photo of a statement page.
Future<List<PdfLine>> readPhotoLines(Uint8List bytes, OcrEngine? ocr) async {
  if (ocr == null) {
    throw StatementFormatException('This device cannot read photos of statements. Use a PDF or CSV.');
  }
  final gray = await decodePhoto(bytes);
  // Photos have no page size; a 4000-pixel side at about 300 dpi is a page.
  final lines = scannedLines(1, await ocr.read(gray), 1 / _scanScale);
  if (lines.isEmpty) throw StatementFormatException('No text could be read from that photo');
  return lines;
}

/// Words a scan was unsure of in rows that hold figures: the amounts and
/// dates worth checking by eye. Engines that give no confidence (Windows)
/// mark nothing; the balance check still applies.
List<String> unsureLines(List<PdfLine> lines, {double below = 0.8}) => [
  for (final l in lines)
    if (l.scanned && l.words.any((w) => (w.confidence ?? 1) < below && w.text.contains(RegExp(r'\d'))))
      'Page ${l.page}: "${l.text}"',
];

List<PdfWord> _words(PdfPageRawText raw, double pageHeight) {
  final words = <PdfWord>[];
  final text = raw.fullText;
  final buf = StringBuffer();
  double l = 0, r = 0, t = 0, b = 0;
  void flush() {
    if (buf.isNotEmpty) words.add(PdfWord(buf.toString(), l, r, t, b));
    buf.clear();
  }

  for (var i = 0; i < text.length && i < raw.charRects.length; i++) {
    final c = text[i];
    final rect = raw.charRects[i];
    if (c.trim().isEmpty) {
      flush();
      continue;
    }
    final top = pageHeight - rect.top, bottom = pageHeight - rect.bottom;
    // PDFium inserts spaces where text has gaps; only a wide gap without one
    // splits here. Glyph boxes of commas and dots are tiny, so measure against
    // the word's full height so far.
    final h = buf.isEmpty
        ? (bottom - top).abs()
        : [(bottom - top).abs(), b - t].reduce((x, y) => x > y ? x : y);
    // A new word at a jump back, a gap wider than about a space, or a new line.
    if (buf.isNotEmpty && (rect.left < r - h * 0.5 || rect.left - r > h || top > b || bottom < t)) {
      flush();
    }
    if (buf.isEmpty) {
      l = rect.left;
      t = top;
      b = bottom;
    }
    buf.write(c);
    r = rect.right;
    if (top < t) t = top;
    if (bottom > b) b = bottom;
  }
  flush();
  return words;
}

/// Groups words whose vertical centres fall within half a line of each other.
List<PdfLine> _lines(int page, List<PdfWord> words) {
  final sorted = [...words]..sort((a, b) => (a.top + a.bottom).compareTo(b.top + b.bottom));
  final out = <List<PdfWord>>[];
  for (final w in sorted) {
    final mid = (w.top + w.bottom) / 2;
    final last = out.isEmpty ? null : out.last;
    if (last != null) {
      final lmid = (last.first.top + last.first.bottom) / 2;
      if ((mid - lmid).abs() <= w.height * 0.5) {
        last.add(w);
        continue;
      }
    }
    out.add([w]);
  }
  return [for (final ws in out) PdfLine(page, ws..sort((a, b) => a.left.compareTo(b.left)))];
}

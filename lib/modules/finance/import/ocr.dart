/// Text recognition for scanned statements and photos, with each
/// platform's own engine: Windows' built-in OCR, ML Kit on Android, and
/// tesseract on Linux. Words come back with their positions, so the PDF
/// statement reader handles a scan like a text PDF. Pictures go to the
/// engine in memory (stdin or bytes); nothing is written to disk.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

import 'pdf_text.dart';
import 'statement.dart';

/// A grayscale picture: one byte per pixel, rows top to bottom.
class GrayImage {
  GrayImage(this.width, this.height, this.pixels) : assert(pixels.length == width * height);
  final int width;
  final int height;
  final Uint8List pixels;

  /// From BGRA (PDFium) or RGBA (Flutter) bytes; the weights are the same
  /// either way round, near enough for text.
  factory GrayImage.fromColour(Uint8List colour, int width, int height, {bool bgra = false}) {
    final out = Uint8List(width * height);
    final (r, b) = bgra ? (2, 0) : (0, 2);
    for (var i = 0, j = 0; i < out.length; i++, j += 4) {
      out[i] = (colour[j + r] * 77 + colour[j + 1] * 150 + colour[j + b] * 29) >> 8;
    }
    return GrayImage(width, height, out);
  }

  /// An 8-bit palettised BMP (Windows' decoder reads it).
  Uint8List toBmp() {
    final stride = (width + 3) & ~3;
    const header = 14 + 40 + 256 * 4;
    final size = header + stride * height;
    final b = ByteData(size);
    b.setUint8(0, 0x42);
    b.setUint8(1, 0x4D);
    b.setUint32(2, size, Endian.little);
    b.setUint32(10, header, Endian.little);
    b.setUint32(14, 40, Endian.little);
    b.setInt32(18, width, Endian.little);
    b.setInt32(22, -height, Endian.little); // top-down rows
    b.setUint16(26, 1, Endian.little);
    b.setUint16(28, 8, Endian.little);
    b.setUint32(34, stride * height, Endian.little);
    b.setUint32(46, 256, Endian.little);
    for (var i = 0; i < 256; i++) {
      b.setUint32(54 + i * 4, i | i << 8 | i << 16, Endian.little);
    }
    final out = b.buffer.asUint8List();
    for (var y = 0; y < height; y++) {
      out.setRange(header + y * stride, header + y * stride + width, pixels, y * width);
    }
    return out;
  }

  /// A binary PGM (tesseract reads it from stdin).
  Uint8List toPgm() {
    final head = ascii.encode('P5\n$width $height\n255\n');
    return Uint8List(head.length + pixels.length)
      ..setRange(0, head.length, head)
      ..setRange(head.length, head.length + pixels.length, pixels);
  }

  /// NV21 with neutral colour, which ML Kit takes as raw bytes.
  Uint8List toNv21() {
    final chroma = ((width + 1) ~/ 2) * ((height + 1) ~/ 2) * 2;
    return Uint8List(pixels.length + chroma)
      ..setRange(0, pixels.length, pixels)
      ..fillRange(pixels.length, pixels.length + chroma, 128);
  }
}

/// Longest side a photo is read at: enough for statement print, small
/// enough for every engine's limits.
const maxOcrSide = 4000;

/// Decodes a JPEG, PNG, WebP (or what else Flutter reads) photo to gray.
Future<GrayImage> decodePhoto(Uint8List bytes) async {
  final ui.Codec codec;
  try {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final scale = maxOcrSide / (descriptor.width > descriptor.height ? descriptor.width : descriptor.height);
    codec = await descriptor.instantiateCodec(
      targetWidth: scale < 1 ? (descriptor.width * scale).round() : null,
      targetHeight: scale < 1 ? (descriptor.height * scale).round() : null,
    );
  } catch (_) {
    throw StatementFormatException('That picture could not be read. Use a JPEG or PNG photo.');
  }
  final frame = await codec.getNextFrame();
  final image = frame.image;
  try {
    final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    return GrayImage.fromColour(rgba!.buffer.asUint8List(), image.width, image.height);
  } finally {
    image.dispose();
    codec.dispose();
  }
}

/// The platform cannot read pictures, and what to do about it.
class OcrUnavailableException extends StatementFormatException {
  OcrUnavailableException(super.message);
}

/// Reads the words in a picture, with pixel positions.
abstract class OcrEngine {
  Future<List<PdfWord>> read(GrayImage image);
}

/// This platform's engine (null where Artha has none: macOS, iOS).
OcrEngine? platformOcr() {
  if (Platform.isWindows) return WindowsOcr();
  if (Platform.isAndroid) return MlKitOcr();
  if (Platform.isLinux) return TesseractOcr();
  return null;
}

/// Windows.Media.Ocr through Windows PowerShell 5.1 (it projects WinRT;
/// PowerShell 7 does not). The picture arrives on stdin as base64; words
/// leave on stdout as x, y, width, height, text separated by tabs. No
/// double quotes, so it passes through -Command unchanged.
class WindowsOcr implements OcrEngine {
  static const _script = r'''
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.InMemoryRandomAccessStream, Windows.Storage.Streams, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.DataWriter, Windows.Storage.Streams, ContentType = WindowsRuntime]
$asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
function Await($op, [Type]$t) { $task = $asTask.MakeGenericMethod($t).Invoke($null, @($op)); $task.Wait(-1) | Out-Null; $task.Result }
$engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
if (-not $engine) { exit 3 }
# Redirected stdin is PowerShell's $input; reading the stream directly races it.
$bytes = [Convert]::FromBase64String((@($input) -join ''))
$stream = New-Object Windows.Storage.Streams.InMemoryRandomAccessStream
$writer = New-Object Windows.Storage.Streams.DataWriter($stream)
$writer.WriteBytes($bytes)
$null = Await ($writer.StoreAsync()) ([UInt32])
$stream.Seek(0)
$decoder = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
$bitmap = Await ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
$result = Await ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
$out = New-Object Text.StringBuilder
foreach ($line in $result.Lines) { foreach ($w in $line.Words) { $r = $w.BoundingRect
  [void]$out.Append([string]::Join([char]9, @([int]$r.X, [int]$r.Y, [int]$r.Width, [int]$r.Height, $w.Text)) + [char]10) } }
[Console]::Out.Write($out.ToString())
''';

  /// Windows PowerShell by full path, never whatever is first on PATH.
  static String get _powershell =>
      '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';

  @override
  Future<List<PdfWord>> read(GrayImage image) async {
    final p = await Process.start(_powershell, ['-NoProfile', '-NonInteractive', '-Command', _script]);
    final out = p.stdout.transform(utf8.decoder).join();
    final err = p.stderr.transform(utf8.decoder).join();
    p.stdin.write(base64.encode(image.toBmp()));
    await p.stdin.close();
    final code = await p.exitCode.timeout(
      const Duration(minutes: 2),
      onTimeout: () {
        p.kill();
        throw StatementFormatException('Reading the scan took too long');
      },
    );
    if (code == 3) {
      throw OcrUnavailableException(
        'Windows has no text recognition for your language. In Settings, open Time & language, '
        'Language & region, choose your language, then Language options, and install '
        '"Optical character recognition". Then import again.',
      );
    }
    if (code != 0) {
      throw StatementFormatException(
        'Windows could not read the scan (${(await err).trim().split('\n').first})',
      );
    }
    return parseTabWords(await out);
  }
}

/// x, y, width, height, text per line, as WindowsOcr prints them.
List<PdfWord> parseTabWords(String text) => [
  for (final line in const LineSplitter().convert(text))
    if (line.split('\t') case [final x, final y, final w, final h, final word, ...]
        when word.trim().isNotEmpty)
      PdfWord(
        word.trim(),
        double.parse(x),
        double.parse(x) + double.parse(w),
        double.parse(y),
        double.parse(y) + double.parse(h),
      ),
];

/// tesseract (installed with Artha's Linux package), reading a PGM on
/// stdin and printing its TSV on stdout.
class TesseractOcr implements OcrEngine {
  /// The package manager's tesseract, found before any on PATH: a program
  /// dropped into a user-writable folder early in PATH is not run instead.
  static String get program => const [
    '/usr/bin/tesseract',
    '/usr/local/bin/tesseract',
    '/run/current-system/sw/bin/tesseract',
  ].firstWhere((x) => File(x).existsSync(), orElse: () => 'tesseract');

  @override
  Future<List<PdfWord>> read(GrayImage image) async {
    final Process p;
    try {
      // psm 6: one block of text, which keeps statement rows on one line.
      p = await Process.start(program, ['stdin', 'stdout', '--psm', '6', 'tsv']);
    } on ProcessException {
      throw OcrUnavailableException(
        'Reading scans needs tesseract. Install it with your package manager '
        '(for example: sudo apt install tesseract-ocr), then import again.',
      );
    }
    final out = p.stdout.transform(utf8.decoder).join();
    final err = p.stderr.transform(utf8.decoder).join();
    p.stdin.add(image.toPgm());
    await p.stdin.close();
    final code = await p.exitCode.timeout(
      const Duration(minutes: 2),
      onTimeout: () {
        p.kill();
        throw StatementFormatException('Reading the scan took too long');
      },
    );
    if (code != 0) {
      throw StatementFormatException(
        'tesseract could not read the scan (${(await err).trim().split('\n').last})',
      );
    }
    return parseTesseractTsv(await out);
  }
}

/// Word rows (level 5) of tesseract's TSV, with its confidence (0-100).
List<PdfWord> parseTesseractTsv(String tsv) {
  final words = <PdfWord>[];
  for (final line in const LineSplitter().convert(tsv).skip(1)) {
    final c = line.split('\t');
    if (c.length < 12 || c[0] != '5' || c[11].trim().isEmpty) continue;
    final left = double.parse(c[6]), top = double.parse(c[7]);
    words.add(
      PdfWord(
        c[11].trim(),
        left,
        left + double.parse(c[8]),
        top,
        top + double.parse(c[9]),
        confidence: (double.tryParse(c[10]) ?? 0) / 100,
      ),
    );
  }
  return words;
}

/// Google ML Kit's on-device Latin text model (bundled; no download, no
/// network).
class MlKitOcr implements OcrEngine {
  @override
  Future<List<PdfWord>> read(GrayImage image) async {
    final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      final result = await recognizer.processImage(
        InputImage.fromBytes(
          bytes: image.toNv21(),
          metadata: InputImageMetadata(
            size: ui.Size(image.width.toDouble(), image.height.toDouble()),
            rotation: InputImageRotation.rotation0deg,
            format: InputImageFormat.nv21,
            bytesPerRow: image.width,
          ),
        ),
      );
      return [
        for (final block in result.blocks)
          for (final line in block.lines)
            for (final e in line.elements)
              PdfWord(
                e.text,
                e.boundingBox.left,
                e.boundingBox.right,
                e.boundingBox.top,
                e.boundingBox.bottom,
                confidence: e.confidence,
              ),
      ];
    } finally {
      await recognizer.close();
    }
  }
}

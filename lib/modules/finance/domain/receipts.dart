import 'dart:io';

import 'package:brahma_core/brahma_core.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../db/database.dart';

class ReceiptException implements Exception, UserFacingError {
  ReceiptException(this.message);
  @override
  final String message;
  @override
  String toString() => message;
}

/// The largest receipt kept: a phone photo or a few-page PDF fits easily.
const maxReceiptBytes = 20 * 1024 * 1024;

/// File types a receipt may be, by extension.
const receiptTypes = {
  'pdf': 'application/pdf',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'png': 'image/png',
  'webp': 'image/webp',
  'heic': 'image/heic',
};

/// Receipts attached to entries. The file stays on the device that added
/// it, encrypted with a key derived from this device's database key, so it
/// is as safe as the books and never leaves the device. Its row syncs (end
/// to end encrypted like every row) so other devices can say where it is.
class ReceiptStore {
  ReceiptStore(this.store, this.keys, {this.deviceName = '', this.dir});

  final Store store;
  final KeyVault keys;
  final String deviceName;

  /// Where the encrypted files go; the app's support folder unless set (tests).
  final Directory? dir;

  AppDatabase get _db => store.db as AppDatabase;
  static final _aead = Xchacha20.poly1305Aead();
  SecretKey? _key;

  Future<SecretKey> _secret() async => _key ??= await Hkdf(
    hmac: Hmac.sha256(),
    outputLength: 32,
  ).deriveKey(secretKey: SecretKey(_hexBytes(await keys.databaseKey())), info: 'artha receipts v1'.codeUnits);

  Future<Directory> _where() async =>
      dir ?? Directory(p.join((await getApplicationSupportDirectory()).path, 'receipts'));

  Future<Directory> _folder() async => (await _where()).create(recursive: true);

  Future<File> _file(String id) async => File(p.join((await _folder()).path, '$id.bin'));

  /// True when this device holds the file.
  bool here(ReceiptRow r) => r.deviceId == store.deviceId;

  /// Where the file is, for a device that does not hold it.
  static String whereIs(ReceiptRow r) =>
      'Saved on ${r.deviceName.isEmpty ? 'another device' : r.deviceName}. '
      'Receipts stay on the device that added them; open it there.';

  Future<List<ReceiptRow>> forEntry(String entryId) =>
      (_db.select(_db.receipts)
            ..where((r) => r.entryId.equals(entryId) & r.deleted.equals(false))
            ..orderBy([(r) => OrderingTerm(expression: r.added), (r) => OrderingTerm(expression: r.id)]))
          .get();

  /// Encrypts [bytes] to this device's receipt folder and records it on
  /// [entryId].
  Future<ReceiptRow> attach(String entryId, String fileName, Uint8List bytes) async {
    final ext = p.extension(fileName).toLowerCase().replaceFirst('.', '');
    final mime = receiptTypes[ext];
    if (mime == null) throw ReceiptException('A receipt must be a photo (JPG, PNG, WebP, HEIC) or a PDF');
    if (bytes.isEmpty) throw ReceiptException('$fileName is empty');
    if (bytes.length > maxReceiptBytes) throw ReceiptException('$fileName is over 20 MB');
    final id = newId();
    final box = await _aead.encrypt(bytes, secretKey: await _secret(), aad: id.codeUnits);
    final file = await _file(id);
    await file.writeAsBytes(box.concatenation(), flush: true);
    final row = ReceiptRow(
      id: id,
      hlc: '',
      deleted: false,
      entryId: entryId,
      deviceId: store.deviceId,
      deviceName: deviceName,
      fileName: p.basename(fileName),
      mime: mime,
      size: bytes.length,
      sha256: _hex((await Sha256().hash(bytes)).bytes),
      added: DateTime.now().toIso8601String().substring(0, 10),
    );
    try {
      await store.save(_db.receipts, row, id);
    } catch (_) {
      await file.delete();
      rethrow;
    }
    return row;
  }

  /// The file's bytes, decrypted in memory; never written out in clear.
  Future<Uint8List> open(ReceiptRow r) async {
    if (!here(r)) throw ReceiptException(whereIs(r));
    final file = await _file(r.id);
    if (!await file.exists()) {
      throw ReceiptException('The file for ${r.fileName} is missing from this device');
    }
    final List<int> clear;
    try {
      final box = SecretBox.fromConcatenation(
        await file.readAsBytes(),
        nonceLength: _aead.nonceLength,
        macLength: _aead.macAlgorithm.macLength,
      );
      clear = await _aead.decrypt(box, secretKey: await _secret(), aad: r.id.codeUnits);
    } catch (_) {
      throw ReceiptException('${r.fileName} is damaged and cannot be opened');
    }
    if (_hex((await Sha256().hash(clear)).bytes) != r.sha256) {
      throw ReceiptException('${r.fileName} does not match what was attached');
    }
    return Uint8List.fromList(clear);
  }

  /// Removes the receipt everywhere; the file goes only from the device
  /// that holds it (others never had it).
  Future<void> remove(ReceiptRow r) async {
    await store.remove(_db.receipts, r.id);
    if (here(r)) {
      final file = await _file(r.id);
      if (await file.exists()) await file.delete();
    }
  }

  /// Deletes this device's files whose receipt was removed (here or on
  /// another device) or whose entry was deleted. Only files the books say
  /// are gone: a file with no row (say, the books were restored from a
  /// backup) is kept. Run at start-up; returns how many went.
  Future<int> sweep() async {
    final gone = await _db
        .customSelect(
          'SELECT r.id FROM receipts r LEFT JOIN entries e ON e.id = r.entry_id '
          'WHERE r.device_id = ? AND (r.deleted = 1 OR e.id IS NULL OR e.deleted = 1)',
          variables: [Variable(store.deviceId)],
        )
        .get();
    if (gone.isEmpty) return 0;
    var n = 0;
    for (final row in gone) {
      final file = await _file(row.read<String>('id'));
      if (await file.exists()) {
        await file.delete();
        n++;
      }
    }
    return n;
  }
}

List<int> _hexBytes(String hex) => [
  for (var i = 0; i + 1 < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
];

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

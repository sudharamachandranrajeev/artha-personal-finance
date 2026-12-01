import 'package:brahma_core/brahma_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../../app/providers.dart';
import '../../../db/database.dart';
import '../domain/receipts.dart';

/// The receipts on one entry, reloaded after any change (here or synced).
final receiptsProvider = FutureProvider.family<List<ReceiptRow>, String>((ref, entryId) {
  ref.watch(revisionProvider);
  return ref.read(sessionProvider).receipts.forEntry(entryId);
});

/// The receipts on one entry: attach, view, remove. A receipt added on
/// another device shows where it is instead of opening.
class ReceiptsSection extends ConsumerWidget {
  const ReceiptsSection(this.entryId, {super.key});

  final String entryId;

  Future<void> _attach(BuildContext context, WidgetRef ref, ReceiptStore receipts) async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: 'Choose a receipt (photo or PDF)',
      type: FileType.custom,
      allowedExtensions: receiptTypes.keys.toList(),
    );
    if (picked.isEmpty || !context.mounted) return;
    final f = picked.single;
    final size = await f.length();
    if (!context.mounted) return;
    if (size != null && size > maxReceiptBytes) {
      return showError(context, ReceiptException('${f.name} is over 20 MB'));
    }
    if (await guarded(context, () async => receipts.attach(entryId, f.name, await f.readAsBytes()))) {
      ref.changed();
    }
  }

  Future<void> _open(BuildContext context, ReceiptStore receipts, ReceiptRow r) async {
    if (!receipts.here(r)) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          icon: const Icon(Icons.devices_other),
          title: Text(r.fileName),
          content: Text(ReceiptStore.whereIs(r)),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
        ),
      );
      return;
    }
    Uint8List? bytes;
    await guarded(context, () async => bytes = await receipts.open(r));
    if (bytes == null || !context.mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _ReceiptViewer(r, bytes!)));
  }

  Future<void> _remove(BuildContext context, WidgetRef ref, ReceiptStore receipts, ReceiptRow r) async {
    final here = receipts.here(r);
    final ok = await confirm(
      context,
      title: 'Remove ${r.fileName}?',
      message: here
          ? 'The file is deleted from this device. This cannot be undone.'
          : 'It is removed from this transaction. The file is deleted from '
                '${r.deviceName.isEmpty ? 'the device that holds it' : r.deviceName} the next time Artha starts there.',
      action: 'Remove',
      destructive: true,
    );
    if (!ok || !context.mounted) return;
    if (await guarded(context, () => receipts.remove(r))) ref.changed();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final receipts = ref.watch(sessionProvider).receipts;
    final list = ref.watch(receiptsProvider(entryId)).value ?? const <ReceiptRow>[];
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            leading: const Icon(Icons.receipt_outlined),
            title: const Text('Receipts'),
            subtitle: const Text('Kept encrypted on the device that adds them'),
            trailing: TextButton.icon(
              onPressed: () => _attach(context, ref, receipts),
              icon: const Icon(Icons.attach_file),
              label: const Text('Attach receipt'),
            ),
          ),
          for (final r in list)
            ListTile(
              leading: Icon(
                !receipts.here(r)
                    ? Icons.devices_other
                    : r.mime == 'application/pdf'
                    ? Icons.picture_as_pdf_outlined
                    : Icons.image_outlined,
              ),
              title: Text(r.fileName, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                receipts.here(r)
                    ? '${_size(r.size)} · on this device'
                    : 'Saved on ${r.deviceName.isEmpty ? 'another device' : r.deviceName}',
              ),
              onTap: () => _open(context, receipts, r),
              trailing: IconButton(
                tooltip: 'Remove receipt',
                icon: const Icon(Icons.close),
                onPressed: () => _remove(context, ref, receipts, r),
              ),
            ),
        ],
      ),
    );
  }
}

String _size(int bytes) =>
    bytes < 1024 * 1024 ? '${(bytes / 1024).ceil()} KB' : '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';

/// Shows a decrypted receipt from memory; nothing is written to disk.
class _ReceiptViewer extends StatelessWidget {
  const _ReceiptViewer(this.receipt, this.bytes);

  final ReceiptRow receipt;
  final Uint8List bytes;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(receipt.fileName)),
    body: receipt.mime == 'application/pdf'
        ? PdfViewer.data(bytes, sourceName: receipt.id)
        : InteractiveViewer(
            maxScale: 8,
            child: Center(
              child: Image.memory(
                bytes,
                errorBuilder: (_, _, _) => const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('This photo type cannot be shown on this device.'),
                ),
              ),
            ),
          ),
  );
}

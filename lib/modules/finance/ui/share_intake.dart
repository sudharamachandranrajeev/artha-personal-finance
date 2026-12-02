/// "Share to Artha" on Android: statements shared from another app (a
/// banking app, Files, an e-mail attachment) open in Import.
///
/// MainActivity reads shared files straight into memory and hands them over
/// on the `dev.artha.artha/share` channel; nothing is copied to disk, and a
/// sender's file name is only ever a label.
library;

import 'dart:io';

import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../import/statement.dart';
import 'import_page.dart';

const _channel = MethodChannel('dev.artha.artha/share');

/// The shared files from the platform's reply: each `{name, bytes}` or
/// `{name, error}`. Any file that could not be taken stops the lot, with
/// a reason the user can act on.
List<IncomingFile> sharedFiles(List<Object?> reply) {
  final out = <IncomingFile>[];
  for (final item in reply.whereType<Map<Object?, Object?>>()) {
    final name = item['name'] is String ? item['name']! as String : 'Shared file';
    switch (item['error']) {
      case 'too big':
        throw StatementFormatException('$name is over 20 MB; it is not a statement');
      case final String _:
        throw StatementFormatException('$name could not be read. Save it to Files and import it from there.');
    }
    final bytes = item['bytes'];
    if (bytes is Uint8List) out.add((name: name, bytes: bytes));
  }
  return out;
}

class ShareHandler extends StatefulWidget {
  const ShareHandler({super.key, required this.child});
  final Widget child;

  @override
  State<ShareHandler> createState() => _ShareHandlerState();
}

class _ShareHandlerState extends State<ShareHandler> {
  @override
  void initState() {
    super.initState();
    if (!Platform.isAndroid) return;
    // Shared while Artha was closed; then, while open, the activity says so.
    _take();
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'shared') await _take();
    });
  }

  @override
  void dispose() {
    if (Platform.isAndroid) _channel.setMethodCallHandler(null);
    super.dispose();
  }

  Future<void> _take() async {
    List<IncomingFile>? files;
    final reply = await _channel.invokeListMethod<Object?>('takeShared');
    if (reply == null || reply.isEmpty || !mounted) return;
    await guarded(context, () async => files = sharedFiles(reply));
    if (files == null || files!.isEmpty || !mounted) return;
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ImportPage(incoming: files)));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

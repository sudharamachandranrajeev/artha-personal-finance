/// "Share to Artha" on Android: statements shared from another app (a
/// banking app, Files, an e-mail attachment) open in Import.
library;

import 'dart:async';
import 'dart:io';

import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

import 'import_page.dart';

class ShareHandler extends StatefulWidget {
  const ShareHandler({super.key, required this.child});
  final Widget child;

  @override
  State<ShareHandler> createState() => _ShareHandlerState();
}

class _ShareHandlerState extends State<ShareHandler> {
  StreamSubscription<List<SharedMediaFile>>? _sub;

  @override
  void initState() {
    super.initState();
    if (!Platform.isAndroid) return;
    final share = ReceiveSharingIntent.instance;
    // Shared while Artha was closed, then while it is open.
    share.getInitialMedia().then((files) {
      _open(files);
      share.reset();
    });
    _sub = share.getMediaStream().listen(_open);
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _open(List<SharedMediaFile> shared) async {
    final paths = [
      for (final f in shared)
        if (f.type != SharedMediaType.text && f.type != SharedMediaType.url) f.path,
    ];
    if (paths.isEmpty || !mounted) return;
    List<IncomingFile>? files;
    await guarded(
      context,
      () async => files = await readIncoming([
        for (final p in paths) (name: p.split(RegExp(r'[\\/]')).last, path: p),
      ]),
    );
    if (files == null || !mounted) return;
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ImportPage(incoming: files)));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

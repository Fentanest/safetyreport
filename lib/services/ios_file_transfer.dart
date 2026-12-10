import 'dart:io';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

/// Platform boundary for iPad share popovers.
class IosFileTransfer {
  static Rect? anchor([BuildContext? context]) {
    if (!Platform.isIOS) return null;
    final box = context?.findRenderObject();
    if (box is RenderBox && box.hasSize && !box.size.isEmpty) {
      return box.localToGlobal(Offset.zero) & box.size;
    }
    final view = WidgetsBinding.instance.platformDispatcher.implicitView;
    if (view == null) return null; // share_plus also centers a missing origin.
    final size = view.physicalSize / view.devicePixelRatio;
    return Rect.fromCenter(
      center: size.center(Offset.zero),
      width: 2,
      height: 2,
    );
  }

  static Future<ShareResult> share(
    List<String> paths, {
    BuildContext? context,
  }) => SharePlus.instance.share(
    ShareParams(
      files: paths.map(XFile.new).toList(),
      sharePositionOrigin: anchor(context),
    ),
  );
}

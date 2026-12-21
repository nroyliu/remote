import 'dart:math' as math;
import 'package:flutter/widgets.dart';

const portraitHeaderHeight = 56.0;

/// Only the initial fit reserves room for controls. The canvas is always full screen.
Rect fittedDesktop(
  Size screen,
  Size remote,
  EdgeInsets safe, {
  required bool controls,
  required bool dock,
}) {
  final landscape = screen.width > screen.height;
  final side =
      math.max(safe.left, safe.right) + (controls && landscape ? 62.0 : 0.0);
  final partitioned = controls && !landscape;
  final bottom = partitioned ? (dock ? 108.0 : 54.0) : 0.0;
  final vertical = math.max(
    safe.top + (partitioned ? portraitHeaderHeight : 0),
    safe.bottom + bottom,
  );
  final available = Size(
    math.max(1, screen.width - 2 * side),
    math.max(1, screen.height - 2 * vertical),
  );
  final fitted = applyBoxFit(BoxFit.contain, remote, available).destination;
  return Rect.fromCenter(
    center: screen.center(Offset.zero),
    width: fitted.width,
    height: fitted.height,
  );
}

Offset clampDesktopPan(
  Offset pan,
  double scale,
  Size screen,
  Rect video, {
  double extraBottom = 0,
}) {
  double axis(double value, double extent, double length, double extra) {
    final center = extent * (1 - scale) / 2;
    final overflow = math.max(0.0, length * scale - extent) / 2;
    return value.clamp(center - overflow - extra, center + overflow);
  }

  return Offset(
    axis(pan.dx, screen.width, video.width, 0),
    axis(pan.dy, screen.height, video.height, extraBottom),
  );
}

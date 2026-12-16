// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'package:flutter/widgets.dart';

/// Shared colour tokens repeatedly used across Termaxal GUI views.
///
/// View-specific dark shades that intentionally differ between views are left
/// at their call sites rather than unified here.
abstract final class TermaxalColors {
  /// Signature slate-blue brand accent.
  static const Color signature = Color(0xFF99AEBB);

  /// Primary dark canvas, scaffold background, and recessed dialog input fill.
  static const Color canvas = Color(0xFF0D1117);

  /// Card, panel, and sheet surface (`ThemeData.colorScheme.surface`).
  static const Color surface = Color(0xFF161B26);

  /// AppBar and compact dark dialog surface.
  static const Color surfaceBar = Color(0xFF161B22);

  /// Standard modal, AlertDialog, menu, and bottom-sheet background.
  static const Color dialog = Color(0xFF1E2430);

  /// Custom SnackBar surface.
  static const Color snackbar = Color(0xFF161F2E);

  /// Navigation rail and bottom navigation chrome background.
  static const Color navBar = Color(0xFF121620);

  /// Navigation selection indicator and secondary container fill.
  static const Color navIndicator = Color(0xFF1E2738);

  /// Subtle border used on dialog inputs and framed boxes.
  static const Color border = Color(0xFF30363D);

  /// Soft red error text and icon highlight on dark surfaces.
  static const Color errorSoft = Color(0xFFFF8B8B);
}

/// Shared spacing scale (in logical pixels) and common padding presets.
abstract final class TermaxalSpacing {
  static const double xs = 4.0;
  static const double sm = 6.0;
  static const double md = 8.0;
  static const double lg = 12.0;
  static const double xl = 16.0;
  static const double xxl = 20.0;

  static const EdgeInsets pagePadding = EdgeInsets.all(xl);
  static const EdgeInsets cardPadding = EdgeInsets.all(lg);
}

/// Shared corner radius scale (in logical pixels).
abstract final class TermaxalRadius {
  static const double xs = 4.0;
  static const double sm = 6.0;
  static const double md = 8.0;
  static const double lg = 10.0;
  static const double xl = 12.0;
}

/// Responsive layout width breakpoints (in logical pixels).
abstract final class TermaxalBreakpoints {
  /// Below this width views switch to compact/mobile layout.
  static const double compact = 720.0;

  /// At or above this width desktop typography sizing is used.
  static const double desktop = 1024.0;
}

/// Shared typography constants and responsive minimum font helper.
abstract final class TermaxalTypography {
  static const double fontSizeCompact = 12.0;
  static const double fontSizeDesktop = 14.0;
  static const String monospace = 'monospace';

  /// Minimum body font size: 14 on desktop-sized windows, 12 below 1024 px.
  static double minFont(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= TermaxalBreakpoints.desktop
          ? fontSizeDesktop
          : fontSizeCompact;
}

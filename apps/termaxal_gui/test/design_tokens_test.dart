import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/main.dart';
import 'package:termaxal_gui/theme/tokens.dart';
import 'package:termaxal_gui/views/diagnostic_dialog.dart';
import 'package:termaxal_gui/views/transfer_panel.dart' show minFont;

void main() {
  test('TermaxalColors preserve exact hex values', () {
    expect(TermaxalColors.signature, const Color(0xFF99AEBB));
    expect(TermaxalColors.canvas, const Color(0xFF0D1117));
    expect(TermaxalColors.surface, const Color(0xFF161B26));
    expect(TermaxalColors.surfaceBar, const Color(0xFF161B22));
    expect(TermaxalColors.dialog, const Color(0xFF1E2430));
    expect(TermaxalColors.snackbar, const Color(0xFF161F2E));
    expect(TermaxalColors.navBar, const Color(0xFF121620));
    expect(TermaxalColors.navIndicator, const Color(0xFF1E2738));
    expect(TermaxalColors.border, const Color(0xFF30363D));
    expect(TermaxalColors.errorSoft, const Color(0xFFFF8B8B));
    expect(TermaxalApp.signatureColor, TermaxalColors.signature);
    expect(DiagnosticDialog.signatureColor, TermaxalColors.signature);
  });

  test('TermaxalSpacing, TermaxalRadius, and TermaxalBreakpoints values', () {
    expect(TermaxalSpacing.xs, 4.0);
    expect(TermaxalSpacing.sm, 6.0);
    expect(TermaxalSpacing.md, 8.0);
    expect(TermaxalSpacing.lg, 12.0);
    expect(TermaxalSpacing.xl, 16.0);
    expect(TermaxalSpacing.xxl, 20.0);
    expect(TermaxalSpacing.pagePadding, const EdgeInsets.all(16));
    expect(TermaxalSpacing.cardPadding, const EdgeInsets.all(12));

    expect(TermaxalRadius.xs, 4.0);
    expect(TermaxalRadius.sm, 6.0);
    expect(TermaxalRadius.md, 8.0);
    expect(TermaxalRadius.lg, 10.0);
    expect(TermaxalRadius.xl, 12.0);

    expect(TermaxalBreakpoints.compact, 720.0);
    expect(TermaxalBreakpoints.desktop, 1024.0);
  });

  testWidgets('TermaxalTypography.minFont matches desktop and compact breakpoints',
      (WidgetTester tester) async {
    double? compactSize;
    double? transferCompactSize;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1023, 800)),
        child: Builder(
          builder: (context) {
            compactSize = TermaxalTypography.minFont(context);
            transferCompactSize = minFont(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(compactSize, 12.0);
    expect(transferCompactSize, 12.0);

    double? desktopSize;
    double? transferDesktopSize;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1024, 800)),
        child: Builder(
          builder: (context) {
            desktopSize = TermaxalTypography.minFont(context);
            transferDesktopSize = minFont(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(desktopSize, 14.0);
    expect(transferDesktopSize, 14.0);
  });

  testWidgets('TermaxalApp theme uses shared design tokens', (WidgetTester tester) async {
    await tester.pumpWidget(const TermaxalApp());
    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    final theme = app.theme!;

    expect(theme.scaffoldBackgroundColor, TermaxalColors.canvas);
    expect(theme.colorScheme.secondary, TermaxalColors.signature);
    expect(theme.colorScheme.surface, TermaxalColors.surface);
    expect(theme.colorScheme.secondaryContainer, TermaxalColors.navIndicator);
    expect(theme.navigationRailTheme.backgroundColor, TermaxalColors.navBar);
    expect(theme.navigationRailTheme.indicatorColor, TermaxalColors.navIndicator);
    expect(theme.cardColor, TermaxalColors.surface);
  });
}

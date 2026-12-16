part of '../terminal_screen.dart';

const double _baseFontSize = 14.5;
const double _minFitFontSize = 4;
const double _maxFitFontSize = 64;

TerminalStyle _terminalStyle(double fontSize) => TerminalStyle(
      fontSize: fontSize,
      height: 1.22,
      fontFamily: 'JetBrains Mono',
      fontFamilyFallback: const [
        'Fira Code',
        'Cascadia Mono',
        'DejaVu Sans Mono',
        'Noto Sans Mono',
        'Roboto Mono',
        'monospace',
      ],
    );

/// Cell size at [fontSize], measured exactly the way xterm's painter does.
Size _measureCell(double fontSize) {
  const sample = 'mmmmmmmmmm';
  final textStyle = _terminalStyle(fontSize).toTextStyle();
  final builder = ui.ParagraphBuilder(textStyle.getParagraphStyle())
    ..pushStyle(textStyle.getTextStyle(textScaler: TextScaler.noScaling))
    ..addText(sample);
  final paragraph = builder.build()..layout(const ui.ParagraphConstraints(width: double.infinity));
  final size = Size(paragraph.maxIntrinsicWidth / sample.length, paragraph.height);
  paragraph.dispose();
  return size;
}

const double _minZoom = 0.5;
const double _maxZoom = 3.5;

/// The view's zoom. Not getMaxScaleOnAxis(): zoom only scales x and y, so below
/// 100% that would report the untouched z axis (1.0).
double _scaleOf(Matrix4 m) => m.entry(0, 0);

mixin _TerminalScreenZoom on State<TerminalScreen> {
  TerminalTab? get _activeTab;
  (Size, int, int)? get _fitKey;
  set _fitKey((Size, int, int)? value);
  ({double fontSize, Size grid})? get _fitValue;
  set _fitValue(({double fontSize, Size grid})? value);

  /// Largest font at which a fixed [cols]×[rows] grid fits [box]: one dimension is
  /// filled, the other is centred by the caller. Shrinks on small windows, grows on
  /// large ones.
  ({double fontSize, Size grid}) _fitGrid(Size box, int cols, int rows) {
    final key = (box, cols, rows);
    if (_fitKey == key && _fitValue != null) return _fitValue!;
    ({double fontSize, Size grid}) result;
    if (box.width <= 0 || box.height <= 0 || !box.isFinite) {
      final cell = _measureCell(_baseFontSize);
      result = (fontSize: _baseFontSize, grid: Size(cols * cell.width, rows * cell.height));
    } else {
      final base = _measureCell(_baseFontSize);
      var font = (_baseFontSize *
              math.min(box.width / (cols * base.width), box.height / (rows * base.height)))
          .clamp(_minFitFontSize, _maxFitFontSize);
      var cell = _measureCell(font);
      // Glyph metrics don't scale perfectly linearly; step down until the grid fits.
      for (var i = 0; i < 6; i++) {
        final w = cols * cell.width, h = rows * cell.height;
        if ((w <= box.width && h <= box.height) || font <= _minFitFontSize) break;
        font = math.max(_minFitFontSize, font * math.min(box.width / w, box.height / h) * 0.999);
        cell = _measureCell(font);
      }
      result = (fontSize: font, grid: Size(cols * cell.width, rows * cell.height));
    }
    _fitKey = key;
    _fitValue = result;
    return result;
  }

  void _zoom(double factor) {
    final tab = _activeTab;
    if (tab == null) return;

    final currentMatrix = tab.transformController.value;
    final newMatrix = currentMatrix.clone()..scaleByDouble(factor, factor, 1.0, 1.0);
    setState(() {
      tab.transformController.value = newMatrix;
    });
  }

  /// Ctrl+wheel zoom around [focal] (scene coordinates), within the viewer's limits.
  void _zoomAt(TerminalTab tab, double factor, Offset focal) {
    final current = tab.transformController.value;
    final scale = _scaleOf(current);
    final target = (scale * factor).clamp(_minZoom, _maxZoom);
    if ((target - 1.0).abs() < 0.04) {
      setState(() => tab.transformController.value = Matrix4.identity());
      return;
    }
    final f = target / scale;
    if ((f - 1.0).abs() < 1e-3) return;
    final next = current.clone()
      ..translateByDouble(focal.dx, focal.dy, 0, 1)
      ..scaleByDouble(f, f, 1.0, 1.0)
      ..translateByDouble(-focal.dx, -focal.dy, 0, 1);
    setState(() => tab.transformController.value = next);
  }

  void _resetZoom() {
    final tab = _activeTab;
    if (tab == null) return;

    setState(() {
      tab.transformController.value = Matrix4.identity();
    });
  }

  bool _isZoomed(TerminalTab tab) {
    final scale = _scaleOf(tab.transformController.value);
    return (scale - 1.0).abs() > 0.05;
  }
}

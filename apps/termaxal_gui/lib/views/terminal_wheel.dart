import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:xterm/xterm.dart';

import '../services/terminal_input.dart';

/// Mouse wheel over a terminal, as in common terminal emulators:
/// * wheel scrolls (the scrollback, or the application when it asked for mouse
///   reports, e.g. tmux with `mouse on`, vim, less in the alternate screen);
/// * Ctrl+wheel (also Cmd+wheel on macOS) zooms.
///
/// xterm's own scroll views handle plain scrolling; [wheelPhysics] makes them step
/// aside for Ctrl+wheel, and while the application takes mouse reports in the
/// normal screen (where xterm would scroll its local scrollback instead).
/// [TerminalWheel] then takes what is left, so the enclosing InteractiveViewer
/// never turns a plain wheel into a zoom.
class TerminalWheel extends StatefulWidget {
  const TerminalWheel({
    super.key,
    required this.terminal,
    required this.viewKey,
    required this.onZoom,
    required this.child,
  });

  final Terminal terminal;
  final GlobalKey<TerminalViewState> viewKey;

  /// Zoom by [factor] around [focalPoint] (in this widget's coordinates).
  final void Function(double factor, Offset focalPoint) onZoom;
  final Widget child;

  /// Whether the held modifiers turn the wheel into zoom.
  static bool get zoomModifierPressed {
    final kb = HardwareKeyboard.instance;
    return kb.isControlPressed || (Platform.isMacOS && kb.isMetaPressed);
  }

  /// Wheel/touch-drag goes to the application whenever mouse scroll reporting
  /// is enabled or the terminal is in the alternate screen (where local
  /// scrollback is empty).
  static bool appTakesWheel(Terminal terminal) =>
      terminal.mouseMode.reportScroll || terminal.isUsingAltBuffer;

  /// Physics for the terminal's scroll views: they ignore the wheel/drag while
  /// it is meant for zooming or for the application.
  static ScrollPhysics wheelPhysics(Terminal terminal) =>
      _YieldingPhysics(() => zoomModifierPressed || appTakesWheel(terminal));

  @override
  State<TerminalWheel> createState() => _TerminalWheelState();
}

class _TerminalWheelState extends State<TerminalWheel> {
  double _pending = 0;
  double _touchPending = 0;
  Offset? _lastTouchPos;

  void _onSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    // Registered after any scroll view below that can use the event, so this only
    // runs when none did.
    GestureBinding.instance.pointerSignalResolver.register(event, (e) {
      final scroll = e as PointerScrollEvent;
      if (TerminalWheel.zoomModifierPressed) {
        final dy = scroll.scrollDelta.dy;
        if (dy != 0) widget.onZoom(dy < 0 ? 1.1 : 1 / 1.1, scroll.localPosition);
      } else if (widget.terminal.mouseMode.reportScroll) {
        _sendWheelDeltaToApp(scroll.scrollDelta.dy, scroll.position, scroll.kind);
      } else if (widget.terminal.isUsingAltBuffer) {
        _sendAlternateScrollDelta(scroll.scrollDelta.dy, scroll.kind);
      }
      // Otherwise there is nothing to scroll; consuming it keeps it from zooming.
    });
  }

  void _onPointerDown(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      _lastTouchPos = event.position;
      _touchPending = 0;
    }
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.kind != PointerDeviceKind.touch) return;
    if (!TerminalWheel.appTakesWheel(widget.terminal)) {
      _lastTouchPos = event.position;
      return;
    }
    final prev = _lastTouchPos;
    _lastTouchPos = event.position;
    if (prev == null) return;

    // Natural touch scrolling: dragging down (dy > 0) pulls history down -> scroll up.
    final dy = -(event.position.dy - prev.dy);
    if (dy == 0) return;

    final render = widget.viewKey.currentState?.renderTerminal;
    final step = (render?.lineHeight ?? 20.0) * 1.4;
    _touchPending += dy;
    final lines = (_touchPending / step).truncate();
    if (lines == 0) return;
    _touchPending -= lines * step;

    if (widget.terminal.mouseMode.reportScroll) {
      _emitWheelSteps(lines, event.position);
    } else if (widget.terminal.isUsingAltBuffer) {
      _emitAlternateArrowSteps(lines);
    }
  }

  void _onPointerUpOrCancel(PointerEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      _lastTouchPos = null;
      _touchPending = 0;
    }
  }

  int _consumeLines(double deltaDy, PointerDeviceKind kind, double lineHeight) {
    if (kind == PointerDeviceKind.mouse) {
      return deltaDy.sign.toInt();
    }
    _pending += deltaDy;
    final step = lineHeight * 3;
    final lines = (_pending / step).truncate();
    _pending -= lines * step;
    return lines;
  }

  void _sendWheelDeltaToApp(double deltaDy, Offset globalPos, PointerDeviceKind kind) {
    final render = widget.viewKey.currentState?.renderTerminal;
    if (render == null) return;
    final lines = _consumeLines(deltaDy, kind, render.lineHeight);
    if (lines == 0) return;
    _emitWheelSteps(lines, globalPos);
  }

  void _sendAlternateScrollDelta(double deltaDy, PointerDeviceKind kind) {
    final render = widget.viewKey.currentState?.renderTerminal;
    final lines = _consumeLines(deltaDy, kind, render?.lineHeight ?? 20.0);
    if (lines == 0) return;
    _emitAlternateArrowSteps(lines);
  }

  void _emitWheelSteps(int lines, Offset globalPos) {
    final render = widget.viewKey.currentState?.renderTerminal;
    if (render == null) return;
    final terminal = widget.terminal;
    final cell = render.getCellOffset(render.globalToLocal(globalPos));
    final firstScreenRow = terminal.buffer.lines.length - terminal.viewHeight;
    final position = CellOffset(cell.x, (cell.y - firstScreenRow).clamp(0, terminal.viewHeight - 1));
    for (var i = 0; i < lines.abs().clamp(1, 10); i++) {
      terminal.mouseInput(
        lines < 0 ? TerminalMouseButton.wheelUp : TerminalMouseButton.wheelDown,
        TerminalMouseButtonState.down,
        position,
      );
    }
  }

  void _emitAlternateArrowSteps(int lines) {
    final key = lines < 0 ? TerminalKey.arrowUp : TerminalKey.arrowDown;
    void send() {
      for (var i = 0; i < lines.abs().clamp(1, 10); i++) {
        widget.terminal.keyInput(key);
      }
    }

    // Scrolling is not a key press: leave the on-screen Ctrl/Alt armed.
    final terminal = widget.terminal;
    if (terminal is TermaxalTerminal) {
      terminal.withoutLatch(send);
    } else {
      send();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerSignal: _onSignal,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _onPointerUpOrCancel,
      onPointerCancel: _onPointerUpOrCancel,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(physics: TerminalWheel.wheelPhysics(widget.terminal)),
        child: widget.child,
      ),
    );
  }
}

/// Mouse handler that reports wheel buttons with the standard codes. xterm 4.0.0
/// sends wheel up/down as 68/69 instead of 64/65, i.e. as Shift+wheel, which tmux
/// and most apps don't bind, so the wheel did nothing there.
class WheelReportFix extends TerminalMouseHandler {
  const WheelReportFix([this.inner = defaultMouseHandler]);

  final TerminalMouseHandler inner;

  @override
  String? call(TerminalMouseEvent event) {
    final out = inner.call(event);
    if (out == null || !event.button.isWheel) return out;
    final wrong = event.button.id;
    final right = wrong - 4;
    return out
        .replaceFirst('\x1b[<$wrong;', '\x1b[<$right;') // SGR
        .replaceFirst('\x1b[M${String.fromCharCode(32 + wrong)}', '\x1b[M${String.fromCharCode(32 + right)}') // normal/UTF-8
        .replaceFirst('\x1b[${32 + wrong};', '\x1b[${32 + right};'); // urxvt
  }
}

class _YieldingPhysics extends ScrollPhysics {
  const _YieldingPhysics(this.yieldNow, {super.parent});

  final bool Function() yieldNow;

  @override
  _YieldingPhysics applyTo(ScrollPhysics? ancestor) => _YieldingPhysics(yieldNow, parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) => !yieldNow() && super.shouldAcceptUserOffset(position);
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class TrackpadWidget extends StatefulWidget {
  final void Function(String input) onKey;
  final VoidCallback onClose;

  const TrackpadWidget({
    super.key,
    required this.onKey,
    required this.onClose,
  });

  @override
  State<TrackpadWidget> createState() => _TrackpadWidgetState();
}

class _TrackpadWidgetState extends State<TrackpadWidget> {
  double _accumulatedDx = 0.0;
  double _accumulatedDy = 0.0;
  static const double _threshold = 18.0;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 140,
      decoration: BoxDecoration(
        color: const Color(0xFF141923),
        border: Border(
          top: BorderSide(color: Colors.cyanAccent.withValues(alpha: 0.3), width: 1.5),
        ),
      ),
      child: Stack(
        children: [
          // Gesture detector covering the whole surface
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) {
              _accumulatedDx = 0.0;
              _accumulatedDy = 0.0;
            },
            onPanUpdate: (details) {
              _accumulatedDx += details.delta.dx;
              _accumulatedDy += details.delta.dy;

              if (_accumulatedDy <= -_threshold) {
                // Dragged UP
                HapticFeedback.selectionClick();
                widget.onKey('\x1b[A');
                _accumulatedDy = 0;
              } else if (_accumulatedDy >= _threshold) {
                // Dragged DOWN
                HapticFeedback.selectionClick();
                widget.onKey('\x1b[B');
                _accumulatedDy = 0;
              }

              if (_accumulatedDx <= -_threshold) {
                // Dragged LEFT
                HapticFeedback.selectionClick();
                widget.onKey('\x1b[D');
                _accumulatedDx = 0;
              } else if (_accumulatedDx >= _threshold) {
                // Dragged RIGHT
                HapticFeedback.selectionClick();
                widget.onKey('\x1b[C');
                _accumulatedDx = 0;
              }
            },
            onTap: () {
              // Tap sends Enter
              HapticFeedback.mediumImpact();
              widget.onKey('\r');
            },
            onDoubleTap: () {
              // Double tap sends Space
              HapticFeedback.lightImpact();
              widget.onKey(' ');
            },
            onLongPress: () {
              // Long press sends Escape
              HapticFeedback.heavyImpact();
              widget.onKey('\x1b');
            },
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.touch_app_outlined,
                    size: 32,
                    color: Colors.cyanAccent.withValues(alpha: 0.6),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Touch Trackpad Surface',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Colors.white70,
                    ),
                  ),
                  const SizedBox(height: 2),
                  const Text(
                    'Swipe: Cursor Navigation  •  Tap: Enter  •  2x Tap: Space  •  Hold: Esc',
                    style: TextStyle(fontSize: 10, color: Colors.white38),
                  ),
                ],
              ),
            ),
          ),
          // Close button at top right
          Positioned(
            top: 6,
            right: 8,
            child: IconButton(
              icon: const Icon(Icons.close, size: 18, color: Colors.white54),
              onPressed: widget.onClose,
              tooltip: 'Hide trackpad',
            ),
          ),
        ],
      ),
    );
  }
}

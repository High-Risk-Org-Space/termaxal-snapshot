import 'package:flutter/material.dart';

/// Shows [children] in an [IndexedStack] and keeps them mounted (state
/// retained) while [busy] is true. Only before the first successful
/// build with `busy == false` (initial connect) is a spinner shown instead.
class KeepMountedStack extends StatefulWidget {
  const KeepMountedStack({
    super.key,
    required this.busy,
    required this.index,
    required this.children,
  });

  final bool busy;
  final int index;
  final List<Widget> children;

  @override
  State<KeepMountedStack> createState() => _KeepMountedStackState();
}

class _KeepMountedStackState extends State<KeepMountedStack> {
  bool _everReady = false;

  @override
  Widget build(BuildContext context) {
    if (!widget.busy) _everReady = true;
    if (widget.busy && !_everReady) {
      return const Center(child: CircularProgressIndicator());
    }
    return Stack(
      children: [
        Positioned.fill(
          child: IndexedStack(index: widget.index, children: widget.children),
        ),
        if (widget.busy)
          const Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: LinearProgressIndicator(minHeight: 2),
          ),
      ],
    );
  }
}

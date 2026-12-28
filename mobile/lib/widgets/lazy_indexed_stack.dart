import 'package:flutter/material.dart';

/// An [IndexedStack] that builds each child only once it has first been
/// shown, then keeps it alive for the rest of the stack's life.
///
/// A plain `IndexedStack` builds every child up front, which eagerly runs the
/// `initState` (and any network fetches) of destinations the user may never
/// open. This variant renders an empty placeholder for slots that have not yet
/// been activated, so a destination's screen is constructed lazily on first
/// visit while staying resident — and preserving its state — afterwards.
class LazyIndexedStack extends StatefulWidget {
  const LazyIndexedStack({
    super.key,
    required this.index,
    required this.children,
  });

  final int index;
  final List<Widget> children;

  @override
  State<LazyIndexedStack> createState() => _LazyIndexedStackState();
}

class _LazyIndexedStackState extends State<LazyIndexedStack> {
  late List<bool> _activated;

  @override
  void initState() {
    super.initState();
    _activated = List<bool>.filled(widget.children.length, false);
    _activate(widget.index);
  }

  @override
  void didUpdateWidget(LazyIndexedStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The child count can change when the shell swaps layouts (e.g. intro vs
    // dashboard). Resize the activation map, preserving what we already built.
    if (widget.children.length != _activated.length) {
      final previous = _activated;
      _activated = List<bool>.filled(widget.children.length, false);
      for (var i = 0;
          i < _activated.length && i < previous.length;
          i++) {
        _activated[i] = previous[i];
      }
    }
    _activate(widget.index);
  }

  void _activate(int index) {
    if (index >= 0 && index < _activated.length) {
      _activated[index] = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    return IndexedStack(
      index: widget.index,
      children: [
        for (var i = 0; i < widget.children.length; i++)
          if (_activated[i])
            widget.children[i]
          else
            const SizedBox.shrink(),
      ],
    );
  }
}

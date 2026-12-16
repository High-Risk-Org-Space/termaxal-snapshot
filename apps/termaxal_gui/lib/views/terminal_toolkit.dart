import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/src/ui/render.dart' show RenderTerminal; // ignore: implementation_imports
import 'package:xterm/xterm.dart';

import '../theme/tokens.dart';

/// Pointer, link and clipboard tools for a terminal view: selection that keeps
/// scrolling past the edges, word/line/block selection, Shift+click to extend,
/// links (plain URLs and OSC 8 hyperlinks) and OSC 52 clipboard escapes.

// ---------------------------------------------------------------------------
// Text of buffer lines, cell by cell

/// The text of one or more buffer rows plus, for every UTF-16 unit of it, the
/// cell it came from (wide characters take one entry for their first cell).
class CellText {
  final String text;
  final List<CellOffset> cells;
  const CellText(this.text, this.cells);

  /// The cells [start, end) of the text cover, as a half-open cell range.
  (CellOffset, CellOffset) range(int start, int end) {
    final first = cells[start];
    final last = cells[end - 1];
    return (first, CellOffset(last.x + 1, last.y));
  }
}

/// Text of buffer rows [from]..[to] (inclusive), joined without line breaks
/// (callers pass rows that wrap into each other).
CellText rowsText(Buffer buffer, int from, int to) {
  final out = StringBuffer();
  final cells = <CellOffset>[];
  for (var y = from; y <= to; y++) {
    final line = buffer.lines[y];
    for (var x = 0; x < line.length; x++) {
      if (x > 0 && line.getWidth(x - 1) == 2) continue;
      final cp = line.getCodePoint(x);
      final s = String.fromCharCode(cp == 0 ? 0x20 : cp);
      out.write(s);
      for (var i = 0; i < s.length; i++) {
        cells.add(CellOffset(x, y));
      }
    }
  }
  return CellText(out.toString(), cells);
}

/// The rows of the logical line (soft-wrapped rows joined) that contains [row].
(int, int) logicalLine(Buffer buffer, int row) {
  var start = row, end = row;
  while (start > 0 && buffer.lines[start].isWrapped) {
    start--;
  }
  while (end + 1 < buffer.lines.length && buffer.lines[end + 1].isWrapped) {
    end++;
  }
  return (start, end);
}

// ---------------------------------------------------------------------------
// Links

class TerminalLink {
  final String uri;

  /// Cells covered, [begin, end).
  final CellOffset begin;
  final CellOffset end;

  /// From an OSC 8 hyperlink (the text shown may differ from [uri]).
  final bool explicit;

  const TerminalLink(this.uri, this.begin, this.end, {this.explicit = false});

  bool contains(CellOffset c) => !c.isBefore(begin) && c.isBefore(end);
}

final _urlPattern = RegExp(
  r'''(?:(?:https?|ftp|file)://|mailto:|www\.)[^\s<>"'`{}|\\^]+''',
  caseSensitive: false,
);

/// Plain URLs in [text], trailing punctuation trimmed (a closing bracket stays
/// when the URL opened one, as in Wikipedia links).
List<(int, int, String)> findUrls(String text) {
  final out = <(int, int, String)>[];
  for (final m in _urlPattern.allMatches(text)) {
    var url = m.group(0)!;
    while (url.isNotEmpty) {
      final last = url[url.length - 1];
      const pairs = {')': '(', ']': '[', '}': '{'};
      if ('.,;:!?\'"'.contains(last)) {
        url = url.substring(0, url.length - 1);
      } else if (pairs.containsKey(last) &&
          pairs[last]!.allMatches(url).length < last.allMatches(url).length) {
        url = url.substring(0, url.length - 1);
      } else {
        break;
      }
    }
    if (url.length < 8) continue;
    final uri = url.toLowerCase().startsWith('www.') ? 'https://$url' : url;
    out.add((m.start, m.start + url.length, uri));
  }
  return out;
}

/// OSC 8 hyperlinks written to [terminal], tracked by cell anchors so they move
/// with the text as it scrolls.
class HyperlinkTracker {
  HyperlinkTracker(this.terminal);

  final Terminal terminal;
  final _links = <_TrackedLink>[];
  _TrackedLink? _open;
  static const _max = 2000;

  /// `ESC ] 8 ; params ; URI ST`: an empty URI ends the current link.
  void handle(List<String> args) {
    final uri = args.length > 1 ? args.sublist(1).join(';') : '';
    final buffer = terminal.buffer;
    final open = _open;
    if (open != null) {
      open.end = buffer.createAnchor(buffer.cursorX.clamp(0, terminal.viewWidth), buffer.absoluteCursorY);
      _links.add(open);
      _open = null;
      while (_links.length > _max) {
        _links.removeAt(0).dispose();
      }
    }
    if (uri.isNotEmpty && uri.length < 8192) {
      _open = _TrackedLink(
        uri,
        buffer.createAnchor(buffer.cursorX.clamp(0, terminal.viewWidth - 1), buffer.absoluteCursorY),
        terminal.isUsingAltBuffer,
      );
    }
  }

  TerminalLink? at(CellOffset cell) {
    for (var i = _links.length - 1; i >= 0; i--) {
      final l = _links[i];
      final end = l.end;
      if (l.alt != terminal.isUsingAltBuffer || !l.start.attached || end == null || !end.attached) continue;
      final link = TerminalLink(l.uri, l.start.offset, end.offset, explicit: true);
      if (link.contains(cell)) return link;
    }
    return null;
  }

  void dispose() {
    for (final l in _links) {
      l.dispose();
    }
    _links.clear();
    _open?.dispose();
  }
}

class _TrackedLink {
  _TrackedLink(this.uri, this.start, this.alt);
  final String uri;
  final CellAnchor start;
  CellAnchor? end;
  final bool alt;
  void dispose() {
    start.dispose();
    end?.dispose();
  }
}

/// The link under [cell]: an OSC 8 hyperlink, else a URL in the text.
TerminalLink? linkAt(Terminal terminal, CellOffset cell, {HyperlinkTracker? hyperlinks}) {
  final explicit = hyperlinks?.at(cell);
  if (explicit != null) return explicit;
  final buffer = terminal.buffer;
  if (cell.y < 0 || cell.y >= buffer.lines.length) return null;
  final (from, to) = logicalLine(buffer, cell.y);
  if (to - from > 64) return null; // a giant wrapped line: not worth scanning
  final text = rowsText(buffer, from, to);
  for (final (s, e, uri) in findUrls(text.text)) {
    final (b, en) = text.range(s, e);
    final link = TerminalLink(uri, b, en);
    if (link.contains(cell)) return link;
  }
  return null;
}

// ---------------------------------------------------------------------------
// OSC 52 clipboard

/// A parsed OSC 52 request: [read] asks for the clipboard, otherwise [text] is
/// what the app copied.
class Osc52 {
  final bool read;
  final String? text;
  const Osc52.read()
      : read = true,
        text = null;
  const Osc52.write(this.text) : read = false;

  /// Up to 1 MiB of base64 is accepted; anything malformed is ignored.
  static Osc52? parse(List<String> args) {
    if (args.length < 2) return null;
    final data = args.sublist(1).join(';');
    if (data == '?') return const Osc52.read();
    if (data.isEmpty || data.length > 1024 * 1024) return null;
    try {
      return Osc52.write(utf8.decode(base64.decode(data), allowMalformed: true));
    } catch (_) {
      return null;
    }
  }

  /// The reply to a read request.
  static String reply(String clipboard) => '\x1b]52;c;${base64.encode(utf8.encode(clipboard))}\x07';
}

// ---------------------------------------------------------------------------
// Pointer tools

enum _Unit { char, word, line }

/// Wraps a [TerminalView] and adds what its own gestures lack:
///  * dragging a selection past the top or bottom edge keeps scrolling and
///    extending it (and so does the wheel while dragging),
///  * double-click-drag selects by words, triple-click (-drag) by lines,
///    Alt+drag a block, Shift+click extends the selection,
///  * links: highlighted under the pointer, Ctrl/Cmd+click opens them, a tap
///    on a touch screen offers them via [onLinkTap],
///  * middle click calls [onMiddleClick] (paste).
/// When the app asked for mouse reports (tmux `mouse on`, vim ...), plain
/// presses go to the app; hold Shift to select locally anyway.
class TerminalPointerTools extends StatefulWidget {
  const TerminalPointerTools({
    super.key,
    required this.terminal,
    required this.controller,
    required this.scrollController,
    required this.viewKey,
    required this.child,
    this.hyperlinks,
    this.onOpenLink,
    this.onLinkTap,
    this.onHoverLink,
    this.onSelectionFinished,
    this.onMiddleClick,
  });

  final Terminal terminal;
  final TerminalController controller;
  final ScrollController scrollController;
  final GlobalKey<TerminalViewState> viewKey;
  final Widget child;
  final HyperlinkTracker? hyperlinks;
  final void Function(TerminalLink link)? onOpenLink;
  final void Function(TerminalLink link, Offset globalPosition)? onLinkTap;
  final void Function(TerminalLink? link)? onHoverLink;
  final void Function()? onSelectionFinished;
  final void Function()? onMiddleClick;

  @override
  State<TerminalPointerTools> createState() => TerminalPointerToolsState();
}

class TerminalPointerToolsState extends State<TerminalPointerTools> {
  // Click counting (double/triple click).
  DateTime _lastDown = DateTime.fromMillisecondsSinceEpoch(0);
  Offset _lastDownPos = Offset.zero;
  int _clicks = 0;

  // Selection drag.
  CellOffset? _anchor; // where the selection started (absolute cell)
  _Unit _unit = _Unit.char;
  bool _block = false;
  Offset? _downLocal;
  Offset? _pointerLocal;
  bool _dragging = false;
  bool _selecting = false;
  void Function()? _pendingApply;
  Timer? _autoScroll;
  double _scrollSpeed = 0;

  // Touch tap on a link.
  int? _touchPointer;
  Offset? _touchDown;
  DateTime? _touchAt;

  // Hover.
  TerminalLink? _hover;
  TerminalHighlight? _hoverHighlight;

  RenderTerminal? get _render => widget.viewKey.currentState?.renderTerminal;

  @override
  void initState() {
    super.initState();
    widget.scrollController.addListener(_onScroll);
  }

  @override
  void didUpdateWidget(TerminalPointerTools oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scrollController != widget.scrollController) {
      oldWidget.scrollController.removeListener(_onScroll);
      widget.scrollController.addListener(_onScroll);
    }
  }

  @override
  void dispose() {
    widget.scrollController.removeListener(_onScroll);
    _autoScroll?.cancel();
    _hoverHighlight?.dispose();
    super.dispose();
  }

  bool get _appWantsMouse => widget.terminal.mouseMode != MouseMode.none;

  bool get _modifierForLinks =>
      HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;

  CellOffset? _cellAt(Offset global) {
    final r = _render;
    if (r == null || !r.attached) return null;
    return r.getCellOffset(r.globalToLocal(global));
  }

  void _onPointerDown(PointerDownEvent e) {
    final r = _render;
    if (r == null) return;
    final local = r.globalToLocal(e.position);
    final cell = r.getCellOffset(local);

    if (e.kind == PointerDeviceKind.touch) {
      _touchPointer = e.pointer;
      _touchDown = e.position;
      _touchAt = DateTime.now();
      return;
    }
    if (e.buttons & kMiddleMouseButton != 0) {
      if (!_appWantsMouse || HardwareKeyboard.instance.isShiftPressed) widget.onMiddleClick?.call();
      return;
    }
    if (e.buttons & kPrimaryMouseButton == 0) return;

    final shift = HardwareKeyboard.instance.isShiftPressed;
    if (_modifierForLinks) {
      final link = linkAt(widget.terminal, cell, hyperlinks: widget.hyperlinks);
      if (link != null) {
        widget.onOpenLink?.call(link);
        _anchor = null;
        return;
      }
    }
    if (_appWantsMouse && !shift) {
      _anchor = null;
      return;
    }

    final now = DateTime.now();
    final again = now.difference(_lastDown) < const Duration(milliseconds: 450) &&
        (e.position - _lastDownPos).distance < 8;
    _clicks = again ? (_clicks % 3) + 1 : 1;
    _lastDown = now;
    _lastDownPos = e.position;

    _block = HardwareKeyboard.instance.isAltPressed;
    _unit = switch (_clicks) { 2 => _Unit.word, 3 => _Unit.line, _ => _Unit.char };
    _downLocal = local;
    _pointerLocal = local;
    _dragging = false;
    _selecting = _clicks > 1;

    final existing = widget.controller.selection;
    if (shift && existing != null && _clicks == 1) {
      // Extend: keep the end farther from the click as the anchor.
      final range = existing.normalized;
      _anchor = cell.isBefore(range.begin) ? CellOffset((range.end.x - 1).clamp(0, range.end.x), range.end.y) : range.begin;
      _selecting = true;
    } else {
      _anchor = cell;
    }
    if (_selecting) _schedule(_apply);
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (e.kind == PointerDeviceKind.touch) {
      if (e.pointer == _touchPointer && (e.position - _touchDown!).distance > 12) _touchPointer = null;
      return;
    }
    if (_anchor == null || e.buttons & kPrimaryMouseButton == 0) return;
    final r = _render;
    if (r == null) return;
    final local = r.globalToLocal(e.position);
    _pointerLocal = local;
    if (!_dragging && (local - _downLocal!).distance > 4) {
      _dragging = true;
      _selecting = true;
    }
    if (!_dragging) return;
    _schedule(_apply);

    // Past an edge (or within half a row of it): keep scrolling, faster the
    // farther out the pointer is.
    final edge = r.lineHeight / 2;
    final h = r.size.height;
    final over = local.dy < edge ? local.dy - edge : (local.dy > h - edge ? local.dy - (h - edge) : 0.0);
    _scrollSpeed = over == 0 ? 0 : over.sign * (over.abs() * 0.6).clamp(4.0, 80.0);
    if (_scrollSpeed != 0) {
      _autoScroll ??= Timer.periodic(const Duration(milliseconds: 30), (_) => _scrollStep());
    } else {
      _stopAutoScroll();
    }
  }

  void _onPointerUp(PointerUpEvent e) {
    if (e.kind == PointerDeviceKind.touch) {
      final quick = _touchAt != null && DateTime.now().difference(_touchAt!) < const Duration(milliseconds: 400);
      if (e.pointer == _touchPointer && quick && widget.onLinkTap != null) {
        final cell = _cellAt(e.position);
        final link = cell == null ? null : linkAt(widget.terminal, cell, hyperlinks: widget.hyperlinks);
        if (link != null) widget.onLinkTap!(link, e.position);
      }
      _touchPointer = null;
      return;
    }
    _stopAutoScroll();
    if (_anchor != null && _selecting) {
      // The view's own tap handling clears the selection on a press; put ours back.
      _schedule(() {
        _apply();
        widget.onSelectionFinished?.call();
      });
    }
    _dragging = false;
    _selecting = false;
  }

  void _onPointerCancel(PointerCancelEvent e) {
    _stopAutoScroll();
    _dragging = false;
    _selecting = false;
    _touchPointer = null;
  }

  void _onHover(PointerHoverEvent e) {
    final cell = _cellAt(e.position);
    final link = cell == null ? null : linkAt(widget.terminal, cell, hyperlinks: widget.hyperlinks);
    if (link?.uri == _hover?.uri && link?.begin.x == _hover?.begin.x && link?.begin.y == _hover?.begin.y) return;
    _setHover(link);
  }

  void _setHover(TerminalLink? link) {
    _hoverHighlight?.dispose();
    _hoverHighlight = null;
    _hover = link;
    if (link != null) {
      final buffer = widget.terminal.buffer;
      try {
        _hoverHighlight = widget.controller.highlight(
          p1: buffer.createAnchorFromOffset(link.begin),
          p2: buffer.createAnchorFromOffset(link.end),
          color: const Color(0x5599AEBB),
        );
      } catch (_) {}
    }
    widget.onHoverLink?.call(link);
    setState(() {});
  }

  /// Runs [f] after the current pointer event has been handled everywhere, so it
  /// wins over the view's own gesture handling of the same event.
  void _schedule(void Function() f) {
    _pendingApply = f;
    scheduleMicrotask(() {
      final p = _pendingApply;
      _pendingApply = null;
      if (mounted) p?.call();
    });
  }

  void _onScroll() {
    if (_dragging) _apply();
  }

  void _scrollStep() {
    final sc = widget.scrollController;
    if (!sc.hasClients || _scrollSpeed == 0) return _stopAutoScroll();
    final pos = sc.position;
    final target = (sc.offset + _scrollSpeed).clamp(0.0, pos.maxScrollExtent);
    if (target != sc.offset) sc.jumpTo(target);
    _apply();
  }

  void _stopAutoScroll() {
    _autoScroll?.cancel();
    _autoScroll = null;
    _scrollSpeed = 0;
  }

  /// Selects from [_anchor] to the cell under the pointer, by [_unit].
  void _apply() {
    final r = _render;
    final anchor = _anchor;
    final at = _pointerLocal;
    if (r == null || anchor == null || at == null) return;
    final buffer = widget.terminal.buffer;
    if (anchor.y >= buffer.lines.length) return;
    final to = r.getCellOffset(at);
    final forward = !to.isBefore(anchor);
    CellOffset begin, end;
    switch (_unit) {
      case _Unit.char:
        begin = forward ? anchor : to;
        end = forward ? to : anchor;
        end = CellOffset(end.x + 1, end.y);
      case _Unit.word:
        final a = buffer.getWordBoundary(anchor);
        final b = buffer.getWordBoundary(to);
        if (a == null || b == null) return;
        final m = a.merge(b).normalized;
        begin = m.begin;
        end = m.end;
      case _Unit.line:
        final first = forward ? anchor.y : to.y;
        final last = forward ? to.y : anchor.y;
        begin = CellOffset(0, logicalLine(buffer, first).$1);
        end = CellOffset(widget.terminal.viewWidth, logicalLine(buffer, last).$2);
    }
    widget.controller.setSelection(
      buffer.createAnchorFromOffset(begin),
      buffer.createAnchorFromOffset(end),
      mode: _block && _unit == _Unit.char ? SelectionMode.block : SelectionMode.line,
    );
  }

  @override
  Widget build(BuildContext context) {
    final linkCursor = _hover != null && (_modifierForLinks || !_appWantsMouse);
    return Listener(
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      onPointerHover: _onHover,
      child: MouseRegion(
        cursor: linkCursor ? SystemMouseCursors.click : MouseCursor.defer,
        onExit: (_) {
          if (_hover != null) _setHover(null);
        },
        child: widget.child,
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Find in scrollback

class FindMatch {
  final CellOffset begin, end;
  const FindMatch(this.begin, this.end);
}

/// Matches of [query] in the logical lines of [buffer] (soft-wrapped rows are
/// searched as one line).
List<FindMatch> findInBuffer(Buffer buffer, String query, {bool caseSensitive = false, int limit = 5000}) {
  if (query.isEmpty) return const [];
  final q = caseSensitive ? query : query.toLowerCase();
  final out = <FindMatch>[];
  var y = 0;
  while (y < buffer.lines.length && out.length < limit) {
    final (from, to) = logicalLine(buffer, y);
    final t = rowsText(buffer, from, to);
    final text = caseSensitive ? t.text : t.text.toLowerCase();
    var i = text.indexOf(q);
    while (i >= 0 && out.length < limit) {
      final (b, e) = t.range(i, i + q.length);
      out.add(FindMatch(b, e));
      i = text.indexOf(q, i + q.length);
    }
    y = to + 1;
  }
  return out;
}

/// Search bar over a terminal: matches are highlighted, the current one is
/// selected and scrolled into view. Enter / Shift+Enter step, Esc closes.
class TerminalFindBar extends StatefulWidget {
  const TerminalFindBar({
    super.key,
    required this.terminal,
    required this.controller,
    required this.scrollController,
    required this.viewKey,
    required this.onClose,
  });

  final Terminal terminal;
  final TerminalController controller;
  final ScrollController scrollController;
  final GlobalKey<TerminalViewState> viewKey;
  final VoidCallback onClose;

  @override
  State<TerminalFindBar> createState() => _TerminalFindBarState();
}

class _TerminalFindBarState extends State<TerminalFindBar> {
  final _query = TextEditingController();
  final _focus = FocusNode();
  bool _caseSensitive = false;
  List<FindMatch> _matches = const [];
  int _current = -1;
  final _highlights = <TerminalHighlight>[];
  int _searchedLines = -1;

  @override
  void initState() {
    super.initState();
    // Start from the selection, if any (single line).
    final sel = widget.controller.selection;
    if (sel != null && sel.begin.y == sel.end.y) {
      final r = sel.normalized;
      final t = rowsText(widget.terminal.buffer, r.begin.y, r.begin.y);
      final start = t.cells.indexWhere((c) => c.x >= r.begin.x);
      final end = t.cells.indexWhere((c) => c.x >= r.end.x);
      if (start >= 0) _query.text = t.text.substring(start, end < 0 ? t.text.length : end).trim();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focus.requestFocus();
      _query.selection = TextSelection(baseOffset: 0, extentOffset: _query.text.length);
      if (_query.text.isNotEmpty) _search(jumpBack: true);
    });
  }

  @override
  void dispose() {
    _clearHighlights();
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _clearHighlights() {
    for (final h in _highlights) {
      h.dispose();
    }
    _highlights.clear();
  }

  void _search({bool jumpBack = false}) {
    _clearHighlights();
    final buffer = widget.terminal.buffer;
    _matches = findInBuffer(buffer, _query.text, caseSensitive: _caseSensitive);
    _searchedLines = buffer.lines.length;
    for (final m in _matches.take(500)) {
      _highlights.add(widget.controller.highlight(
        p1: buffer.createAnchorFromOffset(m.begin),
        p2: buffer.createAnchorFromOffset(m.end),
        color: const Color(0x66FFC857),
      ));
    }
    // Newest output first: start at the last match.
    _current = _matches.isEmpty ? -1 : (jumpBack ? _matches.length - 1 : _current.clamp(0, _matches.length - 1));
    _show();
    setState(() {});
  }

  void _step(int dir) {
    if (widget.terminal.buffer.lines.length != _searchedLines) _search();
    if (_matches.isEmpty) return;
    setState(() => _current = (_current + dir) % _matches.length);
    _show();
  }

  void _show() {
    if (_current < 0) return;
    final m = _matches[_current];
    final buffer = widget.terminal.buffer;
    widget.controller.setSelection(buffer.createAnchorFromOffset(m.begin), buffer.createAnchorFromOffset(m.end));
    final r = widget.viewKey.currentState?.renderTerminal;
    final sc = widget.scrollController;
    if (r == null || !sc.hasClients) return;
    final y = m.begin.y * r.lineHeight;
    final view = sc.position.viewportDimension;
    if (y < sc.offset || y > sc.offset + view - r.lineHeight) {
      sc.jumpTo((y - view / 2).clamp(0.0, sc.position.maxScrollExtent));
    }
  }

  @override
  Widget build(BuildContext context) {
    final fs = TermaxalTypography.minFont(context);
    final count = _query.text.isEmpty
        ? ''
        : _matches.isEmpty
            ? 'No matches'
            : '${_current + 1} of ${_matches.length}${_matches.length >= 5000 ? '+' : ''}';
    return Material(
      color: const Color(0xFF182030),
      elevation: 6,
      borderRadius: BorderRadius.circular(TermaxalRadius.md),
      child: Container(
        width: 420,
        padding: const EdgeInsets.symmetric(horizontal: TermaxalSpacing.md, vertical: TermaxalSpacing.xs),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(TermaxalRadius.md),
          border: Border.all(color: TermaxalColors.signature.withValues(alpha: 0.5)),
        ),
        child: Row(
          children: [
            const Icon(Icons.search, size: 18, color: TermaxalColors.signature),
            const SizedBox(width: TermaxalSpacing.sm),
            Expanded(
              child: CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
                  const SingleActivator(LogicalKeyboardKey.enter): () => _step(-1),
                  const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => _step(1),
                  const SingleActivator(LogicalKeyboardKey.arrowUp): () => _step(-1),
                  const SingleActivator(LogicalKeyboardKey.arrowDown): () => _step(1),
                },
                child: TextField(
                  controller: _query,
                  focusNode: _focus,
                  style: TextStyle(fontSize: fs, color: Colors.white),
                  decoration: const InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: 'Find in terminal',
                  ),
                  onChanged: (_) => _search(jumpBack: true),
                ),
              ),
            ),
            Text(count, style: TextStyle(fontSize: fs, color: Colors.white54)),
            IconButton(
              tooltip: 'Match case',
              visualDensity: VisualDensity.compact,
              isSelected: _caseSensitive,
              icon: Text('Aa',
                  style: TextStyle(
                      fontSize: fs,
                      color: _caseSensitive ? TermaxalColors.signature : Colors.white38,
                      fontWeight: FontWeight.bold)),
              onPressed: () {
                _caseSensitive = !_caseSensitive;
                _search(jumpBack: true);
              },
            ),
            IconButton(
              tooltip: 'Previous (Enter)',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.keyboard_arrow_up, size: 18),
              onPressed: () => _step(-1),
            ),
            IconButton(
              tooltip: 'Next (Shift+Enter)',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.keyboard_arrow_down, size: 18),
              onPressed: () => _step(1),
            ),
            IconButton(
              tooltip: 'Close (Esc)',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.close, size: 18),
              onPressed: widget.onClose,
            ),
          ],
        ),
      ),
    );
  }
}

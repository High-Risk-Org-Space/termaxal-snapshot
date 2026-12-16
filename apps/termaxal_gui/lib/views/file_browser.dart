import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/file_transfer.dart';
import '../services/ipc_client.dart';
import '../services/transfers.dart';
import '../theme/tokens.dart';
import 'sync_dialog.dart';
import 'transfer_panel.dart';

const _signature = TermaxalColors.signature;

bool get _desktop => Platform.isLinux || Platform.isMacOS || Platform.isWindows;

/// Files copied or cut in a browser, for pasting in this or another one.
class _Clipboard {
  _Clipboard(this.host, this.dir, this.entries, this.cut);
  final String host;
  final String dir;
  final List<SftpEntry> entries;
  final bool cut;
}

/// Rows dragged inside the app (to move them into a folder).
class _DragPayload {
  _DragPayload(this.host, this.dir, this.entries);
  final String host;
  final String dir;
  final List<SftpEntry> entries;
}

enum _Sort { name, size, modified }

/// A file manager for one host: browse, select (Ctrl/Shift click, keyboard),
/// download, upload (also by dropping files from the desktop), rename, move (drag
/// onto a folder, cut/paste), copy, delete, permissions, properties, and folder
/// sync. Long operations run in the shared [TransferQueue].
///
/// [compact] lays it out for the terminal's side drawer: two-line rows and the
/// less common actions in menus.
class FileBrowser extends StatefulWidget {
  const FileBrowser({
    super.key,
    required this.client,
    required this.host,
    required this.path,
    this.compact = false,
    this.onPathChanged,
    this.onInsertPath,
  });

  final TermaxalClient client;
  final String host;

  /// Folder to show; changing it navigates there (e.g. following the shell).
  final String path;
  final bool compact;
  final ValueChanged<String>? onPathChanged;

  /// Offered as "Insert path in terminal" when set.
  final ValueChanged<String>? onInsertPath;

  @override
  State<FileBrowser> createState() => FileBrowserState();
}

class FileBrowserState extends State<FileBrowser> {
  static _Clipboard? _clipboard;
  static bool _showHidden = false;

  late HostFiles _fs = HostFiles(widget.client, widget.host);
  late String _path = widget.path;
  late final TextEditingController _pathCtrl = TextEditingController(text: widget.path);
  final _filterCtrl = TextEditingController();
  final _scroll = ScrollController();
  final _focus = FocusNode(debugLabel: 'file browser');

  List<SftpEntry> _entries = [];
  bool _loading = false;
  String? _error;
  final Set<String> _selected = {};
  int? _anchor;
  _Sort _sort = _Sort.name;
  bool _ascending = true;
  bool _dropHover = false;
  int? _dropRow;
  String? _dragOverFolder;
  int _lastTapIndex = -1;
  DateTime _lastTap = DateTime.fromMillisecondsSinceEpoch(0);
  int _loadSeq = 0;

  String get path => _path;
  double get _rowHeight => widget.compact ? 52 : 34;

  @override
  void initState() {
    super.initState();
    _load(_path);
  }

  @override
  void didUpdateWidget(FileBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget;
    if (old.host != widget.host) {
      _fs = HostFiles(widget.client, widget.host);
      _selected.clear();
      _load(widget.path);
    } else if (old.path != widget.path && widget.path != _path) {
      _load(widget.path);
    }
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    _filterCtrl.dispose();
    _scroll.dispose();
    _focus.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- listing

  Future<void> refresh() => _load(_path, keepSelection: true);

  Future<void> _load(String path, {bool keepSelection = false}) async {
    final seq = ++_loadSeq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final listing = await _fs.list(path);
      if (!mounted || seq != _loadSeq) return;
      final changedDir = listing.path != _path;
      setState(() {
        _path = listing.path;
        _pathCtrl.text = listing.path;
        _entries = listing.entries;
        _loading = false;
        if (!keepSelection || changedDir) {
          _selected.clear();
          _anchor = null;
        } else {
          _selected.retainAll(_entries.map((e) => e.name));
        }
      });
      if (changedDir && _scroll.hasClients) _scroll.jumpTo(0);
      if (listing.path != widget.path) widget.onPathChanged?.call(listing.path);
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _error = '$e';
        _loading = false;
        _pathCtrl.text = path;
      });
    }
  }

  void _go(String path) => _load(path);
  void _up() => _go(HostFiles.parent(_path));
  String _full(SftpEntry e) => _fs.join(_path, e.name);

  List<SftpEntry> get _visible {
    final q = _filterCtrl.text.trim().toLowerCase();
    final list = _entries
        .where((e) => _showHidden || !e.name.startsWith('.'))
        .where((e) => q.isEmpty || e.name.toLowerCase().contains(q))
        .toList();
    int by(SftpEntry a, SftpEntry b) => switch (_sort) {
          _Sort.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          _Sort.size => a.size.compareTo(b.size),
          _Sort.modified => a.modified.compareTo(b.modified),
        };
    list.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      final r = by(a, b);
      return _ascending ? r : -r;
    });
    return list;
  }

  List<SftpEntry> get _selection => _visible.where((e) => _selected.contains(e.name)).toList();

  // -------------------------------------------------------------- selection

  void _tap(int index, SftpEntry e, PointerDeviceKind? kind) {
    _focus.requestFocus();
    final now = DateTime.now();
    final isDouble = index == _lastTapIndex && now.difference(_lastTap) < const Duration(milliseconds: 400);
    _lastTap = now;
    _lastTapIndex = index;
    final keys = HardwareKeyboard.instance;
    final touch = kind == PointerDeviceKind.touch || kind == PointerDeviceKind.stylus;

    if (touch && _selected.isEmpty) {
      // Touch: a tap opens folders and downloads nothing by accident.
      if (e.isDir) {
        _open(e);
      } else {
        setState(() => _selected
          ..clear()
          ..add(e.name));
      }
      return;
    }
    if (touch) {
      setState(() => _selected.contains(e.name) ? _selected.remove(e.name) : _selected.add(e.name));
      return;
    }
    if (isDouble && !keys.isControlPressed && !keys.isMetaPressed && !keys.isShiftPressed) {
      _open(e);
      return;
    }
    setState(() {
      if (keys.isShiftPressed && _anchor != null) {
        final vis = _visible;
        final (a, b) = _anchor! < index ? (_anchor!, index) : (index, _anchor!);
        if (!keys.isControlPressed && !keys.isMetaPressed) _selected.clear();
        for (var i = a; i <= b && i < vis.length; i++) {
          _selected.add(vis[i].name);
        }
      } else if (keys.isControlPressed || keys.isMetaPressed) {
        _selected.contains(e.name) ? _selected.remove(e.name) : _selected.add(e.name);
        _anchor = index;
      } else {
        _selected
          ..clear()
          ..add(e.name);
        _anchor = index;
      }
    });
  }

  void _open(SftpEntry e) {
    if (e.isDir) {
      _go(_full(e));
    } else {
      _download([e]);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    // Only when the list itself has focus: keys typed in the path or filter
    // field are text, not file commands.
    if (!node.hasPrimaryFocus) return KeyEventResult.ignored;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    final mod = keys.isControlPressed || keys.isMetaPressed;
    final k = event.logicalKey;
    final vis = _visible;
    final sel = _selection;
    void move(int delta) {
      if (vis.isEmpty) return;
      final cur = _anchor ?? (delta > 0 ? -1 : vis.length);
      final next = (cur + delta).clamp(0, vis.length - 1);
      setState(() {
        if (!keys.isShiftPressed) _selected.clear();
        _selected.add(vis[next].name);
        _anchor = next;
      });
      final top = next * _rowHeight;
      if (_scroll.hasClients) {
        final view = _scroll.position.viewportDimension;
        if (top < _scroll.offset) _scroll.jumpTo(top);
        if (top + _rowHeight > _scroll.offset + view) _scroll.jumpTo(top + _rowHeight - view);
      }
    }

    if (k == LogicalKeyboardKey.arrowDown) {
      move(1);
    } else if (k == LogicalKeyboardKey.arrowUp && keys.isAltPressed) {
      _up();
    } else if (k == LogicalKeyboardKey.arrowUp) {
      move(-1);
    } else if (k == LogicalKeyboardKey.enter && sel.length == 1) {
      _open(sel.single);
    } else if (k == LogicalKeyboardKey.backspace) {
      _up();
    } else if ((k == LogicalKeyboardKey.delete) && sel.isNotEmpty) {
      _delete(sel);
    } else if (k == LogicalKeyboardKey.f2 && sel.length == 1) {
      _rename(sel.single);
    } else if (k == LogicalKeyboardKey.f5) {
      refresh();
    } else if (mod && k == LogicalKeyboardKey.keyA) {
      setState(() => _selected.addAll(vis.map((e) => e.name)));
    } else if (mod && k == LogicalKeyboardKey.keyC && sel.isNotEmpty) {
      _copy(sel, cut: false);
    } else if (mod && k == LogicalKeyboardKey.keyX && sel.isNotEmpty) {
      _copy(sel, cut: true);
    } else if (mod && k == LogicalKeyboardKey.keyV && _clipboard != null) {
      _paste(_path);
    } else if (k == LogicalKeyboardKey.escape && _selected.isNotEmpty) {
      setState(() => _selected.clear());
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // ---------------------------------------------------------------- actions

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        backgroundColor: TermaxalColors.snackbar,
        content: Text(message, style: TextStyle(color: Colors.white, fontSize: minFont(context))),
      ));
  }

  void _failed(String what, Object e) => _snack('$what failed: $e');

  void _done(TransferJob job) {
    if (mounted) refresh();
    if (job.state == JobState.done && job.result != null && mounted) _snack('${job.title}: ${job.result}');
  }

  Future<Conflict?> _askConflict(List<String> names, String where) {
    final fs = minFont(context);
    return showDialog<Conflict>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: Text(names.length == 1 ? '"${names.single}" already exists' : '${names.length} items already exist'),
        content: Text(
          'In $where:\n${names.take(8).join('\n')}${names.length > 8 ? '\n…' : ''}\n\n'
          'Folders are merged; "Replace" overwrites files with the same name.',
          style: TextStyle(fontSize: fs),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, Conflict.skip), child: const Text('Skip existing')),
          TextButton(onPressed: () => Navigator.pop(ctx, Conflict.keepBoth), child: const Text('Keep both')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, Conflict.replace),
            child: const Text('Replace'),
          ),
        ],
      ),
    );
  }

  /// Downloads into the downloads folder, or a folder the user picks.
  Future<void> _download(List<SftpEntry> items, {bool choose = false}) async {
    if (items.isEmpty) return;
    Directory dest;
    var conflict = Conflict.keepBoth;
    if (choose && _desktop) {
      final picked = await getDirectoryPath(
          initialDirectory: (await downloadsDir()).path, confirmButtonText: 'Download here');
      if (picked == null) return;
      dest = Directory(picked);
      final clashes = items
          .map((e) => e.name)
          .where((n) => FileSystemEntity.typeSync('$picked${Platform.pathSeparator}$n') != FileSystemEntityType.notFound)
          .toList();
      if (clashes.isNotEmpty) {
        if (!mounted) return;
        final c = await _askConflict(clashes, picked);
        if (c == null) return;
        conflict = c;
      }
    } else {
      dest = await downloadsDir();
    }
    final dir = _path;
    final title = items.length == 1 ? 'Download ${items.single.name}' : 'Download ${items.length} items';
    TransferQueue.shared.add(title, (job) async {
      final r = await downloadItems(job, _fs, dir, items, dest, conflict);
      return '${r.summary} → ${dest.path}';
    }, onFinished: (job) {
      if (job.state == JobState.done && mounted) {
        final messenger = ScaffoldMessenger.maybeOf(context);
        messenger?.hideCurrentSnackBar();
        messenger?.showSnackBar(SnackBar(
          backgroundColor: TermaxalColors.snackbar,
          content: Text('$title: ${job.result}', style: TextStyle(color: Colors.white, fontSize: minFont(context))),
          action: _desktop
              ? SnackBarAction(
                  label: 'Show in folder',
                  textColor: _signature,
                  onPressed: () => revealInFileManager(dest.path),
                )
              : null,
        ));
      }
    });
  }

  /// Uploads local files/folders into [into] (the current folder by default).
  Future<void> uploadPaths(List<String> localPaths, {String? into}) async {
    if (localPaths.isEmpty) return;
    final target = into ?? _path;
    Set<String> existing;
    try {
      existing = target == _path
          ? _entries.map((e) => e.name).toSet()
          : (await _fs.list(target)).entries.map((e) => e.name).toSet();
    } catch (e) {
      _failed('Upload', e);
      return;
    }
    final clashes = localPaths.map(HostFiles.basename).where(existing.contains).toList();
    var conflict = Conflict.replace;
    if (clashes.isNotEmpty) {
      if (!mounted) return;
      final c = await _askConflict(clashes, target);
      if (c == null) return;
      conflict = c;
    }
    final title = localPaths.length == 1
        ? 'Upload ${HostFiles.basename(localPaths.single)}'
        : 'Upload ${localPaths.length} items';
    TransferQueue.shared.add(
        title, (job) async => (await uploadPathsJob(job, _fs, localPaths, target, existing, conflict)).summary,
        onFinished: _done);
  }

  Future<void> _pickUploadFiles() async {
    final files = await openFiles(confirmButtonText: 'Upload');
    await uploadPaths(files.map((f) => f.path).toList());
  }

  Future<void> _pickUploadFolder() async {
    final dir = await getDirectoryPath(confirmButtonText: 'Upload this folder');
    if (dir != null) await uploadPaths([dir]);
  }

  Future<void> _delete(List<SftpEntry> items) async {
    if (items.isEmpty) return;
    final fs = minFont(context);
    final folders = items.where((e) => e.isDir && !e.isSymlink).length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: Text(items.length == 1 ? 'Delete "${items.single.name}"?' : 'Delete ${items.length} items?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              items.take(10).map(_full).join('\n') + (items.length > 10 ? '\n… ${items.length - 10} more' : ''),
              style: TextStyle(fontFamily: 'monospace', fontSize: fs),
            ),
            const SizedBox(height: 10),
            Text(
              [
                if (folders > 0) 'Folders are deleted with everything in them.',
                if (items.any((e) => e.isSymlink)) 'Links are removed, not what they point to.',
                'This cannot be undone.',
              ].join(' '),
              style: TextStyle(fontSize: fs, color: Colors.white70),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final dir = _path;
    TransferQueue.shared.add(items.length == 1 ? 'Delete ${items.single.name}' : 'Delete ${items.length} items',
        (job) async {
      job.update(filesTotal: items.length);
      var n = 0;
      for (final e in items) {
        job.cancel.check();
        job.update(current: e.name);
        await _fs.remove(_fs.join(dir, e.name), e);
        job.update(filesDone: ++n);
      }
      return '$n deleted';
    }, onFinished: _done);
  }

  Future<String?> _askName(String title, {String initial = '', String action = 'OK', bool selectStem = false}) {
    final ctrl = TextEditingController(text: initial);
    final dot = initial.lastIndexOf('.');
    ctrl.selection = TextSelection(baseOffset: 0, extentOffset: selectStem && dot > 0 ? dot : initial.length);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: Text(title),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(isDense: true),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: Text(action)),
        ],
      ),
    );
  }

  bool _validName(String? n) => n != null && n.isNotEmpty && n != '.' && n != '..' && !n.contains('/');

  Future<void> _newFolder() async {
    final name = await _askName('New folder', action: 'Create');
    if (!_validName(name)) return;
    try {
      await _fs.mkdir(_fs.join(_path, name!));
      await refresh();
      setState(() => _selected
        ..clear()
        ..add(name));
    } catch (e) {
      _failed('Create folder', e);
    }
  }

  Future<void> _newFile() async {
    final name = await _askName('New empty file', action: 'Create');
    if (!_validName(name)) return;
    try {
      await _fs.createFile(_fs.join(_path, name!));
      await refresh();
      setState(() => _selected
        ..clear()
        ..add(name));
    } catch (e) {
      _failed('Create file', e);
    }
  }

  Future<void> _rename(SftpEntry e) async {
    final name = await _askName('Rename', initial: e.name, action: 'Rename', selectStem: !e.isDir);
    if (!_validName(name) || name == e.name) return;
    try {
      await _fs.rename(_full(e), _fs.join(_path, name!));
      await refresh();
      setState(() => _selected
        ..clear()
        ..add(name));
    } catch (err) {
      _failed('Rename', err);
    }
  }

  Future<void> _duplicate(SftpEntry e) async {
    final taken = _entries.map((x) => x.name).toSet();
    final dot = e.isDir ? -1 : e.name.lastIndexOf('.');
    final stem = dot > 0 ? e.name.substring(0, dot) : e.name;
    final ext = dot > 0 ? e.name.substring(dot) : '';
    var name = '$stem copy$ext';
    for (var i = 2; taken.contains(name); i++) {
      name = '$stem copy $i$ext';
    }
    final dir = _path;
    TransferQueue.shared.add('Duplicate ${e.name}', (job) async {
      await _fs.copy(_fs.join(dir, e.name), _fs.join(dir, name));
      return name;
    }, onFinished: _done);
  }

  void _copy(List<SftpEntry> items, {required bool cut}) {
    _clipboard = _Clipboard(widget.host, _path, items, cut);
    _snack('${cut ? 'Cut' : 'Copied'} ${items.length == 1 ? items.single.name : '${items.length} items'} — paste in a folder');
    setState(() {});
  }

  /// Pastes the clipboard into [into]: moves or copies on the same host, and
  /// goes through a temporary folder on this computer between hosts.
  Future<void> _paste(String into) async {
    final clip = _clipboard;
    if (clip == null) return;
    final sameHost = clip.host == widget.host;
    if (sameHost && clip.cut && clip.dir == into) return;
    Set<String> existing;
    try {
      existing = (await _fs.list(into)).entries.map((e) => e.name).toSet();
    } catch (e) {
      _failed('Paste', e);
      return;
    }
    var conflict = Conflict.keepBoth;
    final clashes = clip.entries.map((e) => e.name).where(existing.contains).toList();
    if (clashes.isNotEmpty && !(sameHost && clip.dir == into)) {
      if (!mounted) return;
      final c = await _askConflict(clashes, into);
      if (c == null) return;
      conflict = c;
    }
    final source = HostFiles(widget.client, clip.host);
    final title = '${clip.cut ? 'Move' : 'Copy'} ${clip.entries.length == 1 ? clip.entries.single.name : '${clip.entries.length} items'}';
    if (clip.cut) _clipboard = null;
    TransferQueue.shared.add(title, (job) async {
      final taken = {...existing};
      var n = 0;
      job.update(filesTotal: clip.entries.length);
      if (sameHost) {
        for (final e in clip.entries) {
          job.cancel.check();
          job.update(current: e.name);
          var name = e.name;
          final clash = taken.contains(name);
          if (clash && conflict == Conflict.skip) continue;
          if (clash && conflict == Conflict.keepBoth) name = freeName(name, taken.contains);
          taken.add(name);
          final from = source.join(clip.dir, e.name);
          final to = _fs.join(into, name);
          final replace = clash && conflict == Conflict.replace;
          if (clip.cut) {
            await _fs.rename(from, to, overwrite: replace);
          } else {
            await _fs.copy(from, to, overwrite: replace);
          }
          job.update(filesDone: ++n);
        }
        return '$n item${n == 1 ? '' : 's'}';
      }
      // Between hosts: download to a temporary folder, then upload from there.
      final tmp = await Directory.systemTemp.createTemp('termaxal-paste-');
      try {
        final down = await downloadItems(job, source, clip.dir, clip.entries, tmp, Conflict.replace);
        final paths = clip.entries.map((e) => '${tmp.path}${Platform.pathSeparator}${e.name}').toList();
        final up = await uploadPathsJob(job, _fs, paths, into, existing, conflict);
        if (clip.cut) {
          // Only what arrived in full leaves the source; skipped files and
          // folders with skipped contents (e.g. symlinks) stay where they were.
          final kept = {...down.incomplete, ...up.incomplete};
          for (final e in clip.entries.where((e) => !kept.contains(e.name))) {
            await source.remove(source.join(clip.dir, e.name), e);
          }
          if (kept.isNotEmpty) return '${up.summary}; ${kept.length} not moved (kept at the source)';
        }
        return up.summary;
      } finally {
        await tmp.delete(recursive: true);
      }
    }, onFinished: _done);
  }

  Future<void> _moveTo(List<SftpEntry> items, String folder) async {
    if (items.isEmpty) return;
    Set<String> existing;
    try {
      existing = (await _fs.list(folder)).entries.map((e) => e.name).toSet();
    } catch (e) {
      _failed('Move', e);
      return;
    }
    final clashes = items.map((e) => e.name).where(existing.contains).toList();
    var replace = false;
    if (clashes.isNotEmpty) {
      if (!mounted) return;
      final c = await _askConflict(clashes, folder);
      if (c == null) return;
      if (c == Conflict.keepBoth) {
        _clipboard = _Clipboard(widget.host, _path, items, true);
        return _paste(folder);
      }
      replace = c == Conflict.replace;
      if (c == Conflict.skip) items = items.where((e) => !existing.contains(e.name)).toList();
    }
    final dir = _path;
    TransferQueue.shared.add(
        'Move ${items.length == 1 ? items.single.name : '${items.length} items'} to ${HostFiles.basename(folder)}',
        (job) async {
      for (final e in items) {
        job.cancel.check();
        await _fs.rename(_fs.join(dir, e.name), _fs.join(folder, e.name), overwrite: replace);
      }
      return '${items.length} moved';
    }, onFinished: _done);
  }

  Future<void> _moveToPrompt(List<SftpEntry> items) async {
    final folder = await _askName('Move to folder', initial: _path, action: 'Move');
    if (folder == null || folder.isEmpty || folder == _path) return;
    await _moveTo(items, folder);
  }

  Future<void> _permissions(SftpEntry e) async {
    final result = await showDialog<(int, bool)>(
      context: context,
      builder: (_) => _PermissionsDialog(entry: e, path: _full(e)),
    );
    if (result == null) return;
    final (mode, recursive) = result;
    final p = _full(e);
    TransferQueue.shared.add('Permissions ${mode.toRadixString(8).padLeft(3, '0')} on ${e.name}', (job) async {
      await _fs.chmod(p, mode);
      var n = 1;
      if (recursive && e.isDir) {
        final tree = await _fs.walk(p);
        job.update(filesTotal: tree.entries.length);
        for (final c in tree.entries) {
          if (c.isSymlink) continue;
          job.cancel.check();
          await _fs.chmod(_fs.join(p, c.path), mode);
          job.update(filesDone: ++n);
        }
      }
      return '$n item${n == 1 ? '' : 's'}';
    }, onFinished: _done);
  }

  Future<void> _properties(SftpEntry e) async {
    await showDialog<void>(context: context, builder: (_) => _PropertiesDialog(fs: _fs, entry: e, path: _full(e)));
  }

  void _copyPath(SftpEntry? e) {
    final p = e == null ? _path : _full(e);
    Clipboard.setData(ClipboardData(text: p));
    _snack('Copied $p');
  }

  // ------------------------------------------------------------------ menus

  Future<void> _contextMenu(SftpEntry? e, Offset position) async {
    if (e != null && !_selected.contains(e.name)) {
      setState(() => _selected
        ..clear()
        ..add(e.name));
    }
    final sel = e == null ? <SftpEntry>[] : _selection;
    final single = sel.length == 1 ? sel.single : null;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final fs = minFont(context);
    PopupMenuItem<VoidCallback> item(IconData icon, String label, VoidCallback onTap,
            {Color? color, bool enabled = true, String? shortcut}) =>
        PopupMenuItem<VoidCallback>(
          value: onTap,
          enabled: enabled,
          height: 36,
          child: Row(children: [
            Icon(icon, size: 18, color: enabled ? (color ?? Colors.white70) : Colors.white24),
            const SizedBox(width: 10),
            Expanded(child: Text(label, style: TextStyle(fontSize: fs, color: color))),
            if (shortcut != null) Text(shortcut, style: TextStyle(fontSize: fs, color: Colors.white38)),
          ]),
        );
    final clip = _clipboard;
    final pasteInto = single != null && single.isDir ? _full(single) : _path;
    final canChmod = !(_fs.isLocal && Platform.isWindows);
    final entries = <PopupMenuEntry<VoidCallback>>[
      if (sel.isNotEmpty) ...[
        if (single != null && single.isDir) item(Icons.folder_open, 'Open', () => _open(single)),
        item(Icons.download, 'Download', () => _download(sel)),
        if (_desktop) item(Icons.drive_folder_upload_outlined, 'Download to…', () => _download(sel, choose: true)),
        const PopupMenuDivider(),
        item(Icons.content_cut, 'Cut', () => _copy(sel, cut: true), shortcut: 'Ctrl+X'),
        item(Icons.content_copy, 'Copy', () => _copy(sel, cut: false), shortcut: 'Ctrl+C'),
        if (clip != null && single != null && single.isDir)
          item(Icons.content_paste, 'Paste into ${single.name}', () => _paste(pasteInto)),
        if (single != null) item(Icons.control_point_duplicate, 'Duplicate', () => _duplicate(single)),
        if (single != null) item(Icons.drive_file_rename_outline, 'Rename…', () => _rename(single), shortcut: 'F2'),
        item(Icons.drive_file_move_outline, 'Move to…', () => _moveToPrompt(sel)),
        const PopupMenuDivider(),
        if (single != null) item(Icons.link, 'Copy path', () => _copyPath(single)),
        if (single != null && widget.onInsertPath != null)
          item(Icons.input, 'Insert path in terminal', () => widget.onInsertPath!(_full(single))),
        if (single != null && canChmod) item(Icons.lock_outline, 'Permissions…', () => _permissions(single)),
        if (single != null) item(Icons.info_outline, 'Properties', () => _properties(single)),
        const PopupMenuDivider(),
        item(Icons.delete_outline, 'Delete…', () => _delete(sel), color: Colors.redAccent, shortcut: 'Del'),
      ] else ...[
        item(Icons.create_new_folder_outlined, 'New folder…', _newFolder),
        item(Icons.note_add_outlined, 'New file…', _newFile),
        item(Icons.upload_file, 'Upload files…', _pickUploadFiles),
        if (_desktop) item(Icons.drive_folder_upload, 'Upload folder…', _pickUploadFolder),
        if (clip != null) item(Icons.content_paste, 'Paste', () => _paste(_path), shortcut: 'Ctrl+V'),
        const PopupMenuDivider(),
        item(Icons.select_all, 'Select all', () => setState(() => _selected.addAll(_visible.map((x) => x.name))),
            shortcut: 'Ctrl+A'),
        item(Icons.link, 'Copy folder path', () => _copyPath(null)),
        item(Icons.sync, 'Sync folders…', _openSync),
        item(Icons.refresh, 'Refresh', refresh, shortcut: 'F5'),
      ],
    ];
    final picked = await showMenu<VoidCallback>(
      context: context,
      color: TermaxalColors.dialog,
      position: RelativeRect.fromRect(position & const Size(1, 1), Offset.zero & overlay.size),
      items: entries,
    );
    picked?.call();
  }

  void _openSync() => SyncDialog.show(context, widget.client, widget.host, _path);

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final fs = minFont(context);
    return Focus(
      focusNode: _focus,
      onKeyEvent: _onKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _toolbar(fs),
          if (!widget.compact) _header(fs),
          Expanded(child: _body(fs)),
          _statusBar(fs),
          const TransferPanel(),
        ],
      ),
    );
  }

  Widget _toolbar(double fs) {
    final compact = widget.compact;
    IconButton btn(IconData icon, String tip, VoidCallback? onPressed) => IconButton(
          icon: Icon(icon, size: 18),
          tooltip: tip,
          visualDensity: VisualDensity.compact,
          onPressed: onPressed,
        );
    return Container(
      color: const Color(0xFF181E2C),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      child: Row(
        children: [
          btn(Icons.arrow_upward, 'Parent folder (Backspace)', _path == '/' ? null : _up),
          Expanded(
            child: TextField(
              controller: _pathCtrl,
              style: TextStyle(fontFamily: 'monospace', fontSize: fs),
              decoration: const InputDecoration(isDense: true, border: InputBorder.none),
              onSubmitted: (v) => _go(v.trim().isEmpty ? '.' : v.trim()),
            ),
          ),
          if (!compact) ...[
            SizedBox(
              width: 160,
              child: TextField(
                controller: _filterCtrl,
                style: TextStyle(fontSize: fs),
                decoration: const InputDecoration(isDense: true, hintText: 'Filter', prefixIcon: Icon(Icons.search, size: 18)),
                onChanged: (_) => setState(() {}),
              ),
            ),
            btn(Icons.create_new_folder_outlined, 'New folder', _newFolder),
            btn(Icons.upload_file, 'Upload files', _pickUploadFiles),
            if (_desktop) btn(Icons.drive_folder_upload, 'Upload folder', _pickUploadFolder),
            btn(Icons.sync, 'Sync folders', _openSync),
          ] else
            btn(Icons.upload, 'Upload files', _pickUploadFiles),
          btn(Icons.refresh, 'Refresh (F5)', refresh),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, size: 18),
            tooltip: 'More',
            color: TermaxalColors.dialog,
            onSelected: (v) {
              switch (v) {
                case 'folder':
                  _newFolder();
                case 'file':
                  _newFile();
                case 'upfolder':
                  _pickUploadFolder();
                case 'paste':
                  _paste(_path);
                case 'sync':
                  _openSync();
                case 'hidden':
                  setState(() => _showHidden = !_showHidden);
                case 'name' || 'size' || 'modified':
                  final s = _Sort.values.byName(v);
                  setState(() {
                    _ascending = _sort == s ? !_ascending : true;
                    _sort = s;
                  });
              }
            },
            itemBuilder: (_) {
              PopupMenuItem<String> it(String v, String label, {bool checked = false}) => PopupMenuItem(
                    value: v,
                    height: 36,
                    child: Row(children: [
                      SizedBox(width: 22, child: checked ? const Icon(Icons.check, size: 16, color: _signature) : null),
                      Text(label, style: TextStyle(fontSize: fs)),
                    ]),
                  );
              return [
                it('folder', 'New folder…'),
                it('file', 'New file…'),
                if (_desktop) it('upfolder', 'Upload folder…'),
                if (_clipboard != null) it('paste', 'Paste'),
                it('sync', 'Sync folders…'),
                const PopupMenuDivider(),
                it('hidden', 'Show hidden files', checked: _showHidden),
                it('name', 'Sort by name', checked: _sort == _Sort.name),
                it('size', 'Sort by size', checked: _sort == _Sort.size),
                it('modified', 'Sort by date', checked: _sort == _Sort.modified),
              ];
            },
          ),
        ],
      ),
    );
  }

  Widget _header(double fs) {
    Widget col(String label, _Sort s, {double? width, bool expand = false, TextAlign align = TextAlign.left}) {
      final active = _sort == s;
      final child = InkWell(
        onTap: () => setState(() {
          _ascending = active ? !_ascending : true;
          _sort = s;
        }),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
          child: Row(
            mainAxisAlignment: align == TextAlign.right ? MainAxisAlignment.end : MainAxisAlignment.start,
            children: [
              Text(label, style: TextStyle(fontSize: fs, color: active ? _signature : Colors.white54)),
              if (active) Icon(_ascending ? Icons.arrow_drop_up : Icons.arrow_drop_down, size: 18, color: _signature),
            ],
          ),
        ),
      );
      return expand ? Expanded(child: child) : SizedBox(width: width, child: child);
    }

    return Container(
      color: const Color(0xFF141922),
      padding: const EdgeInsets.only(left: 34),
      child: Row(children: [
        col('Name', _Sort.name, expand: true),
        col('Size', _Sort.size, width: 100, align: TextAlign.right),
        col('Modified', _Sort.modified, width: 150),
        SizedBox(width: 110, child: Text('  Permissions', style: TextStyle(fontSize: fs, color: Colors.white54))),
      ]),
    );
  }

  int? _rowAt(Offset local) {
    final offset = _scroll.hasClients ? _scroll.offset : 0.0;
    final i = ((local.dy + offset) / _rowHeight).floor();
    return i >= 0 && i < _visible.length ? i : null;
  }

  Widget _body(double fs) {
    Widget content;
    if (_loading && _entries.isEmpty) {
      content = const Center(child: CircularProgressIndicator(color: _signature));
    } else if (_error != null) {
      content = Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.error_outline, color: Colors.redAccent),
            const SizedBox(height: 8),
            SelectableText(_error!, textAlign: TextAlign.center, style: TextStyle(fontSize: fs)),
            const SizedBox(height: 8),
            OutlinedButton(onPressed: () => _go(_path), child: const Text('Retry')),
          ]),
        ),
      );
    } else {
      final vis = _visible;
      content = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          _focus.requestFocus();
          setState(() => _selected.clear());
        },
        onSecondaryTapDown: (d) {
          setState(() => _selected.clear());
          _contextMenu(null, d.globalPosition);
        },
        onLongPressStart: (d) => _contextMenu(null, d.globalPosition),
        child: vis.isEmpty
            ? Center(
                child: Text(
                  _desktop ? 'Empty folder — drop files here to upload' : 'Empty folder',
                  style: TextStyle(fontSize: fs, color: Colors.white38),
                ),
              )
            : ListView.builder(
                controller: _scroll,
                itemExtent: _rowHeight,
                itemCount: vis.length,
                itemBuilder: (_, i) => _row(i, vis[i], fs),
              ),
      );
    }
    if (_desktop) {
      content = DropTarget(
        onDragEntered: (_) => setState(() => _dropHover = true),
        onDragExited: (_) => setState(() {
          _dropHover = false;
          _dropRow = null;
        }),
        onDragUpdated: (d) {
          final i = _rowAt(d.localPosition);
          final row = i != null && _visible[i].isDir ? i : null;
          if (row != _dropRow) setState(() => _dropRow = row);
        },
        onDragDone: (d) {
          final i = _rowAt(d.localPosition);
          final vis = _visible;
          final into = i != null && vis[i].isDir ? _full(vis[i]) : null;
          setState(() {
            _dropHover = false;
            _dropRow = null;
          });
          uploadPaths(d.files.map((f) => f.path).toList(), into: into);
        },
        child: content,
      );
    }
    return Stack(children: [
      Positioned.fill(child: content),
      if (_loading && _entries.isNotEmpty)
        const Positioned(top: 0, left: 0, right: 0, child: LinearProgressIndicator(minHeight: 2, color: _signature)),
      if (_dropHover && _dropRow == null)
        Positioned.fill(
          child: IgnorePointer(
            child: Container(
              decoration: BoxDecoration(
                color: _signature.withValues(alpha: 0.08),
                border: Border.all(color: _signature, width: 2),
              ),
              alignment: Alignment.bottomCenter,
              padding: const EdgeInsets.all(12),
              child: Text('Drop to upload to ${HostFiles.basename(_path)}',
                  style: TextStyle(fontSize: fs, color: _signature)),
            ),
          ),
        ),
    ]);
  }

  static String _perm(int mode) {
    const r = 'rwxrwxrwx';
    final b = StringBuffer();
    for (var i = 0; i < 9; i++) {
      b.write(mode & (1 << (8 - i)) != 0 ? r[i] : '-');
    }
    return b.toString();
  }

  static String _date(int secs) {
    if (secs <= 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(secs * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  Widget _row(int i, SftpEntry e, double fs) {
    final selected = _selected.contains(e.name);
    final dropHere = _dropRow == i || _dragOverFolder == e.name;
    final icon = Icon(
      e.isDir ? Icons.folder : (e.isSymlink ? Icons.link : Icons.insert_drive_file_outlined),
      size: 20,
      color: e.isDir ? Colors.amberAccent : (e.isSymlink ? Colors.cyanAccent : Colors.blueGrey.shade200),
    );
    final name = Text(e.name,
        style: TextStyle(fontSize: fs, color: e.name.startsWith('.') ? Colors.white60 : Colors.white),
        overflow: TextOverflow.ellipsis);
    final dim = TextStyle(fontSize: fs, color: Colors.white38);
    Widget tile = widget.compact
        ? Row(children: [
            icon,
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  name,
                  Text(
                    [e.isDir ? 'folder' : formatSize(e.size), _date(e.modified)].where((s) => s.isNotEmpty).join(' · '),
                    style: dim,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ])
        : Row(children: [
            icon,
            const SizedBox(width: 10),
            Expanded(child: name),
            SizedBox(
                width: 100, child: Text(e.isDir ? '' : formatSize(e.size), style: dim, textAlign: TextAlign.right)),
            const SizedBox(width: 12),
            SizedBox(width: 150, child: Text(_date(e.modified), style: dim)),
            SizedBox(
              width: 110,
              child: Text(e.permissions == 0 ? '' : _perm(e.permissions),
                  style: dim.copyWith(fontFamily: 'monospace')),
            ),
          ]);
    tile = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: dropHere
            ? _signature.withValues(alpha: 0.25)
            : selected
                ? _signature.withValues(alpha: 0.16)
                : null,
        border: dropHere ? Border.all(color: _signature) : null,
      ),
      child: tile,
    );
    PointerDeviceKind? kind;
    tile = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) => kind = d.kind,
      onTap: () => _tap(i, e, kind),
      onSecondaryTapDown: (d) => _contextMenu(e, d.globalPosition),
      onLongPressStart: (d) => _contextMenu(e, d.globalPosition),
      child: tile,
    );
    if (_desktop) {
      final dragging = selected ? _selection : [e];
      tile = Draggable<_DragPayload>(
        data: _DragPayload(widget.host, _path, dragging),
        dragAnchorStrategy: pointerDragAnchorStrategy,
        onDragStarted: () {
          if (!selected) {
            setState(() => _selected
              ..clear()
              ..add(e.name));
          }
        },
        feedback: Material(
          color: const Color(0xFF242C3D),
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Text(dragging.length == 1 ? dragging.single.name : '${dragging.length} items',
                style: TextStyle(fontSize: fs, color: Colors.white)),
          ),
        ),
        child: tile,
      );
    }
    if (e.isDir) {
      final inner = tile; // the closure below must not see the reassigned variable
      tile = DragTarget<_DragPayload>(
        onWillAcceptWithDetails: (d) {
          final ok = d.data.host == widget.host && !d.data.entries.any((x) => x.name == e.name && d.data.dir == _path);
          if (ok) setState(() => _dragOverFolder = e.name);
          return ok;
        },
        onLeave: (_) => setState(() => _dragOverFolder = null),
        onAcceptWithDetails: (d) {
          setState(() => _dragOverFolder = null);
          _moveTo(d.data.entries, _full(e));
        },
        builder: (context, candidates, rejected) => inner,
      );
    }
    return tile;
  }

  Widget _statusBar(double fs) {
    final vis = _visible;
    final sel = _selection;
    final selBytes = sel.where((e) => !e.isDir).fold<int>(0, (s, e) => s + e.size);
    final hidden = _entries.length - _entries.where((e) => _showHidden || !e.name.startsWith('.')).length;
    final text = [
      '${vis.length} item${vis.length == 1 ? '' : 's'}',
      if (hidden > 0) '$hidden hidden',
      if (sel.isNotEmpty) '${sel.length} selected${selBytes > 0 ? ' (${formatSize(selBytes)})' : ''}',
      if (_clipboard != null) '${_clipboard!.entries.length} in clipboard',
    ].join(' · ');
    return Container(
      color: const Color(0xFF141922),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Row(children: [
        Expanded(child: Text(text, style: TextStyle(fontSize: fs, color: Colors.white54), overflow: TextOverflow.ellipsis)),
        if (sel.isNotEmpty) ...[
          IconButton(
            icon: const Icon(Icons.download, size: 18, color: _signature),
            tooltip: 'Download selected',
            visualDensity: VisualDensity.compact,
            onPressed: () => _download(sel),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
            tooltip: 'Delete selected',
            visualDensity: VisualDensity.compact,
            onPressed: () => _delete(sel),
          ),
        ],
      ]),
    );
  }
}

/// `uploadPaths` from transfers.dart, under a name that doesn't clash with the
/// browser's method.
Future<TransferResult> uploadPathsJob(TransferJob job, HostFiles fs, List<String> paths, String into, Set<String> existing,
        Conflict conflict) =>
    uploadPaths(job, fs, paths, into, existing, conflict);

class _PermissionsDialog extends StatefulWidget {
  const _PermissionsDialog({required this.entry, required this.path});
  final SftpEntry entry;
  final String path;

  @override
  State<_PermissionsDialog> createState() => _PermissionsDialogState();
}

class _PermissionsDialogState extends State<_PermissionsDialog> {
  late int _mode = widget.entry.permissions & 0x1ff;
  late final _octal = TextEditingController(text: _mode.toRadixString(8).padLeft(3, '0'));
  bool _recursive = false;

  void _set(int mode) => setState(() {
        _mode = mode;
        _octal.text = mode.toRadixString(8).padLeft(3, '0');
      });

  @override
  Widget build(BuildContext context) {
    final fs = minFont(context);
    const who = ['Owner', 'Group', 'Others'];
    const what = ['Read', 'Write', 'Execute'];
    return AlertDialog(
      backgroundColor: TermaxalColors.dialog,
      title: Text('Permissions: ${widget.entry.name}'),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          children: [
            TableRow(children: [
              const SizedBox(),
              for (final w in what)
                Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text(w, style: TextStyle(fontSize: fs, color: Colors.white54))),
            ]),
            for (var r = 0; r < 3; r++)
              TableRow(children: [
                Padding(
                    padding: const EdgeInsets.only(top: 12, right: 12),
                    child: Text(who[r], style: TextStyle(fontSize: fs))),
                for (var c = 0; c < 3; c++)
                  Checkbox(
                    value: _mode & (1 << (8 - (r * 3 + c))) != 0,
                    onChanged: (v) => _set(v == true ? _mode | (1 << (8 - (r * 3 + c))) : _mode & ~(1 << (8 - (r * 3 + c)))),
                  ),
              ]),
          ],
        ),
        const SizedBox(height: 8),
        SizedBox(
          width: 140,
          child: TextField(
            controller: _octal,
            style: TextStyle(fontFamily: 'monospace', fontSize: fs),
            decoration: const InputDecoration(labelText: 'Octal', isDense: true),
            onChanged: (v) {
              final m = int.tryParse(v, radix: 8);
              if (m != null && m <= 0x1ff) setState(() => _mode = m);
            },
          ),
        ),
        if (widget.entry.isDir && !widget.entry.isSymlink)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _recursive,
            onChanged: (v) => setState(() => _recursive = v ?? false),
            title: Text('Also apply to everything inside', style: TextStyle(fontSize: fs)),
          ),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(context, (_mode, _recursive)), child: const Text('Apply')),
      ],
    );
  }
}

class _PropertiesDialog extends StatefulWidget {
  const _PropertiesDialog({required this.fs, required this.entry, required this.path});
  final HostFiles fs;
  final SftpEntry entry;
  final String path;

  @override
  State<_PropertiesDialog> createState() => _PropertiesDialogState();
}

class _PropertiesDialogState extends State<_PropertiesDialog> {
  PathInfo? _info;
  String? _folderSize;

  @override
  void initState() {
    super.initState();
    widget.fs.stat(widget.path).then((i) {
      if (mounted) setState(() => _info = i);
    }, onError: (_) {});
  }

  Future<void> _measure() async {
    setState(() => _folderSize = 'Calculating…');
    try {
      final t = await widget.fs.walk(widget.path);
      final files = t.entries.where((e) => !e.isDir).toList();
      final bytes = files.fold<int>(0, (s, e) => s + e.size);
      final dirs = t.entries.length - files.length;
      if (mounted) {
        setState(() => _folderSize =
            '${formatSize(bytes)} in ${files.length} files, $dirs folders${t.truncated ? ' (stopped early)' : ''}');
      }
    } catch (e) {
      if (mounted) setState(() => _folderSize = 'Failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final fs = minFont(context);
    final e = _info?.entry ?? widget.entry;
    final mode = e.permissions & 0x1ff;
    final rows = <(String, String)>[
      ('Path', widget.path),
      ('Type', e.isSymlink ? 'Symbolic link' : (e.isDir ? 'Folder' : 'File')),
      if (_info?.linkTarget != null) ('Points to', _info!.linkTarget!),
      if (!e.isDir) ('Size', '${formatSize(e.size)} (${e.size} bytes)'),
      ('Modified', FileBrowserState._date(e.modified)),
      if (e.permissions != 0) ('Permissions', '${FileBrowserState._perm(mode)}  (${mode.toRadixString(8).padLeft(3, '0')})'),
      ('Host', widget.fs.host),
    ];
    return AlertDialog(
      backgroundColor: TermaxalColors.dialog,
      title: Text(e.name),
      content: SizedBox(
        width: 480,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final (k, v) in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 110, child: Text(k, style: TextStyle(fontSize: fs, color: Colors.white54))),
                Expanded(child: SelectableText(v, style: TextStyle(fontSize: fs))),
              ]),
            ),
          if (e.isDir && !e.isSymlink)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _folderSize == null
                  ? OutlinedButton(onPressed: _measure, child: const Text('Calculate folder size'))
                  : Text(_folderSize!, style: TextStyle(fontSize: fs, color: _signature)),
            ),
        ]),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
    );
  }
}

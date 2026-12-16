import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/models.dart';
import 'file_transfer.dart';
import 'ipc_client.dart';
import 'transfers.dart';

/// Which way files flow between a folder on this machine and one on the host.
enum SyncDirection {
  /// Make the host's folder match this machine's.
  upload,

  /// Make this machine's folder match the host's.
  download,

  /// Copy what is missing on either side; where both have a file and they
  /// differ, the newer one wins. Never deletes.
  twoWay,
}

enum SyncActionKind { mkdirRemote, mkdirLocal, upload, download, deleteRemote, deleteLocal }

class SyncAction {
  const SyncAction(this.kind, this.path, {this.size = 0, this.isDir = false});
  final SyncActionKind kind;

  /// Relative, "/"-separated.
  final String path;
  final int size;
  final bool isDir;

  @override
  String toString() => '${kind.name} $path';
}

/// A file or folder as the planner sees it.
class SyncItem {
  const SyncItem(this.path, {required this.isDir, this.size = 0, this.mtime = 0});
  final String path;
  final bool isDir;
  final int size;
  final int mtime;
}

class SyncPlan {
  SyncPlan(this.actions, this.conflicts, this.skippedLinks, {this.deletionsRefused = false});
  final List<SyncAction> actions;

  /// Deleting extras was asked for, but the source folder is empty: that would
  /// delete everything on the other side (a wrong path, an unmounted drive), so
  /// nothing is deleted.
  final bool deletionsRefused;

  /// Paths left alone: a file on one side is a folder on the other, or (two-way)
  /// the files differ but neither is clearly newer.
  final List<String> conflicts;
  final int skippedLinks;

  bool get isEmpty => actions.isEmpty;
  int count(SyncActionKind k) => actions.where((a) => a.kind == k).length;
  int get bytes => actions
      .where((a) => a.kind == SyncActionKind.upload || a.kind == SyncActionKind.download)
      .fold(0, (s, a) => s + a.size);
}

int _depth(String p) => '/'.allMatches(p).length;

/// Compares two trees (relative path → item) and lists what to do. Files are
/// equal when their sizes match and modification times are within [tolerance]
/// seconds (FAT and some servers keep 2-second times); transfers carry the
/// time over, so a finished sync plans nothing the next time.
SyncPlan planSync({
  required Map<String, SyncItem> local,
  required Map<String, SyncItem> remote,
  required SyncDirection direction,
  bool deleteExtras = false,
  int tolerance = 2,
  int skippedLinks = 0,
}) {
  final actions = <SyncAction>[];
  final conflicts = <String>[];
  var deletionsRefused = false;
  bool differ(SyncItem a, SyncItem b) => a.size != b.size || (a.mtime - b.mtime).abs() > tolerance;

  void oneWay(Map<String, SyncItem> src, Map<String, SyncItem> dst, SyncActionKind mkdir, SyncActionKind copy,
      SyncActionKind delete) {
    for (final s in src.values) {
      final d = dst[s.path];
      if (d != null && d.isDir != s.isDir) {
        conflicts.add(s.path);
      } else if (s.isDir) {
        if (d == null) actions.add(SyncAction(mkdir, s.path, isDir: true));
      } else if (d == null || differ(s, d)) {
        actions.add(SyncAction(copy, s.path, size: s.size));
      }
    }
    if (deleteExtras && src.isEmpty && dst.isNotEmpty) {
      deletionsRefused = true;
    } else if (deleteExtras) {
      final extras = dst.values.where((d) => !src.containsKey(d.path)).toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      final deletedDirs = <String>[];
      for (final d in extras) {
        // Inside a folder that is deleted anyway.
        if (deletedDirs.any((p) => d.path.startsWith('$p/'))) continue;
        actions.add(SyncAction(delete, d.path, isDir: d.isDir));
        if (d.isDir) deletedDirs.add(d.path);
      }
    }
  }

  switch (direction) {
    case SyncDirection.upload:
      oneWay(local, remote, SyncActionKind.mkdirRemote, SyncActionKind.upload, SyncActionKind.deleteRemote);
    case SyncDirection.download:
      oneWay(remote, local, SyncActionKind.mkdirLocal, SyncActionKind.download, SyncActionKind.deleteLocal);
    case SyncDirection.twoWay:
      for (final l in local.values) {
        final r = remote[l.path];
        if (r == null) {
          actions.add(l.isDir
              ? SyncAction(SyncActionKind.mkdirRemote, l.path, isDir: true)
              : SyncAction(SyncActionKind.upload, l.path, size: l.size));
        } else if (r.isDir != l.isDir) {
          conflicts.add(l.path);
        } else if (!l.isDir && differ(l, r)) {
          if (l.mtime > r.mtime + tolerance) {
            actions.add(SyncAction(SyncActionKind.upload, l.path, size: l.size));
          } else if (r.mtime > l.mtime + tolerance) {
            actions.add(SyncAction(SyncActionKind.download, l.path, size: r.size));
          } else {
            conflicts.add(l.path);
          }
        }
      }
      for (final r in remote.values) {
        if (local.containsKey(r.path)) continue;
        actions.add(r.isDir
            ? SyncAction(SyncActionKind.mkdirLocal, r.path, isDir: true)
            : SyncAction(SyncActionKind.download, r.path, size: r.size));
      }
  }

  // Folders first (parents before children), then files, then deletions
  // (deepest first).
  int rank(SyncAction a) => switch (a.kind) {
        SyncActionKind.mkdirRemote || SyncActionKind.mkdirLocal => 0,
        SyncActionKind.upload || SyncActionKind.download => 1,
        _ => 2,
      };
  actions.sort((a, b) {
    final r = rank(a).compareTo(rank(b));
    if (r != 0) return r;
    if (rank(a) == 0) return _depth(a.path).compareTo(_depth(b.path));
    if (rank(a) == 2) return _depth(b.path).compareTo(_depth(a.path));
    return a.path.compareTo(b.path);
  });
  conflicts.sort();
  return SyncPlan(actions, conflicts, skippedLinks, deletionsRefused: deletionsRefused);
}

/// The trees on both sides, symlinks left out. Fails when the folder that files
/// come from is missing for [direction] (a typo or an unmounted drive must not
/// look like an empty folder).
Future<({Map<String, SyncItem> local, Map<String, SyncItem> remote, int links})> scanSync(
    HostFiles remote, String localRoot, String remoteRoot,
    {SyncDirection direction = SyncDirection.twoWay}) async {
  var links = 0;
  final local = <String, SyncItem>{};
  final root = Directory(localRoot).absolute.path;
  final localExists = await Directory(root).exists();
  final remoteExists = (await remote.stat(remoteRoot, follow: true)).entry?.isDir ?? false;
  final missing = switch (direction) {
    SyncDirection.upload => localExists ? null : localRoot,
    SyncDirection.download => remoteExists ? null : '${remote.host}:$remoteRoot',
    SyncDirection.twoWay => localExists || remoteExists ? null : '$localRoot and ${remote.host}:$remoteRoot',
  };
  if (missing != null) throw StateError('Folder not found: $missing');
  if (localExists) {
    await for (final e in Directory(root).list(recursive: true, followLinks: false)) {
      final rel = e.path.substring(root.length).replaceAll(r'\', '/').replaceFirst(RegExp('^/+'), '');
      if (e is Link) {
        links++;
        continue;
      }
      final st = await e.stat();
      local[rel] = SyncItem(rel,
          isDir: e is Directory, size: e is File ? st.size : 0, mtime: st.modified.millisecondsSinceEpoch ~/ 1000);
    }
  }
  final remoteItems = <String, SyncItem>{};
  if (remoteExists) {
    final tree = await remote.walk(remoteRoot);
    if (tree.truncated) throw StateError('The host folder has too many entries to sync');
    for (final e in tree.entries) {
      if (e.isSymlink) {
        links++;
        continue;
      }
      remoteItems[e.path] = SyncItem(e.path, isDir: e.isDir, size: e.size, mtime: e.modified);
    }
  }
  return (local: local, remote: remoteItems, links: links);
}

/// Carries out [plan] between [localRoot] and [remoteRoot] on [remote].
Future<String> runSync(TransferJob job, HostFiles remote, String localRoot, String remoteRoot, SyncPlan plan) async {
  final sep = Platform.pathSeparator;
  String localPath(String rel) => rel.isEmpty ? localRoot : '$localRoot$sep${rel.replaceAll('/', sep)}';
  final total = plan.bytes;
  final files = plan.count(SyncActionKind.upload) + plan.count(SyncActionKind.download);
  job.update(bytesTotal: total, filesTotal: files);
  await Directory(localRoot).create(recursive: true);
  if (plan.actions.any((a) => a.kind == SyncActionKind.mkdirRemote || a.kind == SyncActionKind.upload)) {
    await remote.mkdir(remoteRoot, parents: true);
  }
  var done = 0;
  var filesDone = 0;
  var deleted = 0;
  for (final a in plan.actions) {
    job.cancel.check();
    job.update(current: a.path);
    final r = remote.join(remoteRoot, a.path);
    switch (a.kind) {
      case SyncActionKind.mkdirRemote:
        await remote.mkdir(r, parents: true);
      case SyncActionKind.mkdirLocal:
        await Directory(localPath(a.path)).create(recursive: true);
      case SyncActionKind.upload:
        final base = done;
        await remote.upload(File(localPath(a.path)), r,
            cancel: job.cancel, onProgress: (d, _) => job.update(bytesDone: base + d));
      case SyncActionKind.download:
        final base = done;
        final dest = File(localPath(a.path));
        await dest.parent.create(recursive: true);
        await remote.download(r, dest,
            size: a.size, cancel: job.cancel, onProgress: (d, _) => job.update(bytesDone: base + d));
      case SyncActionKind.deleteRemote:
        await remote.remove(r, SftpEntry(name: a.path, isDir: a.isDir, size: 0, modified: 0, permissions: 0));
        deleted++;
      case SyncActionKind.deleteLocal:
        final p = localPath(a.path);
        if (a.isDir) {
          await Directory(p).delete(recursive: true);
        } else {
          await File(p).delete();
        }
        deleted++;
    }
    if (a.kind == SyncActionKind.upload || a.kind == SyncActionKind.download) {
      done += a.size;
      filesDone++;
      job.update(bytesDone: done, filesDone: filesDone);
    }
  }
  final parts = ['$filesDone file${filesDone == 1 ? '' : 's'} copied (${formatSize(done)})'];
  if (deleted > 0) parts.add('$deleted deleted');
  if (plan.conflicts.isNotEmpty) parts.add('${plan.conflicts.length} left alone (conflicts)');
  if (plan.deletionsRefused) parts.add('nothing deleted: the source folder is empty');
  return parts.join(', ');
}

/// A remembered local ↔ host folder pair.
class SyncPair {
  SyncPair({
    required this.host,
    required this.localPath,
    required this.remotePath,
    this.direction = SyncDirection.upload,
    this.deleteExtras = false,
    this.watch = false,
  });

  final String host;
  final String localPath;
  final String remotePath;
  SyncDirection direction;
  bool deleteExtras;

  /// Keep syncing while Termaxal runs: after local changes and every
  /// [SyncPairs.pollInterval]. These runs copy but never delete.
  bool watch;

  /// Last run's outcome, for display.
  String? lastResult;
  DateTime? lastRun;

  String get key => '$host\u0000$localPath\u0000$remotePath';

  Map<String, dynamic> toJson() => {
        'host': host,
        'local': localPath,
        'remote': remotePath,
        'direction': direction.name,
        'delete_extras': deleteExtras,
        'watch': watch,
      };

  static SyncPair fromJson(Map<String, dynamic> j) => SyncPair(
        host: j['host'] as String,
        localPath: j['local'] as String,
        remotePath: j['remote'] as String,
        direction: SyncDirection.values.firstWhere((d) => d.name == j['direction'], orElse: () => SyncDirection.upload),
        deleteExtras: j['delete_extras'] == true,
        watch: j['watch'] == true,
      );
}

/// Saved sync pairs (~/.config/termaxal/sync_pairs.json) and the background
/// syncing of the ones marked [SyncPair.watch].
class SyncPairs {
  SyncPairs._();
  static final instance = SyncPairs._();

  static const pollInterval = Duration(seconds: 30);

  final List<SyncPair> pairs = [];
  TermaxalClient? _client;
  bool _loaded = false;
  final Map<String, StreamSubscription<FileSystemEvent>> _watchers = {};
  final Map<String, Timer> _timers = {};
  final Set<String> _running = {};

  File _file() {
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
    return File('$home/.config/termaxal/sync_pairs.json');
  }

  /// Loads the pairs and starts watching; call once with the app's client.
  void start(TermaxalClient client) {
    _client = client;
    if (!_loaded) {
      _loaded = true;
      try {
        final f = _file();
        if (f.existsSync()) {
          final list = jsonDecode(f.readAsStringSync()) as List<dynamic>;
          pairs.addAll(list.map((e) => SyncPair.fromJson(e as Map<String, dynamic>)));
        }
      } catch (_) {}
    }
    for (final p in pairs) {
      _arm(p);
    }
  }

  List<SyncPair> forHost(String host) => pairs.where((p) => p.host == host).toList();

  Future<void> save(SyncPair pair) async {
    pairs.removeWhere((p) => p.key == pair.key);
    pairs.add(pair);
    await _persist();
    _arm(pair);
  }

  Future<void> remove(SyncPair pair) async {
    pairs.removeWhere((p) => p.key == pair.key);
    _disarm(pair.key);
    await _persist();
  }

  Future<void> _persist() async {
    final f = _file();
    await f.parent.create(recursive: true);
    await f.writeAsString(const JsonEncoder.withIndent('  ').convert(pairs.map((p) => p.toJson()).toList()));
  }

  void _disarm(String key) {
    _watchers.remove(key)?.cancel();
    _timers.remove(key)?.cancel();
  }

  void _arm(SyncPair p) {
    _disarm(p.key);
    if (!p.watch || _client == null) return;
    Timer? debounce;
    try {
      _watchers[p.key] = Directory(p.localPath).watch(recursive: true).listen((e) {
        if (e.path.endsWith('.termaxal-part') || e.path.endsWith('.part')) return;
        debounce?.cancel();
        debounce = Timer(const Duration(seconds: 2), () => runNow(p, quiet: true));
      });
    } catch (_) {}
    _timers[p.key] = Timer.periodic(pollInterval, (_) => runNow(p, quiet: true));
  }

  /// Plans and runs one sync of [p] in the transfer queue. [quiet] (background
  /// runs): skip the queue entry when there is nothing to do, and never delete,
  /// since nobody reviews the plan; deletions only happen after a preview.
  Future<void> runNow(SyncPair p, {bool quiet = false}) async {
    final client = _client;
    if (client == null || _running.contains(p.key)) return;
    _running.add(p.key);
    try {
      final fs = HostFiles(client, p.host);
      final scan = await scanSync(fs, p.localPath, p.remotePath, direction: p.direction);
      final plan = planSync(
          local: scan.local,
          remote: scan.remote,
          direction: p.direction,
          deleteExtras: p.deleteExtras && !quiet,
          skippedLinks: scan.links);
      p.lastRun = DateTime.now();
      if (plan.isEmpty) {
        p.lastResult = 'Up to date';
        if (quiet) return;
      }
      final job = TransferQueue.shared.add(
          'Sync ${HostFiles.basename(p.localPath)} ↔ ${p.host}:${p.remotePath}',
          (job) => runSync(job, fs, p.localPath, p.remotePath, plan));
      await TransferQueue.shared.whenFinished(job);
      p.lastResult = job.result ?? job.error?.toString() ?? job.state.name;
    } catch (e) {
      p.lastResult = 'Failed: $e';
    } finally {
      _running.remove(p.key);
    }
  }
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/models.dart';
import 'file_transfer.dart';

enum JobState { queued, running, done, failed, cancelled }

/// One queued file operation (a transfer, delete, copy, sync…).
class TransferJob {
  TransferJob(this.title, this._run, {this.onFinished});

  final String title;
  final Future<String?> Function(TransferJob job) _run;

  /// Runs after the job ends, however it ended (e.g. to refresh a listing).
  final void Function(TransferJob job)? onFinished;
  final CancelToken cancel = CancelToken();

  JobState state = JobState.queued;
  int bytesDone = 0;
  int bytesTotal = 0;
  int filesDone = 0;
  int filesTotal = 0;
  String? current;
  Object? error;

  /// Summary once done ("3 files, 12 MB").
  String? result;
  VoidCallback? _changed;

  bool get finished => state == JobState.done || state == JobState.failed || state == JobState.cancelled;
  double? get fraction => bytesTotal > 0 ? (bytesDone / bytesTotal).clamp(0, 1).toDouble() : null;

  /// Progress update from the running job.
  void update({int? bytesDone, int? bytesTotal, int? filesDone, int? filesTotal, String? current}) {
    if (bytesDone != null) this.bytesDone = bytesDone;
    if (bytesTotal != null) this.bytesTotal = bytesTotal;
    if (filesDone != null) this.filesDone = filesDone;
    if (filesTotal != null) this.filesTotal = filesTotal;
    if (current != null) this.current = current;
    _changed?.call();
  }
}

/// Runs file jobs one after another, app-wide, so transfers keep going when the
/// browser that started them closes.
class TransferQueue extends ChangeNotifier {
  TransferQueue();

  static final shared = TransferQueue();

  final List<TransferJob> jobs = [];
  bool _running = false;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  TransferJob add(
    String title,
    Future<String?> Function(TransferJob job) run, {
    void Function(TransferJob job)? onFinished,
  }) {
    final job = TransferJob(title, run, onFinished: onFinished);
    job._changed = _throttledNotify;
    jobs.add(job);
    notifyListeners();
    _pump();
    return job;
  }

  /// The job's future completes when it has finished (any outcome).
  Future<void> whenFinished(TransferJob job) async {
    while (!job.finished) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  void cancel(TransferJob job) {
    job.cancel.cancel();
    if (job.state == JobState.queued) {
      job.state = JobState.cancelled;
      job.onFinished?.call(job);
    }
    notifyListeners();
  }

  void clearFinished() {
    jobs.removeWhere((j) => j.finished);
    notifyListeners();
  }

  bool get busy => jobs.any((j) => !j.finished);

  void _throttledNotify() {
    final now = DateTime.now();
    if (now.difference(_lastNotify) > const Duration(milliseconds: 100)) {
      _lastNotify = now;
      notifyListeners();
    }
  }

  Future<void> _pump() async {
    if (_running) return;
    _running = true;
    try {
      while (true) {
        final next = jobs.where((j) => j.state == JobState.queued).firstOrNull;
        if (next == null) break;
        next.state = JobState.running;
        notifyListeners();
        try {
          next.result = await next._run(next);
          next.state = JobState.done;
        } on TransferCancelled {
          next.state = JobState.cancelled;
        } catch (e) {
          next.error = e;
          next.state = next.cancel.isCancelled ? JobState.cancelled : JobState.failed;
        }
        next.current = null;
        notifyListeners();
        try {
          next.onFinished?.call(next);
        } catch (_) {}
      }
    } finally {
      _running = false;
    }
  }
}

/// What to do when a transfer's target already exists.
enum Conflict { replace, skip, keepBoth }

/// "name (1).ext" style alternative not in [taken].
String freeName(String name, bool Function(String) taken) {
  if (!taken(name)) return name;
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 1;; i++) {
    final n = '$stem ($i)$ext';
    if (!taken(n)) return n;
  }
}

String formatSize(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = bytes.toDouble();
  var u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return u == 0 ? '$bytes B' : '${v.toStringAsFixed(v < 10 ? 1 : 0)} ${units[u]}';
}

String _summary(int files, int bytes, int skipped) =>
    '$files file${files == 1 ? '' : 's'}, ${formatSize(bytes)}${skipped > 0 ? ', $skipped skipped' : ''}';

/// What a folder/file transfer did.
class TransferResult {
  TransferResult(this.summary, this.incomplete);
  final String summary;

  /// Source names (top level) that were skipped or had something inside skipped
  /// (an existing file, a symlink). Everything else arrived in full.
  final Set<String> incomplete;

  @override
  String toString() => summary;
}

/// Downloads remote files and folders into [destDir].
Future<TransferResult> downloadItems(
  TransferJob job,
  HostFiles fs,
  String remoteDir,
  List<SftpEntry> items,
  Directory destDir,
  Conflict conflict,
) async {
  // Plan: every file with its local target, so the job knows its total size.
  final plan = <(String remote, String local, int size)>[];
  final dirs = <String>[];
  var skipped = 0;
  final incomplete = <String>{};
  final sep = Platform.pathSeparator;
  for (final item in items) {
    final remote = fs.join(remoteDir, item.name);
    var localName = item.name;
    final existing = '${destDir.path}$sep$localName';
    final exists = FileSystemEntity.typeSync(existing, followLinks: false) != FileSystemEntityType.notFound;
    final folder = item.isDir && !item.isSymlink;
    // Folders are merged; "skip" then leaves the files already there alone.
    if (exists && conflict == Conflict.skip && !folder) {
      skipped++;
      incomplete.add(item.name);
      continue;
    }
    if (exists && conflict == Conflict.keepBoth) {
      localName = HostFiles.basename(uniquePath(destDir, item.name));
    }
    final localRoot = '${destDir.path}$sep$localName';
    if (item.isDir && !item.isSymlink) {
      dirs.add(localRoot);
      job.update(current: 'Listing ${item.name}');
      final tree = await fs.walk(remote);
      for (final e in tree.entries) {
        final local = '$localRoot$sep${e.path.replaceAll('/', sep)}';
        if (e.isSymlink) {
          skipped++;
          incomplete.add(item.name);
        } else if (e.isDir) {
          dirs.add(local);
        } else {
          if (conflict == Conflict.skip && File(local).existsSync()) {
            skipped++;
            incomplete.add(item.name);
            continue;
          }
          plan.add((fs.join(remote, e.path), local, e.size));
        }
      }
    } else {
      plan.add((remote, localRoot, item.size));
    }
  }
  final total = plan.fold<int>(0, (a, p) => a + p.$3);
  job.update(bytesTotal: total, filesTotal: plan.length);
  for (final d in dirs) {
    await Directory(d).create(recursive: true);
  }
  var done = 0;
  var files = 0;
  for (final (remote, local, size) in plan) {
    job.cancel.check();
    job.update(current: HostFiles.basename(remote));
    final base = done;
    await fs.download(remote, File(local),
        size: size, cancel: job.cancel, onProgress: (d, _) => job.update(bytesDone: base + d));
    done += size;
    files++;
    job.update(bytesDone: done, filesDone: files);
  }
  return TransferResult(_summary(files, done, skipped), incomplete);
}

/// Uploads local files and folders (paths) into [remoteDir].
Future<TransferResult> uploadPaths(
  TransferJob job,
  HostFiles fs,
  List<String> localPaths,
  String remoteDir,
  Set<String> existingNames,
  Conflict conflict,
) async {
  final plan = <(File local, String remote, int size)>[];
  final dirs = <String>[];
  var skipped = 0;
  final incomplete = <String>{};
  final taken = {...existingNames};
  for (final path in localPaths) {
    var name = HostFiles.basename(path);
    final exists = taken.contains(name);
    final type = FileSystemEntity.typeSync(path, followLinks: true);
    // Folders are merged; "skip" then leaves the files already there alone.
    final source = HostFiles.basename(path);
    if (exists && conflict == Conflict.skip && type != FileSystemEntityType.directory) {
      skipped++;
      incomplete.add(source);
      continue;
    }
    if (exists && conflict == Conflict.keepBoth) name = freeName(name, taken.contains);
    taken.add(name);
    final remoteRoot = fs.join(remoteDir, name);
    if (type == FileSystemEntityType.directory) {
      dirs.add(remoteRoot);
      job.update(current: 'Listing $name');
      // A replaced folder is merged into; with "skip", files already there stay.
      final remoteExisting = <String>{};
      if (exists && conflict == Conflict.skip) {
        remoteExisting.addAll((await fs.walk(remoteRoot)).entries.map((e) => e.path));
      }
      final root = Directory(path).absolute.path;
      await for (final e in Directory(root).list(recursive: true, followLinks: false)) {
        final rel = e.path.substring(root.length).replaceAll(r'\', '/').replaceFirst(RegExp('^/+'), '');
        if (e is Link) {
          skipped++;
          incomplete.add(source);
        } else if (e is Directory) {
          dirs.add(fs.join(remoteRoot, rel));
        } else if (e is File) {
          if (remoteExisting.contains(rel)) {
            skipped++;
            incomplete.add(source);
            continue;
          }
          plan.add((e, fs.join(remoteRoot, rel), await e.length()));
        }
      }
    } else if (type == FileSystemEntityType.file) {
      plan.add((File(path), remoteRoot, await File(path).length()));
    } else {
      skipped++;
      incomplete.add(source);
    }
  }
  final total = plan.fold<int>(0, (a, p) => a + p.$3);
  job.update(bytesTotal: total, filesTotal: plan.length);
  for (final d in dirs) {
    job.cancel.check();
    await fs.mkdir(d, parents: true);
  }
  var done = 0;
  var files = 0;
  for (final (local, remote, size) in plan) {
    job.cancel.check();
    job.update(current: HostFiles.basename(local.path));
    final base = done;
    await fs.upload(local, remote, cancel: job.cancel, onProgress: (d, _) => job.update(bytesDone: base + d));
    done += size;
    files++;
    job.update(bytesDone: done, filesDone: files);
  }
  return TransferResult(_summary(files, done, skipped), incomplete);
}

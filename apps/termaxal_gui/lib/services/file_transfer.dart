import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';

import '../models/models.dart';
import 'ipc_client.dart';

/// Called with bytes done and the total (0 when unknown).
typedef TransferProgress = void Function(int done, int total);

/// Thrown by transfers stopped through their [CancelToken].
class TransferCancelled implements Exception {
  @override
  String toString() => 'Cancelled';
}

class CancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;

  /// Throws [TransferCancelled] once cancelled.
  void check() {
    if (_cancelled) throw TransferCancelled();
  }
}

/// What is at a path, if anything.
class PathInfo {
  PathInfo(this.entry, [this.linkTarget]);
  final SftpEntry? entry;
  final String? linkTarget;
  bool get exists => entry != null;
}

/// Everything below a folder; entries' [SftpEntry.path] are relative to it and
/// always use "/" (also for local Windows folders).
class TreeListing {
  TreeListing(this.root, this.entries, {this.truncated = false});
  final String root;
  final List<SftpEntry> entries;
  final bool truncated;
}

/// File operations on a shell's host, as used by the file browser: over SFTP
/// through the daemon for SSH hosts, and directly on this machine for local
/// shells (the daemon always runs on the same machine as the GUI).
abstract class HostFiles {
  factory HostFiles(TermaxalClient client, String host) =>
      isLocalHost(host) ? LocalFiles(host) : RemoteFiles(client, host);

  /// Bytes per sftp.read / sftp.write call. A write request travels base64-encoded
  /// on one IPC line, which the daemon caps at 1 MiB.
  static const chunkSize = 512 * 1024;

  String get host;
  bool get isLocal;

  static bool isLocalHost(String host) {
    final h = host.toLowerCase();
    return h == 'local' || h == 'localhost' || h == '127.0.0.1';
  }

  /// [dir] + [name] (a name, or a "/"-separated relative path).
  String join(String dir, String name);

  /// The folder containing [path] ("/" at the top; keeps a Windows drive root).
  static String parent(String path) {
    var p = path;
    while (p.length > 1 && !(p.length == 3 && p[1] == ':') && (p.endsWith('/') || p.endsWith(r'\'))) {
      p = p.substring(0, p.length - 1);
    }
    final i = math.max(p.lastIndexOf('/'), p.lastIndexOf(r'\'));
    if (i < 0) return p;
    if (i == 0) return '/';
    if (i == 2 && p[1] == ':') return p.substring(0, 3); // C:\
    return p.substring(0, i);
  }

  static String basename(String path) {
    final parts = path.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty);
    return parts.isEmpty ? path : parts.last;
  }

  static int compare(SftpEntry a, SftpEntry b) {
    if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }

  Future<DirListing> list(String path);
  Future<PathInfo> stat(String path, {bool follow = false});
  Future<TreeListing> walk(String path);
  Future<void> mkdir(String path, {bool parents = false});

  /// Creates an empty file; fails if something is already there.
  Future<void> createFile(String path);

  /// Removes a file, a link (never what it points to), or a folder with
  /// everything in it.
  Future<void> remove(String path, SftpEntry entry);

  /// Renames or moves. [overwrite] replaces an existing file (never a folder).
  Future<void> rename(String from, String to, {bool overwrite = false});

  /// Copies a file or folder on this host, keeping modes and times.
  Future<void> copy(String from, String to, {bool overwrite = false});

  Future<void> chmod(String path, int mode);
  Future<void> setModified(String path, int unixSeconds);

  /// Copies [path] to the local file [dest]. Written to a `.part` file first, so a
  /// failed transfer never leaves a truncated file under the real name, and given
  /// the source's modification time.
  Future<void> download(String path, File dest, {int size = 0, TransferProgress? onProgress, CancelToken? cancel});

  /// Copies the local file [src] to [path], replacing what is there. Written to a
  /// temporary name first and renamed over the target only when complete; keeps
  /// the replaced file's mode (or the source's) and the source's modification time.
  Future<void> upload(File src, String path, {TransferProgress? onProgress, CancelToken? cancel});
}

String _partName(String name) => '.$name.termaxal-part';

int _mtimeOf(FileStat s) => s.modified.millisecondsSinceEpoch ~/ 1000;

/// A host reached over SFTP through the daemon.
class RemoteFiles implements HostFiles {
  RemoteFiles(this.client, this.host);

  final TermaxalClient client;
  @override
  final String host;
  @override
  bool get isLocal => false;

  @override
  String join(String dir, String name) {
    if (dir.isEmpty || dir == '.') return name;
    return dir.endsWith('/') ? '$dir$name' : '$dir/$name';
  }

  @override
  Future<DirListing> list(String path) async {
    final res = await client.sftpListing(host: host, path: path);
    res.entries.removeWhere((e) => e.name == '.' || e.name == '..');
    res.entries.sort(HostFiles.compare);
    return res;
  }

  @override
  Future<PathInfo> stat(String path, {bool follow = false}) async {
    final r = await client.sftpStat(host: host, path: path, follow: follow);
    return PathInfo(r.entry, r.linkTarget);
  }

  @override
  Future<TreeListing> walk(String path) async {
    final r = await client.sftpWalk(host: host, path: path);
    return TreeListing(r.root, r.entries, truncated: r.truncated);
  }

  @override
  Future<void> mkdir(String path, {bool parents = false}) => client.sftpMkdir(host: host, path: path, parents: parents);

  @override
  Future<void> createFile(String path) async {
    if ((await stat(path)).exists) throw FileSystemException('Already exists', path);
    await client.sftpWrite(host: host, path: path, data: const [], truncate: true);
  }

  @override
  Future<void> remove(String path, SftpEntry entry) {
    final folder = entry.isDir && !entry.isSymlink;
    return client.sftpRemove(host: host, path: path, isDir: folder, recursive: folder);
  }

  @override
  Future<void> rename(String from, String to, {bool overwrite = false}) =>
      client.sftpRename(host: host, from: from, to: to, overwrite: overwrite);

  @override
  Future<void> copy(String from, String to, {bool overwrite = false}) =>
      client.sftpCopy(host: host, from: from, to: to, overwrite: overwrite);

  @override
  Future<void> chmod(String path, int mode) => client.sftpSetstat(host: host, path: path, permissions: mode & 0x1ff);

  @override
  Future<void> setModified(String path, int unixSeconds) =>
      client.sftpSetstat(host: host, path: path, mtime: unixSeconds);

  @override
  Future<void> download(String path, File dest, {int size = 0, TransferProgress? onProgress, CancelToken? cancel}) async {
    final part = File('${dest.path}.part');
    try {
      final sink = part.openWrite();
      var offset = 0;
      try {
        // Read until an empty chunk: daemons before the short-read fix could flag
        // eof early, and the file may also have grown since it was listed.
        while (true) {
          cancel?.check();
          final chunk = await client.sftpRead(host: host, path: path, offset: offset, length: HostFiles.chunkSize);
          if (chunk.data.isEmpty) break;
          sink.add(chunk.data);
          offset += chunk.data.length;
          onProgress?.call(offset, size);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      final info = await stat(path, follow: true);
      if (await dest.exists()) await dest.delete();
      await part.rename(dest.path);
      final mtime = info.entry?.modified ?? 0;
      if (mtime > 0) await dest.setLastModified(DateTime.fromMillisecondsSinceEpoch(mtime * 1000));
    } catch (_) {
      if (await part.exists()) await part.delete();
      rethrow;
    }
  }

  @override
  Future<void> upload(File src, String path, {TransferProgress? onProgress, CancelToken? cancel}) async {
    final local = await src.stat();
    final total = local.size;
    final temp = join(HostFiles.parent(path), _partName(HostFiles.basename(path)));
    final existing = (await stat(path)).entry;
    if (existing != null && existing.isDir && !existing.isSymlink) {
      throw FileSystemException('A folder with this name exists', path);
    }
    final raf = await src.open();
    try {
      var offset = 0;
      do {
        cancel?.check();
        final bytes = await raf.read(HostFiles.chunkSize);
        await client.sftpWrite(host: host, path: temp, data: bytes, offset: offset, truncate: offset == 0);
        offset += bytes.length;
        onProgress?.call(offset, total);
      } while (offset < total);
      final mode = existing != null && existing.permissions != 0 ? existing.permissions : local.mode;
      await client.sftpSetstat(host: host, path: temp, permissions: mode & 0x1ff, mtime: _mtimeOf(local));
      await client.sftpRename(host: host, from: temp, to: path, overwrite: true);
    } catch (_) {
      try {
        await client.sftpRemove(host: host, path: temp);
      } catch (_) {}
      rethrow;
    } finally {
      await raf.close();
    }
  }
}

/// This machine's file system (local shells).
class LocalFiles implements HostFiles {
  LocalFiles([this.host = 'local']);

  @override
  final String host;
  @override
  bool get isLocal => true;

  static String? get _home => Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];

  String _p(String path) {
    if (path == '.' || path == '~' || path.isEmpty) return _home ?? Directory.current.path;
    if (path.startsWith('~/')) return '${_home ?? ''}${path.substring(1)}';
    return path;
  }

  @override
  String join(String dir, String name) {
    final sep = Platform.pathSeparator;
    final rel = sep == '/' ? name : name.replaceAll('/', sep);
    final d = _p(dir);
    return d.endsWith('/') || d.endsWith(sep) ? '$d$rel' : '$d$sep$rel';
  }

  static SftpEntry _entry(FileSystemEntity e, FileStat stat, String name, String path) => SftpEntry(
        name: name,
        path: path,
        isDir: e is Directory,
        isSymlink: e is Link,
        size: stat.type == FileSystemEntityType.file ? stat.size : 0,
        modified: _mtimeOf(stat),
        permissions: stat.mode,
      );

  @override
  Future<DirListing> list(String path) async {
    final dir = Directory(_p(path));
    final entries = <SftpEntry>[];
    await for (final e in dir.list(followLinks: false)) {
      final name = HostFiles.basename(e.path);
      entries.add(_entry(e, await e.stat(), name, e.path)); // stat follows links: a linked file's size
    }
    entries.sort(HostFiles.compare);
    return DirListing(dir.absolute.path, entries);
  }

  @override
  Future<PathInfo> stat(String path, {bool follow = false}) async {
    final p = _p(path);
    final type = await FileSystemEntity.type(p, followLinks: follow);
    if (type == FileSystemEntityType.notFound) return PathInfo(null);
    final FileSystemEntity e = switch (type) {
      FileSystemEntityType.directory => Directory(p),
      FileSystemEntityType.link => Link(p),
      _ => File(p),
    };
    final st = await (follow || e is! Link ? FileStat.stat(p) : e.stat());
    final target = e is Link ? await e.target() : null;
    return PathInfo(_entry(e, st, HostFiles.basename(p), p), target);
  }

  @override
  Future<TreeListing> walk(String path) async {
    final root = Directory(_p(path)).absolute.path;
    final entries = <SftpEntry>[];
    await for (final e in Directory(root).list(recursive: true, followLinks: false)) {
      var rel = e.path.substring(root.length);
      rel = rel.replaceAll(r'\', '/');
      while (rel.startsWith('/')) {
        rel = rel.substring(1);
      }
      entries.add(_entry(e, await (e is Link ? e.stat() : FileStat.stat(e.path)), HostFiles.basename(e.path), rel));
    }
    return TreeListing(root, entries);
  }

  @override
  Future<void> mkdir(String path, {bool parents = false}) async {
    final d = Directory(_p(path));
    if (!parents && await d.exists()) throw FileSystemException('Already exists', path);
    await d.create(recursive: parents);
  }

  @override
  Future<void> createFile(String path) async {
    await File(_p(path)).create(exclusive: true);
  }

  @override
  Future<void> remove(String path, SftpEntry entry) async {
    final p = _p(path);
    if (entry.isSymlink) {
      await Link(p).delete();
    } else if (entry.isDir) {
      await Directory(p).delete(recursive: true); // does not follow symlinks
    } else {
      await File(p).delete();
    }
  }

  @override
  Future<void> rename(String from, String to, {bool overwrite = false}) async {
    final (f, t) = (_p(from), _p(to));
    final type = await FileSystemEntity.type(t, followLinks: false);
    if (type != FileSystemEntityType.notFound) {
      if (!overwrite) throw FileSystemException('Already exists', to);
      if (type == FileSystemEntityType.directory) throw FileSystemException('A folder is never replaced', to);
      if (Platform.isWindows) await File(t).delete();
    }
    final ftype = await FileSystemEntity.type(f, followLinks: false);
    switch (ftype) {
      case FileSystemEntityType.directory:
        await Directory(f).rename(t);
      case FileSystemEntityType.link:
        await Link(f).rename(t);
      default:
        await File(f).rename(t);
    }
  }

  @override
  Future<void> copy(String from, String to, {bool overwrite = false}) async {
    final (f, t) = (_p(from), _p(to));
    if (t == f || t.startsWith('$f${Platform.pathSeparator}')) {
      throw FileSystemException('Cannot copy a folder into itself', to);
    }
    final type = await FileSystemEntity.type(f, followLinks: false);
    if (type != FileSystemEntityType.directory) {
      await _copyOne(f, t, type, overwrite);
      return;
    }
    await Directory(t).create(recursive: true);
    await for (final e in Directory(f).list(recursive: true, followLinks: false)) {
      final dst = t + e.path.substring(f.length);
      if (e is Directory) {
        await Directory(dst).create(recursive: true);
      } else {
        await _copyOne(e.path, dst, e is Link ? FileSystemEntityType.link : FileSystemEntityType.file, overwrite);
      }
    }
  }

  Future<void> _copyOne(String src, String dst, FileSystemEntityType type, bool overwrite) async {
    if (await FileSystemEntity.type(dst, followLinks: false) != FileSystemEntityType.notFound) {
      if (!overwrite) throw FileSystemException('Already exists', dst);
      await File(dst).delete();
    }
    if (type == FileSystemEntityType.link) {
      await Link(dst).create(await Link(src).target());
      return;
    }
    final st = await FileStat.stat(src);
    await File(src).copy(dst);
    await File(dst).setLastModified(st.modified);
  }

  @override
  Future<void> chmod(String path, int mode) async {
    if (Platform.isWindows) throw UnsupportedError('Permissions are not supported on Windows');
    final r = await Process.run('chmod', [(mode & 0x1ff).toRadixString(8), _p(path)]);
    if (r.exitCode != 0) throw FileSystemException('${r.stderr}'.trim(), path);
  }

  @override
  Future<void> setModified(String path, int unixSeconds) =>
      File(_p(path)).setLastModified(DateTime.fromMillisecondsSinceEpoch(unixSeconds * 1000));

  @override
  Future<void> download(String path, File dest, {int size = 0, TransferProgress? onProgress, CancelToken? cancel}) =>
      _copyFile(File(_p(path)), dest, onProgress, cancel);

  @override
  Future<void> upload(File src, String path, {TransferProgress? onProgress, CancelToken? cancel}) =>
      _copyFile(src, File(_p(path)), onProgress, cancel);

  /// Chunked copy (for progress and cancel) via a `.part` file, keeping the
  /// modification time and, on Unix, the mode (the replaced file's, if any).
  Future<void> _copyFile(File src, File dest, TransferProgress? onProgress, CancelToken? cancel) async {
    if (src.absolute.path == dest.absolute.path) {
      throw FileSystemException('Source and destination are the same file', dest.path);
    }
    final st = await src.stat();
    final old = await dest.exists() ? await dest.stat() : null;
    final part = File('${dest.parent.path}${Platform.pathSeparator}${_partName(HostFiles.basename(dest.path))}');
    try {
      final out = part.openWrite();
      var done = 0;
      try {
        await for (final chunk in src.openRead()) {
          cancel?.check();
          out.add(chunk);
          done += chunk.length;
          onProgress?.call(done, st.size);
        }
        await out.flush();
      } finally {
        await out.close();
      }
      if (!Platform.isWindows) {
        await Process.run('chmod', [((old ?? st).mode & 0x1ff).toRadixString(8), part.path]);
      }
      if (await dest.exists()) await dest.delete();
      await part.rename(dest.path);
      await dest.setLastModified(st.modified);
      onProgress?.call(st.size, st.size);
    } catch (_) {
      if (await part.exists()) await part.delete();
      rethrow;
    }
  }
}

/// The user's downloads folder (created if missing), or the app's temp folder
/// where there is none.
Future<Directory> downloadsDir() async {
  final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  String? path;
  if (Platform.isLinux) {
    try {
      final r = await Process.run('xdg-user-dir', ['DOWNLOAD']);
      final out = (r.stdout as String).trim();
      if (r.exitCode == 0 && out.isNotEmpty && out != home) path = out;
    } catch (_) {}
    path ??= home == null ? null : '$home/Downloads';
  } else if (Platform.isMacOS || Platform.isWindows) {
    path = home == null ? null : '$home${Platform.pathSeparator}Downloads';
  } else if (Platform.isAndroid) {
    path = '/storage/emulated/0/Download';
  }
  if (path != null) {
    final dir = Directory(path);
    try {
      await dir.create(recursive: true);
      // The folder can exist but be off limits (Android before 11 without storage
      // permission), so make sure a file can be created there.
      final probe = File('${dir.path}${Platform.pathSeparator}.termaxal-write-test-$pid');
      await probe.writeAsString('');
      await probe.delete();
      return dir;
    } catch (_) {}
  }
  return Directory.systemTemp;
}

/// [name] in [dir], with " (1)", " (2)", … before the extension if taken (by a
/// file or a folder).
String uniquePath(Directory dir, String name) {
  final sep = Platform.pathSeparator;
  bool taken(String p) => FileSystemEntity.typeSync(p, followLinks: false) != FileSystemEntityType.notFound;
  var p = '${dir.path}$sep$name';
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 1; taken(p); i++) {
    p = '${dir.path}$sep$stem ($i)$ext';
  }
  return p;
}

File uniqueFile(Directory dir, String name) => File(uniquePath(dir, name));

/// Asks where to save [suggestedName] (starting in the downloads folder). Where
/// the platform has no save dialog (Android), picks a free name in the downloads
/// folder. Null when the user cancelled.
Future<File?> chooseSaveFile(String suggestedName) async {
  final downloads = await downloadsDir();
  if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
    final loc = await getSaveLocation(suggestedName: suggestedName, initialDirectory: downloads.path);
    return loc == null ? null : File(loc.path);
  }
  return uniqueFile(downloads, suggestedName);
}

/// Writes [text] to a file the user picks; returns its path, or null if cancelled.
Future<String?> saveTextAs(String suggestedName, String text) async {
  final file = await chooseSaveFile(suggestedName);
  if (file == null) return null;
  await file.writeAsString(text);
  return file.path;
}

/// Shows [path] (a file or folder) in the system file manager.
Future<void> revealInFileManager(String path) async {
  final isDir = FileSystemEntity.isDirectorySync(path);
  if (Platform.isMacOS) {
    await Process.run('open', isDir ? [path] : ['-R', path]);
  } else if (Platform.isWindows) {
    await Process.run('explorer', isDir ? [path] : ['/select,', path]);
  } else if (Platform.isLinux) {
    await Process.run('xdg-open', [isDir ? path : File(path).parent.path]);
  }
}

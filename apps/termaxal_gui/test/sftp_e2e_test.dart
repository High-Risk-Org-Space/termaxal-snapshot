// End-to-end: the file manager against a real SSH/SFTP server (termaxal-testsshd)
// through a real daemon, checked against the server's folder on disk.
// Skipped unless TERMAXAL_E2E_SFTP_HOST is set; run via scripts/e2e_sftp.sh.
import 'dart:io';
import 'dart:math';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/file_transfer.dart';
import 'package:termaxal_gui/services/folder_sync.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/services/transfers.dart';
import 'package:termaxal_gui/views/file_browser.dart';

void main() {
  final sock = Platform.environment['TERMAXAL_E2E_SOCKET'];
  final host = Platform.environment['TERMAXAL_E2E_SFTP_HOST'];
  final root = Platform.environment['TERMAXAL_E2E_SFTP_ROOT'] ?? '';
  final localRoot = Platform.environment['TERMAXAL_E2E_LOCAL'] ?? '';
  final skip = sock == null || host == null;

  late TermaxalClient client;
  late HostFiles fs;
  File disk(String rel) => File('$root/$rel');
  Directory diskDir(String rel) => Directory('$root/$rel');
  final rnd = Random(7);
  List<int> bytes(int n) => List.generate(n, (_) => rnd.nextInt(256));
  int mtime(FileSystemEntity f) => f.statSync().modified.millisecondsSinceEpoch ~/ 1000;

  setUpAll(() async {
    if (skip) return;
    client = TermaxalClient();
    await client.connect(sock);
    fs = HostFiles(client, host);
  });
  tearDownAll(() async {
    if (!skip) await client.disconnect();
  });

  Future<String?> runJob(Future<Object?> Function(TransferJob) body) async {
    final q = TransferQueue();
    final job = q.add('test', (j) async => (await body(j))?.toString());
    await q.whenFinished(job);
    if (job.state != JobState.done) fail('job ${job.state}: ${job.error}');
    return job.result;
  }

  test('list, upload, download, stat, rename, copy, chmod, delete', () async {
    expect(fs, isA<RemoteFiles>());
    final home = await fs.list('.');
    expect(home.path, '/');

    // Upload: several chunks (more than one 512 KiB write), mode and time kept.
    final src = File('$localRoot/up.bin')..writeAsBytesSync(bytes(1300 * 1024));
    await Process.run('chmod', ['640', src.path]);
    src.setLastModifiedSync(DateTime.fromMillisecondsSinceEpoch(1600000000 * 1000));
    var progress = 0;
    await fs.upload(src, '/up.bin', onProgress: (d, _) => progress = d);
    expect(progress, 1300 * 1024);
    expect(disk('up.bin').readAsBytesSync(), src.readAsBytesSync());
    expect(mtime(disk('up.bin')), 1600000000);
    expect(disk('up.bin').statSync().mode & 0x1ff, 0x1a0); // 0640
    expect(diskDir('').listSync().map((e) => e.path).where((p) => p.contains('termaxal-part')), isEmpty);

    // Replacing keeps the replaced file's mode.
    await Process.run('chmod', ['600', disk('up.bin').path]);
    final src2 = File('$localRoot/up2.bin')..writeAsBytesSync(bytes(1000));
    await fs.upload(src2, '/up.bin');
    expect(disk('up.bin').readAsBytesSync(), src2.readAsBytesSync());
    expect(disk('up.bin').statSync().mode & 0x1ff, 0x180); // 0600

    // Download: the server caps reads at 32 KiB; the file must still arrive whole.
    disk('big.bin').writeAsBytesSync(bytes(2 * 1024 * 1024 + 17));
    disk('big.bin').setLastModifiedSync(DateTime.fromMillisecondsSinceEpoch(1500000000 * 1000));
    final dl = File('$localRoot/big.bin');
    await fs.download('/big.bin', dl, size: 2 * 1024 * 1024 + 17);
    expect(dl.lengthSync(), 2 * 1024 * 1024 + 17);
    expect(dl.readAsBytesSync(), disk('big.bin').readAsBytesSync());
    expect(mtime(dl), 1500000000);

    // Cancel stops a transfer and leaves no partial file behind.
    final token = CancelToken()..cancel();
    await expectLater(fs.download('/big.bin', File('$localRoot/cancelled.bin'), cancel: token),
        throwsA(isA<TransferCancelled>()));
    expect(File('$localRoot/cancelled.bin').existsSync(), isFalse);
    expect(File('$localRoot/cancelled.bin.part').existsSync(), isFalse);

    // stat, mkdir -p, create file.
    expect((await fs.stat('/nope')).exists, isFalse);
    await fs.mkdir('/a/b/c', parents: true);
    expect(diskDir('a/b/c').existsSync(), isTrue);
    await fs.createFile('/a/new.txt');
    expect(disk('a/new.txt').existsSync(), isTrue);
    await expectLater(fs.createFile('/a/new.txt'), throwsA(anything));

    // Rename, with and without replacing.
    await expectLater(fs.rename('/big.bin', '/up.bin'), throwsA(anything));
    await fs.rename('/big.bin', '/up.bin', overwrite: true);
    expect(disk('up.bin').lengthSync(), 2 * 1024 * 1024 + 17);
    await fs.rename('/up.bin', '/a/b/moved.bin');
    expect(disk('a/b/moved.bin').existsSync(), isTrue);

    // Copy a tree on the server; walk sees it.
    await fs.copy('/a', '/a-copy');
    final tree = await fs.walk('/a-copy');
    expect(tree.entries.map((e) => e.path).toSet(), {'b', 'b/c', 'b/moved.bin', 'new.txt'});
    expect(disk('a-copy/b/moved.bin').lengthSync(), 2 * 1024 * 1024 + 17);

    // chmod and set time.
    await fs.chmod('/a/new.txt', 0x1ed); // 0755
    expect(disk('a/new.txt').statSync().mode & 0x1ff, 0x1ed);
    await fs.setModified('/a/new.txt', 1400000000);
    expect(mtime(disk('a/new.txt')), 1400000000);

    // Delete a folder with everything in it.
    final a = (await fs.list('/')).entries.firstWhere((e) => e.name == 'a');
    await fs.remove('/a', a);
    expect(diskDir('a').existsSync(), isFalse);
    expect(diskDir('a-copy').existsSync(), isTrue);
  }, skip: skip);

  test('folder transfers with conflict handling', () async {
    final up = Directory('$localRoot/tree')..createSync();
    Directory('${up.path}/sub').createSync();
    File('${up.path}/one.txt').writeAsStringSync('one');
    File('${up.path}/sub/two.txt').writeAsStringSync('two');
    await runJob((job) => uploadPaths(job, fs, [up.path], '/t', {}, Conflict.replace));
    expect(disk('t/tree/sub/two.txt').readAsStringSync(), 'two');

    // Again with "keep both": a second folder.
    final existing = (await fs.list('/t')).entries.map((e) => e.name).toSet();
    await runJob((job) => uploadPaths(job, fs, [up.path], '/t', existing, Conflict.keepBoth));
    expect(diskDir('t/tree (1)/sub').existsSync(), isTrue);

    // "Skip existing" merges only new files.
    File('${up.path}/sub/three.txt').writeAsStringSync('three');
    disk('t/tree/one.txt').writeAsStringSync('changed on server');
    final r = await runJob((job) => uploadPaths(job, fs, [up.path], '/t', {'tree', 'tree (1)'}, Conflict.skip));
    expect(r, contains('skipped'));
    expect(disk('t/tree/sub/three.txt').readAsStringSync(), 'three');
    expect(disk('t/tree/one.txt').readAsStringSync(), 'changed on server');

    // Download the folder back.
    final dest = Directory('$localRoot/dl')..createSync();
    final list = (await fs.list('/t')).entries.where((e) => e.name == 'tree').toList();
    await runJob((job) => downloadItems(job, fs, '/t', list, dest, Conflict.replace));
    expect(File('${dest.path}/tree/sub/three.txt').readAsStringSync(), 'three');
    expect(File('${dest.path}/tree/one.txt').readAsStringSync(), 'changed on server');
  }, skip: skip);

  test('folder sync both ways, then nothing left to do', () async {
    final local = Directory('$localRoot/sync')..createSync();
    Directory('${local.path}/docs').createSync();
    File('${local.path}/docs/a.md').writeAsStringSync('a');
    File('${local.path}/b.txt').writeAsStringSync('b');

    Future<SyncPlan> plan(SyncDirection d, {bool delete = false}) async {
      final s = await scanSync(fs, local.path, '/mirror', direction: d);
      return planSync(local: s.local, remote: s.remote, direction: d, deleteExtras: delete, skippedLinks: s.links);
    }

    // A missing source folder is an error, not an empty folder.
    await expectLater(scanSync(fs, '${local.path}-typo', '/mirror', direction: SyncDirection.upload),
        throwsA(isA<StateError>()));
    await expectLater(scanSync(fs, local.path, '/no-such-folder', direction: SyncDirection.download),
        throwsA(isA<StateError>()));

    var p = await plan(SyncDirection.upload);
    expect(p.count(SyncActionKind.upload), 2);
    await runJob((job) => runSync(job, fs, local.path, '/mirror', p));
    expect(disk('mirror/docs/a.md').readAsStringSync(), 'a');
    expect((await plan(SyncDirection.upload)).isEmpty, isTrue, reason: 'times were carried over');
    expect((await plan(SyncDirection.twoWay)).isEmpty, isTrue);

    // Change on the server (newer) and locally (a new file): both ways.
    disk('mirror/b.txt').writeAsStringSync('b from server');
    disk('mirror/b.txt').setLastModifiedSync(DateTime.now().add(const Duration(minutes: 1)));
    File('${local.path}/c.txt').writeAsStringSync('c');
    p = await plan(SyncDirection.twoWay);
    expect(p.actions.map((a) => a.toString()).toSet(), {'download b.txt', 'upload c.txt'});
    await runJob((job) => runSync(job, fs, local.path, '/mirror', p));
    expect(File('${local.path}/b.txt').readAsStringSync(), 'b from server');
    expect(disk('mirror/c.txt').readAsStringSync(), 'c');
    expect((await plan(SyncDirection.twoWay)).isEmpty, isTrue);

    // Mirror with deletion: a file removed locally goes away on the server.
    File('${local.path}/docs/a.md').deleteSync();
    p = await plan(SyncDirection.upload, delete: true);
    expect(p.actions.map((a) => a.toString()), ['deleteRemote docs/a.md']);
    await runJob((job) => runSync(job, fs, local.path, '/mirror', p));
    expect(disk('mirror/docs/a.md').existsSync(), isFalse);
    expect(diskDir('mirror/docs').existsSync(), isTrue);
  }, skip: skip);

  testWidgets('FileBrowser: browse, context-menu delete with confirmation, rename with F2', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    diskDir('ui/inner').createSync(recursive: true);
    disk('ui/keep.txt').writeAsStringSync('keep');
    disk('ui/remove-me.txt').writeAsStringSync('x');

    final key = GlobalKey<FileBrowserState>();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: FileBrowser(key: key, client: client, host: host!, path: '/ui')),
    ));
    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await settle();
    expect(find.text('inner'), findsOneWidget);
    expect(find.text('keep.txt'), findsOneWidget);
    expect(find.text('remove-me.txt'), findsOneWidget);

    // Right-click → Delete… → confirm.
    await rightClick(tester, find.text('remove-me.txt'));
    await tester.tap(find.text('Delete…'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Delete "remove-me.txt"?'), findsOneWidget);
    expect(disk('ui/remove-me.txt').existsSync(), isTrue, reason: 'nothing happens before confirming');
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pump();
    await settle();
    expect(disk('ui/remove-me.txt').existsSync(), isFalse);
    expect(find.text('remove-me.txt'), findsNothing);

    // Select with a click, rename with F2.
    await click(tester, find.text('keep.txt'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, 'renamed.txt');
    await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
    await tester.pump();
    await settle();
    expect(disk('ui/renamed.txt').readAsStringSync(), 'keep');
    expect(find.text('renamed.txt'), findsOneWidget);

    // Double-click a folder opens it.
    await click(tester, find.text('inner'));
    await tester.pump(const Duration(milliseconds: 50));
    await click(tester, find.text('inner'));
    await settle();
    expect(key.currentState!.path, '/ui/inner');

    await tester.pumpWidget(const SizedBox());
  }, skip: skip);
}

Future<void> click(WidgetTester tester, Finder f) async {
  final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await g.addPointer(location: tester.getCenter(f));
  await g.down(tester.getCenter(f));
  await g.up();
  await g.removePointer();
}

Future<void> rightClick(WidgetTester tester, Finder f) async {
  final g = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
  await g.addPointer(location: tester.getCenter(f));
  await g.down(tester.getCenter(f));
  await g.up();
  await g.removePointer();
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

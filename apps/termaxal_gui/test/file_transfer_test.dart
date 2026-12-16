import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/file_transfer.dart';
import 'package:termaxal_gui/services/ipc_client.dart';

// Remote (SFTP) operations are covered end to end by sftp_e2e_test.dart
// against a real server; these cover local shells (this machine's files).
void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('termaxal-ft-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('local shells use this machine, SSH hosts go over SFTP', () {
    expect(HostFiles(TermaxalClient(), 'local'), isA<LocalFiles>());
    expect(HostFiles(TermaxalClient(), 'localhost'), isA<LocalFiles>());
    expect(HostFiles(TermaxalClient(), 'me@server'), isA<RemoteFiles>());
  });

  test('list, transfer, rename, copy, remove on this machine', () async {
    final dir = Directory('${tmp.path}/work')..createSync();
    File('${dir.path}/a.txt').writeAsStringSync('hello');
    Directory('${dir.path}/sub/deeper').createSync(recursive: true);
    final outside = Directory('${tmp.path}/outside')..createSync();
    File('${outside.path}/precious').writeAsStringSync('x');
    Link('${dir.path}/ln').createSync(outside.path);
    final fs = LocalFiles();

    final list = await fs.list(dir.path);
    expect(list.entries.map((e) => e.name), ['sub', 'a.txt', 'ln']);
    final ln = list.entries.last;
    expect(ln.isSymlink, isTrue);
    expect((await fs.stat('${dir.path}/ln')).linkTarget, outside.path);
    expect((await fs.stat('${dir.path}/nope')).exists, isFalse);

    // Download keeps the time; no .part file left.
    File('${dir.path}/a.txt').setLastModifiedSync(DateTime(2020, 1, 2, 3, 4, 5));
    final dest = File('${tmp.path}/dl.txt');
    await fs.download('${dir.path}/a.txt', dest, size: 5);
    expect(dest.readAsStringSync(), 'hello');
    expect(dest.lastModifiedSync(), DateTime(2020, 1, 2, 3, 4, 5));
    expect(tmp.listSync().where((e) => e.path.contains('part')), isEmpty);

    // Uploading a file onto itself must not destroy it.
    await expectLater(fs.upload(File('${dir.path}/a.txt'), '${dir.path}/a.txt'), throwsA(anything));
    expect(File('${dir.path}/a.txt').readAsStringSync(), 'hello');

    await fs.upload(dest, '${dir.path}/b.txt');
    expect(File('${dir.path}/b.txt').readAsStringSync(), 'hello');

    await expectLater(fs.rename('${dir.path}/b.txt', '${dir.path}/a.txt'), throwsA(anything));
    await fs.rename('${dir.path}/b.txt', '${dir.path}/c.txt');
    await fs.copy('${dir.path}/sub', '${dir.path}/sub2');
    expect(Directory('${dir.path}/sub2/deeper').existsSync(), isTrue);
    await expectLater(fs.copy('${dir.path}/sub', '${dir.path}/sub/inside'), throwsA(anything));

    final tree = await fs.walk(dir.path);
    expect(tree.entries.map((e) => e.path).toSet(),
        {'sub', 'sub/deeper', 'sub2', 'sub2/deeper', 'a.txt', 'c.txt', 'ln'});

    await fs.remove('${dir.path}/ln', ln);
    expect(File('${outside.path}/precious').existsSync(), isTrue, reason: 'never follow the link');
    await fs.remove('${dir.path}/sub', list.entries.first);
    expect(Directory('${dir.path}/sub').existsSync(), isFalse);

    if (!Platform.isWindows) {
      await fs.chmod('${dir.path}/c.txt', 0x1c0); // 0700
      expect(File('${dir.path}/c.txt').statSync().mode & 0x1ff, 0x1c0);
    }
  });

  test('parent folder', () {
    expect(HostFiles.parent('/home/u/x'), '/home/u');
    expect(HostFiles.parent('/home/'), '/');
    expect(HostFiles.parent('/'), '/');
    expect(HostFiles.parent(r'C:\Users\u'), r'C:\Users');
    expect(HostFiles.parent(r'C:\Users'), r'C:\');
    expect(HostFiles.parent(r'C:\'), r'C:\');
  });

  test('uniqueFile picks a free name', () {
    File('${tmp.path}/r.txt').writeAsStringSync('');
    File('${tmp.path}/r (1).txt').writeAsStringSync('');
    expect(uniqueFile(tmp, 'r.txt').path, '${tmp.path}${Platform.pathSeparator}r (2).txt');
    expect(uniqueFile(tmp, 'new').path, '${tmp.path}${Platform.pathSeparator}new');
  });
}

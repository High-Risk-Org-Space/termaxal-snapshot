import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/folder_sync.dart';
import 'package:termaxal_gui/services/transfers.dart';

Map<String, SyncItem> tree(List<SyncItem> items) => {for (final i in items) i.path: i};
SyncItem f(String p, {int size = 1, int mtime = 1000}) => SyncItem(p, isDir: false, size: size, mtime: mtime);
SyncItem d(String p) => SyncItem(p, isDir: true);
List<String> acts(SyncPlan p) => p.actions.map((a) => a.toString()).toList();

void main() {
  group('planSync', () {
    test('upload copies new and changed files, folders first', () {
      final p = planSync(
        local: tree([d('a'), d('a/b'), f('a/b/x'), f('same'), f('newer', mtime: 2000), f('bigger', size: 9)]),
        remote: tree([f('same'), f('newer'), f('bigger')]),
        direction: SyncDirection.upload,
      );
      expect(acts(p), ['mkdirRemote a', 'mkdirRemote a/b', 'upload a/b/x', 'upload bigger', 'upload newer']);
    });

    test('times within the tolerance are equal; an older source still mirrors', () {
      final p = planSync(
        local: tree([f('close', mtime: 1001), f('older', mtime: 500)]),
        remote: tree([f('close', mtime: 1000), f('older', mtime: 1000)]),
        direction: SyncDirection.upload,
      );
      expect(acts(p), ['upload older']);
    });

    test('extras are only deleted when asked, deepest first, once per folder', () {
      final local = tree([f('keep')]);
      final remote = tree([f('keep'), d('gone'), d('gone/sub'), f('gone/sub/x'), f('stale')]);
      expect(planSync(local: local, remote: remote, direction: SyncDirection.upload).isEmpty, isTrue);
      final p = planSync(local: local, remote: remote, direction: SyncDirection.upload, deleteExtras: true);
      expect(acts(p), ['deleteRemote gone', 'deleteRemote stale']);
    });

    test('download mirrors the other way', () {
      final p = planSync(
        local: tree([f('extra')]),
        remote: tree([d('r'), f('r/y')]),
        direction: SyncDirection.download,
        deleteExtras: true,
      );
      expect(acts(p), ['mkdirLocal r', 'download r/y', 'deleteLocal extra']);
    });

    test('two-way: missing files both ways, newer wins, ties are conflicts, never deletes', () {
      final p = planSync(
        local: tree([f('only-local'), f('l-newer', mtime: 3000), f('r-newer', mtime: 1000), f('tie', size: 1)]),
        remote: tree([f('only-remote'), f('l-newer'), f('r-newer', mtime: 3000), f('tie', size: 2)]),
        direction: SyncDirection.twoWay,
        deleteExtras: true,
      );
      expect(acts(p), ['upload l-newer', 'upload only-local', 'download only-remote', 'download r-newer']);
      expect(p.conflicts, ['tie']);
    });

    test('an empty source never deletes everything on the other side', () {
      final p = planSync(
        local: {},
        remote: tree([f('a'), d('b')]),
        direction: SyncDirection.upload,
        deleteExtras: true,
      );
      expect(p.isEmpty, isTrue);
      expect(p.deletionsRefused, isTrue);
    });

    test('a file on one side and a folder on the other is a conflict', () {
      final p = planSync(local: tree([f('x')]), remote: tree([d('x')]), direction: SyncDirection.upload);
      expect(p.isEmpty, isTrue);
      expect(p.conflicts, ['x']);
    });
  });

  group('TransferQueue', () {
    test('runs jobs one at a time, reports results and errors, cancels', () async {
      final q = TransferQueue();
      final order = <String>[];
      final a = q.add('a', (job) async {
        order.add('a start');
        await Future<void>.delayed(const Duration(milliseconds: 30));
        order.add('a end');
        return 'ok';
      });
      final b = q.add('b', (job) async {
        order.add('b');
        throw StateError('boom');
      });
      final c = q.add('c', (job) async {
        for (var i = 0; i < 100; i++) {
          job.cancel.check();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        return 'never';
      });
      await q.whenFinished(b);
      q.cancel(c);
      await q.whenFinished(c);
      expect(order, ['a start', 'a end', 'b']);
      expect((a.state, a.result), (JobState.done, 'ok'));
      expect(b.state, JobState.failed);
      expect('${b.error}', contains('boom'));
      expect(c.state, JobState.cancelled);
      q.clearFinished();
      expect(q.jobs, isEmpty);
    });

    test('freeName', () {
      expect(freeName('a.txt', {'a.txt', 'a (1).txt'}.contains), 'a (2).txt');
      expect(freeName('dir', {'dir'}.contains), 'dir (1)');
    });
  });
}

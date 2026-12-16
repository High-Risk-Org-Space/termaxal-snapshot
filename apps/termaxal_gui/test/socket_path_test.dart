import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/ipc_client.dart';

String resolve(
  Map<String, String> env, {
  int uid = 1000,
  String tmp = '/var/tmp',
  Map<String, int> owners = const {},
}) =>
    TermaxalClient.resolveDesktopSocketPath(
      environment: env,
      uid: uid,
      tempDir: tmp,
      dirOwnerUid: (d) => owners[d],
    );

void main() {
  test('TERMAXAL_SOCKET wins', () {
    expect(
      resolve({
        'TERMAXAL_SOCKET': '/x/s.sock',
        'TERMAXAL_RUNTIME_DIR': '/rt',
        'XDG_RUNTIME_DIR': '/xdg',
      }),
      '/x/s.sock',
    );
  });

  test('TERMAXAL_RUNTIME_DIR used when socket unset or empty', () {
    expect(
      resolve({'TERMAXAL_SOCKET': '', 'TERMAXAL_RUNTIME_DIR': '/rt', 'XDG_RUNTIME_DIR': '/xdg'}),
      '/rt/termaxald.sock',
    );
  });

  test('XDG_RUNTIME_DIR/termaxal used next', () {
    expect(resolve({'XDG_RUNTIME_DIR': '/run/user/1000'}),
        '/run/user/1000/termaxal/termaxald.sock');
  });

  test('falls back to tempDir/termaxal-<uid>', () {
    expect(resolve({'XDG_RUNTIME_DIR': ''}, uid: 501, tmp: '/var/folders/t'),
        '/var/folders/t/termaxal-501/termaxald.sock');
  });

  test('does not scan /tmp or use /tmp/termaxald.sock', () {
    // A planted /tmp/termaxal-999 owned by someone else is never consulted.
    final consulted = <String>[];
    final p = TermaxalClient.resolveDesktopSocketPath(
      environment: {},
      uid: 1000,
      tempDir: '/tmp',
      dirOwnerUid: (d) {
        consulted.add(d);
        return d == '/tmp/termaxal-999' ? 999 : null;
      },
    );
    expect(p, '/tmp/termaxal-1000/termaxald.sock');
    expect(consulted, ['/tmp/termaxal-1000']);
  });

  test('existing dir owned by another uid is rejected', () {
    expect(
      () => resolve({'XDG_RUNTIME_DIR': '/run/u'}, owners: {'/run/u/termaxal': 0}),
      throwsA(isA<StateError>()),
    );
    expect(
      () => resolve({}, tmp: '/tmp', owners: {'/tmp/termaxal-1000': 999}),
      throwsA(isA<StateError>()),
    );
  });

  test('existing dir owned by current uid or missing dir is accepted', () {
    expect(resolve({'TERMAXAL_RUNTIME_DIR': '/rt'}, owners: {'/rt': 1000}),
        '/rt/termaxald.sock');
    expect(resolve({'TERMAXAL_RUNTIME_DIR': '/rt'}), '/rt/termaxald.sock');
  });
}

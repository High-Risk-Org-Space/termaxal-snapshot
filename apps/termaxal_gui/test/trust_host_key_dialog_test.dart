import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/views/setup_key_dialog.dart';

void main() {
  Future<Future<String?>> open(WidgetTester t) async {
    late BuildContext ctx;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(builder: (c) {
          ctx = c;
          return const SizedBox();
        }),
      ),
    ));
    final f = promptTrustHostKey(
      ctx,
      host: 'box.example',
      port: 2222,
      algorithm: 'ssh-ed25519',
      fingerprint: 'SHA256:abc123',
    );
    await t.pumpAndSettle();
    return f;
  }

  testWidgets('shows host, key type and fingerprint', (t) async {
    await open(t);
    expect(find.text('box.example:2222'), findsOneWidget);
    expect(find.textContaining('ssh-ed25519'), findsOneWidget);
    expect(find.textContaining('SHA256:abc123'), findsOneWidget);
  });

  testWidgets('Trust returns the fingerprint', (t) async {
    final f = await open(t);
    await t.tap(find.text('Trust & Continue'));
    await t.pumpAndSettle();
    expect(await f, 'SHA256:abc123');
  });

  testWidgets('Reject returns null and cannot be dismissed by tapping outside',
      (t) async {
    final f = await open(t);
    await t.tapAt(const Offset(2, 2));
    await t.pumpAndSettle();
    expect(find.text('Reject'), findsOneWidget); // still open
    await t.tap(find.text('Reject'));
    await t.pumpAndSettle();
    expect(await f, isNull);
  });
}

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/views/new_tunnel_dialog.dart';

void main() {
  group('NewTunnelValidators', () {
    test('target', () {
      expect(NewTunnelValidators.target(''), isNotNull);
      expect(NewTunnelValidators.target('  '), isNotNull);
      expect(NewTunnelValidators.target('-oProxyCommand=x'), isNotNull);
      expect(NewTunnelValidators.target('a b'), isNotNull);
      expect(NewTunnelValidators.target('user@'), isNotNull);
      expect(NewTunnelValidators.target('user@host.example.com'), isNull);
      expect(NewTunnelValidators.target('my-alias'), isNull);
    });
    test('port', () {
      expect(NewTunnelValidators.port('', required: true), isNotNull);
      expect(NewTunnelValidators.port('', required: false), isNull);
      expect(NewTunnelValidators.port('abc', required: true), isNotNull);
      expect(NewTunnelValidators.port('0', required: true), isNotNull);
      expect(NewTunnelValidators.port('65536', required: true), isNotNull);
      expect(NewTunnelValidators.port('-5', required: true), isNotNull);
      expect(NewTunnelValidators.port('1', required: true), isNull);
      expect(NewTunnelValidators.port('65535', required: true), isNull);
    });
    test('remoteHost', () {
      expect(NewTunnelValidators.remoteHost(''), isNull);
      expect(NewTunnelValidators.remoteHost('db.internal'), isNull);
      expect(NewTunnelValidators.remoteHost('a b'), isNotNull);
    });
  });

  group('NewTunnelDialog', () {
    Future<Completer<void>> pump(WidgetTester t, List<NewTunnelValues> got) async {
      final c = Completer<void>();
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: NewTunnelDialog(
            title: 'T',
            run: (v) {
              got.add(v);
              return c.future;
            },
            onError: (e, st, v) {},
          ),
        ),
      ));
      return c;
    }

    testWidgets('shows inline errors and does not submit', (t) async {
      final got = <NewTunnelValues>[];
      await pump(t, got);
      await t.enterText(find.byKey(const Key('tunnel_remote_port')), '70000');
      await t.tap(find.byKey(const Key('tunnel_submit')));
      await t.pump();
      expect(find.text('SSH target is required'), findsOneWidget);
      expect(find.text('Port must be 1-65535'), findsOneWidget);
      expect(got, isEmpty);
    });

    testWidgets('valid submit shows progress and disables submit', (t) async {
      final got = <NewTunnelValues>[];
      await pump(t, got);
      await t.enterText(find.byKey(const Key('tunnel_target')), 'user@host');
      await t.tap(find.byKey(const Key('tunnel_submit')));
      await t.pump();
      expect(got.length, 1);
      expect(got.first.remotePort, 80);
      expect(find.byKey(const Key('tunnel_progress')), findsOneWidget);
      final btn = t.widget<FilledButton>(find.byKey(const Key('tunnel_submit')));
      expect(btn.onPressed, isNull);
    });

    testWidgets('auth prompt is modal and on top; form cannot be resubmitted', (t) async {
      final got = <NewTunnelValues>[];
      final proceed = Completer<void>();

      await t.pumpWidget(MaterialApp(
        home: Builder(builder: (parentContext) {
          return Scaffold(
            body: Center(
              child: TextButton(
                key: const Key('open_form'),
                onPressed: () {
                  showDialog<void>(
                    context: parentContext,
                    barrierDismissible: false,
                    builder: (_) => NewTunnelDialog(
                      title: 'T',
                      run: (v) async {
                        got.add(v);
                        // Same pattern as runWithAuthPrompts: showDialog on the
                        // parent context, which is below the form dialog in the tree.
                        await showDialog<void>(
                          context: parentContext,
                          barrierDismissible: false,
                          builder: (_) => const AlertDialog(
                            key: Key('auth_prompt'),
                            title: Text('Host key'),
                            content: Text('Trust this host?'),
                          ),
                        );
                        await proceed.future;
                      },
                      onError: (e, st, v) {},
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          );
        }),
      ));

      await t.tap(find.byKey(const Key('open_form')));
      await t.pumpAndSettle();

      await t.enterText(find.byKey(const Key('tunnel_target')), 'user@host');
      await t.tap(find.byKey(const Key('tunnel_submit')));
      await t.pump();
      await t.pump();

      expect(got, hasLength(1));
      expect(find.byKey(const Key('auth_prompt')), findsOneWidget);
      // (1) Prompt is modal and on top: it is hit-testable, the form button is not.
      expect(find.byKey(const Key('auth_prompt')).hitTestable(), findsOneWidget);
      expect(find.byKey(const Key('tunnel_submit')).hitTestable(), findsNothing);
      // (2) Form is not submittable while the prompt is open.
      final btn = t.widget<FilledButton>(find.byKey(const Key('tunnel_submit')));
      expect(btn.onPressed, isNull);
    });
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/widgets/keep_mounted_stack.dart';

class _Counter extends StatefulWidget {
  const _Counter();
  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  int n = 0;
  @override
  Widget build(BuildContext context) => TextButton(
        onPressed: () => setState(() => n++),
        child: Text('count $n'),
      );
}

void main() {
  testWidgets('view state survives a reconnect cycle', (tester) async {
    Widget app(bool busy) => MaterialApp(
          home: KeepMountedStack(
            busy: busy,
            index: 0,
            children: const [_Counter(), Text('other')],
          ),
        );

    await tester.pumpWidget(app(false));
    await tester.tap(find.text('count 0'));
    await tester.pump();
    expect(find.text('count 1'), findsOneWidget);

    await tester.pumpWidget(app(true)); // reconnecting
    expect(find.text('count 1'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    await tester.pumpWidget(app(false)); // reconnected
    expect(find.text('count 1'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('initial connect shows spinner only', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: KeepMountedStack(busy: true, index: 0, children: [Text('x')]),
    ));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('x'), findsNothing);
  });
}

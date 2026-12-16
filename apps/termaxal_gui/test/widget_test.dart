import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/main.dart';

void main() {
  testWidgets('TermaxalApp smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const TermaxalApp());
    expect(find.text('TERMAXAL'), findsOneWidget);
    expect(find.text('Switchboard'), findsOneWidget);
    expect(find.text('Terminal'), findsOneWidget);
    expect(find.text('Sessions'), findsOneWidget);
    expect(find.text('SFTP'), findsOneWidget);
    expect(find.text('Vault'), findsOneWidget);
  });
}

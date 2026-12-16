import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:termaxal_gui/views/file_browser.dart';

/// FileBrowser on a local folder (local shells use this machine's files, no daemon).
void main() {
  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('termaxal-fb-');
    Directory('${tmp.path}/inner').createSync();
    File('${tmp.path}/keep.txt').writeAsStringSync('keep');
    File('${tmp.path}/remove-me.txt').writeAsStringSync('x');
    File('${tmp.path}/.hidden').writeAsStringSync('h');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<GlobalKey<FileBrowserState>> open(WidgetTester tester, {bool compact = false}) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final key = GlobalKey<FileBrowserState>();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: FileBrowser(key: key, client: TermaxalClient(), host: 'local', path: tmp.path, compact: compact),
      ),
    ));
    await settle(tester);
    return key;
  }

  testWidgets('lists the folder, hides dotfiles', (tester) async {
    await open(tester);
    expect(find.text('inner'), findsOneWidget);
    expect(find.text('keep.txt'), findsOneWidget);
    expect(find.text('.hidden'), findsNothing);
    expect(find.textContaining('1 hidden'), findsOneWidget);
  });

  testWidgets('keys typed in the path and filter fields stay text', (tester) async {
    final key = await open(tester);
    await click(tester, find.text('keep.txt'));
    await tester.pump(const Duration(milliseconds: 500));
    // Typing into the filter: Backspace/Delete edit the text, nothing is deleted
    // and the folder stays.
    await tester.tap(find.widgetWithText(TextField, 'Filter'));
    await tester.pump();
    await tester.enterText(find.widgetWithText(TextField, 'Filter'), 'kee');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await pumpFor(tester);
    expect(key.currentState!.path, tmp.path);
    expect(find.textContaining('Delete'), findsNothing);
    expect(File('${tmp.path}/keep.txt').existsSync(), isTrue);
  });

  testWidgets('compact layout lists too', (tester) async {
    await open(tester, compact: true);
    expect(find.text('keep.txt'), findsOneWidget);
  });

  testWidgets('delete asks first; rename with F2; double-click opens folders', (tester) async {
    final key = await open(tester);

    await rightClick(tester, find.text('remove-me.txt'));
    await tester.tap(find.text('Delete…'));
    await pumpFor(tester);
    expect(find.text('Delete "remove-me.txt"?'), findsOneWidget);
    expect(File('${tmp.path}/remove-me.txt').existsSync(), isTrue);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await settle(tester);
    expect(File('${tmp.path}/remove-me.txt').existsSync(), isFalse);
    expect(find.text('remove-me.txt'), findsNothing);

    await click(tester, find.text('keep.txt'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await pumpFor(tester);
    await tester.enterText(find.byType(TextField).last, 'renamed.txt');
    await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
    await settle(tester);
    expect(File('${tmp.path}/renamed.txt').readAsStringSync(), 'keep');

    await click(tester, find.text('inner'));
    await tester.pump(const Duration(milliseconds: 50));
    await click(tester, find.text('inner'));
    await settle(tester);
    expect(key.currentState!.path, '${tmp.path}${Platform.pathSeparator}inner');
  });

  testWidgets('dragging a row onto a folder moves it; dropped files upload', (tester) async {
    final key = await open(tester);
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: tester.getCenter(find.text('keep.txt')));
    await g.down(tester.getCenter(find.text('keep.txt')));
    final to = tester.getCenter(find.text('inner'));
    for (var i = 1; i <= 10; i++) {
      final from = tester.getCenter(find.text('keep.txt').first);
      await g.moveTo(Offset.lerp(from, to, i / 10)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await g.removePointer();
    await settle(tester);
    expect(File('${tmp.path}/inner/keep.txt').readAsStringSync(), 'keep');
    expect(File('${tmp.path}/keep.txt').existsSync(), isFalse);

    // What a desktop drop does: upload those paths here.
    final outside = Directory.systemTemp.createTempSync('termaxal-drop-');
    addTearDown(() => outside.deleteSync(recursive: true));
    File('${outside.path}/dropped.txt').writeAsStringSync('dropped');
    Directory('${outside.path}/dir/sub').createSync(recursive: true);
    File('${outside.path}/dir/sub/deep.txt').writeAsStringSync('deep');
    await tester.runAsync(() => key.currentState!.uploadPaths(['${outside.path}/dropped.txt', '${outside.path}/dir']));
    await settle(tester);
    await settle(tester);
    expect(File('${tmp.path}/dropped.txt').readAsStringSync(), 'dropped');
    expect(File('${tmp.path}/dir/sub/deep.txt').readAsStringSync(), 'deep');
    expect(find.text('dropped.txt'), findsOneWidget);
  });
}

Future<void> pumpFor(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Lets real file I/O finish between frames.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 50));
  }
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
  await pumpFor(tester);
}

import 'dart:io';

import 'package:flutter/material.dart';

import '../services/file_transfer.dart';
import '../theme/tokens.dart';

/// A file name like `termaxal-diagnostic-2026-11-17T10-42-05.txt`.
String reportFileName(String what) {
  final stamp = DateTime.now().toIso8601String().split('.').first.replaceAll(':', '-');
  return 'termaxal-$what-$stamp.txt';
}

/// Saves debug text to a file the user picks (the downloads folder on Android)
/// and confirms with a snackbar that can show the file in its folder.
Future<void> saveReportToFile(BuildContext context, String suggestedName, String text) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  String? path;
  Object? error;
  try {
    path = await saveTextAs(suggestedName, text);
  } catch (e) {
    error = e;
  }
  if (messenger == null || (path == null && error == null)) return;
  final desktop = Platform.isLinux || Platform.isMacOS || Platform.isWindows;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(
    duration: const Duration(seconds: 5),
    backgroundColor: TermaxalColors.snackbar,
    content: Text(
      error != null ? 'Could not save: $error' : 'Saved to $path',
      style: const TextStyle(color: Colors.white, fontSize: 12),
    ),
    action: path != null && desktop
        ? SnackBarAction(
            label: 'Show in folder',
            textColor: TermaxalColors.signature,
            onPressed: () => revealInFileManager(path!),
          )
        : null,
  ));
}

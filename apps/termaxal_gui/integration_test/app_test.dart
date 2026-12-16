// On-device integration tests: launch the real app on an emulator/device,
// exercise a settings toggle, then drive the full first-run SSH flow against
// a disposable test server:
//   initialize vault -> add host -> connect -> trust host key (TOFU) ->
//   one-time-password key install -> terminal opens -> run a command ->
//   assert its output in the terminal buffer.
//
// The SSH server is termaxal-testsshd on the CI runner host, reached from the
// emulator at 10.0.2.2 (the emulator's alias for the host loopback). The
// android-emulator CI job builds the embedded daemon for x86_64, starts the
// server with a password generated for that run, and passes it in with
// --dart-define=TERMAXAL_E2E_SSH_PASSWORD=... (plus TERMAXAL_E2E_REQUIRE_SSH=1
// so a wiring break fails instead of silently skipping). Without the define
// the SSH test skips itself, so a plain local run still covers launch and
// settings. Host/port/user can be overridden with TERMAXAL_E2E_SSH_HOST,
// TERMAXAL_E2E_SSH_PORT and TERMAXAL_E2E_SSH_USER defines.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:termaxal_gui/main.dart';
import 'package:termaxal_gui/services/ipc_client.dart';
import 'package:xterm/xterm.dart';

const _sshPassword = String.fromEnvironment('TERMAXAL_E2E_SSH_PASSWORD');
const _sshHost =
    String.fromEnvironment('TERMAXAL_E2E_SSH_HOST', defaultValue: '10.0.2.2');
const _sshPort =
    int.fromEnvironment('TERMAXAL_E2E_SSH_PORT', defaultValue: 2222);
const _sshUser =
    String.fromEnvironment('TERMAXAL_E2E_SSH_USER', defaultValue: 'tester');
const _requireSsh = bool.fromEnvironment('TERMAXAL_E2E_REQUIRE_SSH');

const _hostAlias = 'e2e-testsshd';
const _hostTarget = '$_sshUser@$_sshHost:$_sshPort';
// Test-only passphrase for the throwaway vault on a fresh emulator.
const _vaultPassphrase = 'integration-test-vault-passphrase';

String _visibleTexts() {
  final texts = find
      .byType(Text)
      .evaluate()
      .map((e) => (e.widget as Text).data)
      .whereType<String>()
      .where((t) => t.trim().isNotEmpty)
      .toList();
  return texts.take(40).join(' | ');
}

/// Pumps until [condition] holds or [timeout] passes, then fails with the
/// texts on screen so a CI log shows where the flow got stuck.
Future<void> waitFor(
  WidgetTester tester,
  bool Function() condition,
  String description, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $description; visible: ${_visibleTexts()}');
    }
    await tester.pump(const Duration(milliseconds: 250));
  }
  await tester.pump(const Duration(milliseconds: 250));
}

bool _hasText(String text) => find.text(text).evaluate().isNotEmpty;

Future<void> tapText(WidgetTester tester, String text) async {
  await waitFor(
      tester,
      () => find.text(text).hitTestable().evaluate().isNotEmpty,
      '"$text" to be tappable');
  final finder = find.text(text).hitTestable().first;
  await tester.ensureVisible(finder);
  await tester.pump(const Duration(milliseconds: 250));
  await tester.tap(finder);
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> enterField(WidgetTester tester, String label, String value) async {
  final finder = find.widgetWithText(TextField, label);
  await waitFor(tester, () => finder.evaluate().isNotEmpty, '"$label" field');
  await tester.ensureVisible(finder.first);
  await tester.pump(const Duration(milliseconds: 250));
  await tester.enterText(finder.first, value);
  await tester.pump(const Duration(milliseconds: 250));
}

Future<void> dismissKeyboard(WidgetTester tester) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump(const Duration(milliseconds: 500));
}

/// Waits for the navigation shell (compact bottom bar or desktop rail).
Future<void> waitForShell(WidgetTester tester) async {
  await waitFor(
    tester,
    () =>
        find.byType(NavigationBar).evaluate().isNotEmpty ||
        find.byType(NavigationRail).evaluate().isNotEmpty,
    'navigation shell',
    timeout: const Duration(seconds: 30),
  );
}

String _terminalText(WidgetTester tester) {
  final view = find.byType(TerminalView);
  if (view.evaluate().isEmpty) return '';
  final terminal = tester.widget<TerminalView>(view.first).terminal;
  return [
    for (var i = 0; i < terminal.buffer.lines.length; i++)
      terminal.buffer.lines[i].getText(),
  ].join('\n');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('app launches and shell renders', (tester) async {
    await tester.pumpWidget(const TermaxalApp());
    await waitForShell(tester);

    if (find.byType(NavigationBar).evaluate().isNotEmpty) {
      // Compact layout: 4 primary destinations + More.
      expect(find.byType(NavigationDestination), findsNWidgets(5));
      await tester.tap(find.byType(NavigationDestination).at(1));
      await tester.pump(const Duration(seconds: 2));
      await tester.tap(find.byType(NavigationDestination).first);
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(NavigationBar), findsOneWidget);
    } else {
      expect(find.text('TERMAXAL'), findsOneWidget);
    }
  });

  testWidgets('settings: customize tabs toggle applies and restores',
      (tester) async {
    await tester.pumpWidget(const TermaxalApp());
    await waitForShell(tester);

    Future<void> openCustomizeTabs() async {
      if (find.byType(NavigationBar).evaluate().isNotEmpty) {
        await tapText(tester, 'More');
        await tapText(tester, 'Customize Tabs');
      } else {
        await tester.tap(find.byTooltip('Customize View Tabs'));
        await tester.pump(const Duration(milliseconds: 500));
      }
      await waitFor(tester, () => _hasText('Customize View Tabs'),
          'customize tabs dialog');
    }

    // Hide the SFTP tab by its keyed switch; hiding it is safe and does
    // not affect the selected tab. Keyed finders, not row indexes: the
    // dialog list is lazy and other switches may exist in the tree.
    final sftpSwitch = find.byKey(const ValueKey('tab-visibility-sftp'));
    final applyButton = find.byKey(const ValueKey('customize-tabs-apply'));
    bool switchValue() => tester.widget<Switch>(sftpSwitch).value;

    Future<void> tapSwitch() async {
      await waitFor(tester, () => sftpSwitch.hitTestable().evaluate().isNotEmpty,
          'SFTP visibility switch to be tappable');
      await tester.ensureVisible(sftpSwitch);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(sftpSwitch.hitTestable());
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<void> tapApply() async {
      await waitFor(tester, () => applyButton.hitTestable().evaluate().isNotEmpty,
          'Apply Changes button to be tappable');
      await tester.tap(applyButton.hitTestable());
      await tester.pump(const Duration(milliseconds: 500));
      await waitFor(tester, () => !_hasText('Customize View Tabs'),
          'customize tabs dialog to close');
    }

    await openCustomizeTabs();
    await waitFor(tester, () => sftpSwitch.evaluate().isNotEmpty,
        'SFTP visibility switch; visible: ${_visibleTexts()}');
    final before = switchValue();
    await tapSwitch();
    expect(switchValue(), isNot(before),
        reason: 'switch should flip when tapped');
    await tapApply();

    // Applied: in the compact bar the SFTP destination is gone (or back,
    // if it started hidden on a reused emulator).
    if (find.byType(NavigationBar).evaluate().isNotEmpty) {
      final destinations = find
          .byType(NavigationDestination)
          .evaluate()
          .map((e) => (e.widget as NavigationDestination).label)
          .toList();
      expect(destinations.contains('SFTP'), before ? isFalse : isTrue,
          reason: 'compact destinations after apply: $destinations');
    }

    // Reopen: the applied value stuck. Then restore the original setting.
    await openCustomizeTabs();
    await waitFor(tester, () => sftpSwitch.evaluate().isNotEmpty,
        'SFTP visibility switch on reopen');
    expect(switchValue(), isNot(before),
        reason: 'applied tab visibility should persist');
    await tapSwitch();
    expect(switchValue(), before);
    await tapApply();
  });

  testWidgets(
    'add host, connect to test SSH server, run a command',
    (tester) async {
      expect(_sshPassword, isNotEmpty,
          reason: 'TERMAXAL_E2E_SSH_PASSWORD define is required in CI');
      await tester.pumpWidget(const TermaxalApp());
      await waitForShell(tester);

      // The embedded daemon must come up (x86_64 libtermaxal_core.so bundled
      // by CI); without it the vault never loads and this fails here with
      // the offline banner in the visible texts.
      // 'Vault is locked' also shows before the vault status loads, so it
      // is not a settled signal; the daemon badge plus no loading spinner
      // (or an already-loaded vault) is.
      await waitFor(
        tester,
        () =>
            _hasText('Vault not initialized') ||
            _hasText('Vault Hosts (0)') ||
            _hasText(_hostAlias) ||
            (find.textContaining('Daemon online').evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty),
        'embedded daemon online and vault loaded',
        timeout: const Duration(seconds: 90),
      );
      expect(_hasText('Daemon offline'), isFalse,
          reason: 'embedded daemon offline; visible: ${_visibleTexts()}');

      // First run: initialize the vault (or unlock it on a reused emulator).
      if (_hasText('Vault not initialized') || _hasText('Initialize Vault')) {
        await tapText(tester, 'Initialize Vault');
        await waitFor(tester, () => _hasText('Initialize E2EE Vault'),
            'initialize vault dialog');
        // Device lock would need a real lock screen; turn it off if offered.
        final deviceLock = find.byType(Switch);
        if (deviceLock.evaluate().isNotEmpty &&
            tester.widget<Switch>(deviceLock.first).value) {
          await tester.tap(deviceLock.first);
          await tester.pump(const Duration(milliseconds: 500));
        }
        await enterField(tester, 'Master Passphrase', _vaultPassphrase);
        await enterField(tester, 'Confirm Passphrase', _vaultPassphrase);
        await dismissKeyboard(tester);
        await tapText(tester, 'Initialize');
        await waitFor(
            tester,
            () =>
                !_hasText('Initialize E2EE Vault') &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty,
            'initialize vault dialog to close and vault to reload');
      } else if (_hasText('Vault is locked')) {
        await tapText(tester, 'Unlock Vault');
        await waitFor(tester, () => _hasText('Unlock Configuration Vault'),
            'unlock vault dialog');
        await enterField(tester, 'Master Passphrase', _vaultPassphrase);
        await dismissKeyboard(tester);
        await tapText(tester, 'Unlock');
        await waitFor(
            tester,
            () =>
                !_hasText('Unlock Configuration Vault') &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty,
            'unlock vault dialog to close and vault to reload');
      }

      // Add the test host unless a previous run already saved it.
      await waitFor(tester, () => _hasText('Add Host'), 'hosts tab');
      if (!_hasText(_hostAlias)) {
        await tapText(tester, 'Add Host');
        await waitFor(tester, () => _hasText('Save Host'), 'add host dialog');
        await enterField(
            tester, 'Server (user@host[:port] or ssh://...)', _hostTarget);
        await enterField(tester, 'Alias', _hostAlias);
        await dismissKeyboard(tester);
        await tapText(tester, 'Save Host');
        await waitFor(tester, () => _hasText(_hostAlias),
            'saved host card for $_hostAlias');
      }
      expect(find.textContaining(_hostTarget), findsWidgets,
          reason: 'host card should show $_hostTarget');

      // Tap the host card to connect. First connection walks through the
      // host-key trust prompt and the one-time-password key install; on a
      // reused emulator both are already done and the terminal just opens.
      await tapText(tester, _hostAlias);
      final deadline = DateTime.now().add(const Duration(seconds: 150));
      var terminalReady = false;
      while (!terminalReady) {
        if (DateTime.now().isAfter(deadline)) {
          fail('terminal did not open; visible: ${_visibleTexts()}; '
              'terminal: ${_terminalText(tester)}');
        }
        await tester.pump(const Duration(milliseconds: 500));
        if (_terminalText(tester).contains('termaxal-testsshd ready')) {
          terminalReady = true;
        } else if (_hasText('Verify Host Key')) {
          await tapText(tester, 'Trust & Continue');
        } else if (_hasText('Set Up SSH Key')) {
          await enterField(tester, 'One-Time Password', _sshPassword);
          await dismissKeyboard(tester);
          await tapText(tester, 'Install Key');
          // The dialog closes on success and the connect retries by itself;
          // on failure it stays open with an error, which the deadline
          // report above surfaces.
          await waitFor(tester, () => !_hasText('Set Up SSH Key'),
              'key install to finish',
              timeout: const Duration(seconds: 60));
        } else if (find
            .textContaining('Open Terminal (')
            .evaluate()
            .isNotEmpty) {
          fail('connect failed; visible: ${_visibleTexts()}');
        }
      }

      // The daemon agrees a live shell exists for this host.
      final client = TermaxalClient();
      addTearDown(client.disconnect);
      final shells = await client.listShells();
      expect(
        shells.any((s) => s.alive && s.host.contains(_sshHost)),
        isTrue,
        reason: 'live shell for $_sshHost in ${shells.map((s) => s.host)}',
      );

      // Type a command through the soft-keyboard text input path. The
      // arithmetic makes the output distinct from the echoed input line.
      await tester.tap(find.byType(TerminalView).first);
      await tester.pump(const Duration(milliseconds: 500));
      const command = 'echo termaxal-e2e-ok-\$((40+2))\n';
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: command,
        selection: TextSelection.collapsed(offset: command.length),
      ));
      // Soft-keyboard input should deliver the command; if the marker does
      // not appear, type it as hardware key events instead.
      final imeDeadline = DateTime.now().add(const Duration(seconds: 20));
      while (!_terminalText(tester).contains('termaxal-e2e-ok-42') &&
          DateTime.now().isBefore(imeDeadline)) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      if (!_terminalText(tester).contains('termaxal-e2e-ok-42')) {
        const keys = <String, LogicalKeyboardKey>{
          'a': LogicalKeyboardKey.keyA,
          'c': LogicalKeyboardKey.keyC,
          'e': LogicalKeyboardKey.keyE,
          'h': LogicalKeyboardKey.keyH,
          'k': LogicalKeyboardKey.keyK,
          'l': LogicalKeyboardKey.keyL,
          'm': LogicalKeyboardKey.keyM,
          'o': LogicalKeyboardKey.keyO,
          'r': LogicalKeyboardKey.keyR,
          't': LogicalKeyboardKey.keyT,
          'x': LogicalKeyboardKey.keyX,
          ' ': LogicalKeyboardKey.space,
          '-': LogicalKeyboardKey.minus,
          '\$': LogicalKeyboardKey.digit4,
          '(': LogicalKeyboardKey.digit9,
          ')': LogicalKeyboardKey.digit0,
          '+': LogicalKeyboardKey.equal,
          '0': LogicalKeyboardKey.digit0,
          '2': LogicalKeyboardKey.digit2,
          '4': LogicalKeyboardKey.digit4,
        };
        for (final ch in command.trim().split('')) {
          final key = keys[ch];
          if (key != null) {
            await tester.sendKeyEvent(key, character: ch);
          }
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      }
      await waitFor(
        tester,
        () => _terminalText(tester).contains('termaxal-e2e-ok-42'),
        'command output termaxal-e2e-ok-42 in terminal',
        timeout: const Duration(seconds: 30),
      );
    },
    skip: _sshPassword.isEmpty && !_requireSsh,
  );
}

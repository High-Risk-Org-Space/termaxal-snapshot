// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:io';

import 'ipc_client.dart';

class LogEntry {
  final DateTime timestamp;
  final String level;
  final String message;
  final String? category;

  LogEntry({
    required this.timestamp,
    required this.level,
    required this.message,
    this.category,
  });

  @override
  String toString() {
    final cat = category != null ? '[$category] ' : '';
    return '[${timestamp.toIso8601String().substring(11, 19)}] [$level] $cat$message';
  }
}

class DiagnosticReporter {
  static const int maxLogs = 200;
  static final List<LogEntry> _logs = [];

  static final RegExp _pemPrivateKeyRe = RegExp(
    r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----',
    multiLine: true,
  );
  static final RegExp _sshPubKeyRe = RegExp(
    r'\b(ssh-(?:ed25519|rsa|dss)|ecdsa-sha2-nistp\d+|sk-ssh-ed25519@openssh\.com)\s+[A-Za-z0-9+/=]{16,}(?:[ \t]+[^\r\n\]")]+)?',
  );
  static final RegExp _bearerRe = RegExp(
    r'\b(Bearer)\s+[A-Za-z0-9._~+/=-]+',
    caseSensitive: false,
  );
  static final RegExp _secretKvRe = RegExp(
    r'\b(password|passphrase|secret|token|api[_-]?key)\s*([:=])\s*([^\s,;)\]}]+)',
    caseSensitive: false,
  );
  static final RegExp _winHomeRe = RegExp(
    r'''[A-Za-z]:\\{1,2}Users\\{1,2}[^\\\s"'`<>|;,\])}]+''',
    caseSensitive: false,
  );
  static final RegExp _unixHomeRe = RegExp(
    r'''/(?:home|Users)/[^/\s"'`<>|;,\])}]+''',
  );
  static final RegExp _ipv4Re = RegExp(
    r'\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\b',
  );
  static final RegExp _ipv6Re = RegExp(
    r'\b(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{0,4}\b|(?<![:\w])::(?:[0-9a-fA-F]{1,4}:){0,6}[0-9a-fA-F]{1,4}\b',
  );
  static final RegExp _authFailedForRe = RegExp(
    r'(authentication failed for )(.+?)( at )([^\s:)\],;]+)(:\d+)?',
    caseSensitive: false,
  );
  static final RegExp _quotedUserRe = RegExp(
    r'''\b(Login as|Tried username|local user|Either|keys for|only \[[^\]]*\] for)\s+'([^']+)' ''',
    caseSensitive: false,
  );
  static final RegExp _quotedUserBoundaryRe = RegExp(
    r"""\b(Login as|Tried username|local user|Either|keys for|only \[[^\]]*\] for)\s+'([^']+)'""",
    caseSensitive: false,
  );
  static final RegExp _quotedAliasRe = RegExp(
    r"""\b(Host|entry|vault host)\s+'([^']+)'""",
  );
  static final RegExp _quotedPeerRe = RegExp(
    r"""\b(peer)\s+'([^']+)'""",
    caseSensitive: false,
  );
  static final RegExp _userAtHostRe = RegExp(
    r"""(?<![\w<])([^\s"'`@()\[\]{}:;,<>]+)@([^\s"'`@()\[\]{}:;,<>]+)(:\d+)?""",
  );

  /// Strips sensitive and personally identifiable information (local usernames,
  /// home directory paths, remote usernames, host aliases, IP addresses, keys,
  /// tokens, and secrets) from log lines and diagnostic reports.
  static String sanitize(
    String input, {
    Iterable<String> extraSensitive = const [],
  }) {
    if (input.isEmpty) return input;
    var out = input;

    // 1. Secrets, private keys, public key blobs, and bearer tokens.
    out = out.replaceAll(_pemPrivateKeyRe, '<redacted-private-key>');
    out = out.replaceAllMapped(_sshPubKeyRe, (m) => '${m.group(1)} <redacted-key>');
    out = out.replaceAllMapped(_bearerRe, (m) => '${m.group(1)} <redacted>');
    out = out.replaceAllMapped(
      _secretKvRe,
      (m) => '${m.group(1)}${m.group(2)}<redacted>',
    );

    // 2. Exact local home directory paths (including escaped backslashes).
    final env = Platform.environment;
    for (final key in const ['USERPROFILE', 'HOME']) {
      final val = env[key];
      if (val != null && val.trim().length > 2) {
        final trimmed = val.trim().replaceAll(RegExp(r'[/\\]+$'), '');
        if (trimmed.isNotEmpty) {
          out = out.replaceAll(trimmed, '<HOME>');
          final escaped = trimmed.replaceAll(r'\', r'\\');
          if (escaped != trimmed) {
            out = out.replaceAll(escaped, '<HOME>');
          }
        }
      }
    }
    out = out.replaceAll(_winHomeRe, '<HOME>');
    out = out.replaceAll(_unixHomeRe, '<HOME>');

    // 3. Structured SSH auth/diagnostic phrases containing usernames/aliases.
    out = out.replaceAllMapped(_authFailedForRe, (m) {
      final port = m.group(5) ?? '';
      return '${m.group(1)}<user>${m.group(3)}<host>$port';
    });
    out = out.replaceAllMapped(_quotedUserRe, (m) => "${m.group(1)} '<user>' ");
    out = out.replaceAllMapped(_quotedUserBoundaryRe, (m) => "${m.group(1)} '<user>'");
    out = out.replaceAllMapped(_quotedAliasRe, (m) => "${m.group(1)} '<alias>'");
    out = out.replaceAllMapped(_quotedPeerRe, (m) => "${m.group(1)} '<peer>'");

    // 4. `user@host[:port]` tokens (keep generic placeholders like `user@host`).
    out = out.replaceAllMapped(_userAtHostRe, (m) {
      final user = m.group(1) ?? '';
      final host = m.group(2) ?? '';
      final port = m.group(3) ?? '';
      if ((user == 'user' || user == '<user>') &&
          (host == 'host' || host == '<host>' || host == '<ip>')) {
        return m.group(0)!;
      }
      final cleanHost = _isLoopback(host) ? host : '<host>';
      return '<user>@$cleanHost$port';
    });

    // 5. Non-loopback IPv4 and IPv6 addresses.
    out = out.replaceAllMapped(_ipv4Re, (m) {
      final ip = m.group(0)!;
      if (ip == '127.0.0.1' || ip == '0.0.0.0') return ip;
      return '<ip>';
    });
    out = out.replaceAllMapped(_ipv6Re, (m) {
      final ip = m.group(0)!;
      // Ignore HH:MM:SS timestamps (e.g. 10:15:48) and loopback ::1.
      if (ip == '::1' || RegExp(r'^\d{2}:\d{2}:\d{2}$').hasMatch(ip)) {
        return ip;
      }
      return '<ipv6>';
    });

    // 6. Local OS username and any caller-supplied sensitive tokens.
    final sensitiveTokens = <String>{};
    for (final key in const ['USERNAME', 'USER', 'LOGNAME']) {
      final u = env[key]?.trim();
      if (u != null && u.length >= 3) {
        sensitiveTokens.add(u);
      }
    }
    for (final s in extraSensitive) {
      final trimmed = s.trim();
      if (trimmed.length >= 3 && !_isLoopback(trimmed) && !trimmed.startsWith('<')) {
        sensitiveTokens.add(trimmed);
      }
    }
    final sorted = sensitiveTokens.toList()..sort((a, b) => b.length.compareTo(a.length));
    for (final token in sorted) {
      final escaped = RegExp.escape(token);
      out = out.replaceAll(RegExp('(?<![A-Za-z0-9_])$escaped(?![A-Za-z0-9_])'), '<redacted>');
    }

    return out;
  }

  static bool _isLoopback(String host) {
    final lower = host.toLowerCase();
    return lower == 'localhost' || lower == '127.0.0.1' || lower == '::1';
  }

  static String _sanitizeContextEntry(
    String key,
    dynamic value,
    Iterable<String> extraSensitive,
  ) {
    final raw = value?.toString() ?? '';
    final lower = key.toLowerCase();
    if (lower == 'host' || lower == 'hostname' || lower == 'alias' || lower == 'peer') {
      return _isLoopback(raw.trim()) ? raw.trim() : '<host>';
    }
    if (lower == 'target') {
      final match = RegExp(r'^(.+):(\d+)$').firstMatch(raw.trim());
      if (match != null) {
        final h = match.group(1)!;
        final p = match.group(2)!;
        return _isLoopback(h) ? '$h:$p' : '<host>:$p';
      }
      return _isLoopback(raw.trim()) ? raw.trim() : '<host>';
    }
    if (lower == 'resolved username' || lower == 'username' || lower == 'user') {
      final parenIdx = raw.indexOf('(');
      if (parenIdx > 0) {
        final suffix = sanitize(raw.substring(parenIdx), extraSensitive: extraSensitive);
        return '<user> $suffix';
      }
      return '<user>';
    }
    return sanitize(raw, extraSensitive: extraSensitive);
  }

  static void log(String message, {String level = 'INFO', String? category}) {
    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: level,
      message: sanitize(message),
      category: category,
    );
    _logs.add(entry);
    if (_logs.length > maxLogs) {
      _logs.removeAt(0);
    }
  }

  static void error(String message, {String? category, dynamic error, StackTrace? stack}) {
    final details = error != null ? ': $error' : '';
    log('$message$details', level: 'ERROR', category: category);
    if (stack != null) {
      final trimmed = stack.toString().trim();
      if (trimmed.isNotEmpty) {
        log(trimmed.split('\n').take(4).join('\n'), level: 'DEBUG', category: category);
      }
    }
  }

  static List<LogEntry> getRecentLogs([int count = 40]) {
    final start = (_logs.length - count).clamp(0, _logs.length);
    return _logs.sublist(start);
  }

  /// Clears in-memory logs (primarily for tests).
  static void clearLogs() => _logs.clear();

  /// Builds a comprehensive, copiable diagnostic Markdown report for any failure
  /// with sensitive and identifiable information stripped.
  static String generateReport({
    required String operation,
    required dynamic error,
    StackTrace? stackTrace,
    List<String>? directions,
    Map<String, dynamic>? contextData,
  }) {
    final extraSensitive = <String>[];
    if (contextData != null) {
      contextData.forEach((k, v) {
        final lower = k.toLowerCase();
        final raw = v?.toString().trim() ?? '';
        if (raw.isEmpty) return;
        if (lower == 'host' || lower == 'hostname' || lower == 'alias' || lower == 'peer') {
          extraSensitive.add(raw);
        } else if (lower == 'resolved username' || lower == 'username' || lower == 'user') {
          final beforeParen = raw.split('(').first.trim();
          if (beforeParen.isNotEmpty) extraSensitive.add(beforeParen);
        }
      });
    }

    String clean(String text) => sanitize(text, extraSensitive: extraSensitive);

    final sb = StringBuffer();
    final now = DateTime.now().toUtc().toIso8601String();

    sb.writeln('================================================================');
    sb.writeln('TERMAXAL DIAGNOSTIC REPORT (Redacted)');
    sb.writeln('Generated: $now');
    sb.writeln('================================================================\n');

    final appImage = Platform.environment['APPIMAGE'];
    sb.writeln('## OPERATION & ERROR SUMMARY');
    sb.writeln('- Operation:  ${clean(operation)}');
    sb.writeln('- Error:      ${clean(error.toString())}');
    sb.writeln('- Platform:   ${Platform.operatingSystem} (${Platform.operatingSystemVersion})');
    sb.writeln('- AppImage:   ${appImage != null ? clean(appImage) : 'Not AppImage (Standalone/Bundle)'}');
    sb.writeln('- Executable: ${clean(Platform.resolvedExecutable)}');

    if (contextData != null && contextData.isNotEmpty) {
      sb.writeln('\n## OPERATION CONTEXT');
      contextData.forEach((k, v) {
        sb.writeln('- $k: ${_sanitizeContextEntry(k, v, extraSensitive)}');
      });
    }

    sb.writeln('\n## ACTIONABLE TROUBLESHOOTING DIRECTIONS');
    if (directions != null && directions.isNotEmpty) {
      for (int i = 0; i < directions.length; i++) {
        sb.writeln('${i + 1}. ${clean(directions[i])}');
      }
    } else {
      final logPath = clean(TermaxalClient.defaultLogPath());
      sb.writeln('1. Verify your network connection and Tailscale Tailnet connectivity.');
      sb.writeln('2. Ensure the daemon process is running: `termaxal daemon status`');
      sb.writeln(
        Platform.isWindows
            ? '3. Review local daemon logs at $logPath.'
            : '3. Review local daemon logs at $logPath or in system journal.',
      );
      sb.writeln('4. If updating: verify the release host URL or authenticated `gh` credentials.');
    }

    final trimmedStack = stackTrace?.toString().trim() ?? '';
    if (trimmedStack.isNotEmpty) {
      sb.writeln('\n## STACK TRACE');
      sb.writeln('```');
      sb.writeln(clean(trimmedStack));
      sb.writeln('```');
    }

    sb.writeln('\n## RECENT APPLICATION LOGS');
    sb.writeln('```');
    final logs = getRecentLogs(25);
    if (logs.isEmpty) {
      sb.writeln('(No application logs recorded yet)');
    } else {
      for (final l in logs) {
        sb.writeln(clean(l.toString()));
      }
    }
    sb.writeln('```');

    sb.writeln('\n================================================================');
    sb.writeln('End of Report');
    sb.writeln('================================================================');

    return sb.toString();
  }
}

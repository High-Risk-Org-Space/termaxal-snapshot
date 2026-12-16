enum EntityType {
  port,
  url,
  ip,
  filePath,
}

class DetectedEntity {
  final EntityType type;
  final String value;
  final String displayLabel;
  final int? port;
  final String? url;
  final String? path;
  final DateTime timestamp;

  DetectedEntity({
    required this.type,
    required this.value,
    required this.displayLabel,
    this.port,
    this.url,
    this.path,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DetectedEntity &&
          runtimeType == other.runtimeType &&
          type == other.type &&
          value == other.value;

  @override
  int get hashCode => type.hashCode ^ value.hashCode;
}

class EntityDetector {
  static final RegExp _urlRegex = RegExp(
    r'https?://[a-zA-Z0-9_\-\.\:\@\~\%\+\#\?\&\=\/]+',
    caseSensitive: false,
  );

  static final RegExp _hostPortRegex = RegExp(
    r'\b(?:localhost|127\.0\.0\.1|0\.0\.0\.0):([0-9]{2,5})\b',
    caseSensitive: false,
  );

  static final RegExp _explicitPortRegex = RegExp(
    r'\b(?:port|listening on|listen|bound to)\s+[:=]?\s*([0-9]{2,5})\b',
    caseSensitive: false,
  );

  static final RegExp _ipRegex = RegExp(
    r'\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b',
  );

  static final RegExp _filePathRegex = RegExp(
    r'(?:~/|/)[a-zA-Z0-9_\.\-]+(?:/[a-zA-Z0-9_\.\-]+)+',
  );

  /// Scans [text] for actionable terminal entities.
  static List<DetectedEntity> scan(String text) {
    final List<DetectedEntity> entities = [];
    final Set<String> seen = {};

    // 1. Detect URLs
    for (final match in _urlRegex.allMatches(text)) {
      final val = match.group(0)!;
      if (seen.add('url:$val')) {
        // Also extract port if present in URL
        int? extractedPort;
        final uri = Uri.tryParse(val);
        if (uri != null && uri.hasPort) {
          extractedPort = uri.port;
        }

        entities.add(DetectedEntity(
          type: EntityType.url,
          value: val,
          displayLabel: val,
          url: val,
          port: extractedPort,
        ));
      }
    }

    // 2. Detect Host:Port combos
    for (final match in _hostPortRegex.allMatches(text)) {
      final raw = match.group(0)!;
      final portStr = match.group(1)!;
      final p = int.tryParse(portStr);
      if (p != null && p > 0 && p <= 65535) {
        if (seen.add('port:$p')) {
          entities.add(DetectedEntity(
            type: EntityType.port,
            value: raw,
            displayLabel: ':$p',
            port: p,
          ));
        }
      }
    }

    // 3. Detect Explicit Port phrases (e.g. "listening on 8188", "port 5432")
    for (final match in _explicitPortRegex.allMatches(text)) {
      final portStr = match.group(1)!;
      final p = int.tryParse(portStr);
      if (p != null && p > 0 && p <= 65535) {
        if (seen.add('port:$p')) {
          entities.add(DetectedEntity(
            type: EntityType.port,
            value: match.group(0)!,
            displayLabel: ':$p',
            port: p,
          ));
        }
      }
    }

    // 4. Detect IP addresses (excluding localhost and loopback)
    for (final match in _ipRegex.allMatches(text)) {
      final ip = match.group(0)!;
      if (ip == '127.0.0.1' || ip == '0.0.0.0') continue;
      // Basic IPv4 octet validation
      final parts = ip.split('.').map(int.tryParse).toList();
      if (parts.length == 4 && parts.every((n) => n != null && n >= 0 && n <= 255)) {
        if (seen.add('ip:$ip')) {
          entities.add(DetectedEntity(
            type: EntityType.ip,
            value: ip,
            displayLabel: ip,
          ));
        }
      }
    }

    // 5. Detect File paths
    for (final match in _filePathRegex.allMatches(text)) {
      final path = match.group(0)!;
      // Skip common false positives like URLs or CLI flags
      if (path.startsWith('//') || path.contains('..')) continue;
      if (seen.add('path:$path')) {
        final shortName = path.split('/').last;
        entities.add(DetectedEntity(
          type: EntityType.filePath,
          value: path,
          displayLabel: shortName.isNotEmpty ? shortName : path,
          path: path,
        ));
      }
    }

    return entities;
  }
}

/// Accumulator that holds the most recent unique entities detected in a session.
class SessionEntityTracker {
  final int maxEntries;
  final List<DetectedEntity> _entities = [];

  SessionEntityTracker({this.maxEntries = 25});

  List<DetectedEntity> get entities => List.unmodifiable(_entities);

  List<DetectedEntity> get ports =>
      _entities.where((e) => e.type == EntityType.port).toList();

  List<DetectedEntity> get urls =>
      _entities.where((e) => e.type == EntityType.url).toList();

  List<DetectedEntity> get files =>
      _entities.where((e) => e.type == EntityType.filePath).toList();

  void ingest(String text) {
    final scanned = EntityDetector.scan(text);
    for (final entity in scanned) {
      _entities.removeWhere((e) => e.type == entity.type && e.value == entity.value);
      _entities.insert(0, entity);
    }
    if (_entities.length > maxEntries) {
      _entities.removeRange(maxEntries, _entities.length);
    }
  }

  void clear() {
    _entities.clear();
  }
}

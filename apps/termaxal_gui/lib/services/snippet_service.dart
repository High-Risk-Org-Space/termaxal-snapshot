import 'dart:convert';
import 'dart:io';

class CommandSnippet {
  final String id;
  final String title;
  final String template;
  final String description;
  final String category;

  CommandSnippet({
    required this.id,
    required this.title,
    required this.template,
    required this.description,
    required this.category,
  });

  /// Extracts parameter names enclosed in `{{param}}`.
  List<String> get parameters {
    final regex = RegExp(r'\{\{\s*([a-zA-Z0-9_\-]+)\s*\}\}');
    final matches = regex.allMatches(template);
    final Set<String> params = {};
    for (final m in matches) {
      final name = m.group(1);
      if (name != null) params.add(name);
    }
    return params.toList();
  }

  /// Replaces parameter placeholders with user-supplied values.
  String interpolate(Map<String, String> values) {
    var result = template;
    for (final entry in values.entries) {
      result = result.replaceAll(RegExp(r'\{\{\s*' + RegExp.escape(entry.key) + r'\s*\}\}'), entry.value);
    }
    return result;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'template': template,
    'description': description,
    'category': category,
  };

  factory CommandSnippet.fromJson(Map<String, dynamic> json) => CommandSnippet(
    id: json['id'] as String? ?? '',
    title: json['title'] as String? ?? '',
    template: json['template'] as String? ?? '',
    description: json['description'] as String? ?? '',
    category: json['category'] as String? ?? 'General',
  );
}

class SnippetService {
  static final List<CommandSnippet> _defaultSnippets = [
    CommandSnippet(
      id: 'docker-ps',
      title: 'Docker Process List',
      template: 'docker ps --format "table {{.ID}}\\t{{.Names}}\\t{{.Status}}\\t{{.Ports}}"',
      description: 'Tabular listing of running Docker containers',
      category: 'Docker',
    ),
    CommandSnippet(
      id: 'docker-logs',
      title: 'Docker Logs Follow',
      template: 'docker compose logs -f {{service}}',
      description: 'Stream logs for a docker compose service',
      category: 'Docker',
    ),
    CommandSnippet(
      id: 'docker-sh',
      title: 'Docker Exec Shell',
      template: 'docker exec -it {{container}} /bin/sh',
      description: 'Attach interactive shell into container',
      category: 'Docker',
    ),
    CommandSnippet(
      id: 'sys-htop',
      title: 'htop Monitor',
      template: 'htop',
      description: 'Interactive system process viewer',
      category: 'System',
    ),
    CommandSnippet(
      id: 'sys-systemctl',
      title: 'Systemctl Status',
      template: 'systemctl status {{service}}',
      description: 'Query status of a systemd unit',
      category: 'System',
    ),
    CommandSnippet(
      id: 'sys-journal',
      title: 'Journalctl Service Logs',
      template: 'journalctl -u {{service}} -f -n 100',
      description: 'Follow last 100 log lines of systemd service',
      category: 'System',
    ),
    CommandSnippet(
      id: 'net-ss',
      title: 'Listening Ports (ss)',
      template: 'ss -tulpn',
      description: 'List all listening TCP/UDP sockets and processes',
      category: 'Network',
    ),
    CommandSnippet(
      id: 'net-curl',
      title: 'Inspect HTTP Response',
      template: 'curl -i {{url}}',
      description: 'Query HTTP headers and payload response',
      category: 'Network',
    ),
    CommandSnippet(
      id: 'file-tail',
      title: 'Follow File Tail',
      template: 'tail -n 100 -f {{file}}',
      description: 'Real-time output of file updates',
      category: 'Files',
    ),
    CommandSnippet(
      id: 'git-status',
      title: 'Git Status & Recent Commits',
      template: 'git status && git log -n 5 --oneline',
      description: 'Quick repository overview',
      category: 'Git',
    ),
  ];

  static List<CommandSnippet> loadAll() {
    final list = List<CommandSnippet>.from(_defaultSnippets);
    try {
      final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
      final file = File('$home/.config/termaxal/snippets.json');
      if (file.existsSync()) {
        final content = file.readAsStringSync();
        final raw = jsonDecode(content) as List<dynamic>;
        for (final item in raw) {
          list.add(CommandSnippet.fromJson(item as Map<String, dynamic>));
        }
      }
    } catch (_) {}
    return list;
  }

  static void saveCustom(CommandSnippet snippet) {
    try {
      final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
      final dir = Directory('$home/.config/termaxal');
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      final file = File('${dir.path}/snippets.json');
      List<dynamic> existing = [];
      if (file.existsSync()) {
        existing = jsonDecode(file.readAsStringSync()) as List<dynamic>;
      }
      existing.removeWhere((item) => item['id'] == snippet.id);
      existing.add(snippet.toJson());
      file.writeAsStringSync(jsonEncode(existing));
    } catch (_) {}
  }
}

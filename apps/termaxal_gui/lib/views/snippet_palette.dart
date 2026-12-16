import 'package:flutter/material.dart';
import '../services/snippet_service.dart';
import '../theme/tokens.dart';

class SnippetPaletteModal extends StatefulWidget {
  final void Function(String command) onExecute;

  const SnippetPaletteModal({
    super.key,
    required this.onExecute,
  });

  static Future<void> show(BuildContext context, void Function(String command) onExecute) {
    return showModalBottomSheet(
      context: context,
      backgroundColor: TermaxalColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SnippetPaletteModal(onExecute: onExecute),
    );
  }

  @override
  State<SnippetPaletteModal> createState() => _SnippetPaletteModalState();
}

class _SnippetPaletteModalState extends State<SnippetPaletteModal> {
  List<CommandSnippet> _allSnippets = [];
  String _search = '';
  String _selectedCategory = 'All';

  @override
  void initState() {
    super.initState();
    _loadSnippets();
  }

  void _loadSnippets() {
    setState(() {
      _allSnippets = SnippetService.loadAll();
    });
  }

  List<String> get _categories {
    final set = {'All'};
    for (final s in _allSnippets) {
      set.add(s.category);
    }
    return set.toList();
  }

  List<CommandSnippet> get _filteredSnippets {
    return _allSnippets.where((s) {
      final matchesCategory = _selectedCategory == 'All' || s.category == _selectedCategory;
      final matchesSearch = _search.isEmpty ||
          s.title.toLowerCase().contains(_search.toLowerCase()) ||
          s.template.toLowerCase().contains(_search.toLowerCase()) ||
          s.description.toLowerCase().contains(_search.toLowerCase());
      return matchesCategory && matchesSearch;
    }).toList();
  }

  void _handleSnippetTap(CommandSnippet snippet) {
    final params = snippet.parameters;
    if (params.isEmpty) {
      Navigator.pop(context);
      widget.onExecute(snippet.template);
      return;
    }

    // Snippet has parameters like {{service}}, prompt the user
    _promptParameters(snippet, params);
  }

  void _promptParameters(CommandSnippet snippet, List<String> params) {
    final controllers = <String, TextEditingController>{};
    for (final p in params) {
      controllers[p] = TextEditingController();
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: Text('Run: ${snippet.title}'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                snippet.template,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: Colors.cyanAccent,
                ),
              ),
              const SizedBox(height: 16),
              ...params.map((p) => Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: TextField(
                      controller: controllers[p],
                      decoration: InputDecoration(
                        labelText: p.toUpperCase(),
                        hintText: 'Enter value for {{$p}}',
                      ),
                      autofocus: p == params.first,
                    ),
                  )),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.play_arrow, size: 16),
            label: const Text('Dispatch to Terminal'),
            onPressed: () {
              final values = <String, String>{};
              for (final entry in controllers.entries) {
                values[entry.key] = entry.value.text.trim();
              }
              final interpolated = snippet.interpolate(values);
              Navigator.pop(ctx); // Close dialog
              Navigator.pop(context); // Close bottom sheet
              widget.onExecute(interpolated);
            },
          ),
        ],
      ),
    );
  }

  void _showAddCustomDialog() {
    final titleCtrl = TextEditingController();
    final templateCtrl = TextEditingController();
    final descCtrl = TextEditingController();

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TermaxalColors.dialog,
        title: const Text('Add Custom Parameterized Snippet'),
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleCtrl,
                decoration: const InputDecoration(
                  labelText: 'Snippet Title',
                  hintText: 'e.g. Restart Docker App',
                ),
                autofocus: true,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: templateCtrl,
                decoration: const InputDecoration(
                  labelText: 'Command Template',
                  hintText: 'e.g. docker restart {{container_name}}',
                  helperText: 'Use {{variable}} for parameters prompted at runtime',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: descCtrl,
                decoration: const InputDecoration(
                  labelText: 'Description (Optional)',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final title = titleCtrl.text.trim();
              final template = templateCtrl.text.trim();
              if (title.isEmpty || template.isEmpty) return;
              final snippet = CommandSnippet(
                id: 'custom-${DateTime.now().millisecondsSinceEpoch}',
                title: title,
                template: template,
                description: descCtrl.text.trim(),
                category: 'Custom',
              );
              SnippetService.saveCustom(snippet);
              Navigator.pop(ctx);
              _loadSnippets();
            },
            child: const Text('Save Snippet'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: MediaQuery.of(context).size.height * 0.75,
      child: Column(
        children: [
          // Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: Colors.white10)),
            ),
            child: Row(
              children: [
                const Icon(Icons.code, color: Colors.cyanAccent),
                const SizedBox(width: 8),
                const Text(
                  'Parameterized Snippets & Commands',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                OutlinedButton.icon(
                  icon: const Icon(Icons.add, size: 14),
                  label: const Text('Add Custom', style: TextStyle(fontSize: 12)),
                  onPressed: _showAddCustomDialog,
                ),
              ],
            ),
          ),
          // Search & Category Filters
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    decoration: InputDecoration(
                      hintText: 'Search command snippets...',
                      prefixIcon: const Icon(Icons.search, size: 18),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    onChanged: (val) => setState(() => _search = val),
                  ),
                ),
              ],
            ),
          ),
          // Category chips
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: _categories.map((cat) {
                final isSelected = cat == _selectedCategory;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: FilterChip(
                    label: Text(cat, style: const TextStyle(fontSize: 12)),
                    selected: isSelected,
                    onSelected: (_) => setState(() => _selectedCategory = cat),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 8),
          // Snippets List
          Expanded(
            child: _filteredSnippets.isEmpty
                ? const Center(
                    child: Text('No snippets found', style: TextStyle(color: Colors.white38)),
                  )
                : ListView.builder(
                    itemCount: _filteredSnippets.length,
                    itemBuilder: (ctx, i) {
                      final s = _filteredSnippets[i];
                      final hasParams = s.parameters.isNotEmpty;
                      return ListTile(
                        leading: Container(
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: Colors.cyanAccent.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Icon(
                            hasParams ? Icons.tune : Icons.terminal,
                            color: Colors.cyanAccent,
                            size: 18,
                          ),
                        ),
                        title: Row(
                          children: [
                            Text(s.title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                            const SizedBox(width: 8),
                            if (hasParams)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                decoration: BoxDecoration(
                                  color: Colors.amberAccent.withValues(alpha: 0.15),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  '${s.parameters.length} param(s)',
                                  style: const TextStyle(fontSize: 10, color: Colors.amberAccent),
                                ),
                              ),
                          ],
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              s.template,
                              style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (s.description.isNotEmpty)
                              Text(s.description, style: const TextStyle(fontSize: 10, color: Colors.white38)),
                          ],
                        ),
                        trailing: const Icon(Icons.arrow_forward_ios, size: 12, color: Colors.white24),
                        onTap: () => _handleSnippetTap(s),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

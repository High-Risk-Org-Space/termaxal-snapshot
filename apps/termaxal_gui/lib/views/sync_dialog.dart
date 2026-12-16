import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../services/file_transfer.dart';
import '../services/folder_sync.dart';
import '../services/ipc_client.dart';
import '../services/transfers.dart';
import '../theme/tokens.dart';
import 'transfer_panel.dart';

const _signature = TermaxalColors.signature;

/// Sync a folder on this machine with one on [host]: saved pairs (run now, keep
/// syncing, remove) and a form for a new pair with a preview of what would change.
class SyncDialog extends StatefulWidget {
  const SyncDialog({super.key, required this.client, required this.host, required this.remotePath});

  final TermaxalClient client;
  final String host;
  final String remotePath;

  static Future<void> show(BuildContext context, TermaxalClient client, String host, String remotePath) {
    SyncPairs.instance.start(client);
    return showDialog(
      context: context,
      builder: (_) => SyncDialog(client: client, host: host, remotePath: remotePath),
    );
  }

  @override
  State<SyncDialog> createState() => _SyncDialogState();
}

class _SyncDialogState extends State<SyncDialog> {
  late final TextEditingController _local = TextEditingController();
  late final TextEditingController _remote = TextEditingController(text: widget.remotePath);
  SyncDirection _direction = SyncDirection.upload;
  bool _deleteExtras = false;
  bool _watch = false;
  bool _busy = false;
  SyncPlan? _plan;
  String? _error;

  HostFiles get _fs => HostFiles(widget.client, widget.host);

  @override
  void dispose() {
    _local.dispose();
    _remote.dispose();
    super.dispose();
  }

  SyncPair _pair() => SyncPair(
        host: widget.host,
        localPath: _local.text.trim(),
        remotePath: _remote.text.trim(),
        direction: _direction,
        deleteExtras: _direction != SyncDirection.twoWay && _deleteExtras,
        watch: _watch,
      );

  bool get _valid => _local.text.trim().isNotEmpty && _remote.text.trim().isNotEmpty;

  Future<void> _pickLocal() async {
    final dir = await getDirectoryPath(confirmButtonText: 'Use this folder');
    if (dir != null) setState(() => _local.text = dir);
  }

  Future<void> _preview() async {
    if (!_valid) return;
    setState(() {
      _busy = true;
      _error = null;
      _plan = null;
    });
    try {
      final p = _pair();
      final scan = await scanSync(_fs, p.localPath, p.remotePath, direction: p.direction);
      final plan = planSync(
          local: scan.local,
          remote: scan.remote,
          direction: p.direction,
          deleteExtras: p.deleteExtras,
          skippedLinks: scan.links);
      if (mounted) setState(() => _plan = plan);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _run(SyncPlan plan) {
    final p = _pair();
    TransferQueue.shared.add('Sync ${HostFiles.basename(p.localPath)} ↔ ${p.host}:${p.remotePath}',
        (job) => runSync(job, _fs, p.localPath, p.remotePath, plan));
    Navigator.pop(context);
  }

  Future<void> _save() async {
    if (!_valid) return;
    await SyncPairs.instance.save(_pair());
    if (mounted) setState(() {});
  }

  void _edit(SyncPair p) => setState(() {
        _local.text = p.localPath;
        _remote.text = p.remotePath;
        _direction = p.direction;
        _deleteExtras = p.deleteExtras;
        _watch = p.watch;
        _plan = null;
      });

  @override
  Widget build(BuildContext context) {
    final fs = minFont(context);
    final saved = SyncPairs.instance.forHost(widget.host);
    final text = TextStyle(fontSize: fs);
    final dim = TextStyle(fontSize: fs, color: Colors.white54);
    return AlertDialog(
      backgroundColor: TermaxalColors.dialog,
      title: Row(children: [
        const Icon(Icons.sync, color: _signature),
        const SizedBox(width: 8),
        Expanded(child: Text('Sync folders with ${widget.host}', overflow: TextOverflow.ellipsis)),
      ]),
      content: SizedBox(
        width: 620,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (saved.isNotEmpty) ...[
                Text('Saved', style: text.copyWith(color: _signature, fontWeight: FontWeight.bold)),
                for (final p in saved)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: Icon(
                      switch (p.direction) {
                        SyncDirection.upload => Icons.upload,
                        SyncDirection.download => Icons.download,
                        SyncDirection.twoWay => Icons.sync_alt,
                      },
                      color: _signature,
                    ),
                    title: Text('${p.localPath}  ↔  ${p.remotePath}', style: text, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                      [
                        _directionLabel(p.direction),
                        if (p.deleteExtras) 'deletes extras',
                        if (p.watch) 'keeps syncing',
                        if (p.lastResult != null) 'last: ${p.lastResult}',
                      ].join(' · '),
                      style: dim,
                    ),
                    onTap: () => _edit(p),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      IconButton(
                        icon: const Icon(Icons.play_arrow),
                        tooltip: p.deleteExtras ? 'Preview, then sync' : 'Sync now',
                        onPressed: () {
                          if (p.deleteExtras) {
                            // Deletions are only made after looking at the preview.
                            _edit(p);
                            _preview();
                            return;
                          }
                          SyncPairs.instance.runNow(p);
                          Navigator.pop(context);
                        },
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                        tooltip: 'Forget this pair (no files are touched)',
                        onPressed: () async {
                          await SyncPairs.instance.remove(p);
                          setState(() {});
                        },
                      ),
                    ]),
                  ),
                const Divider(color: Colors.white12),
              ],
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _local,
                    style: text,
                    decoration: const InputDecoration(labelText: 'Folder on this computer', isDense: true),
                    onChanged: (_) => setState(() => _plan = null),
                  ),
                ),
                if (Platform.isLinux || Platform.isMacOS || Platform.isWindows)
                  IconButton(icon: const Icon(Icons.folder_open), tooltip: 'Choose…', onPressed: _pickLocal),
              ]),
              const SizedBox(height: 8),
              TextField(
                controller: _remote,
                style: text,
                decoration: InputDecoration(labelText: 'Folder on ${widget.host}', isDense: true),
                onChanged: (_) => setState(() => _plan = null),
              ),
              const SizedBox(height: 12),
              SegmentedButton<SyncDirection>(
                segments: const [
                  ButtonSegment(value: SyncDirection.upload, icon: Icon(Icons.upload), label: Text('Upload')),
                  ButtonSegment(value: SyncDirection.download, icon: Icon(Icons.download), label: Text('Download')),
                  ButtonSegment(value: SyncDirection.twoWay, icon: Icon(Icons.sync_alt), label: Text('Both ways')),
                ],
                selected: {_direction},
                onSelectionChanged: (s) => setState(() {
                  _direction = s.first;
                  _plan = null;
                }),
              ),
              const SizedBox(height: 6),
              Text(_directionHelp(_direction), style: dim),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: _direction != SyncDirection.twoWay && _deleteExtras,
                onChanged: _direction == SyncDirection.twoWay
                    ? null
                    : (v) => setState(() {
                          _deleteExtras = v ?? false;
                          _plan = null;
                        }),
                title: Text(
                  _direction == SyncDirection.download
                      ? 'Delete files on this computer that are not on the host'
                      : 'Delete files on the host that are not on this computer',
                  style: text,
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: _watch,
                onChanged: (v) => setState(() => _watch = v ?? false),
                title: Text(
                    'Keep syncing while Termaxal runs (after local changes, and every 30 s; '
                    'background runs copy but never delete)',
                    style: text),
              ),
              if (_busy) const LinearProgressIndicator(color: _signature),
              if (_error != null) SelectableText(_error!, style: text.copyWith(color: Colors.redAccent)),
              if (_plan != null) _PlanSummary(plan: _plan!),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        TextButton(onPressed: _valid ? _save : null, child: const Text('Save pair')),
        OutlinedButton(onPressed: _valid && !_busy ? _preview : null, child: const Text('Preview')),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: _signature, foregroundColor: Colors.black87),
          onPressed: _plan != null && !_plan!.isEmpty ? () => _run(_plan!) : null,
          child: const Text('Sync now'),
        ),
      ],
    );
  }
}

String _directionLabel(SyncDirection d) => switch (d) {
      SyncDirection.upload => 'upload',
      SyncDirection.download => 'download',
      SyncDirection.twoWay => 'both ways',
    };

String _directionHelp(SyncDirection d) => switch (d) {
      SyncDirection.upload => 'Copies new and changed files from this computer to the host.',
      SyncDirection.download => 'Copies new and changed files from the host to this computer.',
      SyncDirection.twoWay =>
        'Copies what is missing on either side; where both changed, the newer file wins. Never deletes.',
    };

class _PlanSummary extends StatelessWidget {
  const _PlanSummary({required this.plan});
  final SyncPlan plan;

  @override
  Widget build(BuildContext context) {
    final fs = minFont(context);
    if (plan.isEmpty && plan.conflicts.isEmpty && !plan.deletionsRefused) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text('Already in sync.', style: TextStyle(fontSize: fs, color: Colors.greenAccent)),
      );
    }
    final lines = <String>[
      if (plan.count(SyncActionKind.upload) > 0) '${plan.count(SyncActionKind.upload)} to upload',
      if (plan.count(SyncActionKind.download) > 0) '${plan.count(SyncActionKind.download)} to download',
      if (plan.count(SyncActionKind.mkdirRemote) + plan.count(SyncActionKind.mkdirLocal) > 0)
        '${plan.count(SyncActionKind.mkdirRemote) + plan.count(SyncActionKind.mkdirLocal)} folders to create',
      if (plan.count(SyncActionKind.deleteRemote) > 0) '${plan.count(SyncActionKind.deleteRemote)} to delete on the host',
      if (plan.count(SyncActionKind.deleteLocal) > 0)
        '${plan.count(SyncActionKind.deleteLocal)} to delete on this computer',
      if (plan.bytes > 0) formatSize(plan.bytes),
      if (plan.conflicts.isNotEmpty) '${plan.conflicts.length} conflicts left alone',
      if (plan.skippedLinks > 0) '${plan.skippedLinks} symlinks skipped',
    ];
    final refused = plan.deletionsRefused
        ? 'The source folder is empty, so nothing will be deleted (check the path).'
        : null;
    final preview = [
      ...plan.actions.take(200).map((a) => '${_verb(a.kind)}  ${a.path}'),
      if (plan.actions.length > 200) '… ${plan.actions.length - 200} more',
      ...plan.conflicts.take(50).map((c) => 'conflict  $c'),
    ].join('\n');
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(lines.join(' · '), style: TextStyle(fontSize: fs, color: _signature)),
          if (refused != null) Text(refused, style: TextStyle(fontSize: fs, color: Colors.orangeAccent)),
          const SizedBox(height: 4),
          Container(
            constraints: const BoxConstraints(maxHeight: 180),
            width: double.infinity,
            padding: const EdgeInsets.all(TermaxalSpacing.sm),
            color: TermaxalColors.canvas,
            child: SingleChildScrollView(
              child: SelectableText(preview, style: TextStyle(fontFamily: 'monospace', fontSize: fs)),
            ),
          ),
        ],
      ),
    );
  }

  static String _verb(SyncActionKind k) => switch (k) {
        SyncActionKind.upload => '↑',
        SyncActionKind.download => '↓',
        SyncActionKind.mkdirRemote || SyncActionKind.mkdirLocal => '+',
        SyncActionKind.deleteRemote || SyncActionKind.deleteLocal => '✕',
      };
}

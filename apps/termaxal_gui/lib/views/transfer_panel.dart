import 'package:flutter/material.dart';

import '../services/transfers.dart';
import '../theme/tokens.dart';

const _signature = TermaxalColors.signature;

/// Minimum text size: 14 on desktop-sized windows, 12 below 1024 px.
double minFont(BuildContext context) => TermaxalTypography.minFont(context);

/// The shared transfer queue: running and recent jobs with progress, cancel and
/// errors. Hidden while the queue is empty.
class TransferPanel extends StatefulWidget {
  const TransferPanel({super.key, this.queue, this.maxHeight = 220});

  final TransferQueue? queue;
  final double maxHeight;

  @override
  State<TransferPanel> createState() => _TransferPanelState();
}

class _TransferPanelState extends State<TransferPanel> {
  bool _collapsed = false;

  TransferQueue get _queue => widget.queue ?? TransferQueue.shared;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _queue,
      builder: (context, _) {
        final jobs = _queue.jobs.reversed.toList();
        if (jobs.isEmpty) return const SizedBox.shrink();
        final active = jobs.where((j) => !j.finished).length;
        final fs = minFont(context);
        return Container(
          decoration: const BoxDecoration(
            color: Color(0xFF151A24),
            border: Border(top: BorderSide(color: Colors.white12)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              InkWell(
                onTap: () => setState(() => _collapsed = !_collapsed),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Row(
                    children: [
                      Icon(_collapsed ? Icons.expand_less : Icons.expand_more, size: 18, color: Colors.white54),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          active > 0 ? 'Transfers · $active active' : 'Transfers',
                          style: TextStyle(fontSize: fs, color: _signature),
                        ),
                      ),
                      if (jobs.any((j) => j.finished))
                        TextButton(
                          onPressed: _queue.clearFinished,
                          child: Text('Clear finished', style: TextStyle(fontSize: fs)),
                        ),
                    ],
                  ),
                ),
              ),
              if (!_collapsed)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: widget.maxHeight),
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.only(bottom: 4),
                    children: [for (final j in jobs) _JobRow(job: j, queue: _queue)],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _JobRow extends StatelessWidget {
  const _JobRow({required this.job, required this.queue});

  final TransferJob job;
  final TransferQueue queue;

  @override
  Widget build(BuildContext context) {
    final fs = minFont(context);
    final (IconData icon, Color color) = switch (job.state) {
      JobState.queued => (Icons.schedule, Colors.white38),
      JobState.running => (Icons.sync, _signature),
      JobState.done => (Icons.check_circle_outline, Colors.greenAccent),
      JobState.failed => (Icons.error_outline, Colors.redAccent),
      JobState.cancelled => (Icons.cancel_outlined, Colors.white38),
    };
    String detail;
    switch (job.state) {
      case JobState.running:
        final parts = <String>[
          if (job.current != null) job.current!,
          if (job.filesTotal > 0) '${job.filesDone}/${job.filesTotal} files',
          if (job.bytesTotal > 0) '${formatSize(job.bytesDone)} of ${formatSize(job.bytesTotal)}',
        ];
        detail = parts.join(' · ');
      case JobState.done:
        detail = job.result ?? 'Done';
      case JobState.failed:
        detail = '${job.error}';
      case JobState.cancelled:
        detail = 'Cancelled';
      case JobState.queued:
        detail = 'Waiting';
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 2), child: Icon(icon, size: 16, color: color)),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(job.title, style: TextStyle(fontSize: fs, color: Colors.white), overflow: TextOverflow.ellipsis),
                if (job.state == JobState.running) ...[
                  const SizedBox(height: 3),
                  LinearProgressIndicator(value: job.fraction, minHeight: 3, color: _signature),
                ],
                const SizedBox(height: 2),
                job.state == JobState.failed
                    ? SelectableText(detail, style: TextStyle(fontSize: fs, color: Colors.redAccent.shade100))
                    : Text(detail,
                        style: TextStyle(fontSize: fs, color: Colors.white54),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          if (!job.finished)
            IconButton(
              icon: const Icon(Icons.close, size: 16),
              tooltip: 'Cancel',
              visualDensity: VisualDensity.compact,
              onPressed: () => queue.cancel(job),
            ),
        ],
      ),
    );
  }
}

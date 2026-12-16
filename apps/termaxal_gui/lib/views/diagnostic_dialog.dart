// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/diagnostic_reporter.dart';
import '../services/ipc_client.dart';
import '../theme/tokens.dart';
import 'save_report.dart';

class DiagnosticDialog extends StatelessWidget {
  final String operation;
  final dynamic error;
  final StackTrace? stackTrace;
  final String? advice;
  final List<String>? directions;
  final Map<String, dynamic>? contextData;
  /// Optional one-click remedy (e.g. retry with the username the probe proved works).
  final String? retryLabel;
  final VoidCallback? onRetry;

  const DiagnosticDialog({
    super.key,
    required this.operation,
    required this.error,
    this.stackTrace,
    this.advice,
    this.directions,
    this.contextData,
    this.retryLabel,
    this.onRetry,
  });

  static const Color signatureColor = TermaxalColors.signature;

  static Future<void> show(
    BuildContext context, {
    required String operation,
    required dynamic error,
    StackTrace? stackTrace,
    String? advice,
    List<String>? directions,
    Map<String, dynamic>? contextData,
    String? retryLabel,
    VoidCallback? onRetry,
  }) {
    // Record into global diagnostic reporter
    DiagnosticReporter.error(
      'Operation failed: $operation',
      error: error,
      stack: stackTrace,
    );

    return showDialog(
      context: context,
      builder: (ctx) => DiagnosticDialog(
        operation: operation,
        error: error,
        stackTrace: stackTrace,
        advice: advice,
        directions: directions,
        contextData: contextData,
        retryLabel: retryLabel,
        onRetry: onRetry,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final logPath = TermaxalClient.defaultLogPath();
    final resolvedDirections = (directions != null && directions!.isNotEmpty)
        ? directions!
        : [
            'Verify your network connection and Tailscale connectivity.',
            'Ensure the daemon is running: start with `termaxal daemon start`.',
            Platform.isWindows
                ? 'Check daemon logs at `$logPath`.'
                : 'Check daemon logs at `$logPath` or system journal.',
          ];
    final resolvedAdvice = (advice?.trim().isNotEmpty == true)
        ? advice!.trim()
        : (contextData?['Recommended action']?.toString().trim().isNotEmpty == true
            ? contextData!['Recommended action'].toString().trim()
            : null);

    final report = DiagnosticReporter.generateReport(
      operation: operation,
      error: error,
      stackTrace: stackTrace,
      directions: resolvedDirections,
      contextData: contextData,
    );

    return AlertDialog(
      backgroundColor: TermaxalColors.surfaceBar,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TermaxalRadius.lg),
        side: BorderSide(color: Colors.redAccent.withValues(alpha: 0.4)),
      ),
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: Colors.redAccent.withValues(alpha: 0.15),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.error_outline, color: Colors.redAccent, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Operation Failed',
                  style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                ),
                Text(
                  operation,
                  style: const TextStyle(color: signatureColor, fontSize: 13, fontFamily: 'monospace'),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 620,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Error text banner (tap to copy)
              InkWell(
                borderRadius: BorderRadius.circular(TermaxalRadius.sm),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: error.toString()));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Error message copied to clipboard.'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                },
                child: Container(
                  width: double.infinity,
                  padding: TermaxalSpacing.cardPadding,
                  decoration: BoxDecoration(
                    color: Colors.red.withValues(alpha: 0.08),
                    border: Border.all(color: Colors.redAccent.withValues(alpha: 0.3)),
                    borderRadius: BorderRadius.circular(TermaxalRadius.sm),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          error.toString(),
                          style: const TextStyle(
                            color: TermaxalColors.errorSoft,
                            fontFamily: 'monospace',
                            fontSize: 12,
                          ),
                        ),
                      ),
                      const SizedBox(width: TermaxalSpacing.md),
                      const Icon(Icons.copy, size: 15, color: TermaxalColors.errorSoft),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: TermaxalSpacing.xl),

              if (resolvedAdvice != null) ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.amberAccent.withValues(alpha: 0.08),
                    border: Border.all(color: Colors.amberAccent.withValues(alpha: 0.35)),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.lightbulb_outline, size: 16, color: Colors.amberAccent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: SelectableText(
                          resolvedAdvice,
                          style: const TextStyle(color: Color(0xFFFFE082), fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],

              // Actionable Directions Card
              const Text(
                'Troubleshooting Directions & Next Steps:',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: TermaxalSpacing.md),
              Container(
                width: double.infinity,
                padding: TermaxalSpacing.cardPadding,
                decoration: BoxDecoration(
                  color: TermaxalColors.canvas,
                  border: Border.all(color: TermaxalColors.border),
                  borderRadius: BorderRadius.circular(TermaxalRadius.sm),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (int i = 0; i < resolvedDirections.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6.0),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${i + 1}. ',
                              style: const TextStyle(
                                color: signatureColor,
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                              ),
                            ),
                            Expanded(
                              child: SelectableText(
                                resolvedDirections[i],
                                style: const TextStyle(color: Color(0xFFC9D1D9), fontSize: 12),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),

              const SizedBox(height: 16),

              // Technical Log Preview (Terminal style)
              const Text(
                'Diagnostic Log & System Trace (Copiable):',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Container(
                height: 150,
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.black,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: const Color(0xFF21262D)),
                ),
                child: SelectableText(
                  report,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: Color(0xFF8B949E),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        if (onRetry != null)
          FilledButton.icon(
            icon: const Icon(Icons.replay, size: 16),
            label: Text(retryLabel ?? 'Retry', style: const TextStyle(fontSize: 12)),
            onPressed: () {
              Navigator.pop(context);
              onRetry!();
            },
          ),
        OutlinedButton.icon(
          icon: const Icon(Icons.copy, size: 16, color: signatureColor),
          label: const Text('Copy Directions', style: TextStyle(color: signatureColor, fontSize: 12)),
          onPressed: () {
            final text = resolvedDirections
                .asMap()
                .entries
                .map((e) => '${e.key + 1}. ${DiagnosticReporter.sanitize(e.value)}')
                .join('\n');
            Clipboard.setData(ClipboardData(text: text));
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Directions copied to clipboard!'),
                duration: Duration(seconds: 2),
              ),
            );
          },
        ),
        OutlinedButton.icon(
          icon: const Icon(Icons.content_copy, size: 16, color: signatureColor),
          label: const Text('Copy Full Report', style: TextStyle(color: signatureColor, fontSize: 12)),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: report));
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Full diagnostic report copied to clipboard! Ready to paste.'),
                duration: Duration(seconds: 2),
              ),
            );
          },
        ),
        FilledButton.icon(
          icon: const Icon(Icons.save_alt, size: 16, color: Colors.black87),
          label: const Text('Save Report to File…', style: TextStyle(color: Colors.black87, fontWeight: FontWeight.bold, fontSize: 12)),
          style: FilledButton.styleFrom(
            backgroundColor: signatureColor,
          ),
          onPressed: () => saveReportToFile(context, reportFileName('diagnostic'), report),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Dismiss', style: TextStyle(color: Colors.white70)),
        ),
      ],
    );
  }
}

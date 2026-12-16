// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'package:flutter/material.dart';

import '../services/connectivity_service.dart';

/// Visual styling for a [LatencyQuality] tier so status is never conveyed by
/// colour alone (accessibility).
class LatencyStatusVisual {
  const LatencyStatusVisual({
    required this.color,
    required this.icon,
    required this.label,
  });

  final Color color;
  final IconData icon;
  final String label;
}

LatencyStatusVisual latencyStatusVisual(LatencyQuality quality) {
  switch (quality) {
    case LatencyQuality.optimal:
      return const LatencyStatusVisual(
        color: Colors.greenAccent,
        icon: Icons.check_circle_outline,
        label: 'Optimal',
      );
    case LatencyQuality.good:
      return const LatencyStatusVisual(
        color: Colors.cyanAccent,
        icon: Icons.network_check,
        label: 'Good',
      );
    case LatencyQuality.high:
      return const LatencyStatusVisual(
        color: Colors.amberAccent,
        icon: Icons.warning_amber_rounded,
        label: 'High',
      );
    case LatencyQuality.critical:
      return const LatencyStatusVisual(
        color: Colors.redAccent,
        icon: Icons.error_outline,
        label: 'Critical',
      );
    case LatencyQuality.unknown:
      return const LatencyStatusVisual(
        color: Colors.blueGrey,
        icon: Icons.help_outline,
        label: 'Idle',
      );
  }
}

/// Compact pill displaying latency and quality via both a distinct icon and
/// text label so status is not colour-only.
class LatencyStatusPill extends StatelessWidget {
  const LatencyStatusPill({
    super.key,
    required this.latencyMs,
    required this.quality,
    required this.fontSize,
    this.idleLabel = 'Idle',
    this.showPredictiveBolt = false,
    this.margin,
    this.padding = const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
    this.borderRadius = 10,
  });

  final int? latencyMs;
  final LatencyQuality quality;
  final double fontSize;
  final String idleLabel;
  final bool showPredictiveBolt;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry padding;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final visual = latencyStatusVisual(quality);
    final text = latencyMs != null ? '${latencyMs}ms' : idleLabel;
    return Semantics(
      label: latencyMs != null
          ? 'Latency ${latencyMs}ms (${visual.label})'
          : 'Latency $idleLabel',
      excludeSemantics: true,
      child: Container(
        margin: margin,
        padding: padding,
        decoration: BoxDecoration(
          color: visual.color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(borderRadius),
          border: Border.all(color: visual.color.withValues(alpha: 0.25)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(visual.icon, size: 12, color: visual.color),
            const SizedBox(width: 4),
            Text(
              text,
              style: TextStyle(
                fontSize: fontSize,
                fontWeight: FontWeight.bold,
                color: visual.color,
              ),
            ),
            if (showPredictiveBolt && (latencyMs ?? 0) >= 80) ...[
              const SizedBox(width: 4),
              const Text('⚡', style: TextStyle(fontSize: 12)),
            ],
          ],
        ),
      ),
    );
  }
}

/// Small alert badge with a '!' glyph so update availability isn't a bare
/// coloured dot.
class UpdateAlertBadge extends StatelessWidget {
  const UpdateAlertBadge({super.key});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Update available',
      excludeSemantics: true,
      child: Container(
        width: 14,
        height: 14,
        alignment: Alignment.center,
        decoration: const BoxDecoration(
          color: Colors.amberAccent,
          shape: BoxShape.circle,
        ),
        child: const Text(
          '!',
          style: TextStyle(
            color: Colors.black87,
            fontSize: 10,
            fontWeight: FontWeight.bold,
            height: 1.0,
          ),
        ),
      ),
    );
  }
}

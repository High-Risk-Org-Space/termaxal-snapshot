// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import '../models/models.dart';

/// Central cache for diagnostic, discovery, and network scan results.
/// Results are persistently kept in memory across navigation and tab switches
/// until a new probe is explicitly triggered by the user or a background change occurs.
class ResultsCacheService {
  static ProbeScanResult? _cachedProbeResult;
  static DesktopScanReport? _cachedDesktopScan;
  static DateTime? _lastProbeTime;
  static DateTime? _lastDesktopScanTime;

  static ProbeScanResult? get probeResult => _cachedProbeResult;
  static DesktopScanReport? get desktopScan => _cachedDesktopScan;
  static DateTime? get lastProbeTime => _lastProbeTime;
  static DateTime? get lastDesktopScanTime => _lastDesktopScanTime;

  static void setProbeResult(ProbeScanResult result) {
    _cachedProbeResult = result;
    _lastProbeTime = DateTime.now();
  }

  static void setDesktopScan(DesktopScanReport report) {
    _cachedDesktopScan = report;
    _lastDesktopScanTime = DateTime.now();
  }

  static void clearProbeResult() {
    _cachedProbeResult = null;
    _lastProbeTime = null;
  }

  static void clearDesktopScan() {
    _cachedDesktopScan = null;
    _lastDesktopScanTime = null;
  }
}

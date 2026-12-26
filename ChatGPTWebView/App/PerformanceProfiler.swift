import Foundation
import SwiftUI
import UIKit
import QuartzCore
import WebKit

// Bounded aggregate statistics, no per-event allocations or message/file content.
final class PerformanceCounters: @unchecked Sendable {
    static let shared = PerformanceCounters()
    struct Metric {
        var count = 0
        var sum = 0.0
        var max = 0.0
        var last = 0.0
        var failures = 0
        var bytes: Int64 = 0
        var slow = 0
        var buckets = [Int](repeating: 0, count: 12)
        static let limits: [Double] = [1, 2, 4, 8, 16.7, 33.4, 50, 100, 250, 1000, 5000]
        mutating func add(_ ms: Double, failed: Bool, bytes: Int64, slow: Bool) {
            count += 1; sum += ms; max = Swift.max(max, ms); last = ms
            if failed { failures += 1 }
            if slow { self.slow += 1 }
            self.bytes += bytes
            buckets[Self.limits.firstIndex(where: { ms <= $0 }) ?? Self.limits.count] += 1
        }
        var report: [String: Any] {
            var result: [String: Any] = ["count": count, "total_ms": sum, "mean_ms": count > 0 ? sum / Double(count) : 0,
                "max_ms": max, "last_ms": last, "failures": failures, "slow_count": slow, "bytes": bytes,
                "histogram_ms_upper_bounds": Self.limits, "histogram_counts_including_overflow": buckets]
            if bytes > 0 && sum > 0 { result["bytes_per_second_during_measured_work"] = Double(bytes) * 1000 / sum }
            return result
        }
    }
    private let lock = NSLock()
    private var metrics: [String: Metric] = [:]
    private var collecting = false
    private var domCount = 0
    private var domTotalMs = 0.0
    private var domMaxMs = 0.0

    func setEnabled(_ enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        collecting = enabled
    }
    func reset() {
        lock.lock(); defer { lock.unlock() }
        metrics.removeAll(keepingCapacity: true)
        domCount = 0; domTotalMs = 0; domMaxMs = 0
    }
    func record(_ name: String, milliseconds: Double, failed: Bool = false, bytes: Int64 = 0, slow: Bool = false) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard collecting else { return }
        metrics[name, default: Metric()].add(milliseconds, failed: failed, bytes: bytes, slow: slow)
    }
    func recordDOMBatch(count: Int, total: Double, max: Double) {
        guard count > 0, total.isFinite, max.isFinite, total >= 0, max >= 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard collecting else { return }
        domCount += count; domTotalMs += total; domMaxMs = Swift.max(domMaxMs, max)
    }
    func report() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        var result: [String: Any] = metrics.mapValues { $0.report as Any }
        result["dom_snapshot_execution"] = ["count": domCount, "total_ms": domTotalMs,
            "mean_ms": domCount > 0 ? domTotalMs / Double(domCount) : 0, "max_ms": domMaxMs]
        return result
    }
    static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    static func record(_ name: String, since start: Double, failed: Bool = false, bytes: Int64 = 0) {
        shared.record(name, milliseconds: (now() - start) * 1000, failed: failed, bytes: bytes)
    }
}

// Foreground-only baseline capture. No periodic WebView scans are added.
@MainActor
final class PerformanceProfiler: NSObject {
    static let shared = PerformanceProfiler()
    nonisolated static let enabledKey = "device.performanceProfilerEnabled"
    private var link: CADisplayLink?
    private var previousFrame: CFTimeInterval?
    private var sample: [String: Any] = [:]
    private var previousCPU: Double?
    private var previousSampleTime: Double?
    private var previousSampleDeadline: Double?
    private var sessionStart = PerformanceCounters.now()
    private var peakFootprint: UInt64 = 0
    private var sampleCount = 0
    private var foregroundStarted: Double?
    private var foregroundSeconds = 0.0
    private var capturing = false
    private var samplingID = UUID()

    func beginSampling() -> UUID {
        samplingID = UUID()
        start()
        return samplingID
    }
    func endSampling(_ id: UUID) {
        guard id == samplingID else { return }
        stop()
    }

    private func start() {
        guard !capturing else { return }
        capturing = true
        foregroundStarted = PerformanceCounters.now()
        previousFrame = nil; previousCPU = nil; previousSampleTime = nil
        previousSampleDeadline = nil
        PerformanceCounters.shared.setEnabled(true)
        let display = CADisplayLink(target: self, selector: #selector(frame(_:)))
        display.add(to: .main, forMode: .common)
        link = display
        sampleProcess()
    }
    private func stop() {
        link?.invalidate(); link = nil
        if let start = foregroundStarted { foregroundSeconds += PerformanceCounters.now() - start }
        foregroundStarted = nil
        capturing = false
        previousFrame = nil; previousCPU = nil; previousSampleTime = nil
        previousSampleDeadline = nil
        PerformanceCounters.shared.setEnabled(false)
    }
    func reset() {
        PerformanceCounters.shared.reset()
        sessionStart = PerformanceCounters.now(); sampleCount = 0
        foregroundSeconds = 0; foregroundStarted = capturing ? sessionStart : nil
        peakFootprint = 0
        previousCPU = nil; previousSampleTime = nil
        previousFrame = nil; previousSampleDeadline = nil
        sample = [:]
        if capturing { sampleProcess() }
    }

    @objc private func frame(_ display: CADisplayLink) {
        let stamp = display.timestamp
        if let previousFrame, stamp > previousFrame {
            let gap = (stamp - previousFrame) * 1000
            let budget = max(1, (display.targetTimestamp - stamp) * 1000)
            PerformanceCounters.shared.record("display_link_gap", milliseconds: gap, slow: gap > budget * 1.5)
        }
        previousFrame = stamp
    }

    func sampleProcess() {
        guard capturing else { return }
        let now = PerformanceCounters.now()
        if let due = previousSampleDeadline {
            let delay = max(0, (now - due) * 1000)
            PerformanceCounters.shared.record("main_actor_sample_lateness", milliseconds: delay, slow: delay >= 50)
        }
        previousSampleDeadline = now + 1
        var current = CPPerformanceProcessSample()
        if let cpu = (current["cpu_seconds"] as? NSNumber)?.doubleValue {
            if let old = previousCPU, let at = previousSampleTime, now > at, cpu >= old {
                let percent = (cpu - old) / (now - at) * 100
                current["cpu_percent_one_core"] = percent
                PerformanceCounters.shared.record("process_cpu_percent_one_core", milliseconds: percent)
            }
            previousCPU = cpu; previousSampleTime = now
        }
        if let footprint = (current["physical_footprint_bytes"] as? NSNumber)?.uint64Value {
            peakFootprint = max(peakFootprint, footprint)
        }
        let process = ProcessInfo.processInfo
        switch process.thermalState {
        case .nominal: current["thermal_state"] = "nominal"
        case .fair: current["thermal_state"] = "fair"
        case .serious: current["thermal_state"] = "serious"
        case .critical: current["thermal_state"] = "critical"
        @unknown default: current["thermal_state"] = "unknown"
        }
        current["low_power_mode"] = process.isLowPowerModeEnabled
        current["device_physical_memory_bytes"] = process.physicalMemory
        current["active_processor_count"] = process.activeProcessorCount
        current["screen_max_refresh_hz"] = UIScreen.main.maximumFramesPerSecond
        current["sample_uptime_seconds"] = now
        sample = current; sampleCount += 1
    }

    func report() -> [String: Any] {
        ["schema_version": 1, "collecting": capturing,
         "elapsed_seconds_since_reset": PerformanceCounters.now() - sessionStart,
         "foreground_collection_seconds": foregroundSeconds + (foregroundStarted.map { PerformanceCounters.now() - $0 } ?? 0),
         "process_sample_count": sampleCount, "process": sample,
         "peak_physical_footprint_bytes": peakFootprint,
         "metrics": PerformanceCounters.shared.report(),
         "scope": "ContextPort app process; WebKit child CPU and RAM are not included. Display-link gaps and sample lateness are responsiveness proxies, not compositor FPS or definitive main-thread stalls.",
         "histograms": "Timings in milliseconds except process_cpu_percent_one_core (percent of one CPU core). Histogram overflow is the last bucket. No content, credentials, paths, or URLs collected."]
    }
    // Read only existing aggregate isolated-world counters on explicit diagnostics.
    // Never enumerate content, use arbitrary script input, or report page strings.
    static func scrollWorkReport(_ web: WKWebView) async -> [String: Any] {
        let script = #"""
        if (location.origin !== 'https://chatgpt.com') return null;
        const recovery = window.__contextPortChatScrollRecoveryState;
        const guardState = window.__contextPortConversationScrollGuard;
        const read = m => m && [m.count,m.total_ms,m.max_ms].every(Number.isFinite)
          ? {count:m.count,total_ms:m.total_ms,max_ms:m.max_ms} : null;
        return JSON.stringify({
          follow:read(recovery?.performanceCounters?.follow),
          optimization:read(recovery?.performanceCounters?.optimization),
          guard:read(guardState?.performanceCounters),
          guard_index:guardState?.performanceCounters ? {
            rebuilds:guardState.performanceCounters.index_rebuilds,
            hit_test_passes:guardState.performanceCounters.hit_test_passes,
            mutation_batches:guardState.performanceCounters.mutation_batches,
            mutation_callback_total_ms:guardState.performanceCounters.index_total_ms,
            mutation_callback_max_ms:guardState.performanceCounters.index_max_ms
          } : null,
          follow_timer_scheduled:!!recovery?.followTimer,
          optimization_timer_scheduled:!!recovery?.domTimer,
          guard_timer_scheduled:!!guardState?.timer
        });
        """#
        do {
            guard let raw = try await ChatHealth.boundedRead(web, script: script, arguments: [:], world: .defaultClient) as? String,
                  raw.utf8.count <= 4096,
                  let object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
                return ["available": false, "reason": "Scroll metrics not available in this page."]
            }
            var report: [String: Any] = ["available": true, "scope": "Current document only; page-reported aggregate counters."]
            for key in ["follow", "optimization", "guard"] {
                guard let metric = object[key] as? [String: Any],
                      let count = metric["count"] as? Double,
                      let total = metric["total_ms"] as? Double,
                      let max = metric["max_ms"] as? Double,
                      count.isFinite, total.isFinite, max.isFinite,
                      count >= 0, total >= 0, max >= 0, count <= 1e12, total <= 1e12, max <= 1e12 else { continue }
                report[key] = ["count": count, "total_ms": total, "max_ms": max, "mean_ms": count > 0 ? total / count : 0]
            }
            if let rawIndex = object["guard_index"] as? [String: Any] {
                var index: [String: Double] = [:]
                for key in ["rebuilds", "hit_test_passes", "mutation_batches", "mutation_callback_total_ms", "mutation_callback_max_ms"] {
                    if let value = rawIndex[key] as? Double, value.isFinite, value >= 0, value <= 1e12 {
                        index[key] = value
                    }
                }
                if !index.isEmpty { report["guard_index"] = index }
            }
            for key in ["follow_timer_scheduled", "optimization_timer_scheduled", "guard_timer_scheduled"] {
                if let scheduled = object[key] as? Bool { report[key] = scheduled }
            }
            return report
        } catch {
            return ["available": false, "reason": "Scroll metric read failed."]
        }
    }

    func json() -> String {
        do {
            let data = try JSONSerialization.data(withJSONObject: report(), options: [.prettyPrinted, .sortedKeys])
            return String(decoding: data, as: UTF8.self)
        } catch { return "Profiler report encoding failed: " + error.localizedDescription }
    }
}

@MainActor
struct PerformanceProfilerView: View {
    @AppStorage(PerformanceProfiler.enabledKey) private var enabled = true
    @State private var copied = false
    var body: some View {
        Form {
            Section("Foreground measurement") {
                Toggle("Collect performance measurements", isOn: $enabled)
                Text("Collects bounded counters while ContextPort is in the foreground. Runs without additional DOM scans, external requests or saved chat content. Disable to compare profiler overhead. CPU and memory are for the app process only.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Reset baseline") { PerformanceProfiler.shared.reset(); copied = false }
                Button("Copy performance report") {
                    UIPasteboard.general.string = PerformanceProfiler.shared.json()
                    copied = true
                }
                if copied { Text("Report copied.").font(.caption) }
            }
            Section("Live report") {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(PerformanceProfiler.shared.json())
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Performance Profiler")
    }
}

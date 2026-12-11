import Foundation
import SwiftUI
import UIKit
import QuartzCore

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

    func setEnabled(_ enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        collecting = enabled
    }
    func reset() {
        lock.lock(); defer { lock.unlock() }
        metrics.removeAll(keepingCapacity: true)
    }
    func record(_ name: String, milliseconds: Double, failed: Bool = false, bytes: Int64 = 0, slow: Bool = false) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard collecting else { return }
        metrics[name, default: Metric()].add(milliseconds, failed: failed, bytes: bytes, slow: slow)
    }
    func report() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return metrics.mapValues { $0.report }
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
        capturing = false
        previousFrame = nil; previousCPU = nil; previousSampleTime = nil
        previousSampleDeadline = nil
        PerformanceCounters.shared.setEnabled(false)
    }
    func reset() {
        PerformanceCounters.shared.reset()
        sessionStart = PerformanceCounters.now(); sampleCount = 0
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
         "process_sample_count": sampleCount, "process": sample,
         "peak_physical_footprint_bytes": peakFootprint,
         "metrics": PerformanceCounters.shared.report(),
         "scope": "ContextPort app process; WebKit child CPU and RAM are not included. Display-link gaps and sample lateness are responsiveness proxies, not compositor FPS or definitive main-thread stalls.",
         "histograms": "Timings in milliseconds except process_cpu_percent_one_core (percent of one CPU core). Histogram overflow is the last bucket. No content, credentials, paths, or URLs collected."]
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

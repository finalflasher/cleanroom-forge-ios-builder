import Foundation
import UIKit
import ActivityKit
import Darwin

struct RenderTelemetrySnapshot: Sendable {
    var sourceSummary: String = ""
    var outputSummary: String = ""
    var upscalerName: String = ""
    var preDownscaleFactor: Double = 1.0
    var tilesPerFrame: Int = 0
    var framesProcessed: Int = 0
    var framesWritten: Int = 0
    var sceneCutsSkipped: Int = 0
    var avgUpscaleMs: Double = 0
    var avgFaceMs: Double = 0
    var avgInterpMs: Double = 0
    var avgEncodeMs: Double = 0
    var avgTotalMs: Double = 0
    var avgFPS: Double = 0
    var elapsedSec: Double = 0
    var thermalPauses: Int = 0
    var backgroundPauses: Int = 0
    var segmentsStitched: Int = 1
    var startBatteryPct: Int = -1
    var endBatteryPct: Int = -1
    var peakFootprintMB: Double = 0
    var lastPhase: String = "idle"
    var outcome: String = "In Progress"
}

final class DiagnosticsLogger: @unchecked Sendable {
    static let shared = DiagnosticsLogger()

    private let lock = NSLock()
    private let bootTime = Date()
    private var events: [String] = []
    private let maxEvents = 600
    private var lastRenderTelemetry: RenderTelemetrySnapshot? = nil
    private let breadcrumbURL: URL
    private let previousSessionBreadcrumb: String?

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url = caches.appendingPathComponent("fluxa_prev_session.txt")
        self.breadcrumbURL = url
        if let prev = try? String(contentsOf: url, encoding: .utf8), !prev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.previousSessionBreadcrumb = prev
        } else {
            self.previousSessionBreadcrumb = nil
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        log("APP", "Fluxa session started (thermal=\(Self.thermalName(ProcessInfo.processInfo.thermalState)), availRAM=\(Int(Self.availableMemoryMB()))MB)")
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            let t = Self.thermalName(ProcessInfo.processInfo.thermalState)
            self?.log("THERMAL", "Thermal state -> \(t) (footprint=\(Int(Self.appFootprintMB()))MB, avail=\(Int(Self.availableMemoryMB()))MB)")
        }
    }

    func log(_ category: String, _ message: String) {
        let elapsed = Date().timeIntervalSince(bootTime)
        let line = String(format: "[+%.1fs] [%@] %@", elapsed, category, message)
        lock.lock()
        events.append(line)
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
        lock.unlock()
    }

    func recordRenderTelemetry(_ snapshot: RenderTelemetrySnapshot) {
        lock.lock()
        lastRenderTelemetry = snapshot
        let tail = events.suffix(12).joined(separator: "\n")
        lock.unlock()
        persistBreadcrumb(snapshot: snapshot, recentEvents: tail)
    }

    private func persistBreadcrumb(snapshot: RenderTelemetrySnapshot, recentEvents: String) {
        var lines: [String] = []
        lines.append("Source: \(snapshot.sourceSummary) -> Output: \(snapshot.outputSummary) | Outcome: \(snapshot.outcome) | LastPhase: \(snapshot.lastPhase)")
        lines.append(String(format: "Engine: %@ | PreDown=%.2fx | Frames: %d in -> %d out | AvgFPS=%.2f | Elapsed=%.1fs | PeakRAM=%.1fMB",
                            snapshot.upscalerName, snapshot.preDownscaleFactor, snapshot.framesProcessed, snapshot.framesWritten, snapshot.avgFPS, snapshot.elapsedSec, snapshot.peakFootprintMB))
        if !recentEvents.isEmpty {
            lines.append(recentEvents)
        }
        let text = lines.joined(separator: "\n")
        try? text.write(to: breadcrumbURL, atomically: true, encoding: .utf8)
    }

    func snapshotEvents() -> [String] {
        lock.lock()
        let copy = events
        lock.unlock()
        return copy
    }

    func snapshotTelemetry() -> RenderTelemetrySnapshot? {
        lock.lock()
        let copy = lastRenderTelemetry
        lock.unlock()
        return copy
    }

    @MainActor
    func buildFullReport(controller: FluxaController) async -> String {
        var out: [String] = []
        let iso = ISO8601DateFormatter()
        let bundle = Bundle.main
        let ver = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let proc = ProcessInfo.processInfo
        let dev = UIDevice.current
        dev.isBatteryMonitoringEnabled = true

        let thermal = Self.thermalName(proc.thermalState)
        let totalRAMGB = Double(proc.physicalMemory) / (1024 * 1024 * 1024)
        let footprintMB = Self.appFootprintMB()
        let availMB = Self.availableMemoryMB()
        let disk = Self.diskSpaceGB()
        let battPct = dev.batteryLevel >= 0 ? Int((dev.batteryLevel * 100).rounded()) : -1
        let battState: String = {
            switch dev.batteryState {
            case .charging: return "charging"
            case .full: return "full"
            case .unplugged: return "unplugged"
            default: return "unknown"
            }
        }()
        let screen = UIScreen.main

        out.append("=== Fluxa Full Diagnostics Log (\(iso.string(from: Date())) | TZ: \(TimeZone.current.identifier)) ===")
        out.append("App: \(bundle.bundleIdentifier ?? "com.finalflasher.fluxa") v\(ver) (b\(build)) | iOS \(dev.systemVersion) | Device: \(Self.machineIdentifier())")
        out.append("CPU: \(proc.processorCount) cores (active \(proc.activeProcessorCount)) | Uptime: \(Int(proc.systemUptime))s | LPM: \(proc.isLowPowerModeEnabled ? "ON" : "OFF") | Thermal: \(thermal)")
        out.append(String(format: "RAM: %.2f GB total | App Footprint: %.1f MB | Available: %.0f MB", totalRAMGB, footprintMB, availMB))
        out.append(String(format: "Disk: %.2f GB free / %.2f GB total | Battery: %d%% (%@)", disk.free, disk.total, battPct, battState))
        out.append(String(format: "Screen: %.0fx%.0f@%.0fx (%dHz) | UIScale: %.0f%% | TextScale: %.0f%%", screen.bounds.width, screen.bounds.height, screen.scale, screen.maximumFramesPerSecond, controller.uiScale * 100, controller.textScale * 100))
        out.append("LiveActivities: enabled=\(ActivityAuthorizationInfo().areActivitiesEnabled) | active=\(Activity<FluxaActivityAttributes>.activities.count)")

        out.append("--- Offline Core ML Models ---")
        out.append("Catalog: \(controller.downloader.catalog.count) | Downloaded (\(controller.downloader.downloadedIDs.count)): \(controller.downloader.downloadedIDs.sorted().joined(separator: ", "))")
        out.append("Updates available: \(controller.downloader.updateAvailableIDs.sorted().joined(separator: ", "))")

        let s = controller.settings
        out.append("--- Active Render Settings ---")
        out.append("Scale=\(s.scale.label) | Upscaler=\(s.upscalerModelID) | PreDownscale=\(s.preDownscale.rawValue) | TargetFPS=\(s.targetFPS.label) | Interp=\(s.interpEngineID) | SlowMo=\(s.slowMo.label)")
        out.append(String(format: "HDR=%@ | FaceProtect=%@ | Denoise=%.2f | Sharpen=%.2f | Codec=%@ | Quality=%.0f%% | Trim=%.1f..%.1fs",
                          s.preserveHDR ? "ON" : "OFF", s.faceProtection ? "ON" : "OFF", s.denoiseStrength, s.sharpenStrength, s.codec.rawValue, s.quality * 100, s.trimStartSec, s.trimEndSec))

        if let a = controller.analysis {
            out.append("--- Selected Video Analysis ---")
            out.append(String(format: "%@ @ %@ | %@ (bpp=%.3f) | Codec=%@ | HDR10=%@ | Dur=%.1fs",
                              a.resolutionLabel, a.fpsLabel, a.bitrateLabel, a.bpp, a.codecName, a.isHDR10Bit ? "true" : "false", a.durationSec))
            out.append(String(format: "Profile=%@ | Flat=%.2f | Edge=%.2f | SharpnessRatio=%.2f | FakeHDBlur=%@ | Rec=%@ | RecPreDownscale=%@",
                              a.profile.rawValue, a.flatRatio, a.edgeStrength, a.effectiveSharpnessRatio, a.isFakeUpscaledBlur ? "YES" : "NO", a.recommendedUpscalerName, a.recommendedPreDownscale.rawValue))
        }

        if let rt = snapshotTelemetry() {
            out.append("--- Last Render Deep Telemetry ---")
            out.append("Source: \(rt.sourceSummary) -> Output: \(rt.outputSummary) | Outcome: \(rt.outcome) | LastPhase: \(rt.lastPhase)")
            out.append(String(format: "Engine: %@ | PreDownscale=%.2fx | Tiles/frame=%d | Frames: %d in -> %d out | SceneCuts=%d",
                              rt.upscalerName, rt.preDownscaleFactor, rt.tilesPerFrame, rt.framesProcessed, rt.framesWritten, rt.sceneCutsSkipped))
            out.append(String(format: "Avg ms/frame: total=%.1fms (upscale=%.1fms, face=%.1fms, interp=%.1fms, encode=%.1fms) | AvgFPS=%.2f | Elapsed=%.1fs",
                              rt.avgTotalMs, rt.avgUpscaleMs, rt.avgFaceMs, rt.avgInterpMs, rt.avgEncodeMs, rt.avgFPS, rt.elapsedSec))
            out.append(String(format: "Resilience: bgPauses=%d | thermalPauses=%d | segmentsStitched=%d | PeakRAM=%.1f MB | Battery=%d%%->%d%%",
                              rt.backgroundPauses, rt.thermalPauses, rt.segmentsStitched, rt.peakFootprintMB, rt.startBatteryPct, rt.endBatteryPct))
        }

        out.append("--- Render Queue (\(controller.jobs.count)) ---")
        for j in controller.jobs {
            out.append("  [\(j.status.rawValue)] \(j.sourceName) | \(Int(j.progress * 100))% | \(String(format: "%.2f", j.currentFPS)) fps | \(j.statusMessage)")
        }

        let ev = snapshotEvents()
        out.append("--- Internal Event Telemetry (\(ev.count)) ---")
        out.append(ev.joined(separator: "\n"))
        if let prev = previousSessionBreadcrumb, lastRenderTelemetry == nil {
            out.append("--- Previous Session Crash/Exit Breadcrumb ---")
            out.append(prev)
        }
        out.append("=== End Fluxa Diagnostics ===")
        return out.joined(separator: "\n")
    }

    static func appFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    static func availableMemoryMB() -> Double {
        Double(os_proc_available_memory()) / (1024.0 * 1024.0)
    }

    static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func diskSpaceGB() -> (free: Double, total: Double) {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]) {
            let free = Double(vals.volumeAvailableCapacityForImportantUsage ?? 0) / 1_000_000_000.0
            let total = Double(vals.volumeTotalCapacity ?? 0) / 1_000_000_000.0
            return (free, total)
        }
        return (0, 0)
    }

    private static func machineIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }
}

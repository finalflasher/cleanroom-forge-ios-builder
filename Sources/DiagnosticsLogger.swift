import Foundation
import UIKit
import ActivityKit
import Darwin

final class DiagnosticsLogger: @unchecked Sendable {
    static let shared = DiagnosticsLogger()

    private let lock = NSLock()
    private let bootTime = Date()
    private var events: [String] = []
    private let maxEvents = 400

    private init() {
        log("APP", "Fluxa session started")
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

    func snapshotEvents() -> [String] {
        lock.lock()
        let copy = events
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

        let thermal: String = {
            switch proc.thermalState {
            case .nominal: return "nominal"
            case .fair: return "fair"
            case .serious: return "serious"
            case .critical: return "critical"
            @unknown default: return "unknown"
            }
        }()

        let totalRAMGB = Double(proc.physicalMemory) / (1024 * 1024 * 1024)
        let availMB = Double(os_proc_available_memory()) / (1024 * 1024)

        out.append("=== Fluxa Full Diagnostics Log (\(iso.string(from: Date()))) ===")
        out.append("App: \(bundle.bundleIdentifier ?? "com.finalflasher.fluxa") v\(ver) (b\(build)) | iOS \(UIDevice.current.systemVersion) | Device: \(Self.machineIdentifier())")
        out.append(String(format: "RAM: %.2f GB total | Available: %.0f MB | Thermal: %@ | LPM: %@", totalRAMGB, availMB, thermal, proc.isLowPowerModeEnabled ? "ON" : "OFF"))
        out.append("LiveActivities: enabled=\(ActivityAuthorizationInfo().areActivitiesEnabled) | active=\(Activity<FluxaActivityAttributes>.activities.count)")
        out.append("--- Offline Core ML Models ---")
        out.append("Catalog count: \(controller.downloader.catalog.count) | Downloaded: \(controller.downloader.downloadedIDs.sorted().joined(separator: ", "))")
        out.append("Updates available: \(controller.downloader.updateAvailableIDs.sorted().joined(separator: ", "))")
        if let a = controller.analysis {
            out.append("--- Selected Video Analysis ---")
            out.append("\(a.resolutionLabel) @ \(a.fpsLabel) | \(a.bitrateLabel) | HDR10=\(a.isHDR10Bit) | Profile=\(a.profile.rawValue) | Rec=\(a.recommendedUpscalerName)")
        }
        out.append("--- Render Queue (\(controller.jobs.count)) ---")
        for j in controller.jobs {
            out.append("  [\(j.status.rawValue)] \(j.sourceName) | \(Int(j.progress * 100))% | \(String(format: "%.1f", j.currentFPS)) fps | \(j.statusMessage)")
        }
        let ev = snapshotEvents()
        out.append("--- Events (\(ev.count)) ---")
        out.append(ev.joined(separator: "\n"))
        out.append("=== End Fluxa Diagnostics ===")
        return out.joined(separator: "\n")
    }

    private static func machineIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }
}

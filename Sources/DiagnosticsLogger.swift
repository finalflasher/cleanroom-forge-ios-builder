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
        log("APP", "TVPilot session started")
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

    // MARK: - Full Comprehensive Diagnostic Dump

    @MainActor
    func buildFullReport(controller: TVPilotController) async -> String {
        var out: [String] = []
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let nowUTC = iso.string(from: Date())
        let tz = TimeZone.current.identifier

        let bundle = Bundle.main
        let appVer = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let appBuild = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let bundleID = bundle.bundleIdentifier ?? "com.finalflasher.tvpilot"

        UIDevice.current.isBatteryMonitoringEnabled = true
        let battPct = UIDevice.current.batteryLevel >= 0 ? "\(Int((UIDevice.current.batteryLevel * 100).rounded()))%" : "unknown"
        let battState: String = {
            switch UIDevice.current.batteryState {
            case .charging: return "charging"
            case .full: return "full"
            case .unplugged: return "unplugged"
            default: return "unknown"
            }
        }()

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

        let screen = UIScreen.main
        let bounds = screen.bounds
        let native = screen.nativeBounds
        let edrCur = String(format: "%.2fx", screen.currentEDRHeadroom)
        let edrPot = String(format: "%.2fx", screen.potentialEDRHeadroom)

        let totalRAMGB = Double(proc.physicalMemory) / (1024 * 1024 * 1024)
        let appFootprintMB = Double(Self.appMemoryFootprintBytes()) / (1024 * 1024)
        let availMemMB = Double(os_proc_available_memory()) / (1024 * 1024)
        let disk = Self.diskSpaceInfo()

        out.append("=== TVPilot Full Diagnostics Log (\(nowUTC) | TZ: \(tz)) ===")
        out.append("App: \(bundleID) v\(appVer) (b\(appBuild)) | iOS \(UIDevice.current.systemVersion) | Device: \(Self.machineIdentifier()) (\(UIDevice.current.model))")
        out.append("CPU: \(proc.processorCount) cores (active \(proc.activeProcessorCount)) | Uptime: \(Int(proc.systemUptime))s | LPM: \(proc.isLowPowerModeEnabled ? "ON" : "OFF") | Thermal: \(thermal)")
        out.append(String(format: "RAM: %.2f GB total | App Footprint: %.1f MB | Available: %.0f MB", totalRAMGB, appFootprintMB, availMemMB))
        out.append("Disk: \(disk)")
        out.append("Battery: \(battPct) (\(battState)) | Screen: \(Int(bounds.width))x\(Int(bounds.height))@\(Int(screen.scale))x (native \(Int(native.width))x\(Int(native.height)), \(screen.maximumFramesPerSecond)Hz, bright=\(Int((screen.brightness * 100).rounded()))%, EDR=\(edrCur)/\(edrPot))")
        out.append("Locale: \(Locale.current.identifier) | PreferredLangs: \(Locale.preferredLanguages.prefix(3).joined(separator: ","))")

        // Network Interfaces
        let ifaces = Self.networkInterfacesSummary()
        out.append("--- Network Interfaces ---")
        out.append(ifaces.isEmpty ? "(none detected)" : ifaces.joined(separator: "\n"))

        // App Configuration & AI State
        out.append("--- App Settings & AI State ---")
        let trimmedKey = controller.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyStatus = trimmedKey.isEmpty ? "MISSING" : "CONFIGURED (len=\(trimmedKey.count), keychain=YES)"
        out.append("AIMode: \(controller.aiMode.displayLabel) | HandsFree: \(controller.handsFreeMode) | UIScale: \(Int((controller.uiScale * 100).rounded()))% | TextScale: \(Int((controller.textScale * 100).rounded()))%")
        out.append("GeminiAPIKey: \(keyStatus) | ModelsStatus: \(controller.modelsStatus)")
        out.append("ModelPriorityQueue (\(controller.availableModels.count)): \(controller.availableModels.joined(separator: " -> "))")
        out.append("ADB RSA-2048 Fingerprint: \(controller.keyFingerprint)")

        // Live Activities
        let laEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
        let activeLAs = Activity<DownloadActivityAttributes>.activities
        out.append("LiveActivities: enabled=\(laEnabled) | activeCount=\(activeLAs.count)")
        for act in activeLAs {
            let st = act.content.state
            out.append("  LA[\(act.attributes.modelID)]: \(act.attributes.modelName) | \(Int((st.progress * 100).rounded()))% | \(st.speedLabel) | \(st.statusText) | state=\(act.activityState)")
        }

        // Offline Models & Background Downloader
        out.append("--- Offline Models & Background Downloader ---")
        out.append("ActiveOfflineModelID: \(controller.downloader.activeOfflineModelID.isEmpty ? "(none)" : controller.downloader.activeOfflineModelID)")
        out.append("DownloadedIDs: \(controller.downloader.downloadedIDs.sorted().joined(separator: ", "))")
        let filesOnDisk = Self.directoryListing(MultiStreamDownloader.modelsDirectory)
        out.append("Files on disk (OfflineModels/):")
        out.append(filesOnDisk.isEmpty ? "  (empty)" : filesOnDisk.map { "  \($0)" }.joined(separator: "\n"))

        if !controller.downloader.states.isEmpty {
            out.append("Active Download States:")
            for (id, st) in controller.downloader.states.sorted(by: { $0.key < $1.key }) {
                out.append("  [\(id)] dl=\(st.isDownloading) merge=\(st.isMerging) pct=\(Int((st.progress * 100).rounded()))% bytes=\(st.bytesDownloaded)/\(st.totalBytes) speed=\(st.speedLabel) streams=\(st.activeStreams) eta=\(st.etaLabel) err=\(st.error ?? "nil")")
            }
        }
        let bgTasks = await controller.downloader.activeTasksSnapshot()
        out.append("Background URLSession Tasks (\(bgTasks.count)):")
        if bgTasks.isEmpty {
            out.append("  (none)")
        } else {
            out.append(bgTasks.map { "  \($0)" }.joined(separator: "\n"))
        }

        // Connected Android TV & Scanner State
        out.append("--- Android TV & Wireless ADB ---")
        out.append("Scanner: localIP=\(controller.scanner.localIP) | isScanning=\(controller.scanner.isScanning) | discovered=\(controller.scanner.discovered.count)")
        for tv in controller.scanner.discovered {
            out.append("  Discovered: \(tv.name) @ \(tv.host):\(tv.port)")
        }
        if !controller.recentDevices.isEmpty {
            out.append("RecentTVs: " + controller.recentDevices.map { "\($0.name) (\($0.host):\($0.port))" }.joined(separator: ", "))
        }
        if let tv = controller.connectedDevice {
            out.append("ConnectedTV: \(tv.name) @ \(tv.host):\(tv.port) | android=\(tv.androidVersion ?? "?")")
            // Live deep Android TV probe over ADB (fast, read-only)
            let tvProbeCmd = """
            echo "mfr=$(getprop ro.product.manufacturer)"
            echo "brand=$(getprop ro.product.brand)"
            echo "model=$(getprop ro.product.model)"
            echo "device=$(getprop ro.product.device)"
            echo "board=$(getprop ro.board.platform)"
            echo "abi=$(getprop ro.product.cpu.abi)"
            echo "android=$(getprop ro.build.version.release) sdk=$(getprop ro.build.version.sdk) sec=$(getprop ro.build.version.security_patch)"
            echo "build=$(getprop ro.build.fingerprint)"
            echo "display=$(wm size 2>/dev/null | tr '\\n' ' ') | $(wm density 2>/dev/null | tr '\\n' ' ')"
            echo "anim=win:$(settings get global window_animation_scale 2>/dev/null) trans:$(settings get global transition_animation_scale 2>/dev/null) dur:$(settings get global animator_duration_scale 2>/dev/null)"
            echo "mem=$(cat /proc/meminfo 2>/dev/null | head -n 3 | tr '\\n' ' ')"
            echo "storage=$(df -h /data 2>/dev/null | tail -n 1)"
            echo "uptime=$(uptime 2>/dev/null)"
            echo "pkgs_user=$(pm list packages -3 2>/dev/null | wc -l) pkgs_sys=$(pm list packages -s 2>/dev/null | wc -l)"
            """
            if let probeOut = try? await controller.adb.executeShell(tvProbeCmd) {
                let cleaned = probeOut.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    out.append("--- Connected Android TV Deep Hardware & OS Telemetry ---")
                    out.append(cleaned)
                }
            }
        } else {
            out.append("ConnectedTV: (not connected)")
        }

        // Chronological App Events
        let ev = snapshotEvents()
        out.append("--- Internal Event Telemetry (\(ev.count) events) ---")
        out.append(ev.joined(separator: "\n"))

        // Terminal Feed
        out.append("--- Terminal Session Transcript (\(controller.entries.count) entries) ---")
        for e in controller.entries {
            let badgeStr = e.badge.map { " [\($0)]" } ?? ""
            let bodyPreview = e.body.count > 1200 ? String(e.body.prefix(1200)) + "…(truncated)" : e.body
            out.append("[\(e.kind)] \(e.title)\(badgeStr)")
            if !bodyPreview.isEmpty {
                out.append("  \(bodyPreview.replacingOccurrences(of: "\n", with: "\n  "))")
            }
        }

        out.append("=== End TVPilot Diagnostics Log ===")
        return out.joined(separator: "\n")
    }

    // MARK: - Low-Level System Probes

    private static func machineIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
    }

    private static func appMemoryFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kerr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func diskSpaceInfo() -> String {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        do {
            let vals = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
            let avail = Double(vals.volumeAvailableCapacityForImportantUsage ?? 0) / (1024 * 1024 * 1024)
            let total = Double(vals.volumeTotalCapacity ?? 0) / (1024 * 1024 * 1024)
            return String(format: "%.2f GB free / %.2f GB total", avail, total)
        } catch {
            return "unavailable"
        }
    }

    private static func networkInterfacesSummary() -> [String] {
        var results: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return results }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let iface = current.pointee
            let family = iface.ifa_addr.pointee.sa_family
            if family == UInt8(AF_INET) {
                let name = String(cString: iface.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(iface.ifa_addr, socklen_t(iface.ifa_addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                let ip = String(cString: hostname)
                if name != "lo0" {
                    results.append("  \(name): \(ip)")
                }
            }
            ptr = iface.ifa_next
        }
        return results
    }

    private static func directoryListing(_ dir: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: []
        ) else { return [] }
        var lines: [String] = []
        for case let fileURL as URL in enumerator {
            let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if vals?.isDirectory == true { continue }
            let size = vals?.fileSize ?? 0
            let rel = fileURL.path.replacingOccurrences(of: dir.path + "/", with: "")
            let mb = Double(size) / (1024 * 1024)
            lines.append(String(format: "%@ (%.2f MB / %d bytes)", rel, mb, size))
        }
        return lines.sorted()
    }
}

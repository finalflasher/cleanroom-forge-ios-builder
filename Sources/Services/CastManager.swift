import Security
import Foundation
import Network
import AVFoundation
import UIKit
import Darwin

@MainActor
final class CastManager: ObservableObject {
    static let shared = CastManager()

    @Published var discoveredDevices: [DiscoveredCastDevice] = []
    @Published var isScanning = false
    @Published var activeCastDevice: DiscoveredCastDevice? = nil
    @Published var isAirPlayActive = false
    @Published var airPlayDeviceName: String = ""
    @Published var isExternalDisplayConnected = false
    @Published var castStatusText: String = ""
    @Published var castIsPlaying = false
    @Published var castPositionSec: Double = 0
    @Published var castDurationSec: Double = 0
    @Published var castVolume: Float = 0.8

    private var bonjourBrowser: NWBrowser?
    private var airplayBrowser: NWBrowser?
    private var castV2Conn: NWConnection?
    private var airplayCastVolConn: NWConnection?
    private var airplayCastVolHost: String?
    private var airplayCastVolReady: Bool = false
    private var discoveredAirPlayTvs: [String: String] = [:]
    private var samsungWsTask: URLSessionWebSocketTask?
    private var samsungWsHost: String?
    private var lastAirPlayVolumeStepLevel: Float = -1
    private nonisolated let netQueue = DispatchQueue(label: "com.finalflasher.kino.cast", qos: .userInitiated)
    private var castRequestId: Int = 1
    private var castTransportId: String = ""
    private var castMediaSessionId: Int = 0
    private var heartbeatTimer: Timer?
    private var pollTimer: Timer?
    private var pendingMediaToLoad: (url: URL, title: String, posterUrl: String, startSec: Double)?
    private var isPlayerExternalVideoActive: Bool = false
    private var lastTvVolumeSentAt: Date = .distantPast
    private var pendingTvVolumeTask: Task<Void, Never>?
    private var isSsdpScanning: Bool = false
    private var lastSsdpScanAt: Date = .distantPast
    private var pendingAirPlayVolumeAfterScan: Float? = nil

    private init() {
        // Defer initial AirPlay/route check off init() to prevent CastManager.shared <-> PlaybackEngine.shared
        // dispatch_once singleton deadlock crash when already connected to AirPlay at app launch.
        Task { @MainActor [weak self] in
            self?.refreshAirPlayAndExternalStatus()
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAirPlayAndExternalStatus() }
        }
        NotificationCenter.default.addObserver(
            forName: UIScreen.didConnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAirPlayAndExternalStatus() }
        }
        NotificationCenter.default.addObserver(
            forName: UIScreen.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAirPlayAndExternalStatus() }
        }
    }

    var isAnyRemoteCasting: Bool {
        activeCastDevice != nil || isAirPlayActive || isExternalDisplayConnected
    }

    var activeDestinationName: String {
        if let dev = activeCastDevice { return dev.name }
        if isAirPlayActive && !airPlayDeviceName.isEmpty { return airPlayDeviceName }
        if isExternalDisplayConnected { return "External Display (HDMI/USB-C)" }
        return ""
    }

    func refreshAirPlayAndExternalStatus(externalVideoActive: Bool? = nil) {
        if let ext = externalVideoActive {
            isPlayerExternalVideoActive = ext
        }
        let wasAirPlay = isAirPlayActive
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if let airplay = outputs.first(where: { $0.portType == .airPlay }) {
            isAirPlayActive = true
            airPlayDeviceName = airplay.portName
        } else if isPlayerExternalVideoActive {
            isAirPlayActive = true
            if airPlayDeviceName.isEmpty {
                airPlayDeviceName = "AirPlay"
            }
        } else {
            isAirPlayActive = false
            airPlayDeviceName = ""
        }
        // Only treat a real non-mirrored secondary display as external TV (ignore iOS Screen Recording virtual screens)
        let hasRealExternalScreen = UIScreen.screens.count > 1
            && !UIScreen.main.isCaptured
            && UIScreen.screens.dropFirst().contains(where: { $0.mirrored == nil })
        isExternalDisplayConnected = hasRealExternalScreen

        if wasAirPlay != isAirPlayActive {
            let activeNow = isAirPlayActive
            Task { @MainActor in
                PlaybackEngine.shared.handleAirPlayRouteChanged(isAirPlayActive: activeNow)
            }
            if isAirPlayActive {
                lastAirPlayVolumeStepLevel = AVAudioSession.sharedInstance().outputVolume
                startChromecastBonjourDiscovery()
                startAirPlayBonjourDiscovery()
                if !discoveredDevices.contains(where: { $0.renderingControlURL != nil }) {
                    triggerSsdpScanIfNeeded(force: false)
                }
            } else {
                airplayCastVolConn?.cancel()
                airplayCastVolConn = nil
                airplayCastVolHost = nil
                airplayCastVolReady = false
                samsungWsTask?.cancel(with: .normalClosure, reason: nil)
                samsungWsTask = nil
                samsungWsHost = nil
            }
        }
    }

    // MARK: - Discovery (Chromecast mDNS + DLNA SSDP)

    func startDiscovery() {
        isScanning = true
        startChromecastBonjourDiscovery()
        triggerSsdpScanIfNeeded(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.isScanning = false
        }
    }

    func stopDiscovery() {
        bonjourBrowser?.cancel()
        bonjourBrowser = nil
        airplayBrowser?.cancel()
        airplayBrowser = nil
        isScanning = false
    }

    private func startChromecastBonjourDiscovery() {
        bonjourBrowser?.cancel()
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_googlecast._tcp", domain: "local.")
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: descriptor, using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results {
                guard case let .service(name, type, domain, _) = result.endpoint else { continue }
                var friendly = name
                var model = "Google Cast / Android TV"
                if case let .bonjour(txt) = result.metadata {
                    if let fn = txt["fn"], !fn.isEmpty { friendly = fn }
                    if let md = txt["md"], !md.isEmpty { model = md }
                }
                self?.resolveBonjourService(name: name, type: type, domain: domain, friendlyName: friendly, modelName: model)
            }
        }
        browser.start(queue: netQueue)
        bonjourBrowser = browser
    }

    private func startAirPlayBonjourDiscovery() {
        airplayBrowser?.cancel()
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_airplay._tcp", domain: "local.")
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: descriptor, using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results {
                guard case let .service(name, type, domain, _) = result.endpoint else { continue }
                self?.resolveAirPlayHost(name: name, type: type, domain: domain)
            }
        }
        browser.start(queue: netQueue)
        airplayBrowser = browser
    }

    private nonisolated func resolveAirPlayHost(name: String, type: String, domain: String) {
        let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: nil)
        let conn = NWConnection(to: endpoint, using: .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let remote = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, _) = remote {
                    let hostStr = Self.cleanHostString(host)
                    Task { @MainActor in
                        self?.discoveredAirPlayTvs[name] = hostStr
                    }
                }
                conn.cancel()
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: netQueue)
    }

    private nonisolated func resolveBonjourService(name: String, type: String, domain: String, friendlyName: String, modelName: String) {
        let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: nil)
        let params = NWParameters.tcp
        let conn = NWConnection(to: endpoint, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let remote = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    let hostStr = Self.cleanHostString(host)
                    let portInt = Int(port.rawValue)
                    let dev = DiscoveredCastDevice(
                        id: "cc_\(hostStr)_\(portInt)",
                        name: friendlyName,
                        host: hostStr,
                        port: portInt,
                        kind: .chromecast,
                        controlURL: nil,
                        modelName: modelName
                    )
                    Task { @MainActor in
                        self?.upsertDevice(dev)
                    }
                }
                conn.cancel()
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: netQueue)
    }

    private nonisolated static func cleanHostString(_ host: NWEndpoint.Host) -> String {
        let raw = "\(host)"
        if let pct = raw.firstIndex(of: "%") {
            return String(raw[..<pct])
        }
        return raw
    }

    private func triggerSsdpScanIfNeeded(force: Bool) {
        let now = Date()
        if isSsdpScanning { return }
        if !force && now.timeIntervalSince(lastSsdpScanAt) < 12.0 { return }
        isSsdpScanning = true
        lastSsdpScanAt = now
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runSsdpDiscovery()
            await MainActor.run {
                self.isSsdpScanning = false
                if let pendingVol = self.pendingAirPlayVolumeAfterScan,
                   let tv = self.matchedLanTvForVolume() {
                    self.pendingAirPlayVolumeAfterScan = nil
                    self.sendThrottledDlnaVolume(device: tv, level: pendingVol)
                }
            }
        }
    }

    private nonisolated func runSsdpDiscovery() async {
        // Run blocking UDP SSDP socket strictly on a background GCD utility queue (NEVER on MainActor!)
        let locations: Set<String> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var found = Set<String>()
                let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
                guard sock >= 0 else {
                    continuation.resume(returning: found)
                    return
                }
                defer { close(sock) }

                var tv = timeval(tv_sec: 1, tv_usec: 600_000)
                setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var dest = sockaddr_in()
                dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                dest.sin_family = sa_family_t(AF_INET)
                dest.sin_port = in_port_t(1900).bigEndian
                inet_pton(AF_INET, "239.255.255.250", &dest.sin_addr)

                let targets = [
                    "urn:schemas-upnp-org:service:RenderingControl:1",
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "urn:schemas-upnp-org:device:MediaRenderer:1"
                ]
                for st in targets {
                    let msearch = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(st)\r\n\r\n"
                    let reqBytes = Array(msearch.utf8)
                    withUnsafePointer(to: &dest) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            _ = sendto(sock, reqBytes, reqBytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }

                var buf = [UInt8](repeating: 0, count: 4096)
                let deadline = Date().addingTimeInterval(2.0)
                while Date() < deadline {
                    let n = recv(sock, &buf, buf.count, 0)
                    if n <= 0 { break }
                    let resp = String(decoding: buf[0..<n], as: UTF8.self)
                    for line in resp.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("location:") {
                            let loc = line.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines)
                            if loc.hasPrefix("http") { found.insert(loc) }
                        }
                    }
                }
                continuation.resume(returning: found)
            }
        }

        for loc in locations {
            if let dev = await fetchDlnaDeviceDescription(location: loc) {
                await MainActor.run { self.upsertDevice(dev) }
            }
        }
    }

    private nonisolated func fetchDlnaDeviceDescription(location: String) async -> DiscoveredCastDevice? {
        guard let url = URL(string: location),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let xml = String(data: data, encoding: .utf8) else { return nil }

        let friendly = extractXmlTag("friendlyName", in: xml) ?? (url.host ?? "Smart TV")
        let model = extractXmlTag("modelName", in: xml) ?? "DLNA Media Renderer"

        // Find AVTransport controlURL
        var controlPath: String? = nil
        if let avRange = xml.range(of: "AVTransport:1") {
            let sub = String(xml[avRange.lowerBound...])
            controlPath = extractXmlTag("controlURL", in: sub)
        }
        // Find RenderingControl controlURL (enables direct Samsung/LG/Sony Smart TV hardware volume control)
        var renderPath: String? = nil
        if let rcRange = xml.range(of: "RenderingControl:1") {
            let sub = String(xml[rcRange.lowerBound...])
            renderPath = extractXmlTag("controlURL", in: sub)
        }
        let ctrlURL = controlPath.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        let renderURL = renderPath.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        guard ctrlURL != nil || renderURL != nil else { return nil }

        let idKey = (ctrlURL ?? renderURL)!.absoluteString
        return DiscoveredCastDevice(
            id: "dlna_\(idKey)",
            name: friendly,
            host: url.host ?? "",
            port: url.port ?? 80,
            kind: .dlna,
            controlURL: ctrlURL,
            renderingControlURL: renderURL,
            modelName: model
        )
    }

    private nonisolated func extractXmlTag(_ tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"),
              let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex) else { return nil }
        return String(xml[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func upsertDevice(_ device: DiscoveredCastDevice) {
        if let idx = discoveredDevices.firstIndex(where: { $0.id == device.id }) {
            discoveredDevices[idx] = device
        } else {
            discoveredDevices.append(device)
        }
    }

    // MARK: - Cast Control (Chromecast CastV2 + DLNA SOAP)

    func castMovie(
        to device: DiscoveredCastDevice,
        stream: ResolvedStream,
        movie: MovieItem,
        startPositionSec: Double
    ) {
        disconnectCast()
        activeCastDevice = device
        castStatusText = "Connecting to \(device.name)…"

        // Use local LAN proxy so the TV streams seamlessly with all Google Photos headers & Range seeking!
        let castURL = LocalStreamProxy.shared.start(for: stream) ?? stream.url

        switch device.kind {
        case .chromecast:
            pendingMediaToLoad = (castURL, movie.title, movie.displayPosterUrl, startPositionSec)
            connectChromecast(host: device.host, port: device.port)
        case .dlna:
            Task {
                await castToDlna(device: device, mediaURL: castURL, title: movie.title, startSec: startPositionSec)
            }
        case .airplay, .externalDisplay:
            break
        }
    }

    func disconnectCast() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        pollTimer?.invalidate()
        pollTimer = nil
        if let dev = activeCastDevice, dev.kind == .dlna {
            Task { await sendDlnaAction(device: dev, action: "Stop", body: "<InstanceID>0</InstanceID>") }
        }
        castV2Conn?.cancel()
        castV2Conn = nil
        castTransportId = ""
        castMediaSessionId = 0
        pendingMediaToLoad = nil
        activeCastDevice = nil
        castIsPlaying = false
        castStatusText = ""
        LocalStreamProxy.shared.stop()
    }

    func togglePlayPause() {
        guard let dev = activeCastDevice else { return }
        if dev.kind == .chromecast {
            let type = castIsPlaying ? "PAUSE" : "PLAY"
            sendCastMediaCommand(["type": type, "mediaSessionId": castMediaSessionId, "requestId": nextReqId()])
            castIsPlaying.toggle()
        } else if dev.kind == .dlna {
            let action = castIsPlaying ? "Pause" : "Play"
            let body = castIsPlaying ? "<InstanceID>0</InstanceID>" : "<InstanceID>0</InstanceID><Speed>1</Speed>"
            Task { await sendDlnaAction(device: dev, action: action, body: body) }
            castIsPlaying.toggle()
        }
    }

    func seek(to seconds: Double) {
        guard let dev = activeCastDevice else { return }
        let clamped = max(0, seconds)
        castPositionSec = clamped
        if dev.kind == .chromecast {
            sendCastMediaCommand(["type": "SEEK", "mediaSessionId": castMediaSessionId, "currentTime": clamped, "requestId": nextReqId()])
        } else if dev.kind == .dlna {
            let h = Int(clamped) / 3600
            let m = (Int(clamped) % 3600) / 60
            let s = Int(clamped) % 60
            let target = String(format: "%02d:%02d:%02d", h, m, s)
            Task {
                await sendDlnaAction(device: dev, action: "Seek", body: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(target)</Target>")
            }
        }
    }

    func setVolume(_ level: Float) {
        castVolume = min(max(level, 0), 1)
        guard let dev = activeCastDevice else { return }
        if dev.kind == .chromecast {
            sendCastJSON(
                dest: "receiver-0",
                ns: "urn:x-cast:com.google.cast.receiver",
                dict: ["type": "SET_VOLUME", "volume": ["level": Double(castVolume)], "requestId": nextReqId()]
            )
        } else if dev.kind == .dlna {
            sendThrottledDlnaVolume(device: dev, level: castVolume)
        }
    }

    /// Forwards iPhone hardware Volume Up/Down & slider changes during AirPlay Video to both
    /// AVPlayer stream volume and the LAN Smart TV's UPnP RenderingControl:1 hardware volume.
    func setAirPlayAndTvVolume(_ level: Float) {
        let clamped = min(max(level, 0), 1)
        let prevLevel = lastAirPlayVolumeStepLevel >= 0 ? lastAirPlayVolumeStepLevel : castVolume
        let delta = clamped - prevLevel
        lastAirPlayVolumeStepLevel = clamped

        if abs(castVolume - clamped) > 0.004 {
            castVolume = clamped
        }
        PlaybackEngine.shared.player.volume = clamped

        // 1) Sony BRAVIA / Android TV (Bonjour _googlecast._tcp -> direct CastV2 SET_VOLUME on port 8009, SideStore-safe)
        if let ccTv = matchedChromecastTvForAirPlayVolume() {
            sendAirPlayCastVolume(host: ccTv.host, port: ccTv.port, level: clamped)
        }

        // 2) Samsung Tizen Smart TV (Bonjour _airplay._tcp -> Tizen WebSocket KEY_VOLUP / KEY_VOLDOWN, SideStore-safe)
        if abs(delta) > 0.005, let samsungHost = matchedSamsungAirPlayHost() {
            let key = delta > 0 ? "KEY_VOLUP" : "KEY_VOLDOWN"
            sendSamsungTizenVolumeKey(host: samsungHost, key: key)
        }

        // 3) Optional UPnP RenderingControl fallback if discovered
        if let tv = matchedLanTvForVolume() {
            pendingAirPlayVolumeAfterScan = nil
            sendThrottledDlnaVolume(device: tv, level: clamped)
        } else {
            pendingAirPlayVolumeAfterScan = clamped
            triggerSsdpScanIfNeeded(force: false)
        }
    }

    private func matchedChromecastTvForAirPlayVolume() -> DiscoveredCastDevice? {
        let chromecasts = discoveredDevices.filter { $0.kind == .chromecast }
        guard !chromecasts.isEmpty else { return nil }
        let apLower = airPlayDeviceName.lowercased()
        if !apLower.isEmpty && apLower != "airplay" {
            if let exact = chromecasts.first(where: {
                let n = $0.name.lowercased()
                return n.contains(apLower) || apLower.contains(n)
            }) {
                return exact
            }
        }
        // Only fallback to Chromecast TV if no Samsung TV matched AirPlay name
        if apLower.contains("samsung") || apLower.contains("au7600") { return nil }
        return chromecasts.first(where: {
            let n = ($0.name + " " + $0.modelName).lowercased()
            return n.contains("bravia") || n.contains("sony") || n.contains("tv")
        }) ?? chromecasts.first
    }

    private func matchedSamsungAirPlayHost() -> String? {
        guard !discoveredAirPlayTvs.isEmpty else { return nil }
        let apLower = airPlayDeviceName.lowercased()
        if !apLower.isEmpty && apLower != "airplay" {
            if let match = discoveredAirPlayTvs.first(where: {
                let n = $0.key.lowercased()
                return (n.contains(apLower) || apLower.contains(n)) && (n.contains("samsung") || n.contains("au7600") || n.contains("tv"))
            }) {
                return match.value
            }
        }
        return discoveredAirPlayTvs.first(where: {
            let n = $0.key.lowercased()
            return n.contains("samsung") || n.contains("au7600") || n.contains("tizen")
        })?.value
    }

    private func sendAirPlayCastVolume(host: String, port: Int, level: Float) {
        let sendNow: (NWConnection) -> Void = { [weak self] conn in
            guard let self else { return }
            let dict: [String: Any] = [
                "type": "SET_VOLUME",
                "volume": ["level": Double(level)],
                "requestId": self.nextReqId()
            ]
            guard let jsonData = try? JSONSerialization.data(withJSONObject: dict),
                  let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
            let payload = Self.encodeCastMessage(source: "sender-0", dest: "receiver-0", ns: "urn:x-cast:com.google.cast.receiver", payloadUtf8: jsonStr)
            var frame = Data(capacity: 4 + payload.count)
            var len = UInt32(payload.count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
            frame.append(payload)
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }

        if let existing = airplayCastVolConn, airplayCastVolHost == host, airplayCastVolReady {
            sendNow(existing)
            return
        }

        airplayCastVolConn?.cancel()
        airplayCastVolHost = host
        airplayCastVolReady = false
        let tlsOpts = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tlsOpts.securityProtocolOptions, { _, _, complete in complete(true) }, netQueue)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port)) ?? 8009, using: NWParameters(tls: tlsOpts))
        airplayCastVolConn = conn
        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.airplayCastVolConn === conn else { return }
                if case .ready = state {
                    self.airplayCastVolReady = true
                    if let cData = try? JSONSerialization.data(withJSONObject: ["type": "CONNECT"]),
                       let cStr = String(data: cData, encoding: .utf8) {
                        let p = Self.encodeCastMessage(source: "sender-0", dest: "receiver-0", ns: "urn:x-cast:com.google.cast.tp.connection", payloadUtf8: cStr)
                        var f = Data(capacity: 4 + p.count)
                        var l = UInt32(p.count).bigEndian
                        withUnsafeBytes(of: &l) { f.append(contentsOf: $0) }
                        f.append(p)
                        conn.send(content: f, completion: .contentProcessed { _ in })
                    }
                    sendNow(conn)
                } else if case .failed = state {
                    self.airplayCastVolReady = false
                }
            }
        }
        conn.start(queue: netQueue)
    }

    private func sendSamsungTizenVolumeKey(host: String, key: String) {
        let cmd = "{\"method\":\"ms.remote.control\",\"params\":{\"Cmd\":\"Click\",\"DataOfCmd\":\"\(key)\",\"Option\":\"false\",\"TypeOfRemote\":\"SendRemoteKey\"}}"
        if let ws = samsungWsTask, samsungWsHost == host, ws.state == .running {
            ws.send(.string(cmd)) { _ in }
            return
        }
        samsungWsTask?.cancel(with: .normalClosure, reason: nil)
        guard let url = URL(string: "ws://\(host):8001/api/v2/channels/samsung.remote.control?name=Q2luZW1vbg==") else { return }
        let ws = URLSession.shared.webSocketTask(with: url)
        samsungWsTask = ws
        samsungWsHost = host
        ws.resume()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) {
            ws.send(.string(cmd)) { _ in }
        }
    }

    private func matchedLanTvForVolume() -> DiscoveredCastDevice? {
        let candidates = discoveredDevices.filter { $0.renderingControlURL != nil }
        guard !candidates.isEmpty else { return nil }
        let airplayLower = airPlayDeviceName.lowercased()
        if !airplayLower.isEmpty && airplayLower != "airplay" {
            if let exact = candidates.first(where: {
                let n = $0.name.lowercased()
                return n.contains(airplayLower) || airplayLower.contains(n)
            }) {
                return exact
            }
        }
        return candidates.first(where: {
            let n = ($0.name + " " + $0.modelName).lowercased()
            return n.contains("samsung") || n.contains("tv") || n.contains("bravia") || n.contains("lg")
        }) ?? candidates.first
    }

    private func sendThrottledDlnaVolume(device: DiscoveredCastDevice, level: Float) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTvVolumeSentAt)
        pendingTvVolumeTask?.cancel()
        if elapsed >= 0.08 {
            lastTvVolumeSentAt = now
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.sendDlnaSetVolume(device: device, level: level)
            }
        } else {
            let waitNs = UInt64((0.08 - elapsed) * 1_000_000_000)
            pendingTvVolumeTask = Task.detached(priority: .userInitiated) { [weak self] in
                try? await Task.sleep(nanoseconds: waitNs)
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.lastTvVolumeSentAt = Date() }
                await self?.sendDlnaSetVolume(device: device, level: level)
            }
        }
    }

    // MARK: - Chromecast CastV2 TLS Implementation

    private func connectChromecast(host: String, port: Int) {
        let tlsOpts = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tlsOpts.securityProtocolOptions, { _, _, complete in
            complete(true) // Chromecast uses self-signed local LAN TLS certs
        }, netQueue)
        let params = NWParameters(tls: tlsOpts)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port)) ?? 8009, using: params)
        castV2Conn = conn

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.castStatusText = "Launching player on \(self.activeCastDevice?.name ?? "TV")…"
                    self.sendCastJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.tp.connection", dict: ["type": "CONNECT"])
                    self.sendCastJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.receiver", dict: ["type": "LAUNCH", "appId": "CC1AD845", "requestId": self.nextReqId()])
                    self.startCastHeartbeat()
                    self.receiveCastFrame(on: conn)
                case .failed(let err):
                    self.castStatusText = "Cast failed: \(err.localizedDescription)"
                default:
                    break
                }
            }
        }
        conn.start(queue: netQueue)
    }

    private func startCastHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sendCastJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.tp.heartbeat", dict: ["type": "PING"])
                if let tid = self?.castTransportId, !tid.isEmpty {
                    self?.sendCastMediaCommand(["type": "GET_STATUS", "requestId": self?.nextReqId() ?? 1])
                }
            }
        }
    }

    private nonisolated func receiveCastFrame(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] lenData, _, _, err in
            guard let self, let lenData, lenData.count == 4, err == nil else { return }
            let length = lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            guard length > 0 && length < 2_000_000 else { return }
            conn.receive(minimumIncompleteLength: Int(length), maximumLength: Int(length)) { payloadData, _, _, err2 in
                guard let payloadData, err2 == nil else { return }
                if let parsed = Self.decodeCastMessage(payloadData) {
                    Task { @MainActor in
                        self.handleCastMessage(ns: parsed.namespace, jsonText: parsed.payloadUtf8)
                    }
                }
                self.receiveCastFrame(on: conn)
            }
        }
    }

    private func handleCastMessage(ns: String, jsonText: String) {
        guard let data = jsonText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        if type == "PING" {
            sendCastJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.tp.heartbeat", dict: ["type": "PONG"])
            return
        }

        if type == "RECEIVER_STATUS",
           let status = json["status"] as? [String: Any],
           let apps = status["applications"] as? [[String: Any]],
           let app = apps.first(where: { ($0["appId"] as? String) == "CC1AD845" }),
           let tid = app["transportId"] as? String {
            if castTransportId != tid {
                castTransportId = tid
                sendCastJSON(dest: tid, ns: "urn:x-cast:com.google.cast.tp.connection", dict: ["type": "CONNECT"])
                if let pending = pendingMediaToLoad {
                    pendingMediaToLoad = nil
                    let loadDict: [String: Any] = [
                        "type": "LOAD",
                        "requestId": nextReqId(),
                        "autoplay": true,
                        "currentTime": pending.startSec,
                        "media": [
                            "contentId": pending.url.absoluteString,
                            "contentType": "video/mp4",
                            "streamType": "BUFFERED",
                            "metadata": [
                                "metadataType": 1,
                                "title": pending.title,
                                "images": pending.posterUrl.isEmpty ? [] : [["url": pending.posterUrl]]
                            ]
                        ]
                    ]
                    sendCastMediaCommand(loadDict)
                    castStatusText = "Casting to \(activeCastDevice?.name ?? "TV")"
                    castIsPlaying = true
                }
            }
        }

        if type == "MEDIA_STATUS",
           let statuses = json["status"] as? [[String: Any]],
           let st = statuses.first {
            if let sid = st["mediaSessionId"] as? Int { castMediaSessionId = sid }
            if let ct = st["currentTime"] as? Double { castPositionSec = ct }
            if let media = st["media"] as? [String: Any], let dur = media["duration"] as? Double {
                castDurationSec = dur
            }
            if let ps = st["playerState"] as? String {
                castIsPlaying = (ps == "PLAYING" || ps == "BUFFERING")
                castStatusText = ps == "BUFFERING" ? "Buffering on \(activeCastDevice?.name ?? "TV")…" : "Casting to \(activeCastDevice?.name ?? "TV")"
            }
        }
    }

    private func sendCastMediaCommand(_ dict: [String: Any]) {
        guard !castTransportId.isEmpty else { return }
        sendCastJSON(dest: castTransportId, ns: "urn:x-cast:com.google.cast.media", dict: dict)
    }

    private func sendCastJSON(dest: String, ns: String, dict: [String: Any]) {
        guard let conn = castV2Conn,
              let jsonData = try? JSONSerialization.data(withJSONObject: dict),
              let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
        let msg = Self.encodeCastMessage(source: "sender-kino", dest: dest, ns: ns, payloadUtf8: jsonStr)
        var len = UInt32(msg.count).bigEndian
        var frame = Data(bytes: &len, count: 4)
        frame.append(msg)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func nextReqId() -> Int {
        castRequestId += 1
        return castRequestId
    }

    // Minimal Protobuf encoder/decoder for CastMessage (CastV2)
    private static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    private static func encodeStringField(tag: UInt8, value: String) -> Data {
        let bytes = Data(value.utf8)
        var out = Data([tag])
        out.append(encodeVarint(UInt64(bytes.count)))
        out.append(bytes)
        return out
    }

    private static func encodeCastMessage(source: String, dest: String, ns: String, payloadUtf8: String) -> Data {
        var d = Data()
        d.append(contentsOf: [0x08, 0x00]) // protocol_version = 0
        d.append(encodeStringField(tag: 0x12, value: source))
        d.append(encodeStringField(tag: 0x1A, value: dest))
        d.append(encodeStringField(tag: 0x22, value: ns))
        d.append(contentsOf: [0x28, 0x00]) // payload_type = STRING (0)
        d.append(encodeStringField(tag: 0x32, value: payloadUtf8))
        return d
    }

    private nonisolated static func decodeCastMessage(_ data: Data) -> (namespace: String, payloadUtf8: String)? {
        var idx = 0
        let bytes = [UInt8](data)
        var ns = ""
        var payload = ""

        func readVarint() -> UInt64? {
            var res: UInt64 = 0
            var shift: UInt64 = 0
            while idx < bytes.count {
                let b = bytes[idx]
                idx += 1
                res |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return res }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }

        while idx < bytes.count {
            guard let key = readVarint() else { break }
            let fieldNum = key >> 3
            let wireType = key & 0x07
            if wireType == 0 {
                _ = readVarint()
            } else if wireType == 2 {
                guard let len = readVarint(), idx + Int(len) <= bytes.count else { break }
                let slice = bytes[idx..<(idx + Int(len))]
                idx += Int(len)
                if fieldNum == 4 { ns = String(decoding: slice, as: UTF8.self) }
                else if fieldNum == 6 { payload = String(decoding: slice, as: UTF8.self) }
            } else {
                break
            }
        }
        return payload.isEmpty ? nil : (ns, payload)
    }

    // MARK: - DLNA / UPnP SOAP

    private func castToDlna(device: DiscoveredCastDevice, mediaURL: URL, title: String, startSec: Double) async {
        let safeUrl = mediaURL.absoluteString
            .replacingOccurrences(of: "&", with: "&amp;")
        let safeTitle = title
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let didl = "&lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot; xmlns:upnp=&quot;urn:schemas-upnp-org:metadata-1-0/upnp/&quot;&gt;&lt;item id=&quot;0&quot; parentID=&quot;-1&quot; restricted=&quot;1&quot;&gt;&lt;dc:title&gt;\(safeTitle)&lt;/dc:title&gt;&lt;upnp:class&gt;object.item.videoItem&lt;/upnp:class&gt;&lt;res protocolInfo=&quot;http-get:*:video/mp4:*&quot;&gt;\(safeUrl)&lt;/res&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;"

        let setUriBody = "<InstanceID>0</InstanceID><CurrentURI>\(safeUrl)</CurrentURI><CurrentURIMetaData>\(didl)</CurrentURIMetaData>"
        await sendDlnaAction(device: device, action: "SetAVTransportURI", body: setUriBody)
        await sendDlnaAction(device: device, action: "Play", body: "<InstanceID>0</InstanceID><Speed>1</Speed>")

        castIsPlaying = true
        castStatusText = "Casting via DLNA to \(device.name)"
        if startSec > 5 {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            seek(to: startSec)
        }
    }

    private func sendDlnaAction(device: DiscoveredCastDevice, action: String, body: String) async {
        guard let url = device.controlURL else { return }
        let soap = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
              \(body)
            </u:\(action)>
          </s:Body>
        </s:Envelope>
        """
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(soap.utf8)
        _ = try? await URLSession.shared.data(for: req)
    }

    private nonisolated func sendDlnaSetVolume(device: DiscoveredCastDevice, level: Float) async {
        guard let url = device.renderingControlURL else { return }
        let desiredVol = Int(round(min(max(level, 0), 1) * 100.0))
        let soap = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:SetVolume xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1">
              <InstanceID>0</InstanceID>
              <Channel>Master</Channel>
              <DesiredVolume>\(desiredVol)</DesiredVolume>
            </u:SetVolume>
          </s:Body>
        </s:Envelope>
        """
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 2.5
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:RenderingControl:1#SetVolume\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(soap.utf8)
        _ = try? await URLSession.shared.data(for: req)
    }
}

import Foundation
import Network

enum ADBError: LocalizedError {
    case notConnected
    case connectionFailed(String)
    case protocolError(String)
    case authRejected
    case timeout

    var errorDescription: String? {
        switch self {
        case .notConnected: return "No TV connected. Tap the top bar to scan or connect."
        case .connectionFailed(let s): return "Connection failed: \(s)"
        case .protocolError(let s): return "ADB protocol error: \(s)"
        case .authRejected: return "TV did not authorize yet — approve the 'Allow USB debugging' popup on your TV screen and tap Connect again."
        case .timeout: return "ADB request timed out."
        }
    }
}

private struct ADBPacket {
    static let CNXN: UInt32 = 0x4e584e43
    static let AUTH: UInt32 = 0x48545541
    static let OPEN: UInt32 = 0x4e45504f
    static let OKAY: UInt32 = 0x59414b4f
    static let WRTE: UInt32 = 0x45545257
    static let CLSE: UInt32 = 0x45534c43

    let command: UInt32
    let arg0: UInt32
    let arg1: UInt32
    let payload: Data

    func serialize() -> Data {
        var check: UInt32 = 0
        for b in payload { check = check &+ UInt32(b) }
        var data = Data(capacity: 24 + payload.count)
        func put(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        put(command)
        put(arg0)
        put(arg1)
        put(UInt32(payload.count))
        put(check)
        put(command ^ 0xffffffff)
        data.append(payload)
        return data
    }
}

actor ADBClient {
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.finalflasher.tvpilot.adb", qos: .userInitiated)
    private var nextLocalId: UInt32 = 1
    private var rsaKey: ADBRSAKey?
    private(set) var isConnected: Bool = false
    private(set) var connectedBanner: String = ""

    func keyFingerprint() -> String {
        if rsaKey == nil { rsaKey = try? ADBRSAKey() }
        return rsaKey?.fingerprint ?? "Unavailable"
    }

    func resetAuthKey() {
        ADBRSAKey.resetKey()
        rsaKey = try? ADBRSAKey()
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        isConnected = false
        connectedBanner = ""
    }

    func connect(host: String, port: Int = 5555) async throws -> String {
        disconnect()
        if rsaKey == nil { rsaKey = try ADBRSAKey() }
        guard let key = rsaKey else { throw ADBError.connectionFailed("RSA key init failed") }

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw ADBError.connectionFailed("Invalid port \(port)")
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = conn

        try await waitForReady(conn, timeoutSeconds: 5.0)

        // Send CNXN
        let cnxnPayload = Data("host::features=shell_v2,cmd\0".utf8)
        let cnxn = ADBPacket(command: ADBPacket.CNXN, arg0: 0x01000000, arg1: 256 * 1024, payload: cnxnPayload)
        try await sendPacket(cnxn, on: conn)

        var sentSignature = false
        var sentPubKey = false

        while true {
            let pkt = try await readPacket(from: conn, timeoutSeconds: sentPubKey ? 25.0 : 6.0)
            switch pkt.command {
            case ADBPacket.CNXN:
                let banner = String(data: pkt.payload, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0\r\n ")) ?? "Android TV"
                self.isConnected = true
                self.connectedBanner = banner
                return banner
            case ADBPacket.AUTH:
                if pkt.arg0 == 1 { // ADB_AUTH_TOKEN
                    if !sentSignature {
                        let sig = try key.signToken(pkt.payload)
                        let authSig = ADBPacket(command: ADBPacket.AUTH, arg0: 2, arg1: 0, payload: sig)
                        try await sendPacket(authSig, on: conn)
                        sentSignature = true
                    } else if !sentPubKey {
                        let authPub = ADBPacket(command: ADBPacket.AUTH, arg0: 3, arg1: 0, payload: key.adbPublicKeyPayload)
                        try await sendPacket(authPub, on: conn)
                        sentPubKey = true
                    } else {
                        disconnect()
                        throw ADBError.authRejected
                    }
                }
            default:
                continue
            }
        }
    }

    func executeShell(
        _ command: String,
        onChunk: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        guard isConnected, let conn = connection else {
            throw ADBError.notConnected
        }
        let localId = nextLocalId
        nextLocalId &+= 1
        if nextLocalId == 0 { nextLocalId = 1 }

        let openPayload = Data("shell:\(command)\0".utf8)
        try await sendPacket(ADBPacket(command: ADBPacket.OPEN, arg0: localId, arg1: 0, payload: openPayload), on: conn)

        var remoteId: UInt32 = 0
        var fullOutput = Data()

        while true {
            let pkt = try await readPacket(from: conn, timeoutSeconds: 18.0)
            switch pkt.command {
            case ADBPacket.OKAY:
                if pkt.arg1 == localId && remoteId == 0 {
                    remoteId = pkt.arg0
                }
            case ADBPacket.WRTE:
                if pkt.arg1 == localId {
                    if remoteId == 0 { remoteId = pkt.arg0 }
                    fullOutput.append(pkt.payload)
                    if let chunk = String(data: pkt.payload, encoding: .utf8), !chunk.isEmpty {
                        onChunk?(chunk)
                    }
                    try await sendPacket(ADBPacket(command: ADBPacket.OKAY, arg0: localId, arg1: remoteId, payload: Data()), on: conn)
                }
            case ADBPacket.CLSE:
                if pkt.arg1 == localId || (remoteId != 0 && pkt.arg0 == remoteId) {
                    if remoteId != 0 {
                        try? await sendPacket(ADBPacket(command: ADBPacket.CLSE, arg0: localId, arg1: remoteId, payload: Data()), on: conn)
                    }
                    return String(data: fullOutput, encoding: .utf8) ?? ""
                }
            default:
                continue
            }
        }
    }

    // MARK: - Low-level NWConnection async framing

    private func waitForReady(_ conn: NWConnection, timeoutSeconds: Double) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var finished = false
            func finish(_ result: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                cont.resume(with: result)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let err):
                    finish(.failure(ADBError.connectionFailed(err.localizedDescription)))
                case .cancelled:
                    finish(.failure(ADBError.connectionFailed("Cancelled")))
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(ADBError.timeout))
            }
        }
    }

    private func sendPacket(_ pkt: ADBPacket, on conn: NWConnection) async throws {
        let data = pkt.serialize()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err = err {
                    cont.resume(throwing: ADBError.connectionFailed(err.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    private func readExact(_ count: Int, from conn: NWConnection, timeoutSeconds: Double) async throws -> Data {
        if count == 0 { return Data() }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let lock = NSLock()
            var finished = false
            func finish(_ result: Result<Data, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                cont.resume(with: result)
            }
            conn.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, err in
                if let err = err {
                    finish(.failure(ADBError.connectionFailed(err.localizedDescription)))
                } else if let data = data, data.count == count {
                    finish(.success(data))
                } else if isComplete {
                    finish(.failure(ADBError.connectionFailed("TV closed connection")))
                } else {
                    finish(.failure(ADBError.protocolError("Short read")))
                }
            }
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(ADBError.timeout))
            }
        }
    }

    private func readPacket(from conn: NWConnection, timeoutSeconds: Double) async throws -> ADBPacket {
        let header = try await readExact(24, from: conn, timeoutSeconds: timeoutSeconds)
        func u32(_ offset: Int) -> UInt32 {
            header.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
                $0.load(as: UInt32.self).littleEndian
            }
        }
        let cmd = u32(0)
        let arg0 = u32(4)
        let arg1 = u32(8)
        let len = Int(u32(12))
        let magic = u32(20)
        guard magic == (cmd ^ 0xffffffff), len >= 0, len <= 1024 * 1024 else {
            throw ADBError.protocolError("Corrupt ADB packet header")
        }
        let payload = try await readExact(len, from: conn, timeoutSeconds: timeoutSeconds)
        return ADBPacket(command: cmd, arg0: arg0, arg1: arg1, payload: payload)
    }
}

import CryptoKit
import Foundation
import Network

/// A WebSocket server on 127.0.0.1, for tests that drive the real `SignalingClient` over a real
/// `URLSession`. It answers each upgrade with the HTTP status the test chooses (101 admits it)
/// and answers JSON-RPC requests on admitted sockets.
///
/// Built on a plain TCP `NWListener` with its own upgrade and frame handling: the server side of
/// `NWProtocolWebSocket` shows neither the request's path and query (where the SDK sends
/// `uniqueId` and `recover`) nor lets a rejection choose its HTTP status.
///
/// Every callback runs on the server's own serial queue. The test sets `upgradeStatus` and
/// `respond` before the client connects.
final class LocalWebSocketServer: @unchecked Sendable {

    /// One WebSocket upgrade request, in the order the server received them.
    struct Request: CustomStringConvertible {
        /// 0 for the first upgrade request, 1 for the next, and so on.
        let index: Int
        /// The request target: the path and the query.
        let target: String

        /// The value of the query parameter `name`, or nil when it is absent.
        func query(_ name: String) -> String? {
            return URLComponents(string: "http://127.0.0.1\(target)")?.queryItems?.first(where: { $0.name == name })?.value
        }

        var description: String {
            return "#\(index) recover=\(query("recover") ?? "nil") uniqueId=\(query("uniqueId") ?? "nil")"
        }
    }

    /// One JSON-RPC message an admitted socket sent.
    struct Message {
        /// Index of the upgrade request the socket was admitted on.
        let request: Int
        let method: String
    }

    private static let acceptGuid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    private let queue = DispatchQueue(label: "LocalWebSocketServer")
    private let listener: NWListener
    private let lock = NSLock()
    private var upgradeStatusRule: @Sendable (Request) -> Int = { _ in 101 }
    private var respondRule: @Sendable (String) -> Any? = { _ in [String: Any]() }
    private var receivedRequests: [Request] = []
    private var receivedMessages: [Message] = []
    private var connections: [NWConnection] = []

    init() throws {
        let parameters = NWParameters.tcp
        // Loopback only: nothing outside the test process's host can reach it
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// The HTTP status each upgrade request is answered with; 101 admits it. Admits every request
    /// unless set.
    func setUpgradeStatus(_ rule: @escaping @Sendable (Request) -> Int) {
        lock.lock()
        upgradeStatusRule = rule
        lock.unlock()
    }

    /// The `result` of each JSON-RPC request by method, as a JSON object (a dictionary), or nil to
    /// leave the request unanswered. Answers `{}` to every request unless set.
    func setRespond(_ rule: @escaping @Sendable (String) -> Any?) {
        lock.lock()
        respondRule = rule
        lock.unlock()
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return receivedRequests
    }

    var messages: [Message] {
        lock.lock()
        defer { lock.unlock() }
        return receivedMessages
    }

    /// Starts listening and returns the port once the listener is ready.
    func start(timeout: TimeInterval = 10) async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let resumed = LockedBox(false)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                let result: Result<UInt16, Error>?
                switch state {
                case .ready:
                    if let port = self?.listener.port?.rawValue {
                        result = .success(port)
                    } else {
                        result = .failure(LocalWebSocketServerError.noPort)
                    }
                case .failed(let error), .waiting(let error):
                    // Waiting means it cannot listen now (no usable interface): fail rather than hang
                    result = .failure(error)
                case .cancelled:
                    result = .failure(LocalWebSocketServerError.cancelled)
                default:
                    result = nil
                }
                guard let result, !resumed.value else {
                    return
                }
                resumed.value = true
                continuation.resume(with: result)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let open = connections
        connections.removeAll()
        lock.unlock()
        for connection in open {
            connection.cancel()
        }
    }

    // MARK: - Upgrade

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.start(queue: queue)
        readUpgrade(connection, buffer: [])
    }

    private func readUpgrade(_ connection: NWConnection, buffer: [UInt8]) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                return
            }
            var bytes = buffer
            if let data {
                bytes.append(contentsOf: data)
            }
            if let end = Self.endOfHead(bytes) {
                let head = String(decoding: bytes[..<end], as: UTF8.self)
                self.handleUpgrade(connection, head: head, rest: Array(bytes[(end + 4)...]))
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.readUpgrade(connection, buffer: bytes)
            }
        }
    }

    /// Index of the "\r\n\r\n" that ends the HTTP head.
    private static func endOfHead(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else {
            return nil
        }
        for i in 0...(bytes.count - 4) where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            return i
        }
        return nil
    }

    private func handleUpgrade(_ connection: NWConnection, head: String, rest: [UInt8]) {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.components(separatedBy: " ") ?? []
        let target = requestLine.count >= 2 ? requestLine[1] : "/"
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                continue
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        lock.lock()
        let request = Request(index: receivedRequests.count, target: target)
        receivedRequests.append(request)
        let rule = upgradeStatusRule
        lock.unlock()
        let status = rule(request)

        guard status == 101, let key = headers["sec-websocket-key"] else {
            // A refused upgrade: the status, no body, and the connection closed
            let response = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + Self.acceptGuid).utf8))).base64EncodedString()
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
        readFrames(connection, request: request.index, buffer: rest)
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 403: return "Forbidden"
        case 409: return "Conflict"
        case 503: return "Service Unavailable"
        default: return "Refused"
        }
    }

    // MARK: - Frames

    private func readFrames(_ connection: NWConnection, request: Int, buffer: [UInt8]) {
        var bytes = buffer
        while let frame = Self.takeFrame(&bytes) {
            switch frame.opcode {
            case 0x1:
                handleText(connection, request: request, text: String(decoding: frame.payload, as: UTF8.self))
            case 0x8:
                // Close: answer it, then drop the connection
                send(connection, opcode: 0x8, payload: [])
                connection.cancel()
                return
            case 0x9:
                send(connection, opcode: 0xA, payload: frame.payload)
            default:
                break
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                return
            }
            if let data {
                bytes.append(contentsOf: data)
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.readFrames(connection, request: request, buffer: bytes)
        }
    }

    /// Removes one whole frame from the front of `bytes` and returns it unmasked; nil (leaving
    /// `bytes` alone) until a whole frame has arrived. The client sends every message in one frame.
    private static func takeFrame(_ bytes: inout [UInt8]) -> (opcode: UInt8, payload: [UInt8])? {
        guard bytes.count >= 2 else {
            return nil
        }
        let opcode = bytes[0] & 0x0F
        let masked = bytes[1] & 0x80 != 0
        var length = Int(bytes[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard bytes.count >= 4 else {
                return nil
            }
            length = Int(bytes[2]) << 8 | Int(bytes[3])
            offset = 4
        } else if length == 127 {
            guard bytes.count >= 10 else {
                return nil
            }
            length = (2..<10).reduce(0) { $0 << 8 | Int(bytes[$1]) }
            offset = 10
        }
        let maskLength = masked ? 4 : 0
        guard bytes.count >= offset + maskLength + length else {
            return nil
        }
        let mask = masked ? Array(bytes[offset..<(offset + 4)]) : [0, 0, 0, 0]
        let start = offset + maskLength
        var payload = Array(bytes[start..<(start + length)])
        for i in payload.indices {
            payload[i] ^= mask[i % 4]
        }
        bytes.removeFirst(start + length)
        return (opcode, payload)
    }

    private func handleText(_ connection: NWConnection, request: Int, text: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let method = object["method"] as? String else {
            return
        }
        lock.lock()
        receivedMessages.append(Message(request: request, method: method))
        let rule = respondRule
        lock.unlock()
        // A notification (no id) gets no reply
        guard let id = object["id"], let result = rule(method) else {
            return
        }
        let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else {
            return
        }
        send(connection, opcode: 0x1, payload: Array(data))
        // The gateway sends the session's ready once the setup is answered
        if method == "setMediaPreferences" {
            send(connection, opcode: 0x1, payload: Array("{\"jsonrpc\":\"2.0\",\"method\":\"ready\",\"params\":{}}".utf8))
        }
    }

    /// Sends one unmasked frame (a server never masks).
    private func send(_ connection: NWConnection, opcode: UInt8, payload: [UInt8]) {
        var frame: [UInt8] = [0x80 | opcode]
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            frame.append(126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xFF))
        } else {
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((payload.count >> shift) & 0xFF))
            }
        }
        frame.append(contentsOf: payload)
        connection.send(content: Data(frame), completion: .contentProcessed { _ in })
    }
}

enum LocalWebSocketServerError: Error {
    case noPort
    case cancelled
}

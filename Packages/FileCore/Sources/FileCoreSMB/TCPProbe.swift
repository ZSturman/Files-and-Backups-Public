import FileCore
import Foundation
import Network

/// Confirms a TCP connection can be opened before an SMB session is attempted,
/// so an unreachable host (asleep PC, wrong address, Tailscale down, Local
/// Network access denied) is reported as such rather than as a login failure.
public enum TCPProbe {
    public static func check(host: String, port: Int, timeout: TimeInterval) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw FileCoreError.invalidConfiguration("invalid port \(port)")
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "FileCoreSMB.TCPProbe")
        let gate = ResumeGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                @Sendable func finish(_ result: Result<Void, any Error>) {
                    guard gate.claim() else { return }
                    connection.cancel()
                    continuation.resume(with: result)
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        finish(.success(()))
                    case .failed(let error):
                        finish(.failure(FileCoreError.unreachable("\(host):\(port) — \(reason(error))")))
                    case .waiting(let error):
                        // Waiting means no usable path: refused, no route, or
                        // Local Network permission denied on iOS.
                        finish(.failure(FileCoreError.unreachable("\(host):\(port) — \(reason(error)). Check the address, that the computer is awake, and Local Network access in \(settingsName)")))
                    case .cancelled:
                        finish(.failure(FileCoreError.cancelled))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    finish(.failure(FileCoreError.unreachable("\(host):\(port) did not respond within \(Int(timeout)) seconds")))
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Whether an SMB2/3 server answers at all: sends the protocol greeting (NEGOTIATE, no user name or
    /// password). A server that is still starting, or a port forwarder with nothing behind it, accepts
    /// the TCP connection but does not answer, which libsmb2 cannot tell from a rejected password.
    public static func answersSMB(host: String, port: Int, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "FileCoreSMB.SMBProbe")
        let gate = ResumeGate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            @Sendable func finish(_ answer: Bool) {
                guard gate.claim() else { return }
                connection.cancel()
                continuation.resume(returning: answer)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: negotiateRequest, completion: .contentProcessed { if $0 != nil { finish(false) } })
                    // 4 bytes of framing, then the protocol mark every SMB2/3 reply starts with.
                    connection.receive(minimumIncompleteLength: 8, maximumLength: 1024) { data, _, _, _ in
                        finish(data.map { Array($0.dropFirst(4).prefix(4)) == [0xFE, 0x53, 0x4D, 0x42] } ?? false)
                    }
                case .failed, .waiting, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    /// SMB2 NEGOTIATE offering dialects 2.0.2 and 2.1. Any SMB2/3 server replies, even one that refuses both.
    static let negotiateRequest: Data = {
        var body = Data([0xFE, 0x53, 0x4D, 0x42, 64, 0]) + Data(count: 8) + Data([1, 0]) + Data(count: 48)
        body += Data([36, 0, 2, 0, 1, 0]) + Data(count: 30) + Data([0x02, 0x02, 0x10, 0x02])
        return Data([0, 0, 0, UInt8(body.count)]) + body
    }()

    public static var settingsName: String {
        #if os(macOS)
        "System Settings"
        #else
        "Settings"
        #endif
    }

    /// "Connection refused" instead of "The operation couldn’t be completed. (Network.NWError error 61 …)".
    static func reason(_ error: NWError) -> String {
        guard case .posix(let code) = error else { return error.localizedDescription }
        return String(cString: strerror(code.rawValue))
    }
}

private final class ResumeGate: @unchecked Sendable {
    private var claimed = false
    private let lock = NSLock()

    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}

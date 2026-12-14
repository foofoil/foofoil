import Darwin
import Foundation

/// 认证结果来自本机 OpenSSH 的日志管道，远端输出和欢迎横幅不参与密码保存判定。
@MainActor
final class TerminalSSHDiagnostics {
    nonisolated static let logPatterns = "sshconnect2.c:ssh_userauth2():*,sshconnect2.c:input_userauth_failure():*"

    enum LogLine: Equatable {
        case visible
        case internalMessage
        case passwordAccepted
        case authenticated(usingPassword: Bool)
    }

    let path: String
    private let fd: Int32
    private let source: DispatchSourceRead
    private let handleLine: (Data) -> Void
    private var partial = Data()

    init(directory: String, handleLine: @escaping (Data) -> Void) throws {
        self.handleLine = handleLine
        path = directory + "/log"
        guard mkfifo(path, 0o600) == 0 else { throw AgentTransportFailure(code: "ENDPOINT_UNAVAILABLE") }
        fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw AgentTransportFailure(code: "ENDPOINT_UNAVAILABLE") }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        let reader = fd
        source.setCancelHandler { Darwin.close(reader) }
        source.setEventHandler { [weak self] in self?.drain() }
        source.resume()
    }

    deinit { source.cancel() }

    func drain() {
        var buffer = [UInt8](repeating: 0, count: 4_096)
        for _ in 0..<16 {
            let count = Darwin.read(fd, &buffer, buffer.count)
            guard count > 0 else { return }
            for byte in buffer.prefix(count) {
                partial.append(byte)
                if byte == 0x0a {
                    let line = partial
                    partial.removeAll(keepingCapacity: true)
                    handleLine(line)
                }
            }
            if partial.count > 8_192 { partial.removeAll(keepingCapacity: true) }
        }
    }

    static func classify(_ line: String, pid: pid_t) -> LogLine {
        let prefixes = ["sshconnect2.c:ssh_userauth2():", "sshconnect2.c:input_userauth_failure():"]
        guard let prefix = prefixes.first(where: { line.hasPrefix($0) || line.hasPrefix("debug1: " + $0)
            || line.hasPrefix("debug2: " + $0) || line.hasPrefix("debug3: " + $0) }),
              let tag = line.range(of: " (bin=/usr/bin/ssh, pid=\(pid)): ")
                  ?? line.range(of: " (bin=ssh, pid=\(pid)): ") else { return .visible }
        let message = line[tag.upperBound...].trimmingCharacters(in: .newlines)
        if prefix == prefixes[0], message.hasPrefix("Authenticated to "), message.hasSuffix("\".") {
            return .authenticated(usingPassword: message.hasSuffix(" using \"password\"."))
        }
        if prefix == prefixes[1], message == "Authenticated using \"password\" with partial success." {
            return .passwordAccepted
        }
        return .internalMessage
    }
}

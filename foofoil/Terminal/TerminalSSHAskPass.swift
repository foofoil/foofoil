import Darwin
import Foundation

/// OpenSSH 单独启动此入口。只有原始 SSH 进程的密码提示才交给应用。
nonisolated enum TerminalSSHAskPass {
    static let socketEnvironmentKey = "FOOFOIL_SSH_ASKPASS_SOCKET"
    static let maximumPasswordBytes = 1_023

    enum Reply: UInt8 {
        case terminal, password, cancel
    }

    static func isValidPassword(_ password: String) -> Bool {
        !password.isEmpty && password.utf8.count <= maximumPasswordBytes
            && !password.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 })
    }

    static func accountPasswordHost(in prompt: String, username: String) -> String? {
        guard prompt.hasPrefix(username + "@"), prompt.hasSuffix("'s password: ") else { return nil }
        let host = prompt.dropFirst(username.count + 1).dropLast("'s password: ".count)
        // OpenSSH 给 keyboard-interactive 提示加括号前缀，服务端提示不能进入此分支。
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return String(host)
    }

    static func interactivePasswordHost(in prompt: String, username: String) -> String? {
        // 只接受 OpenSSH 加上的主机前缀和常见 PAM 密码提示。任意挑战仍交给终端。
        let prefix = "(\(username)@"
        guard prompt.hasPrefix(prefix) else { return nil }
        let message = prompt.dropFirst(prefix.count)
        guard let end = message.firstIndex(of: ")") else { return nil }
        let host = message[..<end]
        let challenge = message[message.index(after: end)...].trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace }),
              challenge.caseInsensitiveCompare("Password:") == .orderedSame else { return nil }
        return String(host)
    }

    static func run(path: String, prompt: String) -> Never {
        let hint = ProcessInfo.processInfo.environment["SSH_ASKPASS_PROMPT"]
        if hint == "none" {
            // 安全密钥的触摸通知仍显示在原终端上。
            try? FileHandle.standardError.write(contentsOf: Data(("\r" + prompt + "\r\n").utf8))
            exit(EXIT_SUCCESS)
        }
        do {
            if hint == nil {
                let reply = try exchange(path: path, prompt: prompt)
                switch reply.first.flatMap(Reply.init(rawValue:)) {
                case .password:
                    try FileHandle.standardOutput.write(contentsOf: reply.dropFirst())
                    exit(EXIT_SUCCESS)
                case .terminal: break
                default: exit(EXIT_FAILURE)
                }
            }
            // 主机指纹、跳板机、私钥口令和其他交互式挑战沿用 SSH 的 TTY。
            let echo = hint == "confirm" || prompt.hasSuffix("(yes/no/[fingerprint])? ")
            var buffer = [CChar](repeating: 0, count: maximumPasswordBytes + 1)
            let answer = buffer.withUnsafeMutableBufferPointer { bytes -> Data? in
                guard let base = bytes.baseAddress,
                      readpassphrase(prompt, base, bytes.count, RPP_REQUIRE_TTY | (echo ? RPP_ECHO_ON : RPP_ECHO_OFF)) != nil else { return nil }
                defer { _ = memset_s(base, bytes.count, 0, bytes.count) }
                return Data(bytes: base, count: strlen(base))
            }
            guard let answer else { exit(EXIT_FAILURE) }
            try FileHandle.standardOutput.write(contentsOf: answer)
            exit(EXIT_SUCCESS)
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    private static func exchange(path: String, prompt: String) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentTransportFailure(code: "ENDPOINT_UNAVAILABLE") }
        defer { Darwin.close(fd) }
        AgentSocketIO.configure(fd, seconds: 5)
        var address = try AgentSocketIO.address(path)
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        } }
        guard connected == 0, sameUser(fd) else { throw AgentTransportFailure(code: "ENDPOINT_UNAVAILABLE") }
        try AgentSocketIO.write(Data(prompt.utf8), to: fd)
        AgentSocketIO.configure(fd, seconds: 600)
        return try AgentSocketIO.read(fd, limit: maximumPasswordBytes + 1, deadline: .now.addingTimeInterval(600))
    }

    fileprivate static func sameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }
}

nonisolated final class TerminalSSHAskPassListener {
    let path: String
    let directory: String
    private let source: DispatchSourceRead

    init(handler: @escaping @MainActor @Sendable (Client, String, pid_t) -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ff-ssh-\(UUID().uuidString.prefix(12))")
        directory = root.path
        path = root.appendingPathComponent("s").path
        var address = try AgentSocketIO.address(path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = listener >= 0 && withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        } }
        guard bound, chmod(path, 0o600) == 0, listen(listener, 4) == 0,
              fcntl(listener, F_SETFL, O_NONBLOCK) == 0, fcntl(listener, F_SETFD, FD_CLOEXEC) == 0 else {
            if listener >= 0 { Darwin.close(listener) }
            try? FileManager.default.removeItem(at: root)
            throw AgentTransportFailure(code: "ENDPOINT_UNAVAILABLE")
        }
        let queue = DispatchQueue(label: "com.foofoil.ssh.askpass")
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setCancelHandler { Darwin.close(listener); try? FileManager.default.removeItem(at: root) }
        source.setEventHandler {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            let client = Client(fd: fd, queue: queue)
            // Darwin 的 accept 会继承监听端的非阻塞标记；等助手写入完整请求。
            guard fcntl(fd, F_SETFL, 0) == 0 else { return }
            AgentSocketIO.configure(fd, seconds: 2)
            guard let parent = client.peerParentPID(),
                  let data = try? AgentSocketIO.read(fd, limit: 16_384, deadline: .now.addingTimeInterval(2)),
                  let prompt = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in handler(client, prompt, parent) }
        }
        source.resume()
    }

    deinit { source.cancel() }

    final class Client: Sendable {
        private let fd: Int32
        private let queue: DispatchQueue

        fileprivate init(fd: Int32, queue: DispatchQueue) {
            self.fd = fd
            self.queue = queue
        }

        deinit { Darwin.close(fd) }

        fileprivate func peerParentPID() -> pid_t? {
            guard TerminalSSHAskPass.sameUser(fd) else { return nil }
            var pid: pid_t = 0
            var size = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 1 else { return nil }
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else { return nil }
            return pid_t(info.pbi_ppid)
        }

        func respond(_ reply: TerminalSSHAskPass.Reply, password: String? = nil) {
            queue.async { [self] in
                var data = Data([reply.rawValue])
                if let password { data.append(contentsOf: password.utf8) }
                try? AgentSocketIO.write(data, to: fd)
            }
        }
    }
}

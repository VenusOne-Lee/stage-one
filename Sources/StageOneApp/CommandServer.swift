import Foundation
import StageOneCore

/// SO-100: the app side of the `stage` CLI. A Unix domain socket at `IPC.socketPath`
/// (mode 0600, so only this user can talk to it). One request per connection: the CLI
/// writes a JSON `Command` and a newline, the app answers with a JSON `CommandReply`.
final class CommandServer: @unchecked Sendable {
    static let shared = CommandServer()

    private let lock = NSLock()
    private var listener: Int32 = -1

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard listener < 0 else { return }
        let path = IPC.socketPath
        try? FileManager.default.createDirectory(at: IPC.supportDirectory, withIntermediateDirectories: true)
        unlink(path)

        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(s); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, len) }
        }
        guard bound == 0, listen(s, 8) == 0 else { close(s); return }
        chmod(path, 0o600)
        listener = s
        Thread.detachNewThread { [self] in acceptLoop(s) }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard listener >= 0 else { return }
        close(listener)
        listener = -1
        unlink(IPC.socketPath)
    }

    private func acceptLoop(_ s: Int32) {
        while true {
            let client = accept(s, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return  // listener closed
            }
            serve(client)
        }
    }

    /// SO-121: asks in a toast before an MCP tool changes the desk, unless the user allowed
    /// that tool for good. Waits here, off the main thread, for up to 20 seconds.
    private static func confirmThenRun(tool: String, _ command: Command) -> CommandReply {
        let allowed = DispatchQueue.main.sync { MainActor.assumeIsolated { Preferences.shared.mcpAllowed.contains(tool) } }
        if !allowed {
            let answer = Answer()
            DispatchQueue.main.sync { MainActor.assumeIsolated { MCPConfirm.ask(tool: tool, command, answer: answer) } }
            guard answer.wait(seconds: 20) else {
                return .fail("Not allowed: nobody pressed Allow in Stage One. The user can allow \(tool) for good in Stage One › Settings › Integrations.")
            }
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { CommandRouter.run(command) } }
    }

    /// SO-142: context and find read window text and pictures, which is async.
    private static func readsWindows(_ c: Command) -> Bool {
        switch c {
        case .context, .find: return true
        default: return false
        }
    }

    /// Runs an async command on the main actor and waits here, off the main thread.
    private static func runAndWait(_ command: Command) -> CommandReply {
        let box = ReplyBox()
        Task { @MainActor in box.set(await CommandRouter.runAsync(command)) }
        return box.wait(seconds: 20) ?? .fail("Stage One took too long to read the windows.")
    }

    final class ReplyBox: @unchecked Sendable {
        private let sem = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var reply: CommandReply?

        func set(_ r: CommandReply) {
            lock.lock(); reply = r; lock.unlock()
            sem.signal()
        }

        func wait(seconds: Double) -> CommandReply? {
            _ = sem.wait(timeout: .now() + seconds)
            lock.lock(); defer { lock.unlock() }
            return reply
        }
    }

    /// One yes/no answer, given on the main thread and awaited on the socket thread.
    final class Answer: @unchecked Sendable {
        private let sem = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var yes = false

        func allow() {
            lock.lock(); yes = true; lock.unlock()
            sem.signal()
        }

        func wait(seconds: Double) -> Bool {
            _ = sem.wait(timeout: .now() + seconds)
            lock.lock(); defer { lock.unlock() }
            return yes
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while data.count < 1 << 20 {
            let n = read(client, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
            if buf[..<n].contains(10) { break }
        }
        if let nl = data.firstIndex(of: 10) { data = data[..<nl] }

        let reply: CommandReply
        if let command = try? IPC.decode(Command.self, Data(data)) {
            if case .ask(let tool, let inner) = command {
                reply = Self.confirmThenRun(tool: tool, inner)
            } else if Self.readsWindows(command) {
                reply = Self.runAndWait(command)
            } else {
                reply = DispatchQueue.main.sync { MainActor.assumeIsolated { CommandRouter.run(command) } }
            }
        } else {
            reply = .fail("Stage One couldn't read that request. Is the CLI the same version as the app?")
        }
        guard var out = try? IPC.encode(reply) else { return }
        out.append(10)
        out.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(client, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { break }
                off += n
            }
        }
    }
}

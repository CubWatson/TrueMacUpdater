import Foundation

/// The outcome of running an external command.
public struct ShellResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    /// The time limit in seconds, when the command was stopped for running past it.
    public var timedOut: TimeInterval?

    init(status: Int32, stdout: String, stderr: String, timedOut: TimeInterval? = nil) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var ok: Bool { status == 0 && timedOut == nil }

    /// The most useful single line to show a person when a command failed.
    public var failureSummary: String {
        if let timedOut {
            let limit = timedOut < 120 ? "\(Int(timedOut)) seconds" : "\(Int(timedOut / 60)) minutes"
            return "It didn’t finish within \(limit), so it was stopped."
        }
        let lines = (stderr + "\n" + stdout)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let explicit = lines.last(where: { $0.hasPrefix("Error:") || $0.lowercased().hasPrefix("error:") }) {
            return explicit
        }
        return lines.last ?? "Command exited with status \(status)"
    }
}

/// Runs external commands with streamed output. Never uses a shell, so arguments are never re-parsed.
public enum Shell {
    /// Directories searched for tools. A GUI app launched from Finder gets a bare PATH, so this is explicit.
    public static let searchPath = [
        "/opt/homebrew/bin", "/opt/homebrew/sbin",
        "/usr/local/bin", "/usr/local/sbin",
        "/usr/bin", "/bin", "/usr/sbin", "/sbin",
    ]

    /// Finds an executable by name in `searchPath`, then in the inherited PATH.
    public static func locate(_ tool: String) -> String? {
        let inherited = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
        for dir in searchPath + inherited {
            let candidate = (dir as NSString).appendingPathComponent(tool)
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// The environment every child process gets.
    public static func baseEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let inherited = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        env["PATH"] = (searchPath + inherited).filter { seen.insert($0).inserted }.joined(separator: ":")
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"
        // TrueMacUpdater runs `brew update` itself, once per check, so individual commands must not repeat it.
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["HOMEBREW_NO_COLOR"] = "1"
        env["NO_COLOR"] = "1"
        env["NPM_CONFIG_UPDATE_NOTIFIER"] = "false"
        env["NPM_CONFIG_FUND"] = "false"
        return env
    }

    /// Runs `executable` and waits for it to exit.
    ///
    /// - Parameters:
    ///   - environment: Extra variables layered over `baseEnvironment()`.
    ///   - directory: The folder to run in. Matters for tools that read settings from it.
    ///   - timeout: Stops the process if it runs longer than this, by force if it won't stop when asked.
    ///   - onLine: Called for every line of output (stdout and stderr) as it arrives.
    @discardableResult
    public static func run(
        _ executable: String,
        _ arguments: [String] = [],
        environment: [String: String] = [:],
        directory: String? = nil,
        timeout: TimeInterval? = nil,
        onLine: (@Sendable (String) -> Void)? = nil
    ) async -> ShellResult {
        let process = Process()
        let box = ProcessBox(process)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ShellResult, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    process.executableURL = URL(fileURLWithPath: executable)
                    process.arguments = arguments
                    process.environment = baseEnvironment().merging(environment) { _, new in new }
                    if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
                    // Nothing may ever block waiting for keyboard input.
                    process.standardInput = FileHandle.nullDevice

                    let outPipe = Pipe(), errPipe = Pipe()
                    process.standardOutput = outPipe
                    process.standardError = errPipe

                    do {
                        try process.run()
                    } catch {
                        continuation.resume(returning: ShellResult(
                            status: 127, stdout: "",
                            stderr: "Could not run \(executable): \(error.localizedDescription)"))
                        return
                    }
                    if box.cancelled { process.terminate() }

                    let outBuffer = DataBuffer(), errBuffer = DataBuffer()
                    let readers = DispatchGroup()
                    for (pipe, buffer) in [(outPipe, outBuffer), (errPipe, errBuffer)] {
                        readers.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            var splitter = LineSplitter()
                            let handle = pipe.fileHandleForReading
                            while true {
                                let chunk = handle.availableData
                                if chunk.isEmpty || !buffer.append(chunk) { break }
                                if let onLine { splitter.feed(chunk).forEach(onLine) }
                            }
                            if let onLine { splitter.flush().forEach(onLine) }
                            readers.leave()
                        }
                    }

                    let expired = Flag()
                    var timers: [DispatchWorkItem] = []
                    if let timeout {
                        let ask = DispatchWorkItem {
                            guard process.isRunning else { return }
                            expired.raise()
                            process.terminate()
                        }
                        let force = DispatchWorkItem {
                            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        }
                        timers = [ask, force]
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: ask)
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 5, execute: force)
                    }

                    process.waitUntilExit()
                    timers.forEach { $0.cancel() }

                    // The output normally ends with the process. When something it started in the
                    // background still holds the pipe, the output never "ends": stop reading once
                    // it has been silent for a moment.
                    var seen = -1
                    while readers.wait(timeout: .now() + 2) == .timedOut {
                        let size = outBuffer.count + errBuffer.count
                        if size == seen { break }
                        seen = size
                    }
                    let (stdout, stderr) = (outBuffer.finish(), errBuffer.finish())

                    continuation.resume(returning: ShellResult(
                        status: process.terminationStatus, stdout: stdout, stderr: stderr,
                        timedOut: expired.isRaised ? timeout : nil))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// Lets a cancellation handler reach the running process safely.
private final class ProcessBox: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var isCancelled = false

    init(_ process: Process) { self.process = process }

    var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return isCancelled
    }

    func cancel() {
        lock.lock(); isCancelled = true; lock.unlock()
        if process.isRunning { process.terminate() }
    }
}

/// A yes/no that one thread sets and another reads.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    func raise() { lock.lock(); raised = true; lock.unlock() }
    var isRaised: Bool { lock.lock(); defer { lock.unlock() }; return raised }
}

private final class DataBuffer: @unchecked Sendable {
    private var data = Data()
    private var finished = false
    private let lock = NSLock()

    /// Adds output. Returns false once the result has been handed over: later output is dropped.
    func append(_ chunk: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return false }
        data.append(chunk)
        return true
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return data.count
    }

    /// Closes the buffer and returns everything in it.
    func finish() -> String {
        lock.lock(); defer { lock.unlock() }
        finished = true
        return String(decoding: data, as: UTF8.self)
    }
}

/// Turns a byte stream into clean display lines. Treats `\r` as a line break so progress bars
/// become a sequence of lines rather than one enormous one.
struct LineSplitter {
    private var pending = Data()

    mutating func feed(_ chunk: Data) -> [String] {
        pending.append(chunk)
        var lines: [String] = []
        while let index = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = pending[pending.startIndex..<index]
            pending.removeSubrange(pending.startIndex...index)
            if let line = Self.clean(lineData) { lines.append(line) }
        }
        return lines
    }

    mutating func flush() -> [String] {
        defer { pending.removeAll() }
        return Self.clean(pending).map { [$0] } ?? []
    }

    private static func clean(_ data: Data) -> String? {
        let text = stripANSI(String(decoding: data, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Removes terminal colour and cursor escape sequences.
    static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        var result = ""
        var iterator = text.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            guard scalar == "\u{1B}" else { result.unicodeScalars.append(scalar); continue }
            guard let next = iterator.next() else { break }
            guard next == "[" else { continue }
            // CSI sequence: parameters, then one final byte in @...~
            while let part = iterator.next() {
                if (0x40...0x7E).contains(part.value) { break }
            }
        }
        return result
    }
}

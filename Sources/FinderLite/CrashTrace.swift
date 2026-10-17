import AppKit
import Foundation
import FinderLiteCore

/// Writes one precomputed buffer with a raw file descriptor.
///
/// Top level and fileprivate on purpose: it is called from a signal handler, where allocating is not
/// allowed, so it takes bytes that were built earlier and only calls write().
fileprivate func crashWriteAll(_ fd: Int32, _ bytes: [CChar]) {
    bytes.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        var offset = 0
        let total = strlen(base)
        while offset < total {
            let written = write(fd, base + offset, total - offset)
            if written <= 0 { break }
            offset += written
        }
    }
}

/// The signal handler itself.
///
/// A top level function, not a closure: a closure that references anything outside itself cannot be
/// converted to the C function pointer that signal() wants, and this one has to read the shared
/// buffers. Only open, write and close run here, on bytes prepared before the crash.
fileprivate func crashSignalHandler(_ s: Int32) {
    let fd = crashLogPath.withUnsafeBufferPointer { buf -> Int32 in
        guard let path = buf.baseAddress else { return -1 }
        return open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    }
    if fd >= 0 {
        crashWriteAll(fd, crashLineBytes)
        for (number, name) in crashSignalNames where number == s {
            crashWriteAll(fd, name)
            break
        }
        crashWriteAll(fd, Array(")\n".utf8CString))
        close(fd)
    }
    signal(s, SIG_DFL)
    raise(s)
}

// Shared with the handler above, so fileprivate rather than private.
fileprivate var crashLogPath: [CChar] = []
fileprivate var crashLineBytes: [CChar] = Array("crash: died during startup (".utf8CString)
fileprivate let crashSignalNames: [(Int32, [CChar])] = [
    (SIGSEGV, Array("SIGSEGV".utf8CString)),
    (SIGABRT, Array("SIGABRT".utf8CString)),
    (SIGBUS, Array("SIGBUS".utf8CString)),
    (SIGILL, Array("SIGILL".utf8CString)),
    (SIGTRAP, Array("SIGTRAP".utf8CString)),
    (SIGFPE, Array("SIGFPE".utf8CString)),
]

/// The uncaught exception handler. Also top level, for the same reason as the signal handler.
fileprivate func crashExceptionHandler(_ exception: NSException) {
    CrashTrace.record("crash: exception \(exception.name.rawValue) \(exception.reason ?? "") during \(CrashTrace.currentStep)")
    for frame in exception.callStackSymbols.prefix(12) {
        CrashTrace.record("crash:   \(frame)")
    }
}

/// A launch trace that survives a hard crash.
///
/// This exists because of a specific failure: the app crashed on a machine running a macOS two major
/// versions newer than the one it was built and tested on, the user could not find a crash report,
/// and the app gave no other clue. The window appeared and then the process died.
///
/// So the app now keeps its own log. Every step writes one line and closes the file immediately, so
/// nothing sits in a buffer waiting to be lost. Signal handlers and an uncaught exception handler
/// append the signal and the step that was running. On the next launch the previous run's crash line
/// is read back and shown on the first screen, which means the user only has to read a sentence off
/// the screen instead of hunting for a report in a folder they cannot find.
enum CrashTrace {
    private static let logQueue = DispatchQueue(label: "xyz.dailybuild.finderlite.trace")

    /// The step most recently started, so the exception handler can name it.
    fileprivate static var currentStep = "startup"

    static var fileURL: URL { Paths.supportDir.appendingPathComponent("launch.log") }

    /// The previous run's crash, if it left one. Set by `beginRun()`.
    private(set) static var previousCrash: String?

    /// Call once, before anything else. Reads the previous run's crash and starts a fresh log.
    @discardableResult
    static func beginRun() -> String? {
        previousCrash = lastCrashLine()
        try? FileManager.default.removeItem(at: fileURL)
        crashLogPath = Array(fileURL.path.utf8CString)
        return previousCrash
    }

    /// The last crash line in the log, which is the one worth showing.
    static func lastCrashLine() -> String? {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").last { $0.hasPrefix("crash") }.map(String.init)
    }

    /// Marks the start of a step. Cheap enough to call liberally: this runs a handful of times.
    static func step(_ name: String) {
        currentStep = name
        crashLineBytes = Array("crash: died during \(name) (".utf8CString)
        append("step \(stamp()) \(name)")
    }

    static func note(_ text: String) { append("note \(stamp()) \(text)") }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: Date())
    }

    /// Appends one line, flushing immediately. Used by the exception handler too, hence fileprivate.
    fileprivate static func record(_ line: String) { append(line) }

    private static func append(_ line: String) {
        logQueue.sync {
            try? FileManager.default.createDirectory(at: Paths.supportDir, withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                handle.write(Data((line + "\n").utf8))
            } else {
                try? Data((line + "\n").utf8).write(to: fileURL)
            }
        }
    }

    /// Leaves the last step and the signal behind when the process dies.
    static func installHandlers() {
        NSSetUncaughtExceptionHandler(crashExceptionHandler)
        for sig in [SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(sig, crashSignalHandler)
        }
    }
}

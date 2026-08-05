//// The MIT License (MIT)
//
// Copyright (c) Eclypses, Inc.
//
// All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation
import os

/// Severity levels, low → high. See `dev_docs/LOGGING_CONVENTION.md` §1.
/// `.off` is a sentinel used only for `minimumLevel` to silence everything.
enum SocketXLogLevel: Int, Comparable {
    case trace = 0, debug, info, warning, error, fault, off

    static func < (lhs: SocketXLogLevel, rhs: SocketXLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Uppercased tag used in the file log.
    var name: String {
        switch self {
        case .trace:   return "TRACE"
        case .debug:   return "DEBUG"
        case .info:    return "INFO"
        case .warning: return "WARN"
        case .error:   return "ERROR"
        case .fault:   return "FAULT"
        case .off:     return "OFF"
        }
    }
}

/// Thin facade over `os.Logger` — the SocketX counterpart of the relay lib's
/// `PackageLogger`.
///
/// NEVER log secrets — MTE state, Kyber secrets, entropy, nonces, keys, decrypted
/// plaintext or auth tokens — at any level. Log shapes instead: sizes, counts,
/// ids, status codes, route. See `dev_docs/LOGGING_CONVENTION.md` §0. Everything
/// is emitted `.public`, so that discipline is the only guard.
struct SocketXLog {
    static var subsystem = "SocketX"

    /// Minimum level actually emitted. Calls below this are no-ops and never
    /// build their message, so disabled levels cost nothing in production.
    #if DEBUG
    static var minimumLevel: SocketXLogLevel = .debug
    #else
    static var minimumLevel: SocketXLogLevel = .info
    #endif

    static func makeLogger(for type: Any.Type) -> SocketXLoggerWrapper {
        SocketXLoggerWrapper(for: type)
    }

    /// When true, emitted lines are also appended to `logFileURL` for on-device
    /// diagnostics. Toggled via `SocketXClient.enableFileLogging(_:)`.
    static var loggingEnabled: Bool = false

    private static var logWriteCount = 0

    static var logFileURL: URL? {
        let fm = FileManager.default
        if let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            return dir.appendingPathComponent("socketx_debug_log.txt")
        }
        return nil
    }

    static func isEnabled(_ level: SocketXLogLevel) -> Bool {
        level != .off && level >= minimumLevel
    }

    /// Single choke point: level-gate, then emit to the unified log.
    static func write(_ level: SocketXLogLevel,
                      category: String,
                      message: @autoclosure () -> String) {
        guard isEnabled(level) else { return }

        let text = message().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let logger = Logger(subsystem: subsystem, category: category)
        switch level {
        case .trace, .debug: logger.debug("\(text, privacy: .public)")
        case .info:          logger.info("\(text, privacy: .public)")
        case .warning:       logger.log(level: .default, "\(text, privacy: .public)")
        case .error:         logger.error("\(text, privacy: .public)")
        case .fault:         logger.fault("\(text, privacy: .public)")
        case .off:           return
        }

        if loggingEnabled {
            logToFile("[\(category)][\(level.name)] \(text)")
        }
    }

    // MARK: - File capture (field diagnostics)

    static func logToFile(_ message: String) {
        guard loggingEnabled, let url = logFileURL else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)\n"

        do {
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { handle.closeFile() }
                try handle.seekToEnd()
                handle.write(data)
            } else {
                try data.write(to: url)
            }

            logWriteCount += 1
            if logWriteCount >= 1000 {
                logWriteCount = 0
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                if let size = attributes[.size] as? UInt64, size > 1_048_576 {
                    trimLogFile(at: url)
                }
            }
        } catch {
            // Diagnostics must never break the caller — fail silently.
        }
    }

    private static func trimLogFile(at url: URL) {
        guard let content = try? String(contentsOf: url) else { return }
        var lines = content.components(separatedBy: .newlines)
        guard lines.count > 1000 else { return }
        lines.removeFirst(1000)
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

struct SocketXLoggerWrapper {
    private let category: String

    init(for type: Any.Type) {
        self.category = String(describing: type)
    }

    init(category: String) {
        self.category = category
    }

    // Messages are `@autoclosure`: when the level is disabled the string is never
    // built, so log calls on disabled levels are effectively free.
    func trace(_ message: @autoclosure () -> String)   { emit(.trace, message()) }
    func debug(_ message: @autoclosure () -> String)   { emit(.debug, message()) }
    func info(_ message: @autoclosure () -> String)    { emit(.info, message()) }
    func warning(_ message: @autoclosure () -> String) { emit(.warning, message()) }
    func error(_ message: @autoclosure () -> String)   { emit(.error, message()) }
    func fault(_ message: @autoclosure () -> String)   { emit(.fault, message()) }

    private func emit(_ level: SocketXLogLevel, _ message: @autoclosure () -> String) {
        guard SocketXLog.isEnabled(level) else { return }
        SocketXLog.write(level, category: category, message: message())
    }
}

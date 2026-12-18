import Foundation

enum AdminCommandError: LocalizedError {
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Authorization was cancelled."
        case .failed(let message): return message
        }
    }
}

/// Runs a shell command with administrator privileges through `do shell script … with administrator privileges`.
/// macOS shows its own authentication dialog, so CleanM never sees the password. The AppleScript runs on a
/// dedicated thread so the UI stays responsive.
enum AdminCommand {
    /// Quotes `value` for safe use as a single POSIX shell word.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Escapes `value` for embedding inside an AppleScript string literal.
    private static func appleScriptLiteral(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func run(_ shellCommand: String, threadName: String = "CleanM.admin") async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let thread = Thread {
                let source = "do shell script \(appleScriptLiteral(shellCommand)) with administrator privileges"
                guard let script = NSAppleScript(source: source) else {
                    continuation.resume(throwing: AdminCommandError.failed("Could not create AppleScript."))
                    return
                }
                var errorInfo: NSDictionary?
                script.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let code = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
                    if code == -128 {
                        continuation.resume(throwing: AdminCommandError.cancelled)
                    } else {
                        let message = errorInfo[NSAppleScript.errorMessage] as? String ?? "Command failed (\(code))."
                        continuation.resume(throwing: AdminCommandError.failed(message))
                    }
                } else {
                    continuation.resume()
                }
            }
            thread.name = threadName
            thread.start()
        }
    }
}

enum MemoryPurgeService {
    /// Runs `/usr/sbin/purge` with administrator privileges.
    static func purge() async throws {
        try await AdminCommand.run("/usr/sbin/purge", threadName: "CleanM.purge")
    }
}

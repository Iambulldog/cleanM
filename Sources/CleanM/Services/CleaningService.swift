import Foundation

struct CleanFailure: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let message: String
}

struct CleanResult: Sendable {
    var freedBytes: Int64 = 0
    var removedCount: Int = 0
    var failures: [CleanFailure] = []
    var permanently: Bool = false

    mutating func merge(_ other: CleanResult) {
        freedBytes += other.freedBytes
        removedCount += other.removedCount
        failures += other.failures
    }

    var summary: String {
        let verb = permanently ? "Removed" : "Moved to Trash"
        var text = "\(verb) \(removedCount) item\(removedCount == 1 ? "" : "s") · \(ByteFormat.string(freedBytes))"
        if !failures.isEmpty { text += " · \(failures.count) skipped" }
        return text
    }
}

struct CleanRequest: Sendable {
    let url: URL
    let size: Int64
}

enum CleaningService {
    /// Removes the given items after re-validating every path against `SafetyWhitelist`.
    /// - Parameter permanently: `false` (default) moves items to the Trash; `true` deletes them.
    static func clean(_ requests: [CleanRequest],
                      permanently: Bool = false,
                      allowApplications: Bool = false) async -> CleanResult {
        let runningIDs = SafetyWhitelist.runningBundleIDs()
        let runningPaths = SafetyWhitelist.runningBundlePaths()

        return await Task.detached(priority: .userInitiated) {
            var result = CleanResult(permanently: permanently)
            let fm = FileManager.default
            for request in requests {
                if Task.isCancelled { break }
                let verdict = SafetyWhitelist.verdict(for: request.url,
                                                      allowApplications: allowApplications,
                                                      runningIDs: runningIDs,
                                                      runningPaths: runningPaths)
                guard verdict.isAllowed else {
                    result.failures.append(CleanFailure(url: request.url, message: verdict.reason ?? "Not allowed"))
                    continue
                }
                let target = SafetyWhitelist.canonical(request.url)
                guard fm.fileExists(atPath: target.path) || isDanglingSymlink(target) else {
                    // Already gone — nothing to do, not an error.
                    continue
                }
                do {
                    if permanently {
                        try fm.removeItem(at: target)
                    } else {
                        try fm.trashItem(at: target, resultingItemURL: nil)
                    }
                    result.freedBytes += request.size
                    result.removedCount += 1
                } catch {
                    result.failures.append(CleanFailure(url: request.url, message: describe(error, url: target)))
                }
            }
            return result
        }.value
    }

    /// Moves a root-owned application bundle to the current user's Trash (or deletes it when `permanently`)
    /// with administrator privileges.
    /// Only top-level `.app` bundles in /Applications that pass `SafetyWhitelist` are accepted.
    static func trashWithAdminRights(_ request: CleanRequest, permanently: Bool = false) async -> CleanResult {
        var result = CleanResult(permanently: permanently)
        let verdict = SafetyWhitelist.verdict(for: request.url, allowApplications: true)
        guard verdict.isAllowed else {
            result.failures.append(CleanFailure(url: request.url, message: verdict.reason ?? "Not allowed"))
            return result
        }
        let source = SafetyWhitelist.canonical(request.url)
        guard source.pathExtension == "app",
              source.deletingLastPathComponent().path == "/Applications",
              FileManager.default.fileExists(atPath: source.path) else {
            result.failures.append(CleanFailure(url: request.url,
                                                message: "Admin removal is limited to apps in /Applications."))
            return result
        }

        let command: String
        if permanently {
            command = "/bin/rm -rf -- \(AdminCommand.shellQuote(source.path))"
        } else {
            let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
            let destination = uniqueDestination(for: source, in: trash)
            // Only move: macOS App Management blocks changing ownership of a signed app bundle, so the trashed copy
            // stays root-owned and Finder asks for the password again when the Trash is emptied.
            command = "/bin/mv -n \(AdminCommand.shellQuote(source.path)) \(AdminCommand.shellQuote(destination.path))"
        }
        do {
            try await AdminCommand.run(command, threadName: "CleanM.adminTrash")
            if FileManager.default.fileExists(atPath: source.path) {
                result.failures.append(CleanFailure(url: request.url,
                                                    message: permanently ? "The app could not be fully deleted."
                                                                         : "The app could not be moved."))
            } else {
                result.freedBytes = request.size
                result.removedCount = 1
            }
        } catch AdminCommandError.cancelled {
            result.failures.append(CleanFailure(url: request.url,
                                                message: "Admin authorization was cancelled — the app was left in place."))
        } catch {
            result.failures.append(CleanFailure(url: request.url, message: error.localizedDescription))
        }
        return result
    }

    private static func uniqueDestination(for source: URL, in folder: URL) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(source.lastPathComponent)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let base = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        var index = 2
        repeat {
            candidate = folder.appendingPathComponent("\(base) \(index)").appendingPathExtension(ext)
            index += 1
        } while fm.fileExists(atPath: candidate.path)
        return candidate
    }

    /// `true` when `url` exists, is owned by root and the current user can't move it.
    static func needsAdminRights(_ url: URL) -> Bool {
        let path = SafetyWhitelist.canonical(url).path
        guard let owner = try? FileManager.default.attributesOfItem(atPath: path)[.ownerAccountID] as? NSNumber else {
            return false
        }
        return owner.uint32Value == 0 && access(path, W_OK) != 0
    }

    private static func isDanglingSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    static func describe(_ error: Error, url: URL) -> String {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain,
           ns.code == NSFileWriteNoPermissionError || ns.code == NSFileReadNoPermissionError {
            let owner = (try? FileManager.default.attributesOfItem(atPath: url.path)[.ownerAccountName] as? String) ?? nil
            if owner == "root" {
                return "Owned by root — admin rights are needed to remove it."
            }
            return "Permission denied. Grant Full Disk Access or remove it in Finder."
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain,
           underlying.code == Int(EPERM) || underlying.code == Int(EACCES) {
            return "Operation not permitted (protected by macOS)."
        }
        return ns.localizedDescription
    }
}

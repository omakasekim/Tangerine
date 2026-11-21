import Foundation

public enum PathGuardError: Error, LocalizedError, Equatable, Sendable {
    case emptyFilename
    case invalidExtension(String)
    case pathTraversal(String)
    case unsafeArchiveEntry(String)
    case unsafeSymlinkTarget(entry: String, target: String)
    case outputDirectoryCreationFailed(String)
    case archiveInspectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyFilename:
            return "Filename cannot be empty or resolve to a directory marker."
        case .invalidExtension(let ext):
            return "Invalid or unsafe file extension: '\(ext)'."
        case .pathTraversal(let path):
            return "Path escapes target directory boundary: '\(path)'."
        case .unsafeArchiveEntry(let entry):
            return "Blocked unsafe archive entry: '\(entry)'."
        case .unsafeSymlinkTarget(let entry, let target):
            return "Blocked archive symlink escaping extraction root: '\(entry)' -> '\(target)'."
        case .outputDirectoryCreationFailed(let path):
            return "Failed to create output directory: '\(path)'."
        case .archiveInspectionFailed(let detail):
            return "Failed to inspect archive before extraction: \(detail)"
        }
    }
}

public struct PathGuard: Sendable {
    public static let maxComponentBytes = 200

    /// Sanitizes a single filename component (without path separators).
    /// Strips NUL and ASCII control bytes, replaces path separators, rejects "." / "..",
    /// neutralizes leading hyphens to prevent CLI flag injection, and bounds UTF-8 length.
    public static func sanitizeFilenameComponent(_ raw: String, fallback: String = "file") -> String {
        var cleanedScalars: [Unicode.Scalar] = []
        cleanedScalars.reserveCapacity(raw.unicodeScalars.count)

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Strip NUL and ASCII control characters (0x00..0x1F, 0x7F)
            if v <= 0x1F || v == 0x7F {
                continue
            }
            // Replace path separators and colon (HFS+/macOS)
            if scalar == "/" || scalar == "\\" || scalar == ":" {
                cleanedScalars.append("_")
                continue
            }
            cleanedScalars.append(scalar)
        }

        var result = String(String.UnicodeScalarView(cleanedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Collapse runs of dots if the entire component is dots (e.g. ".", "..", "...")
        if result.isEmpty || result.allSatisfy({ $0 == "." }) {
            return fallback
        }

        // Neutralize leading dots or hyphens so hidden files or CLI flags cannot be synthesized
        while result.hasPrefix("-") {
            result = "_" + String(result.dropFirst())
        }
        if result.hasPrefix(".") {
            result = "_" + result
        }

        // Bound UTF-8 byte length while preserving valid UTF-8 boundaries
        if result.utf8.count > maxComponentBytes {
            var truncated = ""
            var byteCount = 0
            for ch in result {
                let len = String(ch).utf8.count
                if byteCount + len > maxComponentBytes {
                    break
                }
                truncated.append(ch)
                byteCount += len
            }
            result = truncated.isEmpty ? fallback : truncated
        }

        return result
    }

    /// Validates and normalizes a target file extension (ASCII alphanumerics only).
    public static func sanitizeExtension(_ raw: String) throws -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(".") {
            trimmed = String(trimmed.dropFirst())
        }
        let lower = trimmed.lowercased()
        guard !lower.isEmpty, lower.count <= 16 else {
            throw PathGuardError.invalidExtension(raw)
        }
        for scalar in lower.unicodeScalars {
            let isDigit = scalar.value >= 0x30 && scalar.value <= 0x39
            let isLower = scalar.value >= 0x61 && scalar.value <= 0x7A
            guard isDigit || isLower else {
                throw PathGuardError.invalidExtension(raw)
            }
        }
        return lower
    }

    /// Ensures the destination directory exists and returns its standardized URL.
    public static func ensureOutputDirectory(_ directory: URL) throws -> URL {
        let standardized = directory.standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: standardized.path, isDirectory: &isDir) {
            if !isDir.boolValue {
                throw PathGuardError.outputDirectoryCreationFailed(standardized.path)
            }
            return standardized
        }
        do {
            try fm.createDirectory(at: standardized, withIntermediateDirectories: true)
            return standardized
        } catch {
            throw PathGuardError.outputDirectoryCreationFailed(standardized.path)
        }
    }

    /// Computes a safe destination URL inside `outputDirectory` (or beside `sourceURL`),
    /// verifying strict directory containment and avoiding collisions unless `overwrite` is true.
    public static func safeDestinationURL(
        for sourceURL: URL,
        newExtension: String,
        outputDirectory: URL? = nil,
        suffix: String = "",
        overwrite: Bool = false
    ) throws -> URL {
        let safeExt = try sanitizeExtension(newExtension)
        let rawBase = sourceURL.deletingPathExtension().lastPathComponent
        let safeBase = sanitizeFilenameComponent(rawBase, fallback: "converted")
        let safeSuffix = suffix.isEmpty ? "" : sanitizeFilenameComponent(suffix, fallback: "")
        let combinedBase = safeSuffix.isEmpty ? safeBase : "\(safeBase)\(safeSuffix)"

        let targetFolder: URL
        if let outDir = outputDirectory {
            targetFolder = try ensureOutputDirectory(outDir)
        } else {
            targetFolder = sourceURL.deletingLastPathComponent().standardizedFileURL
        }

        let candidateName = "\(combinedBase).\(safeExt)"
        var target = targetFolder.appendingPathComponent(candidateName).standardizedFileURL
        try verifyContainment(candidate: target, within: targetFolder)

        if !overwrite {
            var counter = 1
            while FileManager.default.fileExists(atPath: target.path) {
                let numbered = "\(combinedBase)_\(counter).\(safeExt)"
                target = targetFolder.appendingPathComponent(numbered).standardizedFileURL
                try verifyContainment(candidate: target, within: targetFolder)
                counter += 1
            }
        }

        return target
    }

    /// Computes a safe extraction directory inside `outputDirectory` (or beside `archiveURL`).
    public static func safeExtractionDirectory(
        for archiveURL: URL,
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) throws -> URL {
        var rawBase = archiveURL.deletingPathExtension().lastPathComponent
        // Strip secondary .tar from .tar.gz / .tar.bz2 / .tar.xz
        if rawBase.lowercased().hasSuffix(".tar") {
            rawBase = String(rawBase.dropLast(4))
        }
        let safeBase = sanitizeFilenameComponent(rawBase, fallback: "extracted")

        let parentFolder: URL
        if let outDir = outputDirectory {
            parentFolder = try ensureOutputDirectory(outDir)
        } else {
            parentFolder = archiveURL.deletingLastPathComponent().standardizedFileURL
        }

        var dest = parentFolder.appendingPathComponent(safeBase, isDirectory: true).standardizedFileURL
        try verifyContainment(candidate: dest, within: parentFolder)

        if !overwrite {
            var counter = 1
            while FileManager.default.fileExists(atPath: dest.path) {
                dest = parentFolder.appendingPathComponent("\(safeBase)_\(counter)", isDirectory: true).standardizedFileURL
                try verifyContainment(candidate: dest, within: parentFolder)
                counter += 1
            }
        }

        return dest
    }

    /// Verifies that `candidate` lies strictly inside `directory` after path standardization.
    public static func verifyContainment(candidate: URL, within directory: URL) throws {
        let dirPath = directory.standardizedFileURL.path
        let candPath = candidate.standardizedFileURL.path
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        guard candPath.hasPrefix(prefix), candPath != dirPath else {
            throw PathGuardError.pathTraversal(candPath)
        }
    }

    /// Validates an array of relative archive member paths (and optional symlink targets)
    /// against Zip-Slip / Tar-Slip traversal, absolute paths, control bytes, and escaping symlinks.
    public static func validateArchiveEntryPaths(_ entries: [(path: String, linkTarget: String?)]) throws {
        for (rawPath, linkTarget) in entries {
            let trimmed = rawPath.trimmingCharacters(in: .newlines)
            if trimmed.isEmpty { continue }

            // Reject NUL or control characters
            for scalar in trimmed.unicodeScalars {
                if scalar.value <= 0x1F || scalar.value == 0x7F {
                    throw PathGuardError.unsafeArchiveEntry(trimmed)
                }
            }

            // Reject backslashes (Windows-style traversal) and leading slashes or drive letters
            if trimmed.contains("\\") || trimmed.hasPrefix("/") {
                throw PathGuardError.unsafeArchiveEntry(trimmed)
            }
            if trimmed.count >= 2 {
                let second = trimmed[trimmed.index(after: trimmed.startIndex)]
                if second == ":" {
                    throw PathGuardError.unsafeArchiveEntry(trimmed)
                }
            }

            let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
            var depth = 0
            for comp in components {
                if comp == ".." {
                    throw PathGuardError.unsafeArchiveEntry(trimmed)
                }
                if !comp.isEmpty && comp != "." {
                    depth += 1
                }
            }

            // Check symlink / hardlink target escapes
            if let target = linkTarget, !target.isEmpty {
                for scalar in target.unicodeScalars {
                    if scalar.value <= 0x1F || scalar.value == 0x7F {
                        throw PathGuardError.unsafeSymlinkTarget(entry: trimmed, target: target)
                    }
                }
                if target.hasPrefix("/") || target.contains("\\") {
                    throw PathGuardError.unsafeSymlinkTarget(entry: trimmed, target: target)
                }
                // Resolve target relative to parent directory of the entry
                let entryDirDepth = max(0, depth - 1)
                var currentDepth = entryDirDepth
                for comp in target.split(separator: "/", omittingEmptySubsequences: true) {
                    if comp == "." {
                        continue
                    } else if comp == ".." {
                        currentDepth -= 1
                        if currentDepth < 0 {
                            throw PathGuardError.unsafeSymlinkTarget(entry: trimmed, target: target)
                        }
                    } else {
                        currentDepth += 1
                    }
                }
            }
        }
    }

    /// Inspects a ZIP or TAR/GZIP/TGZ archive on disk before extraction and throws if unsafe.
    public static func validateArchive(at archiveURL: URL) throws {
        let ext = archiveURL.pathExtension.lowercased()
        let lowerPath = archiveURL.lastPathComponent.lowercased()

        if ext == "zip" || ext == "epub" {
            let entries = try listZipEntries(at: archiveURL)
            try validateArchiveEntryPaths(entries)
        } else if ext == "tar" || ext == "gz" || ext == "tgz" || ext == "bz2" || ext == "tbz2" || ext == "xz" || ext == "txz" || lowerPath.hasSuffix(".tar.gz") {
            let entries = try listTarEntries(at: archiveURL)
            try validateArchiveEntryPaths(entries)
        } else {
            // Try zip listing first for unknown archive extensions (ArchiveProcessor defaults to ditto -x -k)
            let entries = try listZipEntries(at: archiveURL)
            try validateArchiveEntryPaths(entries)
        }
    }

    private static func listZipEntries(at archiveURL: URL) throws -> [(path: String, linkTarget: String?)] {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo")
        process.arguments = ["-1", "--", archiveURL.path]
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            throw PathGuardError.archiveInspectionFailed(error.localizedDescription)
        }

        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        // zipinfo returns 0 on success, 1 on warnings (like empty zip), >=2 on errors
        if process.terminationStatus >= 2 {
            // Fallback to unzip -Z1 (handles some zip variants)
            let fallback = Process()
            let fbOut = Pipe()
            let fbErr = Pipe()
            fallback.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            fallback.arguments = ["-Z1", "--", archiveURL.path]
            fallback.standardOutput = fbOut
            fallback.standardError = fbErr
            try? fallback.run()
            let fbData = fbOut.fileHandleForReading.readDataToEndOfFile()
            fallback.waitUntilExit()
            if fallback.terminationStatus == 0 {
                let text = String(data: fbData, encoding: .utf8) ?? ""
                return text.components(separatedBy: .newlines).compactMap { line in
                    line.isEmpty ? nil : (line, nil)
                }
            }
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit code \(process.terminationStatus)"
            throw PathGuardError.archiveInspectionFailed(errMsg)
        }

        let text = String(data: outData, encoding: .utf8) ?? ""
        var entries: [(path: String, linkTarget: String?)] = []
        for line in text.components(separatedBy: .newlines) where !line.isEmpty {
            entries.append((line, nil))
        }
        return entries
    }

    private static func listTarEntries(at archiveURL: URL) throws -> [(path: String, linkTarget: String?)] {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-tvf", archiveURL.path]
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            throw PathGuardError.archiveInspectionFailed(error.localizedDescription)
        }

        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit code \(process.terminationStatus)"
            throw PathGuardError.archiveInspectionFailed(errMsg)
        }

        // Also get exact member paths with `tar -tf` to handle spaces in filenames cleanly
        let listProc = Process()
        let listOut = Pipe()
        listProc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        listProc.arguments = ["-tf", archiveURL.path]
        listProc.standardOutput = listOut
        listProc.standardError = Pipe()
        try? listProc.run()
        let listData = listOut.fileHandleForReading.readDataToEndOfFile()
        listProc.waitUntilExit()

        let rawNames = (String(data: listData, encoding: .utf8) ?? "")
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        let verboseLines = (String(data: outData, encoding: .utf8) ?? "")
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }

        var entries: [(path: String, linkTarget: String?)] = []
        for (idx, name) in rawNames.enumerated() {
            var linkTarget: String? = nil
            if idx < verboseLines.count {
                let vLine = verboseLines[idx]
                if vLine.hasPrefix("l"), let arrowRange = vLine.range(of: " -> ") {
                    linkTarget = String(vLine[arrowRange.upperBound...])
                } else if vLine.hasPrefix("h"), let linkRange = vLine.range(of: " link to ") {
                    linkTarget = String(vLine[linkRange.upperBound...])
                }
            }
            entries.append((name, linkTarget))
        }
        return entries
    }
}

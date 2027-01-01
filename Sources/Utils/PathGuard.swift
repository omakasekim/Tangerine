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
        // Standardizing drops "/private" only from paths that exist, so a folder and a file about to be
        // created in it could look unrelated. Both are compared by their real location instead.
        let dirPath = realLocation(directory.standardizedFileURL)
        let file = candidate.standardizedFileURL
        let candPath = (realLocation(file.deletingLastPathComponent()) as NSString).appendingPathComponent(file.lastPathComponent)
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        guard candPath.hasPrefix(prefix), candPath != dirPath else {
            throw PathGuardError.pathTraversal(candPath)
        }
    }

    /// Path with symbolic links resolved in the part that exists.
    private static func realLocation(_ url: URL) -> String {
        var existing = url
        var missing: [String] = []
        while existing.path != "/" {
            if let resolved = realpath(existing.path, nil) {
                defer { free(resolved) }
                return missing.reduce(String(cString: resolved)) { ($0 as NSString).appendingPathComponent($1) }
            }
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return url.path
    }

    /// Validates an array of relative archive member paths (and optional symlink targets)
    /// against Zip-Slip / Tar-Slip traversal, absolute paths, control bytes, and escaping symlinks.
    /// Every link here is a symbolic link; use the `isHardLink` overload for TAR hard links.
    public static func validateArchiveEntryPaths(_ entries: [(path: String, linkTarget: String?)]) throws {
        try validateArchiveEntryPaths(entries.map { (path: $0.path, linkTarget: $0.linkTarget, isHardLink: false) })
    }

    /// Validates archive members. A symbolic link's target is resolved from the link's own
    /// directory; a hard link's target is another member path, so it is resolved from the
    /// archive root (as `tar` does). Targets are followed through the archive's other links, the
    /// way the system will follow them once everything is extracted, and must stay inside the root.
    public static func validateArchiveEntryPaths(_ entries: [(path: String, linkTarget: String?, isHardLink: Bool)]) throws {
        // Members that are links; nothing may be extracted underneath one, because a link
        // that legitimately points at the root would let a nested link step outside it.
        let links = try ArchiveLinks(entries)

        for (rawPath, linkTarget, isHardLink) in entries {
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

            if trimmed.split(separator: "/").contains("..") {
                throw PathGuardError.unsafeArchiveEntry(trimmed)
            }

            let member = ArchiveLinks.key(trimmed)
            if links.passesThroughLink(member) {
                throw PathGuardError.unsafeArchiveEntry(trimmed)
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
                if isHardLink {
                    // A hard link names another member; going through a link member on the way could
                    // leave the root even when the path looks contained.
                    if links.passesThroughLink(ArchiveLinks.key(target)) || !links.staysInside(target, from: []) {
                        throw PathGuardError.unsafeSymlinkTarget(entry: trimmed, target: target)
                    }
                }
                // A hard link to a symbolic link is that same link in another folder, so its target
                // now starts somewhere else.
                if let followed = links.targets[member], !links.staysInside(followed, from: Array(member.dropLast())) {
                    throw PathGuardError.unsafeSymlinkTarget(entry: trimmed, target: target)
                }
            }
        }
    }

    /// The links of one archive, looked up the way a Mac disk does: names that differ only in
    /// case or in how an accent is stored are the same file there.
    private struct ArchiveLinks {
        /// Paths of all links, symbolic and hard.
        private var paths = Set<[String]>()
        /// Targets of the members that will be symbolic links on disk.
        private(set) var targets: [[String]: String] = [:]

        init(_ entries: [(path: String, linkTarget: String?, isHardLink: Bool)]) throws {
            var hardLinks: [[String]: [String]] = [:]
            func add(_ target: String, at member: [String], named path: String) throws {
                // Two links in one place: which of them remains depends on the unpacker.
                if let other = targets[member], other != target { throw PathGuardError.unsafeArchiveEntry(path) }
                targets[member] = target
            }
            for (path, linkTarget, isHardLink) in entries {
                guard let target = linkTarget, !target.isEmpty else { continue }
                let member = ArchiveLinks.key(path)
                paths.insert(member)
                if isHardLink {
                    hardLinks[member] = ArchiveLinks.key(target)
                } else {
                    try add(target, at: member, named: path)
                }
            }
            for (path, linkTarget, isHardLink) in entries where isHardLink && !(linkTarget ?? "").isEmpty {
                let member = ArchiveLinks.key(path)
                var original = hardLinks[member]
                for _ in 0..<ArchiveLinks.limit {
                    guard let next = original.flatMap({ hardLinks[$0] }) else { break }
                    original = next
                }
                if let target = original.flatMap({ targets[$0] }) { try add(target, at: member, named: path) }
            }
            // A file or folder in the place of a symbolic link leaves the same doubt.
            if !targets.isEmpty {
                for (path, linkTarget, _) in entries where (linkTarget ?? "").isEmpty && targets[ArchiveLinks.key(path)] != nil {
                    throw PathGuardError.unsafeArchiveEntry(path)
                }
            }
        }

        /// As many links as macOS follows for one path, and some more.
        private static let limit = 64

        /// The parts of a path, without "." and empty parts, in the form they are compared in.
        static func key(_ path: String) -> [String] {
            path.trimmingCharacters(in: .newlines)
                .split(separator: "/", omittingEmptySubsequences: true)
                .filter { $0 != "." }
                .map { part in
                    let visible = String(String.UnicodeScalarView(part.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }))
                    return visible.uppercased().lowercased().decomposedStringWithCanonicalMapping
                }
        }

        func passesThroughLink(_ member: [String]) -> Bool {
            guard !paths.isEmpty, member.count > 1 else { return false }
            return (1..<member.count).contains { paths.contains(Array(member[0..<$0])) }
        }

        /// Follows `target` from `folder`, link by link. False as soon as a step leaves the root,
        /// and for links that lead around in a circle.
        func staysInside(_ target: String, from folder: [String]) -> Bool {
            var place = folder
            var steps = Array(ArchiveLinks.key(target).reversed())
            var followed = 0
            while let step = steps.popLast() {
                if step == ".." {
                    if place.isEmpty { return false }
                    place.removeLast()
                    continue
                }
                place.append(step)
                guard let next = targets[place] else { continue }
                followed += 1
                if followed > ArchiveLinks.limit || next.hasPrefix("/") { return false }
                place.removeLast()
                steps += ArchiveLinks.key(next).reversed()
            }
            return true
        }
    }

    /// Inspects a ZIP or TAR/GZIP/TGZ archive on disk before extraction and throws if unsafe.
    public static func validateArchive(at archiveURL: URL) throws {
        let ext = archiveURL.pathExtension.lowercased()

        if ext == "zip" || ext == "epub" {
            let entries = try listZipEntries(at: archiveURL)
            try validateArchiveEntryPaths(entries)
        } else if ext == "tar" || ext == "gz" || ext == "tgz" || ext == "bz2" || ext == "tbz2" || ext == "xz" || ext == "txz"
                    || ext == "7z" || ext == "rar" || ext == "iso" || ext == "cab" {
            let entries = try listTarEntries(at: archiveURL)
            try validateArchiveEntryPaths(entries)
        } else {
            // Anything else has to be a ZIP container under another name.
            let entries = try listZipEntries(at: archiveURL)
            try validateArchiveEntryPaths(entries)
        }
    }

    private static func listZipEntries(at archiveURL: URL) throws -> [(path: String, linkTarget: String?)] {
        // zipinfo returns 0 on success, 1 on warnings (like empty zip), >=2 on errors
        let listing: ToolRunner.Result
        do {
            listing = try ToolRunner.run("/usr/bin/zipinfo", ["-1", "--", archiveURL.path])
        } catch {
            throw PathGuardError.archiveInspectionFailed(error.localizedDescription)
        }
        guard listing.status < 2 else {
            throw PathGuardError.archiveInspectionFailed(listing.errorText.isEmpty ? "exit code \(listing.status)" : listing.errorText)
        }
        return try attachZipLinkTargets(names: lines(listing.output), archiveURL: archiveURL)
    }

    /// Output lines. Bytes that are not UTF-8 are replaced, never dropped: an unreadable name
    /// must not make the whole listing look empty and therefore safe.
    private static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    private static func runCapturingOutput(_ executable: String, _ arguments: [String]) -> (status: Int32, output: Data) {
        guard let result = try? ToolRunner.run(executable, arguments) else { return (-1, Data()) }
        return (result.status, result.output)
    }

    /// ZIP members carry their Unix mode, and `ditto -x -k` restores symlink members as real
    /// symlinks. Reads each member's mode from `zipinfo -s` (same order as `zipinfo -1`) and the
    /// stored target of every symlink member, so ZIP links get the same escape checks as TAR links.
    /// Fails closed when symlinks are present but cannot be matched to names or read back.
    private static func attachZipLinkTargets(
        names: [String],
        archiveURL: URL
    ) throws -> [(path: String, linkTarget: String?)] {
        let listing = runCapturingOutput("/usr/bin/zipinfo", ["-s", "--", archiveURL.path])
        let lines = String(decoding: listing.output, as: UTF8.self)
            .components(separatedBy: "\n")
            .filter { line in
                !line.isEmpty
                    && !line.hasPrefix("Archive:")
                    && !line.hasPrefix("Zip file size:")
                    && !line.hasPrefix("Empty zipfile")
                    && line.range(of: #"^\d+ files?, "#, options: .regularExpression) == nil
            }
        let hasSymlink = lines.contains { $0.hasPrefix("l") }
        guard hasSymlink else {
            return names.map { ($0, nil) }
        }
        guard listing.status < 2, lines.count == names.count else {
            throw PathGuardError.archiveInspectionFailed("could not match ZIP symlink members to their names")
        }

        var entries: [(path: String, linkTarget: String?)] = []
        entries.reserveCapacity(names.count)
        for (name, line) in zip(names, lines) {
            guard line.hasPrefix("l") else {
                entries.append((name, nil))
                continue
            }
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count > 3, let expectedSize = Int(fields[3]) else {
                throw PathGuardError.archiveInspectionFailed("unreadable ZIP symlink member '\(name)'")
            }
            // unzip treats member arguments as wildcard patterns; bracket-escape them.
            var pattern = ""
            for ch in name {
                switch ch {
                case "[": pattern += "[[]"
                case "*": pattern += "[*]"
                case "?": pattern += "[?]"
                default: pattern.append(ch)
                }
            }
            let read = runCapturingOutput("/usr/bin/unzip", ["-p", "--", archiveURL.path, pattern])
            guard read.status == 0, read.output.count == expectedSize,
                  let target = String(data: read.output, encoding: .utf8) else {
                throw PathGuardError.archiveInspectionFailed("could not read target of ZIP symlink '\(name)'")
            }
            // An empty target never resolves; treat it as unsafe rather than as "not a link".
            entries.append((name, target.isEmpty ? "/" : target))
        }
        return entries
    }

    private static func listTarEntries(at archiveURL: URL) throws -> [(path: String, linkTarget: String?, isHardLink: Bool)] {
        let verbose: ToolRunner.Result
        let plain: ToolRunner.Result
        do {
            verbose = try ToolRunner.run("/usr/bin/tar", ["-tvf", archiveURL.path])
            // `tar -tf` gives the exact member paths, whatever spaces they contain.
            plain = try ToolRunner.run("/usr/bin/tar", ["-tf", archiveURL.path])
        } catch {
            throw PathGuardError.archiveInspectionFailed(error.localizedDescription)
        }
        guard verbose.status == 0, plain.status == 0 else {
            throw PathGuardError.archiveInspectionFailed(verbose.errorText.isEmpty ? "exit code \(verbose.status)" : verbose.errorText)
        }

        let names = lines(plain.output)
        let details = lines(verbose.output)
        guard names.count == details.count else {
            throw PathGuardError.archiveInspectionFailed("could not match archive members to their details")
        }
        return try zip(names, details).map { name, detail in
            guard let kind = detail.first, kind == "l" || kind == "h" else { return (name, nil, false) }
            // Matched together with the name: a member called "a -> b" must not hide its real target.
            let separator = kind == "l" ? " -> " : " link to "
            guard let range = detail.range(of: " \(name)\(separator)") else {
                throw PathGuardError.archiveInspectionFailed("could not read the target of '\(name)'")
            }
            let target = String(detail[range.upperBound...])
            return (name, target.isEmpty ? "/" : target, kind == "h")
        }
    }
}

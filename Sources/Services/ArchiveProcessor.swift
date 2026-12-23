import Foundation

public struct ArchiveProcessor: Sendable {
    /// Archives whose contents are repacked when converting to another archive format.
    static let readableExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "tbz2", "xz", "txz", "7z", "rar", "iso", "cab"
    ]

    public static func convert(urls: [URL], toExtension ext: String) async throws -> [URL] {
        return try await convert(urls: urls, toExtension: ext, outputDirectory: nil, overwrite: false)
    }

    public static func convert(
        urls: [URL],
        toExtension ext: String,
        outputDirectory: URL?,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        let targetExt = try PathGuard.sanitizeExtension(ext)
        guard ["zip", "tar", "gzip", "gz"].contains(targetExt) else {
            throw SafeOutput.failure("Cannot create .\(targetExt) archives")
        }

        for url in urls {
            let source = url.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
                throw SafeOutput.failure("Input file not found: \(source.path)")
            }
            var out = try PathGuard.safeDestinationURL(
                for: archiveBaseURL(source, isDirectory: isDirectory.boolValue),
                newExtension: targetExt == "zip" ? "zip" : "tar",
                outputDirectory: outputDirectory,
                overwrite: true
            )
            if targetExt == "gzip" || targetExt == "gz" {
                out = out.appendingPathExtension("gz")
            }

            let repack = !isDirectory.boolValue && readableExtensions.contains(source.pathExtension.lowercased())
            let saved = try await SafeOutput.write(to: out, overwrite: overwrite, protecting: urls + results) { staged in
                guard repack else {
                    try pack(folder: source.deletingLastPathComponent(), item: source.lastPathComponent,
                             isDirectory: isDirectory.boolValue, to: staged)
                    return
                }
                let contents = staged.deletingLastPathComponent().appendingPathComponent("contents", isDirectory: true)
                try unpack(source, into: contents)
                try pack(folder: contents, item: nil, isDirectory: true, to: staged)
            }
            results.append(saved)
        }
        return results
    }

    /// Drops the extension of a file (and the inner `.tar`), but keeps dots in folder names.
    private static func archiveBaseURL(_ url: URL, isDirectory: Bool) -> URL {
        if isDirectory { return url.appendingPathExtension("folder") }
        let base = url.deletingPathExtension()
        return base.pathExtension.lowercased() == "tar" ? base : url
    }

    /// `item == nil` packs everything inside `folder`.
    private static func pack(folder: URL, item: String?, isDirectory: Bool, to out: URL) throws {
        if out.pathExtension == "zip" {
            let source = item.map { folder.appendingPathComponent($0) } ?? folder
            var arguments = ["-c", "-k", "--sequesterRsrc"]
            if item != nil && isDirectory { arguments.append("--keepParent") }
            try ToolRunner.check("/usr/bin/ditto", arguments + [source.path, out.path])
        } else {
            // The "./" keeps names such as "-x" or "@list" from being read as options.
            var arguments = [out.pathExtension == "gz" ? "-czf" : "-cf", out.path, "-C", folder.path]
            if let item {
                arguments += ["-s", "|^\\./||", "./" + item]
            } else {
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                guard !names.isEmpty else { throw SafeOutput.failure("The archive is empty") }
                arguments += ["-s", "|^\\./||"] + names.map { "./" + $0 }
            }
            try ToolRunner.check("/usr/bin/tar", arguments)
        }
    }

    public static func extract(urls: [URL]) async throws -> [URL] {
        return try await extract(urls: urls, outputDirectory: nil, overwrite: false)
    }

    public static func extract(
        urls: [URL],
        outputDirectory: URL?,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        for url in urls {
            let destFolder = try PathGuard.safeExtractionDirectory(
                for: url,
                outputDirectory: outputDirectory,
                overwrite: overwrite
            )
            let saved = try await SafeOutput.write(to: destFolder, protecting: urls + results) { staged in
                try unpack(url.standardizedFileURL, into: staged)
                if overwrite, SafeOutput.itemExists(destFolder) {
                    try merge(staged, into: destFolder, protecting: urls + results)
                }
            }
            if overwrite, saved != destFolder {
                // Everything was merged into the existing folder; the numbered folder is a leftover.
                try FileManager.default.removeItem(at: saved)
                results.append(destFolder)
            } else {
                results.append(saved)
            }
        }
        return results
    }

    private static func unpack(_ archive: URL, into folder: URL) throws {
        let fm = FileManager.default
        let ext = archive.pathExtension.lowercased()
        // A single compressed file (notes.txt.gz) is not a tar archive.
        if let decompressor = ["gz": "/usr/bin/gzip", "bz2": "/usr/bin/bzip2"][ext],
           try ToolRunner.run("/usr/bin/tar", ["-tf", archive.path]).status != 0 {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = PathGuard.sanitizeFilenameComponent(archive.deletingPathExtension().lastPathComponent, fallback: "file")
            try ToolRunner.check(decompressor, ["-dc", archive.path], outputFile: folder.appendingPathComponent(name))
            return
        }

        // Members are checked against Zip-Slip / Tar-Slip and escaping links before anything is written.
        try PathGuard.validateArchive(at: archive)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if ext == "zip" {
            try ToolRunner.check("/usr/bin/ditto", ["-x", "-k", archive.path, folder.path])
        } else {
            try ToolRunner.check("/usr/bin/tar", ["-xf", archive.path, "-C", folder.path])
        }
    }

    /// Moves extracted files over an existing folder. Files that are not in the archive stay, and
    /// links already in that folder are never followed.
    private static func merge(_ source: URL, into destination: URL, protecting: [URL]) throws {
        let fm = FileManager.default
        func mode(_ url: URL) -> mode_t? {
            var info = stat()
            return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil
        }
        guard mode(destination) == S_IFDIR else {
            throw SafeOutput.failure("\(destination.lastPathComponent) exists and is not a folder")
        }
        for name in try fm.contentsOfDirectory(atPath: source.path) {
            let from = source.appendingPathComponent(name), to = destination.appendingPathComponent(name)
            switch (mode(from), mode(to)) {
            case (_, nil):
                try fm.moveItem(at: from, to: to)
            case (S_IFDIR, S_IFDIR):
                try merge(from, into: to, protecting: protecting)
            case (S_IFREG, S_IFREG):
                var a = stat(), b = stat()
                lstat(to.path, &a)
                if protecting.contains(where: { stat($0.path, &b) == 0 && a.st_ino == b.st_ino && a.st_dev == b.st_dev }) {
                    throw SafeOutput.failure("\(name) in the archive would replace the archive itself")
                }
                guard rename(from.path, to.path) == 0 else {
                    throw SafeOutput.failure("Could not replace \(name): \(String(cString: strerror(errno)))")
                }
            default:
                throw SafeOutput.failure("\(name) exists and is a different kind of item, so it was not replaced")
            }
        }
    }
}

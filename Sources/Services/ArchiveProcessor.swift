import Foundation

public struct ArchiveProcessor: Sendable {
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

        for url in urls {
            let folder = url.deletingLastPathComponent().standardizedFileURL

            if targetExt == "zip" {
                let out = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: "zip",
                    outputDirectory: outputDirectory,
                    overwrite: overwrite
                )
                if overwrite && FileManager.default.fileExists(atPath: out.path) {
                    try? FileManager.default.removeItem(at: out)
                }
                let process = Process()
                let errPipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                process.arguments = ["-c", "-k", "--sequesterRsrc", "--", url.standardizedFileURL.path, out.path]
                process.standardError = errPipe
                try process.run()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    results.append(out)
                } else {
                    let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "ditto failed"
                    throw NSError(domain: "Tangerine.Archive", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
                }
            } else if targetExt == "tar" {
                let out = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: "tar",
                    outputDirectory: outputDirectory,
                    overwrite: overwrite
                )
                if overwrite && FileManager.default.fileExists(atPath: out.path) {
                    try? FileManager.default.removeItem(at: out)
                }
                let process = Process()
                let errPipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                process.arguments = ["-cf", out.path, "-C", folder.path, "--", url.lastPathComponent]
                process.standardError = errPipe
                try process.run()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    results.append(out)
                } else {
                    let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "tar failed"
                    throw NSError(domain: "Tangerine.Archive", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
                }
            } else if targetExt == "gzip" || targetExt == "gz" {
                let rawBase = url.deletingPathExtension().lastPathComponent
                let safeBase = PathGuard.sanitizeFilenameComponent(rawBase, fallback: "archive")
                let targetFolder: URL
                if let outDir = outputDirectory {
                    targetFolder = try PathGuard.ensureOutputDirectory(outDir)
                } else {
                    targetFolder = folder
                }
                var out = targetFolder.appendingPathComponent("\(safeBase).tar.gz").standardizedFileURL
                try PathGuard.verifyContainment(candidate: out, within: targetFolder)
                if !overwrite {
                    var counter = 1
                    while FileManager.default.fileExists(atPath: out.path) {
                        out = targetFolder.appendingPathComponent("\(safeBase)_\(counter).tar.gz").standardizedFileURL
                        try PathGuard.verifyContainment(candidate: out, within: targetFolder)
                        counter += 1
                    }
                } else if FileManager.default.fileExists(atPath: out.path) {
                    try? FileManager.default.removeItem(at: out)
                }

                let process = Process()
                let errPipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                process.arguments = ["-czf", out.path, "-C", folder.path, "--", url.lastPathComponent]
                process.standardError = errPipe
                try process.run()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    results.append(out)
                } else {
                    let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "tar gzip failed"
                    throw NSError(domain: "Tangerine.Archive", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
                }
            }
        }
        return results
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
            // Security: pre-validate archive members against Zip-Slip / Tar-Slip and escaping symlinks
            try PathGuard.validateArchive(at: url)

            let destFolder = try PathGuard.safeExtractionDirectory(
                for: url,
                outputDirectory: outputDirectory,
                overwrite: overwrite
            )
            try FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)

            let ext = url.pathExtension.lowercased()
            let process = Process()
            let errPipe = Pipe()

            if ext == "zip" {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                process.arguments = ["-x", "-k", "--", url.standardizedFileURL.path, destFolder.path]
            } else if ext == "tar" || ext == "gz" || ext == "tgz" || ext == "bz2" || ext == "tbz2" || ext == "xz" || ext == "txz" {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                process.arguments = ["-xf", url.standardizedFileURL.path, "-C", destFolder.path]
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                process.arguments = ["-x", "-k", "--", url.standardizedFileURL.path, destFolder.path]
            }

            process.standardError = errPipe
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                results.append(destFolder)
            } else {
                let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "archive extraction failed"
                throw NSError(domain: "Tangerine.Archive", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }
        return results
    }
}

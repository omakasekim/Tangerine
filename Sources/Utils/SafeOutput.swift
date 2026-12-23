import Foundation

/// Writes results so that a failed, cancelled or colliding conversion can never damage a file
/// that is already on disk.
///
/// The work happens in a hidden staging folder next to the destination. Only a finished,
/// non-empty result is moved to its final name, in one step. Without `overwrite` an existing
/// file is never replaced (the name gets a number); with `overwrite` the original inputs and the
/// results of the same batch are still never replaced.
public enum SafeOutput {
    /// Files of the running batch that must survive even when `overwrite` is on.
    @TaskLocal static var protectedFiles: [URL] = []

    static func failure(_ message: String) -> NSError {
        NSError(domain: "Tangerine.Output", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @discardableResult
    public static func write(
        to destination: URL,
        overwrite: Bool = false,
        protecting: [URL] = [],
        _ produce: (URL) async throws -> Void
    ) async throws -> URL {
        let staged = try stage(for: destination)
        defer { discard(staged) }
        try await produce(staged)
        try Task.checkCancellation()
        return try finish(staged, destination, overwrite, protecting)
    }

    /// The same guarantees for callers that are not asynchronous.
    @discardableResult
    static func writeSync(
        to destination: URL,
        overwrite: Bool = false,
        protecting: [URL] = [],
        _ produce: (URL) throws -> Void
    ) throws -> URL {
        let staged = try stage(for: destination)
        defer { discard(staged) }
        try produce(staged)
        return try finish(staged, destination, overwrite, protecting)
    }

    private static func stage(for destination: URL) throws -> URL {
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".tangerine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        return staging.appendingPathComponent(destination.lastPathComponent)
    }

    private static func discard(_ staged: URL) {
        let folder = staged.deletingLastPathComponent()
        guard (try? FileManager.default.removeItem(at: folder)) == nil else { return }
        // Folders unpacked from an ISO or archive can be write-protected. Links are not followed.
        let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        while let item = items?.nextObject() as? URL {
            var info = stat()
            if lstat(item.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { chmod(item.path, 0o700) }
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private static func finish(_ staged: URL, _ destination: URL, _ overwrite: Bool, _ protecting: [URL]) throws -> URL {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: staged.path, isDirectory: &isDirectory) else {
            throw failure("No output was produced for \(destination.lastPathComponent)")
        }
        if !isDirectory.boolValue {
            let size = (try fm.attributesOfItem(atPath: staged.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else {
                throw failure("The result for \(destination.lastPathComponent) was empty, so it was not saved")
            }
        }
        return try publish(staged, to: destination, overwrite: overwrite, protecting: protecting + protectedFiles).standardizedFileURL
    }

    private static func publish(_ staged: URL, to destination: URL, overwrite: Bool, protecting: [URL]) throws -> URL {
        if overwrite, isReplaceableFile(destination, protecting: protecting) {
            guard rename(staged.path, destination.path) == 0 else {
                throw failure("Could not save \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            return destination
        }
        var target = destination
        var counter = 1
        while true {
            if renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            let code = errno
            if code == ENOTSUP || code == EINVAL {
                // Volumes without an exclusive rename; moveItem also refuses an existing target.
                if !itemExists(target) {
                    try FileManager.default.moveItem(at: staged, to: target)
                    return target
                }
            } else if code != EEXIST {
                throw failure("Could not save \(target.lastPathComponent): \(String(cString: strerror(code)))")
            }
            target = numbered(destination, counter)
            counter += 1
        }
    }

    /// `photo.jpg` -> `photo_1.jpg`, `backup.tar.gz` -> `backup_1.tar.gz`.
    static func numbered(_ url: URL, _ counter: Int) -> URL {
        let folder = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        if name.hasSuffix(".tar.gz") {
            return folder.appendingPathComponent("\(name.dropLast(7))_\(counter).tar.gz")
        }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        return folder.appendingPathComponent(ext.isEmpty ? "\(base)_\(counter)" : "\(base)_\(counter).\(ext)")
    }

    /// True for a name in use, including a dangling symbolic link.
    static func itemExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private static func isReplaceableFile(_ url: URL, protecting: [URL]) -> Bool {
        var target = stat()
        guard lstat(url.path, &target) == 0 else { return true }
        guard target.st_mode & S_IFMT == S_IFREG else { return false }
        // Compared by identity, so other spellings, letter case and links count as the same file.
        return !protecting.contains { other in
            var info = stat()
            return stat(other.path, &info) == 0 && info.st_dev == target.st_dev && info.st_ino == target.st_ino
        }
    }
}

/// Runs command line helpers without a shell. Output is drained while the process runs, so a
/// chatty tool cannot block, and names are always handed over as UTF-8.
enum ToolRunner {
    struct Result {
        let status: Int32
        let output: Data
        let errorText: String
        let signalled: Bool

        /// "exit 1", or "signal 5" for a tool that was stopped.
        var ending: String { "\(signalled ? "signal" : "exit") \(status)" }
    }

    private final class Box: @unchecked Sendable { var data = Data() }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// With a `timeLimit`, a tool that is still running after that many seconds is stopped and reported.
    static func run(_ executable: String, _ arguments: [String], currentDirectory: URL? = nil, outputFile: URL? = nil,
                    timeLimit: TimeInterval? = nil) throws -> Result {
        let process = Process()
        let out = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "en_US.UTF-8"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        if let outputFile {
            guard FileManager.default.createFile(atPath: outputFile.path, contents: nil) else {
                throw SafeOutput.failure("Could not create \(outputFile.lastPathComponent)")
            }
            process.standardOutput = try FileHandle(forWritingTo: outputFile)
        } else {
            process.standardOutput = out
        }
        process.standardError = err
        try process.run()

        let overdue = Flag()
        let watch = DispatchWorkItem {
            overdue.set()
            kill(process.processIdentifier, SIGKILL)
        }
        if let timeLimit { DispatchQueue.global().asyncAfter(deadline: .now() + timeLimit, execute: watch) }
        defer { watch.cancel() }

        let errors = Box()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            errors.data = err.fileHandleForReading.readDataToEndOfFile()
        }
        let output = outputFile != nil ? Data() : out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        if overdue.isSet, let timeLimit {
            throw SafeOutput.failure("no answer within \(Int(timeLimit.rounded(.up))) seconds")
        }
        let text = String(decoding: errors.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return Result(status: process.terminationStatus, output: output, errorText: text,
                      signalled: process.terminationReason == .uncaughtSignal)
    }

    /// Like `run`, but a non-zero exit becomes an error with the tool's own message.
    @discardableResult
    static func check(_ executable: String, _ arguments: [String], currentDirectory: URL? = nil, outputFile: URL? = nil) throws -> Result {
        let result = try run(executable, arguments, currentDirectory: currentDirectory, outputFile: outputFile)
        guard result.status == 0, !result.signalled else {
            let tool = URL(fileURLWithPath: executable).lastPathComponent
            throw SafeOutput.failure(result.errorText.isEmpty ? "\(tool) failed (\(result.ending))" : "\(tool): \(result.errorText.suffix(600))")
        }
        return result
    }
}

import Foundation
import AppKit

@MainActor
public final class FolderWatcherService: ObservableObject {
    public static let shared = FolderWatcherService()

    /// Path, size and change date: a new file under a used name is converted again.
    private struct Version: Hashable {
        let path: String
        let size: Int64
        let modified: Date
    }

    private var timer: Timer?
    private var pendingCandidates: [String: (version: Version, stableTicks: Int)] = [:]
    private var processed: Set<Version> = []
    private var produced: Set<String> = []

    /// Rules used instead of the saved ones (command line), with their own output folder.
    private var ownRules: [WatchRule]?
    private var ownOptions = HeadlessConversionOptions()
    private var report: ((ConversionFileResult) -> Void)?

    private let ignoredExtensions: Set<String> = [
        "tmp", "temp", "part", "partial", "crdownload", "download", "opdownload", "filepart", "ds_store"
    ]

    init() {}

    public func start() {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.scanWatchedFolders()
            }
        }
    }

    /// Watches one folder without touching the rules saved by the app and without any window.
    public func start(rule: WatchRule, options: HeadlessConversionOptions, report: @escaping (ConversionFileResult) -> Void) {
        ownRules = [rule]
        ownOptions = options
        self.report = report
        start()
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        pendingCandidates.removeAll()
    }

    public func addRule(folderURL: URL, targetFormat: String, moveOriginals: Bool = false) {
        var rules = SettingsStore.shared.watchRules
        rules.removeAll { $0.folderPath == folderURL.path }
        rules.append(WatchRule(folderPath: folderURL.path, targetFormat: targetFormat, moveOriginals: moveOriginals, isEnabled: true))
        SettingsStore.shared.watchRules = rules
    }

    public func removeRule(id: UUID) {
        var rules = SettingsStore.shared.watchRules
        rules.removeAll { $0.id == id }
        SettingsStore.shared.watchRules = rules
    }

    public func toggleRule(id: UUID) {
        var rules = SettingsStore.shared.watchRules
        if let idx = rules.firstIndex(where: { $0.id == id }) {
            rules[idx].isEnabled.toggle()
            SettingsStore.shared.watchRules = rules
        }
    }

    private func scanWatchedFolders() {
        for rule in (ownRules ?? SettingsStore.shared.watchRules) where rule.isEnabled {
            for file in settledFiles(for: rule) {
                Task { await processWatchFile(file, rule: rule) }
            }
        }
    }

    /// One look at the folder: files whose size and date did not change for two looks, once each.
    func settledFiles(for rule: WatchRule) -> [URL] {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: rule.folderPath)
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        let target = ConversionMatrix.normalizeExtension(rule.targetFormat)
        var ready: [URL] = []

        for file in files {
            let ext = file.pathExtension.lowercased()
            let path = file.path
            if ignoredExtensions.contains(ext) || produced.contains(path) || ConversionMatrix.normalizeExtension(ext) == target {
                continue
            }
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0,
                  let modified = attrs[.modificationDate] as? Date else {
                continue
            }
            let version = Version(path: path, size: size, modified: modified)
            if processed.contains(version) { continue }

            // Finder marks a file it is still copying with the creation date January 24, 1984
            if let created = attrs[.creationDate] as? Date {
                let comps = Calendar.current.dateComponents([.year, .month, .day], from: created)
                if comps.year == 1984 && comps.month == 1 && comps.day == 24 {
                    continue
                }
            }

            guard let candidate = pendingCandidates[path], candidate.version == version else {
                pendingCandidates[path] = (version, 0)
                continue
            }
            if candidate.stableTicks + 1 >= 2 {
                pendingCandidates[path] = nil
                processed.insert(version)
                ready.append(file)
            } else {
                pendingCandidates[path] = (version, candidate.stableTicks + 1)
            }
        }
        return ready
    }

    private func processWatchFile(_ file: URL, rule: WatchRule) async {
        let isCommandLine = ownRules != nil
        var options = ownOptions
        if !isCommandLine {
            let store = SettingsStore.shared
            options.quality = store.jpegQuality
            options.dpi = store.pdfDPI
            if !store.saveBesideOriginal && !store.customOutputDirectory.isEmpty {
                options.outputDirectory = URL(fileURLWithPath: store.customOutputDirectory)
            }
            ProgressHUDManager.shared.startJob(title: "Converting...", detail: "\(file.lastPathComponent) to \(rule.targetFormat.uppercased())")
        }
        let result = await Self.convert(file, rule: rule, options: options) {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
        produced.formUnion(result.outputs)
        report?(result)
        guard !isCommandLine else { return }

        let outputs = result.outputs.map { URL(fileURLWithPath: $0) }
        if result.success {
            ProgressHUDManager.shared.finishJob(outputURLs: outputs)
        } else {
            ProgressHUDManager.shared.failJob(error: result.error ?? "Unknown error")
        }
        ConversionHistoryManager.shared.record(
            sources: [file], outputs: outputs, format: rule.targetFormat.lowercased(), success: result.success, error: result.error
        )
    }

    /// Converts one file. The original goes to the Trash only when the rule asks for it and every
    /// result exists on disk with content.
    static func convert(
        _ file: URL,
        rule: WatchRule,
        options: HeadlessConversionOptions,
        trash: (URL) throws -> Void
    ) async -> ConversionFileResult {
        let report = await ConversionEngine.runHeadlessConvert(urls: [file], toExtension: rule.targetFormat, options: options)
        let result = report.results[0]
        let isSaved = result.success && !result.outputs.isEmpty && result.outputs.allSatisfy {
            $0 != file.path && ImageProcessor.fileSize(URL(fileURLWithPath: $0)) > 0
        }
        if rule.moveOriginals && isSaved {
            try? trash(file)
        }
        return result
    }
}

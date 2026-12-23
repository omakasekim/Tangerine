import Foundation

/// The command line encoders Tangerine uses for formats macOS cannot write. Copies come with the
/// app; an installed one is used when the bundled copy lacks an encoder. Every candidate is
/// started once before it is trusted, and one that cannot start is reported, never skipped in silence.
public enum HelperTools {
    struct Tool {
        let path: String
        let encoders: Set<String>
    }

    struct Lookup {
        var tools: [Tool] = []
        var problems: [String] = []
    }

    static let ffmpeg = find("ffmpeg", in: candidates("ffmpeg"))
    static let cwebp = find("cwebp", in: candidates("cwebp"))

    /// The ffmpeg encoders a format needs. An empty list means that any working ffmpeg will do.
    static let requiredEncoders: [String: Set<String>] = [
        "mp3": ["libmp3lame"], "ogg": [], "opus": [], "wma": ["wmav2"], "mkv": [],
        "webm": ["libvpx-vp9", "libopus"], "avi": ["mpeg4", "libmp3lame"], "wmv": ["wmv2", "wmav2"],
    ]

    static func ffmpeg(with encoders: Set<String> = []) -> Tool? {
        ffmpeg.tools.first { encoders.isSubset(of: $0.encoders) }
    }

    /// Why a format cannot be written on this Mac, or nil when it can.
    public static func reasonUnavailable(_ format: String) -> String? {
        let format = format.lowercased()
        if format == "webp" {
            return cwebp.tools.isEmpty ? explain("cwebp", [], cwebp.problems, install: "webp") : nil
        }
        guard let encoders = requiredEncoders[format], ffmpeg(with: encoders) == nil else { return nil }
        return explain("ffmpeg", encoders, ffmpeg.problems, install: "ffmpeg")
    }

    /// Formats that cannot be written on this Mac, with the reason.
    public static var unavailableFormats: [(format: String, reason: String)] {
        (Array(requiredEncoders.keys) + ["webp"]).sorted().compactMap { format in
            reasonUnavailable(format).map { (format.uppercased(), $0) }
        }
    }

    /// Helpers that are present but do not start.
    public static var problems: [String] { ffmpeg.problems + cwebp.problems }

    static func explain(_ name: String, _ encoders: Set<String>, _ problems: [String], install: String) -> String {
        let wanted = encoders.isEmpty ? name : "\(name) with \(encoders.sorted().joined(separator: " and "))"
        return (["No working \(wanted) was found. Install it with: brew install \(install)"] + problems).joined(separator: ". ")
    }

    /// macOS checks a program before its first start, and that check can stall. `timeLimit` keeps the app from waiting forever.
    static func find(_ name: String, in paths: [String], timeLimit: TimeInterval = 30) -> Lookup {
        var result = Lookup()
        for path in paths where FileManager.default.fileExists(atPath: path) {
            do {
                let answer = try ToolRunner.run(path, name == "ffmpeg" ? ["-hide_banner", "-encoders"] : ["-version"],
                                                timeLimit: timeLimit)
                guard answer.status == 0 else {
                    result.problems.append("\(path) does not start (\(answer.ending))")
                    continue
                }
                // Lines look like " A....D libmp3lame           libmp3lame MP3 (MPEG audio layer 3)".
                var encoders: Set<String> = []
                if name == "ffmpeg" {
                    for line in String(decoding: answer.output, as: UTF8.self).components(separatedBy: "\n") {
                        let words = line.components(separatedBy: " ").filter { !$0.isEmpty }
                        if words.count > 1, words[0].count == 6 { encoders.insert(words[1]) }
                    }
                }
                result.tools.append(Tool(path: path, encoders: encoders))
            } catch {
                result.problems.append("\(path) does not start (\(error.localizedDescription))")
            }
        }
        return result
    }

    private static func candidates(_ name: String) -> [String] {
        [bundledResource("Tools/\(name)")?.path].compactMap { $0 }
            + ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/opt/local/bin/\(name)"]
    }

    /// A file from `Resources`: inside the app, next to the command line tool when that is started
    /// through a link, or in the source checkout this was built from. The caller's current folder is
    /// never searched, because it could hold somebody else's program.
    static func bundledResource(_ path: String) -> URL? {
        let program = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folders = [
            Bundle.main.resourceURL,
            program.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources"),
            package.appendingPathComponent("Resources"),
        ]
        return folders.compactMap { $0?.appendingPathComponent(path) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

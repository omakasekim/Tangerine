import Foundation
import AVFoundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Video and audio. macOS writes MP4, MOV, M4A, WAV, AIFF, FLAC and AAC itself; the other formats
/// need an ffmpeg with the right encoders (see `HelperTools`) and fail with an explanation without one.
public struct MediaProcessor: Sendable {
    // MARK: - Public operations

    public static func convert(
        urls: [URL],
        toExtension ext: String,
        outputDirectory: URL? = nil,
        overwrite: Bool = false,
        stripMetadata strip: Bool = false
    ) async throws -> [URL] {
        let target = try PathGuard.sanitizeExtension(ext)
        let isAudio = FileCategory.detect(from: [URL(fileURLWithPath: "x.\(target)")]) == .audio
        return try await each(urls, extension: target, suffix: "", outputDirectory, overwrite) { url, staged in
            if isAudio, nativeType(url) != nil, try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).isEmpty {
                throw SafeOutput.failure("\(url.lastPathComponent) has no audio track")
            }
            switch target {
            case "mp4", "mov": try await exportVideo(from: url, to: staged, strip: strip)
            case "gif": try await videoToGIF(from: url, to: staged)
            case "m4a", "wav", "aiff", "flac", "aac": try await exportAudio(from: url, to: staged, format: target, strip: strip)
            case _ where HelperTools.requiredEncoders[target] != nil: try await exportWithFFmpeg(from: url, to: staged, format: target, strip: strip)
            default: throw SafeOutput.failure("Cannot convert media to .\(target)")
            }
        }
    }

    public static func mute(urls: [URL], outputDirectory: URL? = nil, overwrite: Bool = false) async throws -> [URL] {
        try await each(urls, extension: nil, suffix: "_muted", outputDirectory, overwrite) { url, staged in
            guard let type = nativeType(url) else {
                try ffmpeg(["-i", url.path, "-map", "0:v", "-c", "copy", "-an", staged.path], needed: "muting .\(url.pathExtension) files")
                return
            }
            let asset = AVURLAsset(url: url)
            let copy = try await composition(of: asset, types: [.video])
            try await export(copy, preset: AVAssetExportPresetPassthrough, type: type, to: staged, metadata: try await asset.load(.metadata))
        }
    }

    public static func snapshot(urls: [URL], outputDirectory: URL? = nil, overwrite: Bool = false) async throws -> [URL] {
        try await each(urls, extension: "png", suffix: "_snapshot", outputDirectory, overwrite) { url, staged in
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            let duration = try await asset.load(.duration).seconds
            let (image, _) = try await generator.image(at: CMTime(seconds: min(0.1, duration / 2), preferredTimescale: 600))
            guard let destination = CGImageDestinationCreateWithURL(staged as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw SafeOutput.failure("The snapshot could not be created")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw SafeOutput.failure("The snapshot could not be written") }
        }
    }

    /// Re-encodes video as HEVC at its own size. The result is never larger than the source: when
    /// nothing can be saved, the copy holds the original data.
    public static func compress(urls: [URL], outputDirectory: URL? = nil, overwrite: Bool = false) async throws -> [URL] {
        try await each(urls, extension: nil, suffix: "_compressed", outputDirectory, overwrite) { url, staged in
            guard let type = nativeType(url) else {
                throw SafeOutput.failure("Only MP4, MOV and M4V videos can be compressed. Convert \(url.lastPathComponent) to MP4 first.")
            }
            let asset = AVURLAsset(url: url)
            guard try await !asset.loadTracks(withMediaType: .video).isEmpty else {
                throw SafeOutput.failure("\(url.lastPathComponent) has no video track")
            }
            try await export(asset, preset: AVAssetExportPresetHEVCHighestQuality, type: type, to: staged,
                             sizeLimit: ImageProcessor.fileSize(url) * 6 / 10)
            try await requireSameDuration(asset, staged)
            if ImageProcessor.fileSize(staged) >= ImageProcessor.fileSize(url) {
                try FileManager.default.removeItem(at: staged)
                try FileManager.default.copyItem(at: url, to: staged)
            }
        }
    }

    /// Keeps the part between two times (in seconds) without re-encoding. Cuts start at the
    /// nearest position the format allows.
    public static func trim(
        urls: [URL],
        startTime: Double = 0.0,
        endTime: Double? = nil,
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        try await each(urls, extension: nil, suffix: "_trimmed", outputDirectory, overwrite) { url, staged in
            let asset = AVURLAsset(url: url)
            let type = nativeType(url)
            let total: Double
            if type != nil {
                total = try await asset.load(.duration).seconds
            } else {
                total = endTime ?? .greatestFiniteMagnitude
            }
            let end = min(total, endTime ?? total)
            guard startTime >= 0, startTime < end else {
                throw SafeOutput.failure("The start of the cut must be before its end and inside the file")
            }
            guard let type else {
                let limit = end == .greatestFiniteMagnitude ? [] : ["-t", String(end - startTime)]
                try ffmpeg(["-ss", String(startTime), "-i", url.path] + limit + ["-map", "0", "-c", "copy", staged.path],
                           needed: "trimming .\(url.pathExtension) files")
                return
            }
            let range = CMTimeRange(start: CMTime(seconds: startTime, preferredTimescale: 600),
                                    end: CMTime(seconds: end, preferredTimescale: 600))
            try await export(asset, preset: AVAssetExportPresetPassthrough, type: type, to: staged, range: range)
        }
    }

    /// Copies only the picture and sound tracks. Titles, dates, device names and the location
    /// (including the timed location track of phone videos) stay behind.
    public static func stripMetadata(urls: [URL], outputDirectory: URL? = nil, overwrite: Bool = false) async throws -> [URL] {
        try await each(urls, extension: nil, suffix: "_nometa", outputDirectory, overwrite) { url, staged in
            if let type = nativeType(url) {
                let copy = try await composition(of: AVURLAsset(url: url), types: [.video, .audio])
                try await export(copy, preset: AVAssetExportPresetPassthrough, type: type, to: staged, metadata: [])
            } else {
                try ffmpeg(["-i", url.path, "-map", "0:V?", "-map", "0:a?", "-map_metadata", "-1", "-map_chapters", "-1",
                            "-c", "copy", "-fflags", "+bitexact", "-flags:v", "+bitexact", "-flags:a", "+bitexact", staged.path],
                           needed: "removing metadata from .\(url.pathExtension) files")
            }
        }
    }

    // MARK: - Shared steps

    private static func each(
        _ urls: [URL],
        extension ext: String?,
        suffix: String,
        _ outputDirectory: URL?,
        _ overwrite: Bool,
        _ body: (URL, URL) async throws -> Void
    ) async throws -> [URL] {
        var results: [URL] = []
        for url in urls {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw SafeOutput.failure("Input file not found: \(url.path)")
            }
            let out = try PathGuard.safeDestinationURL(
                for: url, newExtension: ext ?? url.pathExtension, outputDirectory: outputDirectory, suffix: suffix, overwrite: true
            )
            results.append(try await SafeOutput.write(to: out, overwrite: overwrite, protecting: urls + results) { staged in
                try await body(url, staged)
            })
        }
        return results
    }

    /// Containers AVFoundation can write under the same extension.
    private static func nativeType(_ url: URL) -> AVFileType? {
        switch url.pathExtension.lowercased() {
        case "mp4": return .mp4
        case "mov": return .mov
        case "m4v": return .m4v
        case "m4a": return .m4a
        default: return nil
        }
    }

    private static func composition(of asset: AVAsset, types: [AVMediaType]) async throws -> AVMutableComposition {
        let result = AVMutableComposition()
        let duration = try await asset.load(.duration)
        for type in types {
            for track in try await asset.loadTracks(withMediaType: type) {
                guard let copy = result.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw SafeOutput.failure("The media tracks could not be copied")
                }
                let range = try await track.load(.timeRange)
                try copy.insertTimeRange(CMTimeRange(start: range.start, end: min(range.end, duration)), of: track, at: range.start)
                if type == .video { copy.preferredTransform = try await track.load(.preferredTransform) }
            }
        }
        guard !result.tracks.isEmpty else { throw SafeOutput.failure("The file has no \(types == [.video] ? "video" : "playable") track") }
        return result
    }

    private static func export(
        _ asset: AVAsset,
        preset: String,
        type: AVFileType,
        to staged: URL,
        range: CMTimeRange? = nil,
        metadata: [AVMetadataItem]? = nil,
        sizeLimit: Int64? = nil
    ) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset), session.supportedFileTypes.contains(type) else {
            throw SafeOutput.failure("macOS cannot write this file as .\(staged.pathExtension)")
        }
        session.outputURL = staged
        session.outputFileType = type
        if let range { session.timeRange = range }
        if let metadata { session.metadata = metadata }
        if let sizeLimit { session.fileLengthLimit = sizeLimit }
        await session.export()
        guard session.status == .completed else {
            throw session.error ?? SafeOutput.failure("The export did not finish")
        }
    }

    private static func requireSameDuration(_ source: AVAsset, _ result: URL) async throws {
        let before = try await source.load(.duration).seconds
        let after = try await AVURLAsset(url: result).load(.duration).seconds
        guard after >= before - max(0.5, before * 0.01) else {
            throw SafeOutput.failure("The result was cut short, so it was not saved")
        }
    }

    // MARK: - Conversions

    private static func exportVideo(from url: URL, to staged: URL, strip: Bool) async throws {
        let asset = AVURLAsset(url: url)
        let type: AVFileType = staged.pathExtension == "mov" ? .mov : .mp4
        let readable = (try? await asset.load(.isReadable)) ?? false
        let video = readable ? ((try? await asset.loadTracks(withMediaType: .video)) ?? []) : []
        guard !video.isEmpty else {
            // The bundled ffmpeg has no libx264; the encoder of macOS takes its place at a similar quality.
            let encoder = HelperTools.ffmpeg(with: ["libx264"]) != nil
                ? ["libx264", "-crf", "18"] : ["h264_videotoolbox", "-q:v", "75", "-allow_sw", "1"]
            try ffmpeg(["-i", url.path, "-map", "0:V", "-map", "0:a?", "-c:v"] + encoder + ["-pix_fmt", "yuv420p",
                        "-c:a", "aac", "-b:a", "256k"] + (strip ? ["-map_metadata", "-1"] : []) + ["-movflags", "+faststart", staged.path],
                       encoders: [encoder[0]], needed: "reading .\(url.pathExtension) video")
            return
        }
        let source: AVAsset = strip ? try await composition(of: asset, types: [.video, .audio]) : asset
        let metadata: [AVMetadataItem]? = strip ? [] : nil
        // MP4 and MOV usually hold the same streams, so try to change only the container first.
        if await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPresetPassthrough, with: source, outputFileType: type) {
            do {
                try await export(source, preset: AVAssetExportPresetPassthrough, type: type, to: staged, metadata: metadata)
                return
            } catch {
                try? FileManager.default.removeItem(at: staged)
            }
        }
        try await export(source, preset: AVAssetExportPresetHighestQuality, type: type, to: staged, metadata: metadata)
        try await requireSameDuration(asset, staged)
    }

    private static func exportAudio(from url: URL, to staged: URL, format: String, strip: Bool) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let isVideo = !((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty

        // AAC and Apple Lossless go into M4A unchanged.
        if format == "m4a", let track = tracks.first, nativeType(url) != nil {
            let codecs = try await track.load(.formatDescriptions).map { CMFormatDescriptionGetMediaSubType($0) }
            if codecs.allSatisfy({ $0 == kAudioFormatMPEG4AAC || $0 == kAudioFormatAppleLossless }) {
                let audio = try await composition(of: asset, types: [.audio])
                try await export(audio, preset: AVAssetExportPresetPassthrough, type: .m4a, to: staged,
                                 metadata: strip ? [] : try await asset.load(.metadata))
                return
            }
        }
        // ffmpeg keeps titles and artists; afconvert is part of macOS but drops them.
        if HelperTools.ffmpeg() != nil {
            try await exportWithFFmpeg(from: url, to: staged, format: format, strip: strip)
            return
        }
        var input = url
        if isVideo {
            input = staged.deletingLastPathComponent().appendingPathComponent("audio.mov")
            let audio = try await composition(of: asset, types: [.audio])
            try await export(audio, preset: AVAssetExportPresetPassthrough, type: .mov, to: input)
        }
        let deep = sampleDepth(of: tracks.isEmpty ? [] : try await tracks[0].load(.formatDescriptions)) > 16
        let arguments: [String]
        switch format {
        case "wav": arguments = ["-f", "WAVE", "-d", deep ? "LEI24" : "LEI16"]
        case "aiff": arguments = ["-f", "AIFF", "-d", deep ? "BEI24" : "BEI16"]
        case "flac": arguments = ["-f", "flac", "-d", "flac"]
        case "aac": arguments = ["-f", "adts", "-d", "aac", "-q", "127"]
        default: arguments = ["-f", "m4af", "-d", "aac", "-q", "127", "-s", "3", "-u", "vbrq", "110"]
        }
        if format == "flac", deep {
            throw SafeOutput.failure("Writing 24-bit FLAC needs ffmpeg (brew install ffmpeg); without it the sound would be reduced to 16 bit")
        }
        try ToolRunner.check("/usr/bin/afconvert", arguments + [input.path, staged.path])
    }

    private static func sampleDepth(of formats: [CMFormatDescription]) -> UInt32 {
        guard let format = formats.first, let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return 16 }
        if basic.mFormatID == kAudioFormatLinearPCM { return basic.mBitsPerChannel }
        if basic.mFormatID == kAudioFormatFLAC || basic.mFormatID == kAudioFormatAppleLossless {
            return basic.mFormatFlags >= kAppleLosslessFormatFlag_20BitSourceData ? 24 : 16
        }
        return 16
    }

    private static func exportWithFFmpeg(from url: URL, to staged: URL, format: String, strip: Bool) async throws {
        let audioOnly = ["-map", "0:a:0", "-vn"]
        let video = ["-map", "0:V", "-map", "0:a?"]
        var encoders = HelperTools.requiredEncoders[format] ?? []
        let arguments: [String]
        switch format {
        case "ogg" where HelperTools.ffmpeg(with: ["libvorbis"]) != nil:
            encoders = ["libvorbis"]
            arguments = audioOnly + ["-c:a", "libvorbis", "-q:a", "7"]
        case "ogg", "opus":
            // Without libvorbis an .ogg file holds Opus: ffmpeg's own Vorbis encoder damages stereo sound.
            guard HelperTools.ffmpeg(with: ["libopus"]) != nil else {
                try exportOpusWithMacOS(from: url, to: staged, strip: strip)
                return
            }
            encoders = ["libopus"]
            arguments = audioOnly + ["-c:a", "libopus", "-b:a", "160k"]
        case "mp3": arguments = audioOnly + ["-c:a", "libmp3lame", "-q:a", "0"]
        case "wma": arguments = audioOnly + ["-c:a", "wmav2", "-b:a", "256k"]
        case "m4a", "aac": arguments = audioOnly + ["-c:a", "aac", "-b:a", "256k"]
        case "flac": arguments = audioOnly + ["-c:a", "flac"]
        case "wav", "aiff":
            let tracks = (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio)) ?? []
            let deep = sampleDepth(of: tracks.isEmpty ? [] : try await tracks[0].load(.formatDescriptions)) > 16
            arguments = audioOnly + ["-c:a", "pcm_s\(deep ? 24 : 16)\(format == "wav" ? "le" : "be")"]
                + (format == "aiff" ? ["-write_id3v2", "1"] : [])
        case "mkv": arguments = video + ["-map", "0:s?", "-c", "copy", "-c:s", "srt"]
        case "webm": arguments = video + ["-c:v", "libvpx-vp9", "-crf", "30", "-b:v", "0", "-row-mt", "1", "-c:a", "libopus", "-b:a", "160k"]
        case "avi": arguments = video + ["-c:v", "mpeg4", "-q:v", "2", "-c:a", "libmp3lame", "-q:a", "0"]
        case "wmv": arguments = video + ["-c:v", "wmv2", "-q:v", "2", "-c:a", "wmav2", "-b:a", "256k"]
        default: throw SafeOutput.failure("Cannot convert media to .\(format)")
        }
        try ffmpeg(["-i", url.path] + arguments + (strip ? ["-map_metadata", "-1", "-map_chapters", "-1"] : []) + [staged.path],
                   encoders: encoders, needed: "creating .\(format) files")
    }

    /// macOS encodes Opus but cannot store it with tags, so ffmpeg only decodes and repacks here.
    private static func exportOpusWithMacOS(from url: URL, to staged: URL, strip: Bool) throws {
        let purpose = "creating .\(staged.pathExtension) files"
        let folder = staged.deletingLastPathComponent()
        let sound = folder.appendingPathComponent("sound.caf"), encoded = folder.appendingPathComponent("sound.mp4")
        try ffmpeg(["-i", url.path, "-map", "0:a:0", "-vn", "-c:a", "pcm_s24le", sound.path], needed: purpose)
        guard try AVAudioFile(forReading: sound).fileFormat.channelCount <= 2 else {
            throw SafeOutput.failure("Surround sound as .\(staged.pathExtension) needs an ffmpeg with libopus (brew install ffmpeg)")
        }
        try ToolRunner.check("/usr/bin/afconvert", ["-f", "mp4f", "-d", "opus@48000", "-b", "160000", sound.path, encoded.path])
        // Ogg files keep their tags on the sound track, other files on the file itself.
        let tags = strip ? ["-map_metadata", "-1", "-map_chapters", "-1"] : ["-map_metadata", "1", "-map_metadata:s:a:0", "1:s:a:0"]
        try ffmpeg(["-i", encoded.path, "-i", url.path, "-map", "0:a:0"] + tags + ["-c", "copy", staged.path], needed: purpose)
    }

    /// Paths are absolute, so a leading dash or a colon in a file name is never read as an option or protocol.
    private static func ffmpeg(_ arguments: [String], encoders: Set<String> = [], needed purpose: String) throws {
        guard let tool = HelperTools.ffmpeg(with: encoders) else {
            let reason = HelperTools.explain("ffmpeg", encoders, HelperTools.ffmpeg.problems, install: "ffmpeg")
            throw SafeOutput.failure("ffmpeg is needed for \(purpose). \(reason)")
        }
        try ToolRunner.check(tool.path, ["-nostdin", "-v", "error", "-xerror", "-protocol_whitelist", "file", "-y"] + arguments)
    }

    /// Ten frames per second (fewer for long clips, at most 600 frames), at most 800 pixels wide or
    /// high, with the playing time of the video.
    private static func videoToGIF(from url: URL, to staged: URL) async throws {
        var asset = AVURLAsset(url: url)
        if !((try? await asset.load(.isReadable)) ?? false) {
            // macOS cannot open MKV, WebM or WMV, so ffmpeg makes a file it can read first.
            let readable = staged.deletingLastPathComponent().appendingPathComponent("video.mp4")
            try await exportVideo(from: url, to: readable, strip: true)
            asset = AVURLAsset(url: readable)
        }
        let duration = try await asset.load(.duration).seconds
        guard duration > 0 else { throw SafeOutput.failure("\(url.lastPathComponent) has no playable video") }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 800, height: 800)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)

        let count = max(1, min(600, Int((duration * 10).rounded())))
        let delay = duration / Double(count)
        guard let destination = CGImageDestinationCreateWithURL(staged as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw SafeOutput.failure("The GIF could not be created")
        }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let properties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary
        var last: CGImage?
        for index in 0..<count {
            try Task.checkCancellation()
            // Sound can outlast the picture; the final frame then stays on screen.
            let time = CMTime(seconds: Double(index) * delay, preferredTimescale: 600)
            if let frame = try? await generator.image(at: time).image { last = frame }
            guard let last else { throw SafeOutput.failure("\(url.lastPathComponent) has no readable video frames") }
            CGImageDestinationAddImage(destination, last, properties)
        }
        guard CGImageDestinationFinalize(destination) else { throw SafeOutput.failure("The GIF could not be written") }
    }
}

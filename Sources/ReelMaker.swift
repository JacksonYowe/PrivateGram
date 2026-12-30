import AVFoundation
import CoreImage
import CoreText
import ImageIO

// Turns a photo or video plus the person's own audio file into an MP4 for the web Reel uploader.
// The top half has no UI so it can be run and checked on a Mac; the screen is below, iOS only.

// MARK: - Engine

/// Everything that decides what the finished file looks and sounds like.
struct ReelSpec {
    /// The picked video, or the short clip made from a photo.
    var videoURL: URL
    var isPhoto: Bool
    var videoStart: Double = 0
    var duration: Double
    var fill = true
    var songURL: URL?
    var songStart: Double = 0
    var songVolume: Float = 1
    var originalVolume: Float = 1
    var fade = true
    /// Nil or empty title and artist means no label.
    var labelTitle: String?
    var labelArtist: String?
    /// 0 is the top of the allowed area, 1 the bottom.
    var labelPosition: Double = 0.8
}

/// Preview and export both use this, so what is seen is what gets posted.
struct ReelBuild {
    let composition: AVComposition
    let videoComposition: AVVideoComposition
    let audioMix: AVAudioMix
    let duration: CMTime
}

enum ReelError: LocalizedError {
    case badPhoto, badVideo, protectedSong, badSong, exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .badPhoto: return "That photo could not be read."
        case .badVideo: return "That video could not be used. Try another one."
        case .protectedSong:
            return "That song is copy-protected, so it cannot be used. Only your own or royalty-free audio works."
        case .badSong: return "That file has no audio this app can read."
        case .exportFailed(let why): return "The video could not be made. \(why)"
        }
    }
}

enum ReelEngine {
    static let size = CGSize(width: 1080, height: 1920)
    static let maxSeconds = 60.0
    private static let timescale: CMTimeScale = 600

    /// Rounded down to whole frames so the result never runs past the limit.
    private static func frameTime(_ seconds: Double) -> CMTime {
        CMTime(value: CMTimeValue((seconds * 30 + 0.001).rounded(.down)) * 20, timescale: timescale)
    }

    // MARK: Photo to clip

    /// Writes one second of the still picture; the composition stretches it to the chosen length.
    static func makeStillClip(from imageURL: URL, to output: URL) async throws {
        let image = try loadImage(imageURL)
        let width = image.width, height = image.height
        // Only as large as filling the frame needs, and within what H.264 allows.
        var scale = min(1, max(size.width / CGFloat(width), size.height / CGFloat(height)))
        scale = min(scale, 4096 / CGFloat(max(width, height)))
        let outWidth = max(64, Int(CGFloat(width) * scale) & ~1)
        let outHeight = max(64, Int(CGFloat(height) * scale) & ~1)

        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outWidth,
            AVVideoHeightKey: outHeight,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outWidth,
            kCVPixelBufferHeightKey as String: outHeight
        ])
        writer.add(input)
        guard writer.startWriting() else { throw ReelError.badPhoto }
        writer.startSession(atSourceTime: .zero)

        var buffer: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
        guard let buffer else { throw ReelError.badPhoto }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: outWidth, height: outHeight,
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        if let context {
            let bounds = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
            // Transparent pictures would otherwise turn into noise.
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(bounds)
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard context != nil else { throw ReelError.badPhoto }

        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw ReelError.badPhoto }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
            else { throw ReelError.badPhoto }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 30, timescale: 30))
        await writer.finishWriting()
        guard writer.status == .completed else { throw ReelError.badPhoto }
    }

    /// Decodes at a bounded size and applies the camera's rotation flag.
    private static func loadImage(_ url: URL) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw ReelError.badPhoto }
        return image
    }

    // MARK: Checks

    static func videoLength(_ url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let (protected, duration) = try await asset.load(.hasProtectedContent, .duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard !protected, !tracks.isEmpty, duration.seconds.isFinite, duration.seconds > 0
        else { throw ReelError.badVideo }
        return duration.seconds
    }

    static func checkSong(_ url: URL) async throws -> (length: Double, title: String, artist: String) {
        let asset = AVURLAsset(url: url)
        let protected: Bool, exportable: Bool, duration: CMTime, metadata: [AVMetadataItem]
        do {
            (protected, exportable, duration, metadata) =
                try await asset.load(.hasProtectedContent, .isExportable, .duration, .commonMetadata)
        } catch {
            throw ReelError.badSong
        }
        if protected || !exportable { throw ReelError.protectedSong }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty, duration.seconds.isFinite, duration.seconds > 0 else { throw ReelError.badSong }

        func text(_ identifier: AVMetadataIdentifier) async -> String {
            guard let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: identifier).first,
                  let value = try? await item.load(.stringValue) else { return "" }
            return value
        }
        return (duration.seconds, await text(.commonIdentifierTitle), await text(.commonIdentifierArtist))
    }

    // MARK: Composition

    static func build(_ spec: ReelSpec) async throws -> ReelBuild {
        let asset = AVURLAsset(url: spec.videoURL)
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else { throw ReelError.badVideo }
        let (videoRange, transform) = try await sourceVideo.load(.timeRange, .preferredTransform)

        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw ReelError.badVideo }
        video.preferredTransform = transform

        var total = frameTime(min(spec.duration, maxSeconds))
        var mix: [AVMutableAudioMixInputParameters] = []

        if spec.isPhoto {
            try video.insertTimeRange(videoRange, of: sourceVideo, at: .zero)
            video.scaleTimeRange(CMTimeRange(start: .zero, duration: videoRange.duration), toDuration: total)
        } else {
            let start = CMTimeAdd(videoRange.start, CMTime(seconds: spec.videoStart, preferredTimescale: timescale))
            let available = CMTimeSubtract(videoRange.end, start).seconds
            total = frameTime(min(spec.duration, maxSeconds, available))
            guard total > .zero else { throw ReelError.badVideo }
            let wanted = CMTimeRange(start: start, duration: total)
            try video.insertTimeRange(wanted, of: sourceVideo, at: .zero)

            if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first {
                let audioRange = try await sourceAudio.load(.timeRange)
                let part = wanted.intersection(audioRange)
                if part.duration > .zero,
                   let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    // Keep the offset when the sound starts later than the picture.
                    try track.insertTimeRange(part, of: sourceAudio, at: CMTimeSubtract(part.start, start))
                    let parameters = AVMutableAudioMixInputParameters(track: track)
                    parameters.setVolume(spec.originalVolume, at: .zero)
                    mix.append(parameters)
                }
            }
        }

        if let songURL = spec.songURL {
            let song = AVURLAsset(url: songURL)
            guard let source = try await song.loadTracks(withMediaType: .audio).first else { throw ReelError.badSong }
            let songRange = try await source.load(.timeRange)
            let offset = min(max(0, spec.songStart), max(0, songRange.duration.seconds - 1))
            let start = CMTimeAdd(songRange.start, CMTime(seconds: offset, preferredTimescale: timescale))
            let length = CMTimeMinimum(total, CMTimeSubtract(songRange.end, start))
            if length > .zero,
               let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try track.insertTimeRange(CMTimeRange(start: start, duration: length), of: source, at: .zero)
                let parameters = AVMutableAudioMixInputParameters(track: track)
                let volume = spec.songVolume
                if spec.fade {
                    let ramp = CMTime(seconds: min(1, length.seconds / 4), preferredTimescale: timescale)
                    parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume,
                                             timeRange: CMTimeRange(start: .zero, duration: ramp))
                    parameters.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0,
                                             timeRange: CMTimeRange(start: CMTimeSubtract(length, ramp), duration: ramp))
                } else {
                    parameters.setVolume(volume, at: .zero)
                }
                mix.append(parameters)
            }
        }

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mix

        let label = makeLabel(title: spec.labelTitle ?? "", artist: spec.labelArtist ?? "")
            .map { place($0, at: spec.labelPosition) }
        let videoComposition = try await filtered(composition, fill: spec.fill, label: label)

        guard let frozen = composition.copy() as? AVComposition else { throw ReelError.badVideo }
        return ReelBuild(composition: frozen, videoComposition: videoComposition, audioMix: audioMix, duration: total)
    }

    private static func filtered(_ asset: AVAsset, fill: Bool, label: CIImage?) async throws -> AVVideoComposition {
        let frame = CGRect(origin: .zero, size: size)
        let result = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            // The source image already has the track's rotation applied.
            var image = request.sourceImage
            let extent = image.extent
            let sx = frame.width / extent.width, sy = frame.height / extent.height
            let scale = fill ? max(sx, sy) : min(sx, sy)
            image = image
                .transformed(by: CGAffineTransform(translationX: -extent.midX, y: -extent.midY))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .transformed(by: CGAffineTransform(translationX: frame.midX, y: frame.midY))
            var output = image.composited(over: CIImage(color: .black).cropped(to: frame))
            if let label { output = label.composited(over: output) }
            request.finish(with: output.cropped(to: frame), context: nil)
        }
        result.renderSize = size
        result.frameDuration = CMTime(value: 1, timescale: 30)
        // Otherwise the source's own frame rate wins over the 30 fps above.
        result.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        // HDR phone video is brought down to ordinary colour, which Instagram's site expects.
        result.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        result.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        result.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return result
    }

    // MARK: Label

    /// A dark pill with the song's title and artist. Drawn into the picture, so not tappable.
    private static func makeLabel(title: String, artist: String) -> CIImage? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let grey = CGColor(red: 1, green: 1, blue: 1, alpha: 0.78)
        let maxText: CGFloat = 800

        func line(_ text: String, _ type: CTFontUIFontType, _ points: CGFloat, _ color: CGColor) -> CTLine? {
            guard !text.isEmpty, let font = CTFontCreateUIFontForLanguage(type, points, nil) else { return nil }
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ]
            let full = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            let dots = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: attributes))
            return CTLineCreateTruncatedLine(full, Double(maxText), .end, dots) ?? full
        }

        let lines = [line(title, .emphasizedSystem, 46, white), line(artist, .system, 36, grey)].compactMap { $0 }
        guard !lines.isEmpty else { return nil }
        let widths = lines.map { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) }
        let rowHeight: CGFloat = 58
        let width = Int(min(maxText, widths.max() ?? 0).rounded(.up)) + 72
        let height = Int(rowHeight * CGFloat(lines.count)) + 40

        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.6)
        context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: width, height: height),
                               cornerWidth: 32, cornerHeight: 32, transform: nil))
        context.fillPath()
        for (index, row) in lines.enumerated() {
            // Core Graphics counts from the bottom, so the first row sits highest.
            context.textPosition = CGPoint(x: (CGFloat(width) - widths[index]) / 2,
                                           y: CGFloat(height) - 20 - rowHeight * CGFloat(index + 1) + 16)
            CTLineDraw(row, context)
        }
        return context.makeImage().map { CIImage(cgImage: $0) }
    }

    private static func place(_ label: CIImage, at position: Double) -> CIImage {
        // Stay clear of the areas Instagram covers with its own buttons and captions.
        let top = size.height - 220 - label.extent.height
        let bottom: CGFloat = 380
        let y = top - (top - bottom) * CGFloat(min(max(position, 0), 1))
        return label.transformed(by: CGAffineTransform(translationX: ((size.width - label.extent.width) / 2).rounded(),
                                                       y: y.rounded()))
    }

    // MARK: Export

    /// Cancelling the surrounding task cancels the export. No half-written file is left behind.
    static func export(_ build: ReelBuild, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let session = AVAssetExportSession(asset: build.composition, presetName: AVAssetExportPresetHighestQuality)
        else { throw ReelError.exportFailed("This device cannot export this video.") }
        session.videoComposition = build.videoComposition
        session.audioMix = build.audioMix
        session.timeRange = CMTimeRange(start: .zero, duration: build.duration)
        session.shouldOptimizeForNetworkUse = true
        // Nothing from the source files, location included, goes into the result.
        session.metadata = []
        session.metadataItemFilter = .forSharing()

        do {
            try Task.checkCancellation()
            if #available(iOS 18, macOS 15, *) {
                let monitor = Task {
                    for await state in session.states(updateInterval: 0.2) {
                        if case .exporting(let value) = state { progress(value.fractionCompleted) }
                    }
                }
                defer { monitor.cancel() }
                try await session.export(to: url, as: .mp4)
            } else {
                session.outputURL = url
                session.outputFileType = .mp4
                let monitor = Task {
                    while !Task.isCancelled {
                        progress(Double(session.progress))
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
                defer { monitor.cancel() }
                await withTaskCancellationHandler {
                    await session.export()
                } onCancel: {
                    session.cancelExport()
                }
                if session.status != .completed {
                    throw session.error ?? CancellationError()
                }
            }
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: url)
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw ReelError.exportFailed(error.localizedDescription)
        }
    }
}

// MARK: - Screen

#if os(iOS)
import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The picker's file only exists during the import, so it is copied (never loaded into memory).
private func copyToTemp(_ source: URL) throws -> URL {
    let ext = source.pathExtension
    let target = FileManager.default.temporaryDirectory
        .appendingPathComponent("ReelPick-" + UUID().uuidString)
        .appendingPathExtension(ext)
    try FileManager.default.copyItem(at: source, to: target)
    return target
}

private struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { PickedMovie(url: try copyToTemp($0.file)) }
    }
}

private struct PickedPhoto: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { PickedPhoto(url: try copyToTemp($0.file)) }
    }
}

private struct ReelOptions: Equatable {
    var photoSeconds = 15.0
    var videoStart = 0.0
    var fill = true
    var songStart = 0.0
    var songVolume = 1.0
    var originalVolume = 1.0
    var fade = true
    var showLabel = false
    var title = ""
    var artist = ""
    var labelPosition = 0.8
}

@MainActor
private final class ReelModel: ObservableObject {
    struct Media { let url: URL; let isPhoto: Bool; let length: Double }
    struct Song { let url: URL; let name: String; let length: Double }

    @Published var options = ReelOptions()
    @Published private(set) var media: Media?
    @Published private(set) var song: Song?
    @Published private(set) var loading = 0
    @Published private(set) var progress: Double?
    @Published private(set) var hasPreview = false
    @Published private(set) var playingSong = false
    @Published var message: String?

    let player = AVPlayer()
    private let songPlayer = AVPlayer()
    private let folder: URL
    private var previewTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var songStopTask: Task<Void, Never>?
    private var mediaRequest = 0
    private var songRequest = 0

    init() {
        let temp = FileManager.default.temporaryDirectory
        Self.sweep(temp)
        folder = temp.appendingPathComponent("ReelMaker-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Clears what a crash or a force quit left behind. Finished reels are kept for a day,
    /// because the uploader may still be reading a recent one.
    private static func sweep(_ temp: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let name = file.lastPathComponent
            let age = -((try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSinceNow ?? 0)
            if name.hasPrefix("ReelMaker-") || name.hasPrefix("ReelPick-") || (name.hasPrefix("reel-") && age > 86_400) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    var clipSeconds: Double {
        guard let media, !media.isPhoto else { return options.photoSeconds }
        return min(ReelEngine.maxSeconds, media.length - options.videoStart)
    }

    var maxSongStart: Double { max(0, (song?.length ?? 0) - clipSeconds) }
    var canExport: Bool { media != nil && song != nil && loading == 0 && progress == nil }

    private var spec: ReelSpec? {
        guard let media else { return nil }
        return ReelSpec(videoURL: media.url, isPhoto: media.isPhoto,
                        videoStart: options.videoStart, duration: clipSeconds, fill: options.fill,
                        songURL: song?.url, songStart: min(options.songStart, maxSongStart),
                        songVolume: Float(options.songVolume), originalVolume: Float(options.originalVolume),
                        fade: options.fade,
                        labelTitle: options.showLabel ? options.title : nil,
                        labelArtist: options.showLabel ? options.artist : nil,
                        labelPosition: options.labelPosition)
    }

    // MARK: Picking

    func pick(_ item: PhotosPickerItem) {
        mediaRequest += 1
        let request = mediaRequest
        stopPlayback()
        message = nil
        loading += 1
        let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
        Task {
            defer { loading -= 1 }
            var picked: URL?
            do {
                let new: Media
                if isVideo {
                    guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { throw ReelError.badVideo }
                    picked = movie.url
                    let url = try move(movie.url)
                    picked = url
                    new = Media(url: url, isPhoto: false, length: try await ReelEngine.videoLength(url))
                } else {
                    guard let photo = try await item.loadTransferable(type: PickedPhoto.self) else { throw ReelError.badPhoto }
                    picked = photo.url
                    let clip = folder.appendingPathComponent(UUID().uuidString + ".mp4")
                    // The original, with any location in it, is not needed once the clip exists.
                    defer { try? FileManager.default.removeItem(at: photo.url) }
                    try await ReelEngine.makeStillClip(from: photo.url, to: clip)
                    picked = clip
                    new = Media(url: clip, isPhoto: true, length: 0)
                }
                guard request == mediaRequest else {
                    try? FileManager.default.removeItem(at: new.url)
                    return
                }
                if let old = media { try? FileManager.default.removeItem(at: old.url) }
                options.videoStart = 0
                media = new
                refreshPreview()
            } catch {
                if let picked { try? FileManager.default.removeItem(at: picked) }
                if request == mediaRequest { message = error.localizedDescription }
                refreshPreview()
            }
        }
    }

    func pickSong(_ result: Result<URL, Error>) {
        songRequest += 1
        let request = songRequest
        stopPlayback()
        message = nil
        loading += 1
        let folder = folder
        Task {
            defer { loading -= 1 }
            var copied: URL?
            do {
                let source = try result.get()
                let name = source.deletingPathExtension().lastPathComponent
                let url = try await Task.detached {
                    try Self.importFile(source, into: folder)
                }.value
                copied = url
                let info = try await ReelEngine.checkSong(url)
                guard request == songRequest else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                if let old = song { try? FileManager.default.removeItem(at: old.url) }
                song = Song(url: url, name: name, length: info.length)
                options.songStart = 0
                options.title = info.title.isEmpty ? name : info.title
                options.artist = info.artist
                refreshPreview()
            } catch {
                if let copied { try? FileManager.default.removeItem(at: copied) }
                if request == songRequest { message = error.localizedDescription }
            }
        }
    }

    /// Coordinated so that a file still in iCloud is downloaded first.
    private nonisolated static func importFile(_ source: URL, into folder: URL) throws -> URL {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let target = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(source.pathExtension)
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
            do { try FileManager.default.copyItem(at: url, to: target) } catch { copyError = error }
        }
        if let error = coordinationError ?? copyError { throw error }
        return target
    }

    private func move(_ url: URL) throws -> URL {
        let target = folder.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: target)
        return target
    }

    // MARK: Preview

    func refreshPreview() {
        previewTask?.cancel()
        guard progress == nil else { return }
        previewTask = Task {
            // Sliders change many times a second; wait for them to settle.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let spec else { return }
            do {
                let build = try await ReelEngine.build(spec)
                guard !Task.isCancelled else { return }
                let item = AVPlayerItem(asset: build.composition)
                item.videoComposition = build.videoComposition
                item.audioMix = build.audioMix
                player.replaceCurrentItem(with: item)
                hasPreview = true
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    /// Makes preview sound play even with the ring switch on silent.
    func activateAudio() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    func toggleSong() {
        if playingSong { stopSong(); return }
        guard let song else { return }
        player.pause()
        activateAudio()
        let start = min(options.songStart, maxSongStart)
        let seconds = clipSeconds
        songPlayer.replaceCurrentItem(with: AVPlayerItem(url: song.url))
        songPlayer.volume = Float(options.songVolume)
        songPlayer.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        songPlayer.play()
        playingSong = true
        songStopTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, min(seconds, song.length - start)) * 1_000_000_000))
            if !Task.isCancelled { stopSong() }
        }
    }

    func stopSong() {
        songStopTask?.cancel()
        // Publishing with nothing to stop would redraw the screen, which asks to stop again, forever.
        guard playingSong else { return }
        songPlayer.pause()
        songPlayer.replaceCurrentItem(with: nil)
        playingSong = false
    }

    func stopPlayback() {
        stopSong()
        player.pause()
    }

    // MARK: Export

    func export(onDone: @escaping (URL) -> Void) {
        guard canExport, let spec else { return }
        previewTask?.cancel()
        stopPlayback()
        message = nil
        progress = 0
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("reel-\(UUID().uuidString).mp4")
        let wasIdleDisabled = UIApplication.shared.isIdleTimerDisabled
        // A locked screen would stop the export half way.
        UIApplication.shared.isIdleTimerDisabled = true
        exportTask = Task {
            defer {
                UIApplication.shared.isIdleTimerDisabled = wasIdleDisabled
                progress = nil
            }
            do {
                let build = try await ReelEngine.build(spec)
                try await ReelEngine.export(build, to: output) { value in
                    Task { @MainActor in
                        if self.progress != nil { self.progress = value }
                    }
                }
                try Task.checkCancellation()
                close()
                onDone(output)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: output)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func cancelExport() { exportTask?.cancel() }

    func close() {
        previewTask?.cancel()
        exportTask?.cancel()
        stopPlayback()
        player.replaceCurrentItem(with: nil)
        hasPreview = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

struct ReelMakerView: View {
    private let onDone: (URL) -> Void
    private let onCancel: () -> Void

    @StateObject private var model = ReelModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var choosingSong = false
    @Environment(\.scenePhase) private var scenePhase

    init(onDone: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
        self.onDone = onDone
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationStack {
            Form {
                if let message = model.message {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                    }
                }
                previewSection
                mediaSection
                songSection
                if model.song != nil { labelSection }
            }
            .disabled(model.progress != nil)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("New Reel")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.close()
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Next") { model.export(onDone: onDone) }
                        .disabled(!model.canExport)
                }
            }
            .safeAreaInset(edge: .bottom) { exportBar }
        }
        .preferredColorScheme(.dark)
        .fileImporter(isPresented: $choosingSong, allowedContentTypes: [.audio]) { model.pickSong($0) }
        .onChange(of: pickerItem) { _, item in
            if let item {
                model.pick(item)
                // Cleared so that choosing the same item again still counts.
                pickerItem = nil
            }
        }
        .onChange(of: model.options) {
            model.stopSong()
            model.refreshPreview()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.stopPlayback() }
        }
        .onReceive(model.player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { status in
            if status != .paused {
                model.stopSong()
                model.activateAudio()
            }
        }
        // Only pause: a full-screen preview also counts as disappearing.
        .onDisappear { model.stopPlayback() }
    }

    // MARK: Sections

    @ViewBuilder private var previewSection: some View {
        if model.hasPreview {
            Section {
                VideoPlayer(player: model.player)
                    .aspectRatio(9.0 / 16.0, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 420)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.black)
                    .accessibilityLabel("Preview of your reel")
            }
        }
    }

    private var mediaSection: some View {
        Section("Photo or video") {
            // Read here: the picker's label is not allowed to reach into the model.
            let pickerTitle = model.media == nil ? "Choose a photo or video" : "Change photo or video"
            PhotosPicker(selection: $pickerItem, matching: .any(of: [.images, .videos])) {
                Label(pickerTitle,
                      systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            if model.loading > 0 { ProgressView("Loading\u{2026}") }
            if let media = model.media {
                Picker("Framing", selection: $model.options.fill) {
                    Text("Fill").tag(true)
                    Text("Fit").tag(false)
                }
                .pickerStyle(.segmented)
                if media.isPhoto {
                    slider("Length", value: $model.options.photoSeconds, in: 5...60, step: 1,
                           shown: "\(Int(model.options.photoSeconds)) seconds")
                } else {
                    if media.length > 3 {
                        slider("Start video at", value: $model.options.videoStart, in: 0...(media.length - 3),
                               shown: clock(model.options.videoStart))
                    }
                    LabeledContent("Length", value: clock(model.clipSeconds))
                    slider("Original sound volume", value: $model.options.originalVolume, in: 0...1,
                           shown: percent(model.options.originalVolume))
                }
            }
        }
    }

    private var songSection: some View {
        Section {
            Button { choosingSong = true } label: {
                Label(model.song.map { "Song: \($0.name)" } ?? "Choose a song from Files", systemImage: "music.note")
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            if model.song != nil {
                if model.maxSongStart > 0 {
                    slider("Start song at", value: $model.options.songStart, in: 0...model.maxSongStart,
                           shown: clock(min(model.options.songStart, model.maxSongStart)))
                }
                Button { model.toggleSong() } label: {
                    Label(model.playingSong ? "Stop" : "Play this part",
                          systemImage: model.playingSong ? "stop.fill" : "play.fill")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                slider("Song volume", value: $model.options.songVolume, in: 0...1,
                       shown: percent(model.options.songVolume))
                Toggle("Fade in and out", isOn: $model.options.fade)
            }
        } header: {
            Text("Song")
        } footer: {
            Text("Use your own or royalty-free audio. Instagram may mute or block a song it recognises.")
        }
    }

    private var labelSection: some View {
        Section {
            Toggle("Show song name on the video", isOn: $model.options.showLabel)
            if model.options.showLabel {
                TextField("Title", text: $model.options.title)
                    .submitLabel(.done)
                    .frame(minHeight: 44)
                TextField("Artist", text: $model.options.artist)
                    .submitLabel(.done)
                    .frame(minHeight: 44)
                slider("Label position, top to bottom", value: $model.options.labelPosition, in: 0...1,
                       shown: percent(model.options.labelPosition))
            }
        } header: {
            Text("Label")
        } footer: {
            Text("The label is part of the picture. It is not tappable and does not link to the song.")
        }
    }

    @ViewBuilder private var exportBar: some View {
        if let progress = model.progress {
            VStack(spacing: 8) {
                ProgressView(value: min(max(progress, 0), 1)) { Text("Making your video\u{2026}") }
                Button("Cancel export", role: .cancel) { model.cancelExport() }
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .padding()
            .background(.regularMaterial)
        } else if model.media != nil && model.song == nil {
            Text("Choose a song to continue.")
                .font(.footnote)
                .padding(8)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial)
        }
    }

    // MARK: Helpers

    private func slider(_ name: String, value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double? = nil, shown: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(name, value: shown)
                .accessibilityHidden(true)
            Group {
                if let step {
                    Slider(value: value, in: range, step: step)
                } else {
                    Slider(value: value, in: range)
                }
            }
            .frame(minHeight: 44)
            .accessibilityLabel(name)
            .accessibilityValue(shown)
        }
    }

    private func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded())
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    private func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }
}
#endif

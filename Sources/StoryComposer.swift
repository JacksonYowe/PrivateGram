import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Observation
import PencilKit
import PhotosUI
import SwiftUI
import UIKit

// A photo story editor. Instagram's web uploader only takes one still picture, so everything
// is flattened into a 1080x1920 JPEG. All positions and sizes are stored in those export
// pixels ("canvas units"), and the screen only ever scales them, so both always agree.

// MARK: - Model

enum StoryCanvas {
    static let size = CGSize(width: 1080, height: 1920)
    static let coveredTop: CGFloat = 250
    static let coveredBottom: CGFloat = 340
}

struct StoryRGB: Equatable, Sendable {
    var r, g, b: CGFloat
    static let black = StoryRGB(r: 0, g: 0, b: 0)
    static let white = StoryRGB(r: 1, g: 1, b: 1)
    var uiColor: UIColor { UIColor(red: r, green: g, blue: b, alpha: 1) }
    var color: Color { Color(uiColor) }
    var isLight: Bool { 0.299 * r + 0.587 * g + 0.114 * b > 0.6 }

    static let palette: [(name: String, value: StoryRGB)] = [
        ("White", .white), ("Black", .black),
        ("Red", StoryRGB(r: 0.93, g: 0.2, b: 0.22)), ("Orange", StoryRGB(r: 1, g: 0.55, b: 0.1)),
        ("Yellow", StoryRGB(r: 1, g: 0.85, b: 0.15)), ("Green", StoryRGB(r: 0.2, g: 0.75, b: 0.35)),
        ("Blue", StoryRGB(r: 0.1, g: 0.55, b: 0.98)), ("Purple", StoryRGB(r: 0.55, g: 0.3, b: 0.85)),
        ("Pink", StoryRGB(r: 0.96, g: 0.3, b: 0.62)),
    ]
}

struct StoryPlacement: Equatable, Sendable {
    var center = CGPoint(x: StoryCanvas.size.width / 2, y: StoryCanvas.size.height / 2)
    /// Photo: multiple of aspect-fit. Text: multiple of its natural size.
    var scale: CGFloat = 1
    var rotation: CGFloat = 0

    /// Scale and turn around `anchor`, then move, so a pinch stays under the fingers.
    mutating func apply(translation: CGPoint, scale factor: CGFloat, rotation angle: CGFloat,
                        anchor: CGPoint, limits: ClosedRange<CGFloat>) {
        let newScale = min(max(scale * factor, limits.lowerBound), limits.upperBound)
        let used = newScale / scale
        let dx = (center.x - anchor.x) * used, dy = (center.y - anchor.y) * used
        let x = anchor.x + dx * cos(angle) - dy * sin(angle) + translation.x
        let y = anchor.y + dx * sin(angle) + dy * cos(angle) + translation.y
        // The middle stays on the canvas so nothing can be lost off the edge.
        center = CGPoint(x: min(max(x, 0), StoryCanvas.size.width),
                         y: min(max(y, 0), StoryCanvas.size.height))
        scale = newScale
        rotation += angle
    }
}

enum StoryTextStyle: String, CaseIterable, Sendable {
    case plain = "Plain", filled = "Filled", outline = "Outline"
}

enum StoryFontDesign: String, CaseIterable, Sendable {
    case standard = "Default", rounded = "Rounded", serif = "Serif", mono = "Mono"
    var system: UIFontDescriptor.SystemDesign {
        switch self {
        case .standard: .default
        case .rounded: .rounded
        case .serif: .serif
        case .mono: .monospaced
        }
    }
}

enum StoryAlignment: CaseIterable, Sendable {
    case center, left, right
    var ns: NSTextAlignment {
        switch self {
        case .center: .center
        case .left: .left
        case .right: .right
        }
    }
    var icon: String {
        switch self {
        case .center: "text.aligncenter"
        case .left: "text.alignleft"
        case .right: "text.alignright"
        }
    }
    var next: StoryAlignment {
        switch self {
        case .center: .left
        case .left: .right
        case .right: .center
        }
    }
}

struct StoryText: Identifiable, Equatable, Sendable {
    var id = UUID()
    var text = ""
    var style = StoryTextStyle.plain
    var design = StoryFontDesign.standard
    var color = StoryRGB.white
    var alignment = StoryAlignment.center
    var place = StoryPlacement()
}

enum StoryFilter: String, CaseIterable, Sendable {
    case none = "None", warm = "Warm", cool = "Cool", mono = "Mono", fade = "Fade"

    private static let context = CIContext()

    /// Only per-pixel filters, so a small preview looks the same as the full export.
    func apply(to image: CGImage) -> CGImage {
        guard self != .none else { return image }
        let input = CIImage(cgImage: image)
        let output: CIImage?
        switch self {
        case .none:
            output = input
        case .warm, .cool:
            let f = CIFilter.temperatureAndTint()
            f.inputImage = input
            f.neutral = CIVector(x: 6500, y: 0)
            f.targetNeutral = CIVector(x: self == .warm ? 5000 : 8500, y: 0)
            output = f.outputImage
        case .mono:
            let f = CIFilter.photoEffectMono()
            f.inputImage = input
            output = f.outputImage
        case .fade:
            let f = CIFilter.photoEffectFade()
            f.inputImage = input
            output = f.outputImage
        }
        guard let output, let result = Self.context.createCGImage(output, from: input.extent) else { return image }
        return result
    }

    /// Darkened a little so a fitted photo stands out from its backdrop.
    static func backdrop(of image: CGImage) -> StoryRGB {
        let input = CIImage(cgImage: image)
        let f = CIFilter.areaAverage()
        f.inputImage = input
        f.extent = input.extent
        guard let output = f.outputImage else { return .black }
        var px = [UInt8](repeating: 0, count: 4)
        context.render(output, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return StoryRGB(r: CGFloat(px[0]) / 255 * 0.8, g: CGFloat(px[1]) / 255 * 0.8, b: CGFloat(px[2]) / 255 * 0.8)
    }
}

// MARK: - Loading

enum StoryImageLoader {
    /// Enough to zoom in a fair way without holding a 48 MP bitmap.
    static let fullPixels = 3240
    static let previewPixels = 1600

    static func downsample(_ data: Data, maxPixels: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let thumbnail = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail)
    }

    /// Redraws so the orientation is baked into the pixels and the size is capped.
    static func downsample(_ image: UIImage, maxPixels: Int) -> CGImage? {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        let k = min(1, CGFloat(maxPixels) / max(pixels.width, pixels.height))
        let size = CGSize(width: (pixels.width * k).rounded(), height: (pixels.height * k).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }
}

// MARK: - Rendering

struct StorySnapshot: Sendable {
    var photo: CGImage
    var placement: StoryPlacement
    var filter: StoryFilter
    var background: StoryRGB
    var drawing: PKDrawing
    var texts: [StoryText]
}

enum StoryRenderer {
    /// Size of the photo in canvas units, before rotation. Used by the screen and the export.
    static func photoSize(_ image: CGSize, scale: CGFloat) -> CGSize {
        let k = fitScale(image) * scale
        return CGSize(width: image.width * k, height: image.height * k)
    }

    static func fitScale(_ image: CGSize) -> CGFloat {
        min(StoryCanvas.size.width / image.width, StoryCanvas.size.height / image.height)
    }

    /// The `scale` at which the photo covers the whole canvas.
    static func fillScale(_ image: CGSize) -> CGFloat {
        max(StoryCanvas.size.width / image.width, StoryCanvas.size.height / image.height) / fitScale(image)
    }

    private static let padding = CGSize(width: 32, height: 20)

    private static func string(_ item: StoryText, color: UIColor, extra: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        let base = UIFont.systemFont(ofSize: 80, weight: .bold)
        let font = base.fontDescriptor.withDesign(item.design.system).map { UIFont(descriptor: $0, size: 80) } ?? base
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = item.alignment.ns
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        attributes.merge(extra) { _, new in new }
        return NSAttributedString(string: item.text, attributes: attributes)
    }

    private static func textBounds(_ item: StoryText) -> CGSize {
        let box = string(item, color: .white).boundingRect(
            with: CGSize(width: 920, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return CGSize(width: ceil(box.width) + 1, height: ceil(box.height))
    }

    /// Natural size of a text block in canvas units.
    static func textSize(_ item: StoryText) -> CGSize {
        let t = textBounds(item)
        return CGSize(width: t.width + padding.width * 2, height: t.height + padding.height * 2)
    }

    /// Draws one text block with its top left at the origin of the current UIKit context.
    private static func drawTextBlock(_ item: StoryText) {
        let size = textSize(item)
        let rect = CGRect(origin: CGPoint(x: padding.width, y: padding.height), size: textBounds(item))
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let contrast: UIColor = item.color.isLight ? .black : .white
        switch item.style {
        case .plain:
            string(item, color: item.color.uiColor).draw(with: rect, options: options, context: nil)
        case .filled:
            item.color.uiColor.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 28).fill()
            string(item, color: contrast).draw(with: rect, options: options, context: nil)
        case .outline:
            // Stroke first and fill over it, so the outline does not eat into the letters.
            UIGraphicsGetCurrentContext()?.setLineJoin(.round)
            string(item, color: contrast, extra: [.strokeColor: contrast, .strokeWidth: 16])
                .draw(with: rect, options: options, context: nil)
            string(item, color: item.color.uiColor).draw(with: rect, options: options, context: nil)
        }
    }

    /// The same drawing as the export, for showing on screen at `pixelsPerUnit`.
    static func textImage(_ item: StoryText, pixelsPerUnit: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = pixelsPerUnit
        return UIGraphicsImageRenderer(size: textSize(item), format: format).image { _ in drawTextBlock(item) }
    }

    /// A new bitmap, so nothing from the source file (location, camera, date) comes along.
    static func render(_ s: StorySnapshot) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let photo = UIImage(cgImage: s.filter.apply(to: s.photo))
        let canvas = CGRect(origin: .zero, size: StoryCanvas.size)

        // PencilKit swaps black and white in dark mode; the editor draws in light mode.
        var ink: UIImage?
        if !s.drawing.strokes.isEmpty {
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                ink = s.drawing.image(from: canvas, scale: 1)
            }
        }

        let image = UIGraphicsImageRenderer(size: StoryCanvas.size, format: format).image { context in
            let cg = context.cgContext
            cg.interpolationQuality = .high
            s.background.uiColor.setFill()
            cg.fill(canvas)

            let size = photoSize(CGSize(width: s.photo.width, height: s.photo.height), scale: s.placement.scale)
            cg.saveGState()
            cg.translateBy(x: s.placement.center.x, y: s.placement.center.y)
            cg.rotate(by: s.placement.rotation)
            photo.draw(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
            cg.restoreGState()

            ink?.draw(in: canvas)

            for item in s.texts {
                let block = textSize(item)
                cg.saveGState()
                cg.translateBy(x: item.place.center.x, y: item.place.center.y)
                cg.rotate(by: item.place.rotation)
                cg.scaleBy(x: item.place.scale, y: item.place.scale)
                cg.translateBy(x: -block.width / 2, y: -block.height / 2)
                drawTextBlock(item)
                cg.restoreGState()
            }
        }
        return image.jpegData(compressionQuality: 0.92)
    }
}

// MARK: - State

@MainActor @Observable
private final class StoryModel {
    enum Mode { case arrange, draw, filter }
    enum Target: Equatable { case photo, text(UUID) }

    var photo: CGImage?
    var preview: CGImage?
    var shown: UIImage?
    var photoBackdrop = StoryRGB.black
    var useBlack = false
    var placement = StoryPlacement()
    var filter = StoryFilter.none
    var isFiltering = false

    var texts: [StoryText] = []
    var editing: StoryText?

    var drawing = PKDrawing()
    var history: [PKDrawing] = []
    /// Bumped when the app, not the finger, changes the drawing.
    var revision = 0
    var inkColor = StoryRGB.white
    var inkWidth: CGFloat = 14

    var mode = Mode.arrange
    var dragging: Target?
    var overBin = false

    var isLoading = false
    var isExporting = false
    var failure: String?
    private var fromCamera = false

    var background: StoryRGB { useBlack ? .black : photoBackdrop }

    var photoPixels: CGSize? { photo.map { CGSize(width: $0.width, height: $0.height) } }

    var isFilled: Bool {
        guard let size = photoPixels else { return false }
        var filled = StoryPlacement()
        filled.scale = StoryRenderer.fillScale(size)
        return placement == filled
    }

    /// A camera shot exists nowhere else, so leaving would lose it even untouched.
    var wouldLoseWork: Bool {
        guard photo != nil else { return false }
        return fromCamera || !texts.isEmpty || !drawing.strokes.isEmpty || filter != .none
            || useBlack || !isFilled
    }

    func load(fromCamera: Bool, _ decode: @escaping @Sendable () async throws -> (CGImage, CGImage)?) {
        isLoading = true
        failure = nil
        Task {
            let result = try? await Task.detached(priority: .userInitiated, operation: decode).value
            isLoading = false
            guard let (full, small) = result else {
                failure = "That photo could not be opened. If it is in iCloud, check your connection and try again."
                return
            }
            self.fromCamera = fromCamera
            photoBackdrop = await Task.detached { StoryFilter.backdrop(of: small) }.value
            preview = small
            shown = UIImage(cgImage: small)
            photo = full
            fill()
        }
    }

    func fill() {
        guard let size = photoPixels else { return }
        placement = StoryPlacement()
        placement.scale = StoryRenderer.fillScale(size)
    }

    func fit() { placement = StoryPlacement() }

    func setFilter(_ new: StoryFilter) {
        guard let preview, new != filter else { return }
        filter = new
        isFiltering = true
        Task {
            let (image, backdrop) = await Task.detached(priority: .userInitiated) {
                let image = new.apply(to: preview)
                return (image, StoryFilter.backdrop(of: image))
            }.value
            guard filter == new else { return }  // a later tap wins
            shown = UIImage(cgImage: image)
            photoBackdrop = backdrop
            isFiltering = false
        }
    }

    func stroke(_ new: PKDrawing) {
        history.append(drawing)
        if history.count > 50 { history.removeFirst() }
        drawing = new
    }

    func undo() {
        guard let previous = history.popLast() else { return }
        drawing = previous
        revision += 1
    }

    func clear() {
        guard !drawing.strokes.isEmpty else { return }
        stroke(PKDrawing())
        revision += 1
    }

    // Text

    func addText() {
        mode = .arrange
        editing = StoryText()
    }

    func commitText() {
        guard let item = editing else { return }
        editing = nil
        let empty = item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let i = texts.firstIndex(where: { $0.id == item.id }) {
            if empty { texts.remove(at: i) } else { texts[i] = item }
        } else if !empty {
            texts.append(item)
        }
    }

    func delete(_ id: UUID) { texts.removeAll { $0.id == id } }

    func adjust(_ id: UUID, translation: CGPoint = .zero, scale: CGFloat = 1) {
        guard let i = texts.firstIndex(where: { $0.id == id }) else { return }
        texts[i].place.apply(translation: translation, scale: scale, rotation: 0,
                             anchor: texts[i].place.center, limits: 0.3...8)
    }

    // Gestures, all in canvas units

    /// The topmost text under the finger. `reach` keeps tiny text at a touchable size.
    func text(at point: CGPoint, reach: CGFloat) -> StoryText? {
        texts.reversed().first { item in
            let size = StoryRenderer.textSize(item)
            let dx = point.x - item.place.center.x, dy = point.y - item.place.center.y
            let a = -item.place.rotation
            let x = dx * cos(a) - dy * sin(a), y = dx * sin(a) + dy * cos(a)
            return abs(x) <= max(size.width * item.place.scale, reach) / 2
                && abs(y) <= max(size.height * item.place.scale, reach) / 2
        }
    }

    func beginDrag(at point: CGPoint, firstTouch: CGPoint, reach: CGFloat) {
        let hit = text(at: point, reach: reach) ?? text(at: firstTouch, reach: reach)
        dragging = hit.map { .text($0.id) } ?? .photo
    }

    func drag(translation: CGPoint, scale: CGFloat, rotation: CGFloat, anchor: CGPoint, finger: CGPoint) {
        switch dragging {
        case .photo:
            guard let size = photoPixels else { return }
            placement.apply(translation: translation, scale: scale, rotation: rotation, anchor: anchor,
                            limits: 0.3...(StoryRenderer.fillScale(size) * 8))
        case .text(let id):
            guard let i = texts.firstIndex(where: { $0.id == id }) else { return }
            texts[i].place.apply(translation: translation, scale: scale, rotation: rotation,
                                 anchor: anchor, limits: 0.3...8)
            let bin = StoryBin.center
            overBin = hypot(finger.x - bin.x, finger.y - bin.y) < 150
        case nil:
            break
        }
    }

    func endDrag(cancelled: Bool) {
        if !cancelled, overBin, case .text(let id) = dragging { delete(id) }
        dragging = nil
        overBin = false
    }

    func export(_ done: @escaping (URL) -> Void) {
        guard let photo, !isExporting else { return }
        isExporting = true
        failure = nil
        let snapshot = StorySnapshot(photo: photo, placement: placement, filter: filter,
                                     background: background, drawing: drawing, texts: texts)
        Task {
            let url = await Task.detached(priority: .userInitiated) { () -> URL? in
                guard let data = StoryRenderer.render(snapshot) else { return nil }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("story-\(UUID().uuidString).jpg")
                do { try data.write(to: url, options: .atomic) } catch { return nil }
                return url
            }.value
            isExporting = false
            if let url { done(url) } else { failure = "The story could not be saved. Check free space and try again." }
        }
    }
}

private enum StoryBin {
    static let center = CGPoint(x: StoryCanvas.size.width / 2, y: StoryCanvas.size.height - 180)
}

// MARK: - Views

struct StoryComposerView: View {
    private let onDone: (URL) -> Void
    private let onCancel: () -> Void

    @State private var model = StoryModel()
    @State private var picked: PhotosPickerItem?
    @State private var showCamera = false
    @State private var confirmDiscard = false

    init(onDone: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
        self.onDone = onDone
        self.onCancel = onCancel
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Group {
                if model.photo == nil { start } else { editor }
            }
            // The keyboard must not resize the canvas under the text editor.
            .ignoresSafeArea(.keyboard)
            .accessibilityHidden(model.editing != nil)

            if model.editing != nil { StoryTextEditor(model: model) }

            if model.isExporting {
                Color.black.opacity(0.6).ignoresSafeArea()
                ProgressView("Making your story…").tint(.white)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil  // so the same photo can be picked again
            model.load(fromCamera: false) {
                guard let data = try await item.loadTransferable(type: Data.self),
                      let full = StoryImageLoader.downsample(data, maxPixels: StoryImageLoader.fullPixels),
                      let small = StoryImageLoader.downsample(data, maxPixels: StoryImageLoader.previewPixels)
                else { return nil }
                return (full, small)
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            StoryCamera { image in
                showCamera = false
                guard let image else { return }
                model.load(fromCamera: true) {
                    guard let full = StoryImageLoader.downsample(image, maxPixels: StoryImageLoader.fullPixels),
                          let small = StoryImageLoader.downsample(UIImage(cgImage: full), maxPixels: StoryImageLoader.previewPixels)
                    else { return nil }
                    return (full, small)
                }
            }
            .ignoresSafeArea()
        }
        .confirmationDialog("Discard this story?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive, action: onCancel)
            Button("Keep editing", role: .cancel) {}
        }
    }

    // Start

    private var start: some View {
        VStack(spacing: 20) {
            HStack {
                iconButton("xmark", "Close", action: onCancel)
                Spacer()
            }
            Spacer()
            if model.isLoading {
                ProgressView("Loading photo…").tint(.white)
            } else {
                Text("New story").font(.title2.bold())
                PhotosPicker(selection: $picked, matching: .images) {
                    startLabel("Choose a photo", "photo.on.rectangle")
                }
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button(action: openCamera) { startLabel("Take a photo", "camera") }
                }
                failureText
            }
            Spacer()
        }
        .padding(.horizontal)
    }

    private func startLabel(_ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.headline)
            .frame(maxWidth: 280, minHeight: 50)
            .background(Color.white.opacity(0.15), in: Capsule())
    }

    @ViewBuilder private var failureText: some View {
        if let failure = model.failure {
            Label(failure, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.yellow)
                .multilineTextAlignment(.center)
        }
    }

    private func openCamera() {
        model.failure = nil
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted:
            model.failure = "Camera access is off. Turn it on in Settings, or choose a photo instead."
        default:
            showCamera = true
        }
    }

    // Editor

    private var editor: some View {
        VStack(spacing: 8) {
            topBar
                .opacity(model.editing == nil ? 1 : 0) // the text editor has its own buttons here
            failureText
            StoryCanvasView(model: model)
            bottomBar.frame(minHeight: 104, alignment: .top)
        }
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            iconButton("xmark", "Close") {
                if model.wouldLoseWork { confirmDiscard = true } else { onCancel() }
            }
            Spacer()
            if model.mode == .draw {
                iconButton("arrow.uturn.backward", "Undo") { model.undo() }
                    .disabled(model.history.isEmpty)
                iconButton("trash", "Clear drawing") { model.clear() }
                    .disabled(model.drawing.strokes.isEmpty)
                textButton("Done") { model.mode = .arrange }
            } else {
                textButton(model.isFilled ? "Fit" : "Fill") {
                    if model.isFilled { model.fit() } else { model.fill() }
                }
                Button { model.useBlack.toggle() } label: {
                    Circle()
                        .fill(model.useBlack ? model.photoBackdrop.color : .black)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                        .frame(width: 24, height: 24)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(model.useBlack ? "Use photo colour behind the photo" : "Use black behind the photo")
                Button { model.export(onDone) } label: {
                    Text("Next").font(.headline).foregroundStyle(.black)
                        .padding(.horizontal, 18).frame(minHeight: 36)
                        .background(.white, in: Capsule())
                        .frame(minHeight: 44)
                }
                .disabled(model.isFiltering || model.isExporting)
            }
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder private var bottomBar: some View {
        switch model.mode {
        case .arrange:
            HStack(spacing: 28) {
                toolButton("Text", "textformat") { model.addText() }
                toolButton("Draw", "scribble") { model.mode = .draw }
                toolButton("Filter", "camera.filters") { model.mode = .filter }
            }
        case .draw:
            VStack(spacing: 4) {
                StoryColorRow(selection: model.inkColor) { model.inkColor = $0 }
                HStack(spacing: 16) {
                    ForEach([(CGFloat(6), "Thin"), (14, "Medium"), (34, "Thick")], id: \.0) { width, name in
                        Button { model.inkWidth = width } label: {
                            Circle().frame(width: 6 + width * 0.6, height: 6 + width * 0.6)
                                .frame(width: 44, height: 44)
                                .background(model.inkWidth == width ? Color.white.opacity(0.2) : .clear, in: Circle())
                        }
                        .accessibilityLabel("\(name) pen")
                        .accessibilityAddTraits(model.inkWidth == width ? .isSelected : [])
                    }
                }
            }
        case .filter:
            VStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(StoryFilter.allCases, id: \.self) { filter in
                            StoryChip(title: filter.rawValue, selected: model.filter == filter) { model.setFilter(filter) }
                        }
                    }
                    .padding(.horizontal)
                }
                textButton("Done") { model.mode = .arrange }
            }
        }
    }

    private func iconButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3.weight(.semibold)).frame(width: 44, height: 44)
        }
        .accessibilityLabel(label)
    }

    private func textButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).padding(.horizontal, 10).frame(minWidth: 44, minHeight: 44)
        }
    }

    private func toolButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title2).frame(height: 28)
                Text(title).font(.caption)
            }
            .frame(minWidth: 56, minHeight: 56)
        }
    }
}

private struct StoryCanvasView: View {
    let model: StoryModel
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let s = min(geometry.size.width / StoryCanvas.size.width, geometry.size.height / StoryCanvas.size.height)
            if s > 0 {
                canvas(s)
                    .frame(width: StoryCanvas.size.width * s, height: StoryCanvas.size.height * s)
                    .clipped()
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            }
        }
    }

    /// `s` is screen points per canvas unit; it is the only thing that differs from the export.
    private func canvas(_ s: CGFloat) -> some View {
        ZStack {
            model.background.color

            if let image = model.shown, let pixels = model.photoPixels {
                let size = StoryRenderer.photoSize(pixels, scale: model.placement.scale)
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width * s, height: size.height * s)
                    .rotationEffect(.radians(model.placement.rotation))
                    .position(x: model.placement.center.x * s, y: model.placement.center.y * s)
                    .allowsHitTesting(false)
                    .accessibilityLabel("Story photo")
            }

            StoryDrawingView(drawing: model.drawing, revision: model.revision, scale: s,
                             active: model.mode == .draw, color: model.inkColor, width: model.inkWidth) {
                model.stroke($0)
            }
            .allowsHitTesting(model.mode == .draw)

            ForEach(model.texts) { item in
                textView(item, s)
            }
            .allowsHitTesting(false)

            if model.mode != .draw {
                StoryGestureSurface(model: model, scale: s)
                    // Hidden from VoiceOver so the texts underneath stay reachable.
                    .accessibilityHidden(true)
            }

            if model.dragging != nil { guides(s) }
        }
    }

    private func textView(_ item: StoryText, _ s: CGFloat) -> some View {
        let size = StoryRenderer.textSize(item)
        let k = item.place.scale * s
        // Redraw only at powers of two, not on every frame of a pinch; cap the bitmap size.
        let wanted = pow(2, ceil(log2(max(k * displayScale, 0.1))))
        let pixels = min(wanted, 2048 / max(size.width, size.height))
        return Image(uiImage: StoryRenderer.textImage(item, pixelsPerUnit: pixels))
            .resizable()
            .frame(width: size.width * k, height: size.height * k)
            .accessibilityLabel("Text: \(item.text)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.editing = item }
            .accessibilityAction(named: "Delete") { model.delete(item.id) }
            .accessibilityAction(named: "Move up") { model.adjust(item.id, translation: CGPoint(x: 0, y: -100)) }
            .accessibilityAction(named: "Move down") { model.adjust(item.id, translation: CGPoint(x: 0, y: 100)) }
            .accessibilityAction(named: "Make bigger") { model.adjust(item.id, scale: 1.25) }
            .accessibilityAction(named: "Make smaller") { model.adjust(item.id, scale: 0.8) }
            .rotationEffect(.radians(item.place.rotation))
            .position(x: item.place.center.x * s, y: item.place.center.y * s)
    }

    private func guides(_ s: CGFloat) -> some View {
        ZStack {
            VStack(spacing: 0) {
                covered(StoryCanvas.coveredTop * s, edge: .bottom)
                Spacer(minLength: 0)
                covered(StoryCanvas.coveredBottom * s, edge: .top)
            }
            if case .text = model.dragging {
                Image(systemName: model.overBin ? "trash.fill" : "trash")
                    .font(.title2)
                    .frame(width: 56, height: 56)
                    .background(model.overBin ? Color.red : Color.black.opacity(0.6), in: Circle())
                    .scaleEffect(model.overBin ? 1.25 : 1)
                    .position(x: StoryBin.center.x * s, y: StoryBin.center.y * s)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func covered(_ height: CGFloat, edge: Alignment) -> some View {
        Color.white.opacity(0.12)
            .frame(height: height)
            .overlay(alignment: edge) { Color.white.opacity(0.6).frame(height: 1) }
    }
}

private struct StoryTextEditor: View {
    @Bindable var model: StoryModel
    @FocusState private var focused: Bool

    private var item: Binding<StoryText> {
        Binding(get: { model.editing ?? StoryText() },
                set: { if model.editing != nil { model.editing = $0 } })
    }

    var body: some View {
        let value = item.wrappedValue
        ZStack {
            Color.black.opacity(0.85).ignoresSafeArea()
            VStack(spacing: 8) {
                HStack {
                    Button { item.wrappedValue.alignment = value.alignment.next } label: {
                        Image(systemName: value.alignment.icon).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Text alignment")
                    Spacer()
                    Button("Done") {
                        focused = false
                        model.commitText()
                    }
                    .font(.headline)
                    .frame(minWidth: 44, minHeight: 44)
                }

                // Shows the style exactly as it will be exported.
                GeometryReader { geometry in
                    if !value.text.isEmpty {
                        let size = StoryRenderer.textSize(value)
                        let k = min(geometry.size.width / size.width, geometry.size.height / size.height, 0.45)
                        if k > 0 {
                            Image(uiImage: StoryRenderer.textImage(value, pixelsPerUnit: min(k * 3, 2048 / max(size.width, size.height))))
                                .resizable()
                                .frame(width: size.width * k, height: size.height * k)
                                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                        }
                    }
                }
                .accessibilityHidden(true)

                TextField("Type something", text: item.text, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($focused)
                    .padding(12)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(StoryTextStyle.allCases, id: \.self) { style in
                            StoryChip(title: style.rawValue, selected: value.style == style) { item.wrappedValue.style = style }
                        }
                        Divider().frame(height: 28)
                        ForEach(StoryFontDesign.allCases, id: \.self) { design in
                            StoryChip(title: design.rawValue, selected: value.design == design) { item.wrappedValue.design = design }
                        }
                    }
                }
                StoryColorRow(selection: value.color) { item.wrappedValue.color = $0 }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .onAppear { focused = true }
    }
}

private struct StoryChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color.black : .white)
                .padding(.horizontal, 14)
                .frame(minWidth: 44, minHeight: 44)
                .background(selected ? Color.white : Color.white.opacity(0.15), in: Capsule())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct StoryColorRow: View {
    let selection: StoryRGB
    let choose: (StoryRGB) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(StoryRGB.palette, id: \.name) { entry in
                    Button { choose(entry.value) } label: {
                        Circle()
                            .fill(entry.value.color)
                            .overlay(Circle().stroke(.white, lineWidth: selection == entry.value ? 3 : 1))
                            .frame(width: selection == entry.value ? 32 : 26, height: selection == entry.value ? 32 : 26)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(entry.name)
                    .accessibilityAddTraits(selection == entry.value ? .isSelected : [])
                }
            }
        }
    }
}

// MARK: - UIKit wrappers

/// The drawing is kept in canvas units; the view only holds a scaled copy.
private struct StoryDrawingView: UIViewRepresentable {
    let drawing: PKDrawing
    let revision: Int
    let scale: CGFloat
    let active: Bool
    let color: StoryRGB
    let width: CGFloat
    let onChange: (PKDrawing) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PKCanvasView {
        let view = PKCanvasView()
        view.drawingPolicy = .anyInput
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isScrollEnabled = false
        view.contentInsetAdjustmentBehavior = .never
        // Keeps black ink black inside this dark app.
        view.overrideUserInterfaceStyle = .light
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: PKCanvasView, context: Context) {
        let coordinator = context.coordinator
        coordinator.scale = scale
        coordinator.onChange = onChange
        view.tool = PKInkingTool(.pen, color: color.uiColor, width: width * scale)
        view.isUserInteractionEnabled = active
        view.accessibilityElementsHidden = !active
        if coordinator.applied?.revision != revision || coordinator.applied?.scale != scale {
            coordinator.applied = (revision, scale)
            let scaled = drawing.transformed(using: CGAffineTransform(scaleX: scale, y: scale))
            coordinator.synced = scaled
            view.drawing = scaled
        }
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        var scale: CGFloat = 1
        var applied: (revision: Int, scale: CGFloat)?
        var synced = PKDrawing()
        var onChange: (PKDrawing) -> Void = { _ in }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            // Also called when we set the drawing ourselves; that is not a new stroke.
            guard canvasView.drawing != synced, scale > 0 else { return }
            synced = canvasView.drawing
            onChange(synced.transformed(using: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)))
        }
    }
}

/// One touch surface for everything, so two fingers can resize text smaller than they are.
private struct StoryGestureSurface: UIViewRepresentable {
    let model: StoryModel
    let scale: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isMultipleTouchEnabled = true
        let c = context.coordinator
        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.changed))
        pan.maximumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.changed))
        let turn = UIRotationGestureRecognizer(target: c, action: #selector(Coordinator.changed))
        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tapped))
        for recognizer in [pan, pinch, turn, tap] {
            recognizer.delegate = c
            view.addGestureRecognizer(recognizer)
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.scale = scale }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        // Leaving mid-drag must not leave the guides stuck on.
        coordinator.finish()
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let model: StoryModel
        var scale: CGFloat = 1
        private var active: Set<ObjectIdentifier> = []
        private var firstTouch = CGPoint.zero

        init(model: StoryModel) { self.model = model }

        private func units(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / scale, y: p.y / scale) }
        private var reach: CGFloat { 44 / scale }

        @objc func changed(_ g: UIGestureRecognizer) {
            guard scale > 0, let view = g.view else { return }
            let id = ObjectIdentifier(g)
            switch g.state {
            case .began, .changed:
                if active.isEmpty {
                    model.beginDrag(at: units(g.location(in: view)), firstTouch: firstTouch, reach: reach)
                }
                active.insert(id)
                var translation = CGPoint.zero, factor: CGFloat = 1, angle: CGFloat = 0
                // Each recogniser reports only the change since last time.
                if let pan = g as? UIPanGestureRecognizer {
                    translation = units(pan.translation(in: view))
                    pan.setTranslation(.zero, in: view)
                } else if let pinch = g as? UIPinchGestureRecognizer {
                    factor = pinch.scale
                    pinch.scale = 1
                } else if let turn = g as? UIRotationGestureRecognizer {
                    angle = turn.rotation
                    turn.rotation = 0
                }
                let location = units(g.location(in: view))
                model.drag(translation: translation, scale: factor, rotation: angle, anchor: location, finger: location)
            default:
                guard active.remove(id) != nil, active.isEmpty else { return }
                model.endDrag(cancelled: g.state != .ended)
            }
        }

        func finish() {
            guard !active.isEmpty else { return }
            active = []
            model.endDrag(cancelled: true)
        }

        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard scale > 0, let view = g.view else { return }
            if let item = model.text(at: units(g.location(in: view)), reach: reach) {
                model.editing = item
            }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if active.isEmpty, g.numberOfTouches == 0, scale > 0 { firstTouch = units(touch.location(in: g.view)) }
            return true
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            g.view === other.view
        }
    }
}

private struct StoryCamera: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void
        init(done: @escaping (UIImage?) -> Void) { self.done = done }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { done(nil) }
    }
}

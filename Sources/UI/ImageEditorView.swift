import SwiftUI
import AppKit
import UniformTypeIdentifiers

public enum EditorMode: String, CaseIterable, Identifiable {
    case crop = "Crop"
    case annotate = "Annotate & Redact"
    case adjust = "Adjust"
    case background = "Add Background"

    public var id: String { rawValue }
}

public enum AspectRatioPreset: String, CaseIterable, Identifiable {
    case freeform = "Freeform"
    case square1x1 = "1:1 Square"
    case ratio4x3 = "4:3 Standard"
    case ratio16x9 = "16:9 Wide"
    case ratio3x2 = "3:2 Classic"
    case ratio9x16 = "9:16 Vertical"

    public var id: String { rawValue }

    public var ratio: CGFloat? {
        switch self {
        case .freeform: return nil
        case .square1x1: return 1.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio16x9: return 16.0 / 9.0
        case .ratio3x2: return 3.0 / 2.0
        case .ratio9x16: return 9.0 / 16.0
        }
    }
}

public struct RedactionBox: Identifiable, Equatable {
    public let id = UUID()
    public var rect: CGRect
    public var isRedaction: Bool // true: black box, false: yellow highlight

    /// The dragged area as fractions of the shown picture, cut off at its edges.
    static func normalized(from start: CGPoint, to end: CGPoint, in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0 else { return nil }
        let drawn = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        let visible = drawn.intersection(CGRect(origin: .zero, size: size))
        guard !visible.isNull, !visible.isEmpty else { return nil }
        return CGRect(x: visible.minX / size.width, y: visible.minY / size.height,
                      width: visible.width / size.width, height: visible.height / size.height)
    }

    /// The same area in the saved picture, measured from the bottom like a bitmap: `crop` is the part
    /// of the whole picture that is kept, in pixels from its top left corner, and `padding` the border
    /// around it. Nil when the area was cropped away.
    func placed(in picture: CGSize, crop: CGRect, padding: CGFloat) -> CGRect? {
        let marked = CGRect(x: rect.minX * picture.width, y: rect.minY * picture.height,
                            width: rect.width * picture.width, height: rect.height * picture.height)
            .integral.intersection(crop)
        guard !marked.isNull, !marked.isEmpty else { return nil }
        return CGRect(x: marked.minX - crop.minX + padding, y: crop.maxY - marked.maxY + padding,
                      width: marked.width, height: marked.height).integral
    }
}

@MainActor
public final class ImageEditorViewModel: ObservableObject {
    public let url: URL
    @Published public var originalImage: NSImage
    @Published public var currentMode: EditorMode = .crop

    // Crop settings
    @Published public var selectedPreset: AspectRatioPreset = .freeform
    @Published public var cropWidthPx: Int = 0
    @Published public var cropHeightPx: Int = 0
    @Published public var cropOriginXPx: Int = 0
    @Published public var cropOffsetYPx: Int = 0

    // Annotations & Redactions
    @Published public var redactions: [RedactionBox] = []
    @Published public var currentToolIsRedact: Bool = true

    // Adjustments
    @Published public var brightness: Double = 0.0
    @Published public var contrast: Double = 1.0
    @Published public var saturation: Double = 1.0

    // Background
    @Published public var bgPadding: CGFloat = 30
    @Published public var bgColor: Color = .white

    public init(url: URL, initialMode: EditorMode = .crop) {
        self.url = url
        self.currentMode = initialMode
        let img = NSImage(contentsOf: url) ?? NSImage()
        self.originalImage = img

        // Size as displayed: a rotated photo stores its width and height the other way round.
        if let source = try? ImageProcessor.SourceImage(url: url) {
            let properties = source.properties(at: source.mainIndex)
            let w = properties[kCGImagePropertyPixelWidth] as? Int ?? 0, h = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
            let sideways = (properties[kCGImagePropertyOrientation] as? UInt32 ?? 1) >= 5
            originalImagePixelWidth = sideways ? h : w
            originalImagePixelHeight = sideways ? w : h
        }
        cropWidthPx = originalImagePixelWidth
        cropHeightPx = originalImagePixelHeight
    }

    public func applyPreset(_ preset: AspectRatioPreset) {
        selectedPreset = preset
        guard let ratio = preset.ratio else { return }

        let origW = originalImagePixelWidth
        let origH = originalImagePixelHeight

        if ratio >= 1.0 {
            let newW = min(origW, Int(CGFloat(origH) * ratio))
            let newH = Int(CGFloat(newW) / ratio)
            cropWidthPx = newW
            cropHeightPx = newH
        } else {
            let newH = min(origH, Int(CGFloat(origW) / ratio))
            let newW = Int(CGFloat(newH) * ratio)
            cropWidthPx = newW
            cropHeightPx = newH
        }
        cropOriginXPx = (origW - cropWidthPx) / 2
        cropOffsetYPx = (origH - cropHeightPx) / 2
    }

    public private(set) var originalImagePixelWidth: Int = 0
    public private(set) var originalImagePixelHeight: Int = 0

    @Published public var errorMessage: String?

    /// Saves the edited copy, or returns nil after setting `errorMessage`.
    public func executeSave() async -> URL? {
        do {
            let suffix = currentMode == .crop ? "_cropped" : (currentMode == .annotate ? "_annotated" : (currentMode == .adjust ? "_edited" : "_with_bg"))
            return try await ImageProcessor.saveEdited(try renderEdited(), of: url, suffix: suffix)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func renderEdited() throws -> CGImage {
        let source = try ImageProcessor.SourceImage(url: url)
        // Upright, like the preview the boxes and the crop size refer to.
        var cgImage = try source.uprightImage(at: source.mainIndex)

        let origW = cgImage.width
        let origH = cgImage.height

        // 1. Apply Adjustments if modified
        if brightness != 0.0 || contrast != 1.0 || saturation != 1.0 {
            let ciImage = CIImage(cgImage: cgImage)
            let filter = CIFilter(name: "CIColorControls")
            filter?.setValue(ciImage, forKey: kCIInputImageKey)
            filter?.setValue(brightness, forKey: kCIInputBrightnessKey)
            filter?.setValue(contrast, forKey: kCIInputContrastKey)
            filter?.setValue(saturation, forKey: kCIInputSaturationKey)

            if let outputCI = filter?.outputImage {
                let context = CIContext()
                if let adjustedCG = context.createCGImage(outputCI, from: outputCI.extent) {
                    cgImage = adjustedCG
                }
            }
        }

        // 2. Apply Crop
        let cropW = max(1, min(cropWidthPx, origW))
        let cropH = max(1, min(cropHeightPx, origH))
        let cropX = max(0, min(cropOriginXPx, origW - cropW))
        // In CGImage, y = 0 is top
        let cropY = max(0, min(cropOffsetYPx, origH - cropH))

        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        guard let croppedCG = cgImage.cropping(to: cropRect) else { throw SafeOutput.failure("The image could not be cropped") }

        // 3. Render Annotations / Redactions / Background
        let finalW = currentMode == .background ? croppedCG.width + Int(bgPadding * 2) : croppedCG.width
        let finalH = currentMode == .background ? croppedCG.height + Int(bgPadding * 2) : croppedCG.height

        guard let context = ImageProcessor.makeContext(like: croppedCG, width: finalW, height: finalH, opaque: false) else {
            throw SafeOutput.failure("Not enough memory to edit this image")
        }

        // Background fill
        if currentMode == .background {
            let nsColor = NSColor(bgColor)
            context.setFillColor(nsColor.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: finalW, height: finalH))
            let drawRect = CGRect(x: CGFloat(bgPadding), y: CGFloat(bgPadding), width: CGFloat(croppedCG.width), height: CGFloat(croppedCG.height))
            context.draw(croppedCG, in: drawRect)
        } else {
            context.draw(croppedCG, in: CGRect(x: 0, y: 0, width: finalW, height: finalH))
        }

        // Draw redactions
        for red in redactions {
            // The boxes were drawn on the whole picture, whatever is cropped or added around it.
            let padding = currentMode == .background ? bgPadding : 0
            guard let rRect = red.placed(in: CGSize(width: origW, height: origH), crop: cropRect, padding: padding) else { continue }

            if red.isRedaction {
                context.setFillColor(NSColor.black.cgColor)
                context.fill(rRect)
            } else {
                context.setFillColor(NSColor.yellow.withAlphaComponent(0.45).cgColor)
                context.fill(rRect)
            }
        }

        guard let finalCG = context.makeImage() else { throw SafeOutput.failure("The image could not be drawn") }
        return finalCG
    }
}

public struct ImageEditorView: View {
    @ObservedObject var vm: ImageEditorViewModel
    public let onSave: (URL) -> Void
    public let onCancel: () -> Void

    public init(vm: ImageEditorViewModel, onSave: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
        self.vm = vm
        self.onSave = onSave
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Mode Picker Toolbar
            HStack {
                Picker("Mode", selection: $vm.currentMode) {
                    Text("✂ Crop").tag(EditorMode.crop)
                    Text("✏ Annotate & Redact").tag(EditorMode.annotate)
                    Text("🎛 Adjust").tag(EditorMode.adjust)
                    Text("🎨 Add Background").tag(EditorMode.background)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 480)

                Spacer()

                Button("Reset") {
                    vm.applyPreset(.freeform)
                    vm.redactions.removeAll()
                    vm.brightness = 0.0
                    vm.contrast = 1.0
                    vm.saturation = 1.0
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.regularMaterial)

            Divider()

            // Main Editor Canvas
            ZStack {
                Color.black.opacity(0.12)
                    .ignoresSafeArea()

                Image(nsImage: vm.originalImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay(
                        editorOverlays
                    )
                    .padding(24)
            }
            .frame(minHeight: 380)

            Divider()

            // Contextual Control Panel
            HStack(spacing: 20) {
                switch vm.currentMode {
                case .crop:
                    cropControlBar
                case .annotate:
                    annotateControlBar
                case .adjust:
                    adjustControlBar
                case .background:
                    backgroundControlBar
                }

                Spacer()

                if let message = vm.errorMessage {
                    Text("Not saved: \(message)")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.red)
                }

                // Actions
                HStack(spacing: 12) {
                    Button("Cancel", action: onCancel)
                        .keyboardShortcut(.cancelAction)

                    Button("Apply & Save") {
                        Task {
                            if let output = await vm.executeSave() {
                                onSave(output)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.orange)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(.regularMaterial)
        }
        .frame(minWidth: 700, minHeight: 540)
    }

    @ViewBuilder
    private var editorOverlays: some View {
        if vm.currentMode == .crop {
            // Semi-transparent crop guide
            Rectangle()
                .strokeBorder(Color.orange, lineWidth: 2)
                .background(Color.orange.opacity(0.08))
        } else if vm.currentMode == .annotate {
            // Render active redactions
            GeometryReader { geo in
                ForEach(vm.redactions) { box in
                    Rectangle()
                        .fill(box.isRedaction ? Color.black : Color.yellow.opacity(0.5))
                        .frame(
                            width: box.rect.size.width * geo.size.width,
                            height: box.rect.size.height * geo.size.height
                        )
                        .position(
                            x: (box.rect.origin.x + box.rect.size.width / 2) * geo.size.width,
                            y: (box.rect.origin.y + box.rect.size.height / 2) * geo.size.height
                        )
                }
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 10)
                            .onEnded { value in
                                if let rect = RedactionBox.normalized(from: value.startLocation, to: value.location, in: geo.size) {
                                    vm.redactions.append(RedactionBox(rect: rect, isRedaction: vm.currentToolIsRedact))
                                }
                            }
                    )
            }
        }
    }

    private var cropControlBar: some View {
        HStack(spacing: 16) {
            Picker("Aspect Ratio", selection: $vm.selectedPreset) {
                ForEach(AspectRatioPreset.allCases) { preset in
                    Text(preset.rawValue).tag(preset)
                }
            }
            .frame(width: 170)
            .onChange(of: vm.selectedPreset) { _, newPreset in
                vm.applyPreset(newPreset)
            }

            HStack(spacing: 6) {
                Text("W:")
                    .font(.system(size: 11, weight: .bold))
                TextField("Width", value: $vm.cropWidthPx, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                Text("px")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)

                Text("×")
                    .foregroundStyle(Color.secondary)

                Text("H:")
                    .font(.system(size: 11, weight: .bold))
                TextField("Height", value: $vm.cropHeightPx, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                Text("px")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)
            }

            Text("Original: \(vm.originalImagePixelWidth) × \(vm.originalImagePixelHeight) px")
                .font(.system(size: 11))
                .foregroundStyle(Color.secondary)
        }
    }

    private var annotateControlBar: some View {
        HStack(spacing: 14) {
            Picker("Tool", selection: $vm.currentToolIsRedact) {
                Text("⬛ Redact (Blackout)").tag(true)
                Text("🟨 Highlight").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 220)

            if !vm.redactions.isEmpty {
                Button("Undo Last") {
                    _ = vm.redactions.popLast()
                }
                Button("Clear All") {
                    vm.redactions.removeAll()
                }
            }

            Text("Drag over any area to redact or highlight")
                .font(.system(size: 11))
                .foregroundStyle(Color.secondary)
        }
    }

    private var adjustControlBar: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Brightness: \(Int(vm.brightness * 100))%")
                    .font(.system(size: 10))
                Slider(value: $vm.brightness, in: -0.5...0.5)
                    .frame(width: 110)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Contrast: \(Int(vm.contrast * 100))%")
                    .font(.system(size: 10))
                Slider(value: $vm.contrast, in: 0.5...1.8)
                    .frame(width: 110)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Saturation: \(Int(vm.saturation * 100))%")
                    .font(.system(size: 10))
                Slider(value: $vm.saturation, in: 0.0...2.0)
                    .frame(width: 110)
            }
        }
    }

    private var backgroundControlBar: some View {
        HStack(spacing: 16) {
            ColorPicker("Background Color", selection: $vm.bgColor)

            HStack {
                Text("Padding: \(Int(vm.bgPadding)) px")
                    .font(.system(size: 11))
                Slider(value: $vm.bgPadding, in: 0...100, step: 5)
                    .frame(width: 100)
            }
        }
    }
}

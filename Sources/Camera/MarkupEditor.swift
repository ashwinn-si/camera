import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// One drawn shape, in image pixels with a top-left origin.
struct Mark: Identifiable, Sendable {
    enum Tool: String, CaseIterable, Identifiable, Sendable {
        case pen, circle, rectangle, arrow
        var id: Self { self }
        var symbol: String {
            switch self {
            case .pen: "scribble.variable"
            case .circle: "circle"
            case .rectangle: "rectangle"
            case .arrow: "arrow.up.right"
            }
        }
        var name: String { self == .pen ? "Draw" : rawValue.capitalized }
    }

    let id = UUID()
    let tool: Tool
    let color: CGColor
    let width: CGFloat
    var points: [CGPoint]

    var path: CGPath {
        let path = CGMutablePath()
        guard let start = points.first, let end = points.last else { return path }
        switch tool {
        case .pen:
            path.move(to: start)
            if points.count < 3 { path.addLine(to: end); break } // A click leaves a dot.
            for (a, b) in zip(points.dropFirst(), points.dropFirst(2)) {
                path.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
            }
            path.addLine(to: end)
        case .circle, .rectangle:
            let box = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                             width: abs(end.x - start.x), height: abs(end.y - start.y))
            tool == .circle ? path.addEllipse(in: box) : path.addRect(box)
        case .arrow:
            path.move(to: start)
            path.addLine(to: end)
            let angle = atan2(end.y - start.y, end.x - start.x)
            let head = min(width * 5, hypot(end.x - start.x, end.y - start.y))
            for side in [CGFloat.pi * 0.82, -CGFloat.pi * 0.82] {
                path.move(to: end)
                path.addLine(to: CGPoint(x: end.x + head * cos(angle + side), y: end.y + head * sin(angle + side)))
            }
        }
        return path
    }

    /// Too small to be deliberate, such as a click with the circle tool.
    var isEmpty: Bool {
        guard tool != .pen, let a = points.first, let b = points.last else { return points.isEmpty }
        return hypot(a.x - b.x, a.y - b.y) < width
    }

    static func render(_ marks: [Mark], on image: CGImage) -> Data? {
        let size = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(image, in: size)
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for mark in marks {
            context.setStrokeColor(mark.color)
            context.setLineWidth(mark.width)
            context.addPath(mark.path)
            context.strokePath()
        }
        let data = NSMutableData()
        guard let result = context.makeImage(),
              let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(output, result, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(output) ? data as Data : nil
    }
}

/// Draw on a photo. Saving makes a new photo, so the original is never changed.
struct MarkupEditor: View {
    let image: CGImage
    let library: PhotoLibrary
    @Binding var hasUnsavedDrawing: Bool
    /// Receives the saved copy, or nil if cancelled.
    let done: (Photo?) -> Void

    @State private var marks: [Mark] = []
    @State private var undone: [Mark] = []
    @State private var current: Mark?
    @State private var tool = Mark.Tool.pen
    @State private var color = Color.red
    @State private var thickness = 2
    @State private var saving = false
    @State private var confirmDiscard = false

    private static let colors: [(String, Color)] = [
        ("Red", .red), ("Yellow", .yellow), ("Green", .green), ("Blue", .blue), ("White", .white), ("Black", .black),
    ]

    var body: some View {
        ZStack {
            GeometryReader { canvas($0.size) }.ignoresSafeArea()
            VStack {
                topBar
                Spacer()
                tools
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 16)
        }
        .onChange(of: marks.isEmpty) { _, empty in hasUnsavedDrawing = !empty }
        .onDisappear { hasUnsavedDrawing = false }
        .confirmationDialog("Discard your drawing?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) { done(nil) }
            Button("Keep Editing", role: .cancel) {}
        }
    }

    private func canvas(_ size: CGSize) -> some View {
        let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let fitted = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.high)
            .overlay {
                Canvas { context, _ in
                    context.scaleBy(x: scale, y: scale)
                    for mark in marks + (current.map { [$0] } ?? []) {
                        context.stroke(Path(mark.path), with: .color(Color(cgColor: mark.color)),
                                       style: StrokeStyle(lineWidth: mark.width, lineCap: .round, lineJoin: .round))
                    }
                }
            }
            .frame(width: fitted.width, height: fitted.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { draw(to: $0.location, scale: scale) }
                .onEnded { _ in finishMark() })
            .accessibilityLabel("Photo being edited")
            .frame(width: size.width, height: size.height)
    }

    private func draw(to location: CGPoint, scale: CGFloat) {
        guard !saving, scale > 0 else { return }
        let point = CGPoint(x: location.x / scale, y: location.y / scale)
        if current == nil {
            let unit = CGFloat(max(image.width, image.height)) * 0.0025
            current = Mark(tool: tool, color: NSColor(color).cgColor, width: unit * CGFloat(thickness), points: [point])
        }
        if tool == .pen {
            current?.points.append(point)
        } else if let start = current?.points.first {
            current?.points = [start, point]
        }
    }

    private func finishMark() {
        if let current, !current.isEmpty {
            marks.append(current)
            undone = []
        }
        current = nil
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { marks.isEmpty ? done(nil) : (confirmDiscard = true) } label: { Text("Cancel").pill() }
                .keyboardShortcut(.cancelAction)
                .focusable(false)
            Spacer()
            Button { if let last = marks.popLast() { undone.append(last) } } label: {
                Image(systemName: "arrow.uturn.backward").pill(width: 38)
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(marks.isEmpty)
            .iconButton("Undo (⌘Z)")
            Button { if let last = undone.popLast() { marks.append(last) } } label: {
                Image(systemName: "arrow.uturn.forward").pill(width: 38)
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(undone.isEmpty)
            .iconButton("Redo (⇧⌘Z)")
            Button(action: save) { Text(saving ? "Saving…" : "Save").pill(tint: .accentColor) }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(marks.isEmpty || saving)
                .focusable(false)
                .help("Save as a new photo (⌘S)")
        }
        .buttonStyle(.plain)
    }

    private var tools: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                ForEach(Mark.Tool.allCases) { item in
                    choice(item.name, selected: tool == item) { tool = item } label: {
                        Image(systemName: item.symbol).font(.system(size: 15, weight: .semibold))
                    }
                }
            }
            Divider().frame(height: 22)
            HStack(spacing: 4) {
                ForEach(Self.colors, id: \.0) { name, value in
                    choice(name, selected: color == value) { color = value } label: {
                        Circle().fill(value).overlay(Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1))
                            .frame(width: 18, height: 18)
                    }
                }
            }
            Divider().frame(height: 22)
            HStack(spacing: 4) {
                ForEach([1, 2, 4], id: \.self) { size in
                    choice(size == 1 ? "Thin" : size == 2 ? "Medium" : "Thick", selected: thickness == size) {
                        thickness = size
                    } label: {
                        Circle().fill(.white).frame(width: 4 + CGFloat(size) * 3, height: 4 + CGFloat(size) * 3)
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: 50)
        .floatingPanel(in: Capsule())
    }

    private func choice<L: View>(_ name: String, selected: Bool, action: @escaping () -> Void,
                                 @ViewBuilder label: () -> L) -> some View {
        Button(action: action) {
            label()
                .frame(width: 32, height: 32)
                .background(.white.opacity(selected ? 0.28 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .iconButton(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func save() {
        saving = true
        let marks = marks, image = image
        Task {
            let data = await Task.detached(priority: .userInitiated) { Mark.render(marks, on: image) }.value
            if let data {
                // On failure the library shows the reason and the drawing stays open.
                if let photo = await library.save(data, date: Date()) { return done(photo) }
            } else {
                library.errorMessage = "Couldn’t save the edited photo."
            }
            saving = false
        }
    }
}

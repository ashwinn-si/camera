import AppKit
import AVKit
import SwiftUI

// MARK: - Shared pieces

private struct Thumbnail: View {
    let photo: Photo
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        // Color.clear owns the layout so a filled image can't stretch its cell.
        Color.clear
            .overlay {
                if let image = image ?? PhotoImages.cachedThumbnail(photo.url) {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.white.opacity(0.08))
                    if failed { Image(systemName: "photo").foregroundStyle(.secondary) }
                }
            }
            .overlay {
                if photo.isVideo {
                    Image(systemName: "play.fill").foregroundStyle(.white).shadow(radius: 4)
                }
            }
            .clipped()
            .task(id: photo.url) {
                let loaded = await PhotoImages.thumbnail(photo.url)
                guard !Task.isCancelled else { return }
                image = loaded
                failed = loaded == nil
            }
    }
}

/// A copy button's "Copied" state, which clears itself after a moment.
@MainActor
private final class CopyFeedback: ObservableObject {
    @Published private(set) var active = false
    private var task: Task<Void, Never>?

    func show() {
        active = true
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.3))
            if !Task.isCancelled { self?.active = false }
        }
    }
}

private struct PhotoMenu: View {
    let library: PhotoLibrary
    let photos: [Photo]

    var body: some View {
        Button("Copy") { library.copy(photos) }
        Button("Show in Finder") { library.revealInFinder(photos) }
        Divider()
        Button("Move to Trash", role: .destructive) { library.trash(photos) }
    }
}

private extension Photo {
    var accessibilityName: String {
        "\(isVideo ? "Video" : "Photo") from \(date.formatted(date: .abbreviated, time: .standard))"
    }

    var dragProvider: NSItemProvider { NSItemProvider(object: url as NSURL) }
}

// MARK: - Filmstrip

struct Filmstrip: View {
    @ObservedObject private var library: PhotoLibrary
    @Binding private var selected: Photo?
    private let showAll: () -> Void

    init(library: PhotoLibrary, selected: Binding<Photo?>, showAll: @escaping () -> Void) {
        self.library = library
        _selected = selected
        self.showAll = showAll
    }

    var body: some View {
        HStack(spacing: 0) {
            strip
            Button(action: showAll) {
                VStack(spacing: 3) {
                    Image(systemName: "square.grid.2x2.fill").font(.title3)
                    Text("All \(library.photos.count)").font(.caption.weight(.medium)).monospacedDigit()
                }
                .frame(width: 64)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Show all photos")
            .accessibilityLabel("All Photos, \(library.photos.count)")
        }
        .frame(height: 68)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .environment(\.colorScheme, .dark)
    }

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(library.photos) { photo in
                        FilmstripCell(library: library, photo: photo, isSelected: selected == photo) {
                            selected = photo
                        }
                        .id(photo.id)
                    }
                }
                .padding(.horizontal, 9)
            }
            .onChange(of: library.photos) { old, new in
                guard new.count > old.count, let newest = new.first, newest != old.first else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(newest.id, anchor: .leading) }
            }
        }
    }
}

private struct FilmstripCell: View {
    let library: PhotoLibrary
    let photo: Photo
    let isSelected: Bool
    let select: () -> Void
    @State private var hovering = false
    @StateObject private var copied = CopyFeedback()

    var body: some View {
        Thumbnail(photo: photo)
            .frame(width: 68, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isSelected ? Color.accentColor : .white.opacity(0.2), lineWidth: isSelected ? 3 : 1)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: select)
            .onDrag { photo.dragProvider }
            .overlay(alignment: .topTrailing) {
                if hovering || copied.active {
                    Button {
                        if library.copy([photo]) { copied.show() }
                    } label: {
                        Image(systemName: copied.active ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(copied.active ? .green : .white)
                            .frame(width: 24, height: 24)
                            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .iconButton(copied.active ? "Copied" : "Copy photo")
                    .padding(4)
                }
            }
            .onHover { hovering = $0 }
            .contextMenu { PhotoMenu(library: library, photos: [photo]) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(photo.accessibilityName)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { select() }
            .accessibilityAction(named: "Copy") { library.copy([photo]) }
    }
}

// MARK: - All photos

struct AllPhotosView: View {
    @ObservedObject private var library: PhotoLibrary
    private let open: (Photo) -> Void
    private let close: () -> Void
    @State private var selection: Set<URL> = []
    @State private var anchor: URL?
    @StateObject private var copied = CopyFeedback()
    @FocusState private var focused: Bool
    @State private var columns = 1
    /// The photo last reached with an arrow key, which is scrolled into view.
    @State private var keyboardTarget: URL?

    private static let cellWidth: CGFloat = 160
    private static let spacing: CGFloat = 12
    private static let margin: CGFloat = 16

    init(library: PhotoLibrary, open: @escaping (Photo) -> Void, close: @escaping () -> Void) {
        self.library = library
        self.open = open
        self.close = close
    }

    private var selectedPhotos: [Photo] { library.photos.filter { selection.contains($0.url) } }

    var body: some View {
        VStack(spacing: 0) {
            header
            if library.photos.isEmpty {
                ContentUnavailableView("No Photos Yet", systemImage: "camera",
                                       description: Text("Press Space to take one. Your photos appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                grid
            }
        }
        .background(Color(white: 0.1).ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onMoveCommand(perform: move)
        .onKeyPress(.return) {
            guard selection.count == 1, let photo = selectedPhotos.first else { return .ignored }
            open(photo)
            return .handled
        }
        // Edit menu items; the key equivalents live on the header buttons.
        .onCommand(#selector(NSText.copy(_:)), perform: selection.isEmpty ? nil : copySelection)
        .onCommand(#selector(NSResponder.selectAll(_:)), perform: selectAll)
        .onChange(of: library.photos) { _, photos in
            let existing = Set(photos.map(\.url))
            selection.formIntersection(existing)
            if let anchor, !existing.contains(anchor) { self.anchor = nil }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: close) { Image(systemName: "chevron.left").pill(width: 38) }
                .keyboardShortcut(.cancelAction)
                .iconButton("Back to Camera (Esc)")
            VStack(alignment: .leading, spacing: 0) {
                Text("All Photos").font(.system(size: 20, weight: .bold))
                Text(countText).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.leading, 4)
            Spacer(minLength: 8)
            Button { allSelected ? (selection = []) : selectAll() } label: {
                Text(allSelected ? "Deselect All" : "Select All").pill()
            }
            .keyboardShortcut("a", modifiers: .command)
            .disabled(library.photos.isEmpty)
            .focusable(false)
            .help("Select all (⌘A)")
            Button { library.revealInFinder(selectedPhotos) } label: { Image(systemName: "folder").pill(width: 38) }
                .iconButton("Show in Finder")
            Button { library.trash(selectedPhotos) } label: { Image(systemName: "trash").pill(width: 38) }
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(selection.isEmpty)
                .iconButton("Move to Trash")
            Button(action: copySelection) {
                Label(copyTitle, systemImage: copied.active ? "checkmark" : "doc.on.doc")
                    .monospacedDigit()
                    .frame(minWidth: 72)
                    .pill(tint: selection.isEmpty ? .white.opacity(0.12) : .accentColor)
            }
            .keyboardShortcut("c", modifiers: .command)
            .disabled(selection.isEmpty)
            .focusable(false)
            .help("Copy selected (⌘C)")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private var allSelected: Bool { !library.photos.isEmpty && selection.count == library.photos.count }

    private var countText: String {
        let videos = library.photos.filter(\.isVideo).count
        let photos = library.photos.count - videos
        let parts = [photos == 1 ? "1 photo" : "\(photos) photos"] + (videos == 0 ? [] : [videos == 1 ? "1 video" : "\(videos) videos"])
        return parts.joined(separator: ", ")
    }

    private var copyTitle: String {
        if copied.active { return "Copied" }
        return selection.isEmpty ? "Copy" : "Copy \(selection.count)"
    }

    private var grid: some View {
        ScrollViewReader { proxy in
            scrollingGrid.onChange(of: keyboardTarget) { _, target in
                if let target { proxy.scrollTo(target) }
            }
        }
    }

    private func move(_ direction: MoveCommandDirection) {
        guard let photo = photo(toward: direction) else { return }
        selection = [photo.url]
        anchor = photo.url
        keyboardTarget = photo.url
    }

    /// The photo an arrow key leads to. Starts at the newest when nothing is selected.
    private func photo(toward direction: MoveCommandDirection) -> Photo? {
        let photos = library.photos
        guard let current = photos.firstIndex(where: { $0.url == anchor }) else { return photos.first }
        let step = switch direction {
        case .left: -1
        case .right: 1
        case .up: -columns
        case .down: columns
        @unknown default: 0
        }
        return photos.indices.contains(current + step) ? photos[current + step] : nil
    }

    private var scrollingGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cellWidth, maximum: 260), spacing: Self.spacing)],
                      spacing: Self.spacing) {
                ForEach(library.photos) { photo in cell(photo).id(photo.id) }
            }
            .background {
                // As many columns as fit, which is how an adaptive grid counts them.
                GeometryReader { geometry in
                    Color.clear.onChange(of: geometry.size.width, initial: true) { _, width in
                        columns = max(1, Int((width + Self.spacing) / (Self.cellWidth + Self.spacing)))
                    }
                }
            }
            .padding([.horizontal, .bottom], Self.margin)
            .padding(.top, 4)
            .frame(maxWidth: .infinity)
            .background {
                // Clicking empty space clears the selection.
                Color.clear.contentShape(Rectangle()).onTapGesture { selection = [] }
            }
        }
    }

    private func cell(_ photo: Photo) -> some View {
        let isSelected = selection.contains(photo.url)
        return Thumbnail(photo: photo)
            .aspectRatio(4 / 3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isSelected ? Color.accentColor : .white.opacity(0.12), lineWidth: isSelected ? 4 : 1)
            }
            .overlay(alignment: .bottomTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(8)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { click(photo) }
            // Simultaneous, so single clicks select without waiting for a second one.
            .simultaneousGesture(TapGesture(count: 2).onEnded { open(photo) })
            .onDrag { photo.dragProvider }
            .contextMenu {
                Button("Open") { open(photo) }
                PhotoMenu(library: library, photos: isSelected ? selectedPhotos : [photo])
            }
            .help(photo.url.lastPathComponent)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(photo.accessibilityName)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { click(photo) }
            .accessibilityAction(named: "Open") { open(photo) }
    }

    private func click(_ photo: Photo) {
        focused = true
        let modifiers = NSEvent.modifierFlags
        let urls = library.photos.map(\.url)
        if modifiers.contains(.shift), let anchor,
           let from = urls.firstIndex(of: anchor), let to = urls.firstIndex(of: photo.url) {
            let range = Set(urls[min(from, to)...max(from, to)])
            selection = modifiers.contains(.command) ? selection.union(range) : range
            return
        }
        if modifiers.contains(.command) {
            selection.formSymmetricDifference([photo.url])
        } else {
            selection = [photo.url]
        }
        anchor = photo.url
    }

    private func selectAll() { selection = Set(library.photos.map(\.url)) }

    private func copySelection() {
        if library.copy(selectedPhotos) { copied.show() }
    }
}

// MARK: - Single photo

struct PhotoViewer: View {
    @ObservedObject private var library: PhotoLibrary
    @Binding private var photo: Photo?
    @State private var loaded: (url: URL, image: CGImage?)?
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var pinchStart: CGFloat?
    @State private var panStart: CGSize?
    @StateObject private var copied = CopyFeedback()
    @Binding private var isEditing: Bool
    @Binding private var hasUnsavedDrawing: Bool

    private static let zoomRange: ClosedRange<CGFloat> = 1...8

    init(library: PhotoLibrary, photo: Binding<Photo?>, isEditing: Binding<Bool>, hasUnsavedDrawing: Binding<Bool>) {
        self.library = library
        _photo = photo
        _isEditing = isEditing
        _hasUnsavedDrawing = hasUnsavedDrawing
    }

    private var index: Int? { photo.flatMap { library.photos.firstIndex(of: $0) } }

    var body: some View {
        ZStack {
            backdrop
            if isEditing, let image = fullImage {
                MarkupEditor(image: image, library: library, hasUnsavedDrawing: $hasUnsavedDrawing) { saved in
                    if let saved { photo = saved }
                    isEditing = false
                }
            } else {
                if let photo, photo.isVideo {
                    MoviePlayer(url: photo.url).id(photo.url).ignoresSafeArea()
                } else {
                    GeometryReader { geometry in canvas(geometry.size) }.ignoresSafeArea()
                }
                HStack {
                    arrow(-1, "chevron.left", "Previous (←)", .leftArrow)
                    Spacer()
                    arrow(1, "chevron.right", "Next (→)", .rightArrow)
                }
                .padding(16)
                VStack {
                    toolbar
                    Spacer()
                    if photo?.isVideo == false { zoomBar }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
        }
        .onDisappear { isEditing = false }
        .environment(\.colorScheme, .dark)
        .task(id: photo?.url) {
            resetZoom()
            guard let photo, !photo.isVideo else { return }
            let url = photo.url
            let image = await PhotoImages.full(url)
            if !Task.isCancelled { loaded = (url, image) }
        }
        .onChange(of: library.photos) { _, photos in
            // Deleted outside the app, or the save folder changed.
            if let photo, !photos.contains(photo) { self.photo = nil }
        }
    }

    // MARK: Image

    private var fullImage: CGImage? {
        guard let loaded, loaded.url == photo?.url else { return nil }
        return loaded.image
    }

    /// A soft blur of the photo fills whatever the photo itself doesn't cover.
    private var backdrop: some View {
        Color.black
            .overlay {
                if let photo, let thumbnail = PhotoImages.cachedThumbnail(photo.url) {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
                        .blur(radius: 50, opaque: true)
                        .overlay(.black.opacity(0.35))
                }
            }
            .clipped()
            .ignoresSafeArea()
    }

    /// The full image, or its thumbnail while that is loading.
    private var image: CGImage? {
        guard let photo else { return nil }
        if let loaded, loaded.url == photo.url { return loaded.image }
        return PhotoImages.cachedThumbnail(photo.url)
    }

    @ViewBuilder
    private func canvas(_ size: CGSize) -> some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .scaleEffect(zoom)
                    .offset(clamp(pan, in: size))
            } else if let loaded, loaded.url == photo?.url {
                ContentUnavailableView("Can’t Open This Photo", systemImage: "photo")
            } else {
                ProgressView()
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        .gesture(
            DragGesture()
                .onChanged { value in
                    let start = panStart ?? clamp(pan, in: size)
                    panStart = start
                    pan = clamp(CGSize(width: start.width + value.translation.width,
                                       height: start.height + value.translation.height), in: size)
                }
                .onEnded { _ in panStart = nil }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    let start = pinchStart ?? zoom
                    pinchStart = start
                    setZoom(start * value.magnification)
                }
                .onEnded { _ in pinchStart = nil }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            withAnimation(.easeOut(duration: 0.2)) { zoom > 1 ? resetZoom() : setZoom(2.5) }
        })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(photo?.accessibilityName ?? "Photo")
        .accessibilityAddTraits(.isImage)
    }

    /// Keeps the zoomed photo's edges from being dragged inside the view.
    private func clamp(_ offset: CGSize, in size: CGSize) -> CGSize {
        guard let image, image.width > 0, image.height > 0 else { return .zero }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let fit = min(size.width / width, size.height / height)
        let limitX = max(0, (width * fit * zoom - size.width) / 2)
        let limitY = max(0, (height * fit * zoom - size.height) / 2)
        return CGSize(width: min(max(offset.width, -limitX), limitX),
                      height: min(max(offset.height, -limitY), limitY))
    }

    /// Scales the pan too, so the point at the center stays there.
    private func setZoom(_ value: CGFloat) {
        let new = min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        pan = CGSize(width: pan.width * new / zoom, height: pan.height * new / zoom)
        zoom = new
    }

    private func resetZoom() {
        zoom = 1
        pan = .zero
        pinchStart = nil
        panStart = nil
    }

    // MARK: Controls

    private var toolbar: some View {
        ZStack {
            HStack(spacing: 10) {
                Button { photo = nil } label: { Image(systemName: "chevron.left").pill(width: 38) }
                    .keyboardShortcut(.cancelAction)
                    .iconButton("Back (Esc)")
                Spacer()
                if photo?.isVideo == false {
                    Button { isEditing = true } label: { Label("Edit", systemImage: "pencil.tip.crop.circle").pill() }
                        .keyboardShortcut("e", modifiers: .command)
                        .disabled(fullImage == nil)
                        .focusable(false)
                        .help("Draw on this photo (⌘E)")
                }
                Button { if let photo { library.revealInFinder([photo]) } } label: {
                    Image(systemName: "folder").pill(width: 38)
                }
                .iconButton("Show in Finder")
                Button(action: trash) { Image(systemName: "trash").pill(width: 38) }
                    .keyboardShortcut(.delete, modifiers: [])
                    .iconButton("Move to Trash")
                Button {
                    if let photo, library.copy([photo]) { copied.show() }
                } label: {
                    Label(copied.active ? "Copied" : "Copy", systemImage: copied.active ? "checkmark" : "doc.on.doc")
                        .frame(minWidth: 72)
                        .pill(tint: .accentColor)
                }
                .keyboardShortcut("c", modifiers: .command)
                .focusable(false)
                .help("Copy (⌘C)")
            }
            .buttonStyle(.plain)
            if let photo {
                VStack(spacing: 1) {
                    Text(photo.date.formatted(date: .abbreviated, time: .shortened)).font(.callout.weight(.semibold))
                    if let index {
                        Text("\(index + 1) of \(library.photos.count)").font(.caption).monospacedDigit().opacity(0.75)
                    }
                }
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 38)
                .floatingPanel(in: Capsule())
            }
        }
    }

    private var zoomBar: some View {
        HStack(spacing: 10) {
            Button { setZoom(zoom / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .keyboardShortcut("-", modifiers: .command)
                .iconButton("Zoom out (⌘−)")
            Slider(value: Binding(get: { zoom }, set: { setZoom($0) }), in: Self.zoomRange)
                .controlSize(.small)
                .tint(.white)
                .frame(width: 150)
                .focusable(false)
                .accessibilityLabel("Zoom")
            Button { setZoom(zoom * 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                .keyboardShortcut("=", modifiers: .command)
                .iconButton("Zoom in (⌘+)")
            Button { resetZoom() } label: { Text("\(Int((zoom * 100).rounded()))%").monospacedDigit().frame(width: 42) }
                .keyboardShortcut("0", modifiers: .command)
                .iconButton("Fit to window (⌘0)")
        }
        .buttonStyle(.plain)
        .pill()
    }

    private func neighbour(_ step: Int) -> Photo? {
        guard let index, library.photos.indices.contains(index + step) else { return nil }
        return library.photos[index + step]
    }

    private func arrow(_ step: Int, _ symbol: String, _ label: String, _ key: KeyEquivalent) -> some View {
        let target = neighbour(step)
        return Button { if let target { photo = target } } label: {
            Image(systemName: symbol)
                .pill(width: 38)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: [])
        .disabled(target == nil)
        .opacity(target == nil ? 0 : 1)
        .iconButton(label)
    }

    private func trash() {
        guard let current = photo else { return }
        photo = neighbour(1) ?? neighbour(-1)
        library.trash([current])
    }
}

private struct MoviePlayer: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.player = AVPlayer(url: url)
        view.player?.play()
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

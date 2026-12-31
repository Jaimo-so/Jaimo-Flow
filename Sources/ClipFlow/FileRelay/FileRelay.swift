import AppKit
import ClipFlowKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers
import QuickLookThumbnailing
import Quartz

struct FileRelayItem: Codable, Identifiable, Equatable {
    let id: UUID
    let originalName: String
    var relativePath: String? = nil
    var sourcePath: String? = nil
    var bookmarkData: Data? = nil
    let isDirectory: Bool
    let byteSize: Int64
    let addedAt: Date
}

struct RelayDraggedFile {
    let item: FileRelayItem
    let originalURL: URL
}

@MainActor
final class FileRelayModel: ObservableObject {
    private struct ThumbnailSource: Equatable {
        let url: URL
        let modifiedAt: Date?
        let size: Int?
    }

    @Published private(set) var items: [FileRelayItem] = []
    @Published private(set) var isImporting = false
    @Published var errorMessage: String? {
        didSet {
            errorWork?.cancel()
            errorWork = nil
            guard errorMessage != nil else { return }
            let work = DispatchWorkItem { [weak self] in self?.errorMessage = nil }
            errorWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        }
    }
    private var errorWork: DispatchWorkItem?
    @Published var statusMessage: String?
    private var statusWork: DispatchWorkItem?
    @Published var isDropTargeted = false
    @Published var isPinned = false
    @Published var isDraggingOut = false
    @Published private(set) var thumbnails: [UUID: NSImage] = [:]
    private var thumbnailSources: [UUID: ThumbnailSource] = [:]

    private let rootURL: URL
    private let indexStore: JSONFileStore<[FileRelayItem]>
    private var pendingImports: [[URL]] = []

    init(rootURL: URL? = nil) {
        let baseURL = rootURL ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
            .appendingPathComponent("ClipFlow", isDirectory: true)
            .appendingPathComponent("FileRelay", isDirectory: true)
        self.rootURL = baseURL
        indexStore = JSONFileStore(fileURL: baseURL.appendingPathComponent("index.json"))
        load()
    }

    func resolvedURL(for item: FileRelayItem) -> URL? {
        let fileManager = FileManager.default
        if let path = item.sourcePath {
            if let bookmark = item.bookmarkData {
                var stale = false
                if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
                   fileManager.fileExists(atPath: url.path) {
                    return url.standardizedFileURL
                }
            }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            return fileManager.fileExists(atPath: url.path) ? url : nil
        }
        guard let url = legacyURL(for: item), fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func legacyURL(for item: FileRelayItem) -> URL? {
        guard item.sourcePath == nil, let path = item.relativePath,
              path == item.id.uuidString + "/" + item.originalName,
              !item.originalName.isEmpty, !item.originalName.contains("/"),
              item.originalName != ".", item.originalName != ".." else { return nil }
        return rootURL.appendingPathComponent(path)
    }

    func pruneMissingItems() {
        let missing = items.filter { resolvedURL(for: $0) == nil }
        guard !missing.isEmpty else { return }
        discard(missing, deleteLegacyFile: false)
    }

    func add(urls: [URL]) {
        let accepted = urls.filter { $0.isFileURL }
        guard !accepted.isEmpty else { return }
        if !isImporting && pendingImports.isEmpty { errorMessage = nil }
        pendingImports.append(accepted)
        processNextImport()
    }

    private func processNextImport() {
        guard !isImporting, !pendingImports.isEmpty else { return }
        let accepted = pendingImports.removeFirst()
        isImporting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.validateSources(accepted)
            DispatchQueue.main.async {
                guard let self else { return }
                var knownPaths = Set(self.items.compactMap { item -> String? in
                    guard let sourcePath = item.sourcePath else { return nil }
                    return self.resolvedURL(for: item)?.path ?? sourcePath
                })
                let added = result.items.filter { item in
                    guard let path = item.sourcePath else { return false }
                    return knownPaths.insert(path).inserted
                }
                if !added.isEmpty {
                    self.items.insert(contentsOf: added, at: 0)
                    self.persist()
                }
                if !result.errors.isEmpty {
                    let failure = "部分文件无法导入：" + result.errors.joined(separator: "；")
                    self.errorMessage = [self.errorMessage, failure].compactMap { $0 }.joined(separator: "；")
                }
                self.isImporting = false
                self.processNextImport()
            }
        }
    }

    func remove(_ item: FileRelayItem) {
        discard([item], deleteLegacyFile: true)
    }

    func clearAll() {
        errorMessage = nil
        discard(items, deleteLegacyFile: true)
    }

    func finishDrag(_ draggedFiles: [RelayDraggedFile], operation: NSDragOperation) {
        isDraggingOut = false
        guard !operation.isEmpty else { return }
        let completed = draggedFiles.filter { file in
            operation.contains(.move) || !FileManager.default.fileExists(atPath: file.originalURL.path)
        }
        discard(completed.map(\.item), deleteLegacyFile: false)
    }

    private func discard(_ discarded: [FileRelayItem], deleteLegacyFile: Bool) {
        let ids = Set(discarded.map(\.id))
        var removed: Set<UUID> = []
        var errors: [String] = []
        for item in items where ids.contains(item.id) {
            do {
                if let url = legacyURL(for: item) { try cleanLegacyContainer(at: url, deleteFile: deleteLegacyFile) }
                removed.insert(item.id)
            } catch {
                errors.append("无法移除「\(item.originalName)」：\(error.localizedDescription)")
                if !deleteLegacyFile { removed.insert(item.id) }
            }
        }
        if !removed.isEmpty {
            items.removeAll { removed.contains($0.id) }
            for id in removed {
                thumbnails.removeValue(forKey: id)
                thumbnailSources.removeValue(forKey: id)
            }
            persist()
        }
        if !errors.isEmpty {
            errorMessage = ([errorMessage].compactMap { $0 } + errors).joined(separator: "；")
        }
    }

    private func cleanLegacyContainer(at url: URL, deleteFile: Bool) throws {
        let container = url.deletingLastPathComponent()
        if deleteFile,
           let values = try? container.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           values.isDirectory == true, values.isSymbolicLink != true {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile { }
        }
        // After a drag, even a legacy directory may contain the user's new destination.
        // rmdir can only remove an empty directory.
        if rmdir(container.path) != 0, ![ENOENT, ENOTEMPTY, EEXIST, ENOTDIR].contains(errno) {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func requireFileURL(for item: FileRelayItem) -> URL? {
        guard let url = resolvedURL(for: item) else {
            errorMessage = "「\(item.originalName)」已经不存在，请移除此记录"
            return nil
        }
        return url
    }

    func copy(_ item: FileRelayItem) {
        guard let url = requireFileURL(for: item) else { return }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.writeObjects([url as NSURL]) {
            errorMessage = nil
            showStatus("已复制文件")
        } else {
            errorMessage = "无法复制文件"
        }
    }

    private func showStatus(_ message: String) {
        statusWork?.cancel()
        statusMessage = message
        let work = DispatchWorkItem { [weak self] in self?.statusMessage = nil }
        statusWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    func thumbnail(for item: FileRelayItem) {
        guard let url = resolvedURL(for: item) else { return }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let source = ThumbnailSource(url: url, modifiedAt: values?.contentModificationDate, size: values?.fileSize)
        guard thumbnailSources[item.id] != source else { return }
        thumbnailSources[item.id] = source
        thumbnails.removeValue(forKey: item.id)
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 96, height: 70), scale: 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] representation, _ in
            guard let image = representation?.nsImage else { return }
            DispatchQueue.main.async {
                guard let self, self.thumbnailSources[item.id] == source else { return }
                self.thumbnails[item.id] = image
            }
        }
    }

    func refreshLoadedThumbnails() {
        for item in items where thumbnailSources[item.id] != nil { thumbnail(for: item) }
    }

    func reveal(_ item: FileRelayItem) {
        guard let url = requireFileURL(for: item) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func load() {
        do {
            try indexStore.prepareDirectory()
            guard indexStore.exists else { return }
            items = try indexStore.load().sorted { $0.addedAt > $1.addedAt }
            pruneMissingItems()
        } catch {
            errorMessage = "无法读取文件中转站：\(error.localizedDescription)"
        }
    }

    private func persist() {
        do {
            try indexStore.save(items)
        } catch {
            errorMessage = "无法保存文件中转记录：\(error.localizedDescription)"
        }
    }

    nonisolated private static func validateSources(_ urls: [URL]) -> (items: [FileRelayItem], errors: [String]) {
        let fileManager = FileManager.default
        var imported: [FileRelayItem] = []
        var errors: [String] = []
        for source in urls {
            let url = source.standardizedFileURL
            let name = url.lastPathComponent
            guard fileManager.fileExists(atPath: url.path) else {
                errors.append("「\(name)」不存在")
                continue
            }
            do {
                let values = try url.resourceValues(forKeys: [
                    .isDirectoryKey, .fileSizeKey, .volumeIsReadOnlyKey, .isVolumeKey, .isUserImmutableKey, .isSystemImmutableKey
                ])
                guard values.volumeIsReadOnly != true, values.isVolume != true,
                      values.isUserImmutable != true, values.isSystemImmutable != true,
                      fileManager.isWritableFile(atPath: url.deletingLastPathComponent().path) else {
                    errors.append("「\(name)」无法移动，请检查所在磁盘或目录的权限")
                    continue
                }
                let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                imported.append(FileRelayItem(id: UUID(), originalName: name, sourcePath: url.path, bookmarkData: bookmark,
                                             isDirectory: values.isDirectory == true, byteSize: Int64(values.fileSize ?? 0),
                                             addedAt: Date()))
            } catch {
                errors.append("「\(name)」无法读取：\(error.localizedDescription)")
            }
        }
        return (imported, errors)
    }
}

@MainActor
final class RelayPreview: NSObject, @preconcurrency QLPreviewPanelDataSource {
    static let shared = RelayPreview()
    private var url: URL?
    @discardableResult
    func show(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        self.url = url
        guard let panel = QLPreviewPanel.shared() else { return false }
        panel.dataSource = self
        panel.reloadData()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        return true
    }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { url as NSURL? }
}

struct RelayDragHandle: NSViewRepresentable {
    let model: FileRelayModel
    let items: [FileRelayItem]
    let label: String
    var onContextMenuChanged: ((Bool) -> Void)?

    func makeNSView(context: Context) -> RelayDragView { RelayDragView() }
    func updateNSView(_ view: RelayDragView, context: Context) {
        view.model = model
        view.items = items
        view.onContextMenuChanged = onContextMenuChanged
        view.setAccessibilityLabel(label)
    }
}

final class RelayDragView: NSView, NSDraggingSource {
    static let sourceOperations: NSDragOperation = [.move, .copy]

    weak var model: FileRelayModel?
    var items: [FileRelayItem] = []
    var onContextMenuChanged: ((Bool) -> Void)?
    private var start: NSPoint?
    private var draggedFiles: [RelayDraggedFile] = []

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let model, let first = items.first {
            start = nil
            if let url = model.requireFileURL(for: first) { RelayPreview.shared.show(url) }
            return
        }
        start = event.locationInWindow
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let model, let item = items.first else { return }
        onContextMenuChanged?(true)
        defer { onContextMenuChanged?(false) }

        let menu = NSMenu()
        let previewItem = NSMenuItem(title: "预览", action: #selector(previewFirst), keyEquivalent: "")
        previewItem.target = self
        menu.addItem(previewItem)

        let copyItem = NSMenuItem(title: "复制文件", action: #selector(copyFirst), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let revealItem = NSMenuItem(title: "在访达中显示", action: #selector(revealFirst), keyEquivalent: "")
        revealItem.target = self
        menu.addItem(revealItem)

        menu.addItem(.separator())

        let removeItem = NSMenuItem(title: "移除「\(item.originalName)」", action: #selector(removeFirst), keyEquivalent: "")
        removeItem.target = self
        menu.addItem(removeItem)

        if model.items.count > 1 {
            let clearItem = NSMenuItem(title: "清空全部", action: #selector(clearAllItems), keyEquivalent: "")
            clearItem.target = self
            menu.addItem(clearItem)
        }

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func previewFirst() {
        guard let model, let item = items.first, let url = model.requireFileURL(for: item) else { return }
        RelayPreview.shared.show(url)
    }

    @objc private func copyFirst() {
        guard let model, let item = items.first else { return }
        model.copy(item)
    }

    @objc private func revealFirst() {
        guard let model, let item = items.first else { return }
        model.reveal(item)
    }

    @objc private func removeFirst() {
        guard let model, let item = items.first else { return }
        model.remove(item)
    }

    @objc private func clearAllItems() {
        model?.clearAll()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 3,
              let model, !items.isEmpty else { return }
        self.start = nil
        let existingFiles = items.compactMap { item -> RelayDraggedFile? in
            guard let url = model.requireFileURL(for: item) else { return nil }
            return RelayDraggedFile(item: item, originalURL: url)
        }
        guard !existingFiles.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        let dragging = existingFiles.enumerated().map { index, file -> NSDraggingItem in
            let url = file.originalURL
            let drag = NSDraggingItem(pasteboardWriter: url as NSURL)
            let offset = CGFloat(min(index, 4)) * 4
            drag.setDraggingFrame(NSRect(x: point.x - 20 + offset, y: point.y - 20 - offset, width: 40, height: 40),
                                  contents: model.thumbnails[file.item.id] ?? NSWorkspace.shared.icon(forFile: url.path))
            return drag
        }
        draggedFiles = existingFiles
        model.isDraggingOut = true
        beginDraggingSession(with: dragging, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        Self.sourceOperations
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let files = draggedFiles
        draggedFiles = []
        model?.finishDrag(files, operation: operation)
    }
}

struct FileRelayAppearanceView: View {
    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var model: FileRelayModel
    var onContextMenuChanged: ((Bool) -> Void)?
    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        FileRelayPanelView(model: model, onContextMenuChanged: onContextMenuChanged)
            .environment(\.colorScheme, preferences.appearance.colorScheme ?? systemColorScheme)
    }
}

struct FileRelayPanelView: View {
    @ObservedObject var model: FileRelayModel
    var onContextMenuChanged: ((Bool) -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    private let earRadius: CGFloat = 18
    private let bottomRadius: CGFloat = 22

    var body: some View {
        let theme = ClipFlowTheme(scheme: colorScheme)
        let pocketShape = RelayPocketShape(earRadius: earRadius, bottomRadius: bottomRadius)
        let borderShape = RelayPocketBorderShape(earRadius: earRadius, bottomRadius: bottomRadius)

        ZStack {
            FlowWindowBackground(theme: theme)
            theme.accentWash
                .opacity(model.isDropTargeted ? 1 : 0)
                .flowFeedback(model.isDropTargeted, animation: FlowMotion.press)
                .allowsHitTesting(false)

            if model.items.isEmpty {
                Image(systemName: "tray.and.arrow.down")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(model.isDropTargeted ? theme.accent : theme.muted.opacity(0.75))
                    .accessibilityLabel("拖入文件")
            } else {
                GeometryReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 10) {
                            ForEach(model.items) { item in
                                fileTile(item, theme: theme)
                            }
                        }
                        .frame(minWidth: proxy.size.width, minHeight: proxy.size.height, alignment: .center)
                    }
                }
                .padding(.horizontal, earRadius + 10)
                .padding(.vertical, 10)
            }

            if model.isImporting {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, earRadius + 10)
                    .padding(.bottom, 10)
            }
        }
        .foregroundStyle(theme.foreground)
        .clipShape(pocketShape)
        .overlay(
            borderShape
                .stroke(
                    model.isDropTargeted ? AnyShapeStyle(theme.accent) : AnyShapeStyle(theme.highlight),
                    lineWidth: model.isDropTargeted ? 1.5 : 1
                )
                .allowsHitTesting(false)
        )
        .overlay(alignment: .bottom) {
            if let error = model.errorMessage {
                Text(error)
                    .flowReplacement(error)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .padding(.horizontal, 26)
                    .padding(.bottom, 4)
                    .help(error)
            }
        }
    }

    private func fileTile(_ item: FileRelayItem, theme: ClipFlowTheme) -> some View {
        let thumbnail = model.thumbnails[item.id]
        let icon = thumbnail ?? model.resolvedURL(for: item).map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSImage(systemSymbolName: "doc", accessibilityDescription: nil) ?? NSImage()

        return VStack(spacing: 4) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 46, height: 46)
                .flowReplacement(thumbnail != nil)
                .clipShape(RoundedRectangle(cornerRadius: thumbnail == nil ? 0 : 6, style: .continuous))
            Text(item.originalName)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(theme.foreground)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 66)
        }
        .frame(width: 68, height: 68)
        .contentShape(Rectangle())
        .overlay(
            RelayDragHandle(
                model: model,
                items: [item],
                label: "拖出 \(item.originalName)",
                onContextMenuChanged: onContextMenuChanged
            )
        )
        .onAppear { model.thumbnail(for: item) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.originalName)
        .accessibilityHint("拖出文件或右键查看更多操作")
    }
}

struct RelayPocketShape: Shape {
    var earRadius: CGFloat = 18
    var bottomRadius: CGFloat = 22

    func path(in rect: CGRect) -> Path {
        let ear = min(earRadius, rect.width * 0.16, rect.height * 0.45)
        let r = min(bottomRadius, max(0, (rect.width - ear * 2) / 2), max(0, rect.height - ear))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addCurve(
            to: CGPoint(x: rect.minX + ear, y: rect.minY + ear),
            control1: CGPoint(x: rect.minX + ear * 0.65, y: rect.minY),
            control2: CGPoint(x: rect.minX + ear, y: rect.minY + ear * 0.35)
        )
        path.addLine(to: CGPoint(x: rect.minX + ear, y: rect.maxY - r))
        path.addCurve(
            to: CGPoint(x: rect.minX + ear + r, y: rect.maxY),
            control1: CGPoint(x: rect.minX + ear, y: rect.maxY - r * 0.42),
            control2: CGPoint(x: rect.minX + ear + r * 0.42, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.maxX - ear - r, y: rect.maxY))
        path.addCurve(
            to: CGPoint(x: rect.maxX - ear, y: rect.maxY - r),
            control1: CGPoint(x: rect.maxX - ear - r * 0.42, y: rect.maxY),
            control2: CGPoint(x: rect.maxX - ear, y: rect.maxY - r * 0.42)
        )
        path.addLine(to: CGPoint(x: rect.maxX - ear, y: rect.minY + ear))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control1: CGPoint(x: rect.maxX - ear, y: rect.minY + ear * 0.35),
            control2: CGPoint(x: rect.maxX - ear * 0.65, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }
}

struct RelayPocketBorderShape: Shape {
    var earRadius: CGFloat = 18
    var bottomRadius: CGFloat = 22

    func path(in rect: CGRect) -> Path {
        let inset = rect.insetBy(dx: 0.5, dy: 0)
        let maxY = inset.maxY - 0.5
        let ear = min(earRadius, inset.width * 0.16, inset.height * 0.45)
        let r = min(bottomRadius, max(0, (inset.width - ear * 2) / 2), max(0, maxY - inset.minY - ear))
        var path = Path()
        path.move(to: CGPoint(x: inset.minX, y: inset.minY + 0.5))
        path.addCurve(
            to: CGPoint(x: inset.minX + ear, y: inset.minY + ear),
            control1: CGPoint(x: inset.minX + ear * 0.65, y: inset.minY + 0.5),
            control2: CGPoint(x: inset.minX + ear, y: inset.minY + ear * 0.35)
        )
        path.addLine(to: CGPoint(x: inset.minX + ear, y: maxY - r))
        path.addCurve(
            to: CGPoint(x: inset.minX + ear + r, y: maxY),
            control1: CGPoint(x: inset.minX + ear, y: maxY - r * 0.42),
            control2: CGPoint(x: inset.minX + ear + r * 0.42, y: maxY)
        )
        path.addLine(to: CGPoint(x: inset.maxX - ear - r, y: maxY))
        path.addCurve(
            to: CGPoint(x: inset.maxX - ear, y: maxY - r),
            control1: CGPoint(x: inset.maxX - ear - r * 0.42, y: maxY),
            control2: CGPoint(x: inset.maxX - ear, y: maxY - r * 0.42)
        )
        path.addLine(to: CGPoint(x: inset.maxX - ear, y: inset.minY + ear))
        path.addCurve(
            to: CGPoint(x: inset.maxX, y: inset.minY + 0.5),
            control1: CGPoint(x: inset.maxX - ear, y: inset.minY + ear * 0.35),
            control2: CGPoint(x: inset.maxX - ear * 0.65, y: inset.minY + 0.5)
        )
        return path
    }
}

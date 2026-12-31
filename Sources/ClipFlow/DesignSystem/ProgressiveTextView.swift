import AppKit
import ClipFlowKit
import SwiftUI

/// Keep one scroll view and one selectable document across rapid selections.
/// Append exact source runs so even a selection spanning blocks stays intact.
struct ProgressiveTextView: NSViewRepresentable {
    let recordID: Int64
    let text: String
    let foreground: Color

    func makeNSView(context: Context) -> PreviewScrollView { PreviewScrollView() }

    func updateNSView(_ view: PreviewScrollView, context: Context) {
        view.enqueue(text, id: recordID, color: NSColor(foreground))
    }

    final class PreviewScrollView: NSScrollView {
        private let document = NSTextView(frame: .zero)
        private var recordID: Int64?
        private var source: String?
        private var cursor: TextChunker.Chunks?
        private var scheduled = false
        private var attributes: [NSAttributedString.Key: Any] = [:]

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            drawsBackground = false
            hasVerticalScroller = true
            autohidesScrollers = false
            document.drawsBackground = false
            document.isEditable = false
            document.isSelectable = true
            document.isRichText = false
            document.isVerticallyResizable = true
            document.isHorizontallyResizable = false
            document.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            document.autoresizingMask = [.width]
            document.textContainer?.widthTracksTextView = true
            document.textContainer?.lineFragmentPadding = 0
            document.textContainerInset = .zero
            document.textContainer?.lineBreakMode = .byCharWrapping
            documentView = document
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 8.5
            attributes = [.font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
                          .paragraphStyle: paragraph]
            contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scheduleMore),
                                                   name: NSView.boundsDidChangeNotification, object: contentView)
        }

        required init?(coder: NSCoder) { nil }

        private var pending: (String, Int64, NSColor)?

        // Coalesce changes within the current selection transaction. The first
        // paint stays synchronous, later selections never build stale documents.
        func enqueue(_ text: String, id: Int64, color: NSColor) {
            if recordID == nil {
                display(text, recordID: id, color: color)
                return
            }
            let alreadyScheduled = pending != nil
            pending = (text, id, color)
            guard !alreadyScheduled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let (text, id, color) = self.pending else { return }
                self.pending = nil
                self.display(text, recordID: id, color: color)
            }
        }

        func display(_ text: String, recordID: Int64, color: NSColor) {
            let colorChanged = attributes[.foregroundColor] as? NSColor != color
            attributes[.foregroundColor] = color
            guard self.recordID != recordID || source != text else {
                if colorChanged { document.textColor = color }
                return
            }
            self.recordID = recordID
            source = text
            cursor = TextChunker.Chunks(text, targetLength: 480, maximumLength: 720)
            if document.selectedRange() != NSRange(location: 0, length: 0) {
                document.setSelectedRange(NSRange(location: 0, length: 0))
            }
            if let first = nextRun() { document.textStorage?.setAttributedString(first) }
            if contentView.bounds.minY != 0 { document.scroll(.zero) }
            scheduleMore()
        }

        override func layout() {
            super.layout()
            scheduleMore()
        }

        /// Prefetch a short distance below the viewport. Coalesce layout and
        /// scroll notifications and always read from the latest cursor.
        @objc private func scheduleMore() {
            guard cursor != nil, !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                guard self.cursor != nil, self.window != nil, self.contentSize.width > 0,
                      self.document.bounds.height < self.contentView.bounds.maxY + 100 else { return }
                if let run = self.nextRun() {
                    self.document.textStorage?.append(run)
                    self.scheduleMore()
                }
            }
        }

        private func nextRun() -> NSAttributedString? {
            guard let block = cursor?.next() else { cursor = nil; return nil }
            return NSAttributedString(string: block.text + block.trailingSeparator, attributes: attributes)
        }
    }
}

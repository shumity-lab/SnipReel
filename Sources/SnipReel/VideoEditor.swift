import AppKit
import AVFoundation

/// 動画の編集内容(元の動画の秒で表す)。start〜end の外と cuts の部分を削る
struct VideoEdit: Equatable {
    /// 編集後に最低限残す長さ(秒)
    static let minimumLength: Double = 0.1

    var start: Double
    var end: Double
    /// 削る範囲。重なりのない昇順
    private(set) var cuts: [ClosedRange<Double>] = []

    static func full(_ duration: Double) -> VideoEdit { VideoEdit(start: 0, end: duration) }

    /// 残す部分(昇順)
    var keptRanges: [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        var cursor = start
        for c in cuts where c.upperBound > cursor && c.lowerBound < end {
            if c.lowerBound > cursor { result.append(cursor...c.lowerBound) }
            cursor = max(cursor, c.upperBound)
        }
        if cursor < end { result.append(cursor...end) }
        return result.filter { $0.upperBound - $0.lowerBound >= 1.0 / 600 }
    }

    var keptLength: Double { keptRanges.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }

    /// 動画の時刻は 1/600 秒単位に丸められるので、残す部分の始まりのわずかに手前も残す部分として扱う。
    /// (そうしないと、始まりへシークした結果が丸めで手前になり、また飛ばそうとして先へ進めなくなる)
    static let tolerance: Double = 0.002

    func isRemoved(_ t: Double) -> Bool {
        !keptRanges.contains { $0.lowerBound - Self.tolerance <= t && t < $0.upperBound }
    }

    /// t 以降で最初に再生される位置(t が残す部分の中なら t)。なければ nil
    func nextKept(from t: Double) -> Double? {
        keptRanges.first { $0.upperBound > t }.map { max($0.lowerBound, t) }
    }

    /// range を削る。残りが短くなりすぎる場合は何もせず false
    mutating func cut(_ range: ClosedRange<Double>) -> Bool {
        var new = self
        var all = (cuts + [range]).sorted { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Double>] = []
        for c in all {
            if let last = merged.last, c.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, c.upperBound)
            } else {
                merged.append(c)
            }
        }
        all = merged
        new.cuts = all
        guard new.keptLength >= Self.minimumLength else { return false }
        self = new
        return true
    }

    /// t を含む削除範囲(途中を削った部分)。なければ nil
    func cut(containing t: Double) -> ClosedRange<Double>? {
        cuts.first { $0.contains(t) && t >= start && t <= end }
    }

    /// 途中を削った範囲 range を元に戻す
    mutating func restore(_ range: ClosedRange<Double>) {
        cuts.removeAll { $0 == range }
    }

    /// シーク用の時刻。丸めで t より手前にならないよう切り上げる
    static func cmTime(_ t: Double) -> CMTime {
        CMTime(value: CMTimeValue((max(0, t) * 600).rounded(.up)), timescale: 600)
    }

    /// 書き出し用の時間範囲
    var keptTimeRanges: [CMTimeRange] {
        keptRanges.map {
            CMTimeRange(start: CMTime(seconds: $0.lowerBound, preferredTimescale: 600),
                        end: CMTime(seconds: $0.upperBound, preferredTimescale: 600))
        }
    }

    /// 0:03.2 のような表示
    static func format(_ t: Double) -> String {
        let tenths = Int((max(0, t) * 10).rounded())
        let s = tenths / 10
        return s >= 3600
            ? String(format: "%d:%02d:%02d.%d", s / 3600, s / 60 % 60, s % 60, tenths % 10)
            : String(format: "%d:%02d.%d", s / 60, s % 60, tenths % 10)
    }
}

/// コマ画像を並べたタイムライン。両端の黄色いつまみで開始・終了位置を、ドラッグで削る範囲を選ぶ
final class VideoTimelineView: NSView {
    static let handleWidth: CGFloat = 10

    var duration: Double = 1
    var edit = VideoEdit.full(1) {
        didSet { if edit != oldValue { needsDisplay = true; onEditChanged?() } }
    }
    /// false の間(書き出し中)はマウス操作を受け付けない
    var isEnabled = true
    private(set) var selection: ClosedRange<Double>? { didSet { needsDisplay = true; onSelectionChanged?() } }
    var playhead: Double = 0 { didSet { if playhead != oldValue { needsDisplay = true } } }
    var thumbnails: [CGImage?] = [] { didSet { needsDisplay = true } }
    /// コマ画像 1 枚の幅 / 高さ
    var thumbnailAspect: CGFloat = 16.0 / 9

    /// つまみのドラッグ・選択中に、その位置を表示するため
    var onSeek: ((Double) -> Void)?
    /// つまみを動かし終えた(取り消し用に変更前の内容を渡す)
    var onEditCommitted: ((VideoEdit) -> Void)?
    var onSelectionChanged: (() -> Void)?
    /// 編集内容が変わった(ドラッグ中も呼ばれる)
    var onEditChanged: (() -> Void)?
    /// 右クリックメニューを作る(クリックした位置の時刻を渡す)
    var menuProvider: ((Double) -> NSMenu?)?

    private enum Drag { case none, start, end, select(anchor: Double) }
    private var drag = Drag.none
    private var editBeforeDrag: VideoEdit?
    private var mouseDownX: CGFloat = 0

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// コマ画像を並べる範囲(両端はつまみの分だけ空ける)
    var trackRect: NSRect { bounds.insetBy(dx: Self.handleWidth, dy: 0) }

    /// トラックの幅に並べるコマ画像の数
    var thumbnailCount: Int {
        let w = trackRect.height * thumbnailAspect
        return w > 0 ? max(1, Int(ceil(trackRect.width / w))) : 1
    }

    /// i 枚目のコマ画像に使う時刻
    func thumbnailTime(_ i: Int) -> Double {
        let w = trackRect.height * thumbnailAspect
        return min(duration, Double((CGFloat(i) + 0.5) * w / max(1, trackRect.width)) * duration)
    }

    private func x(_ t: Double) -> CGFloat {
        trackRect.minX + CGFloat(t / max(duration, 0.001)) * trackRect.width
    }

    private func time(_ x: CGFloat) -> Double {
        min(duration, max(0, Double((x - trackRect.minX) / max(1, trackRect.width)) * duration))
    }

    func clearSelection() { selection = nil }

    override func draw(_ dirtyRect: NSRect) {
        let track = trackRect
        let radius: CGFloat = 4
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).addClip()
        NSColor.black.setFill()
        track.fill()
        if let ctx = NSGraphicsContext.current?.cgContext {
            let w = track.height * thumbnailAspect
            for (i, image) in thumbnails.enumerated() {
                guard let image else { continue }
                ctx.draw(image, in: CGRect(x: track.minX + CGFloat(i) * w, y: track.minY, width: w, height: track.height))
            }
        }
        // 削る部分を暗くする
        NSColor.black.withAlphaComponent(0.7).setFill()
        var prev = 0.0
        for r in edit.keptRanges + [duration...duration] {
            if r.lowerBound > prev {
                NSRect(x: x(prev), y: track.minY, width: x(r.lowerBound) - x(prev), height: track.height).fill()
            }
            prev = r.upperBound
        }
        // 選択範囲
        if let s = selection {
            let rect = NSRect(x: x(s.lowerBound), y: track.minY, width: x(s.upperBound) - x(s.lowerBound),
                              height: track.height)
            NSColor.controlAccentColor.withAlphaComponent(0.35).setFill()
            rect.fill()
            NSColor.controlAccentColor.setStroke()
            let p = NSBezierPath(rect: rect.insetBy(dx: 1, dy: 1))
            p.lineWidth = 2
            p.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()

        // 残す範囲の枠と両端のつまみ
        let xs = x(edit.start), xe = x(edit.end)
        NSColor.systemYellow.setStroke()
        let frame = NSBezierPath(rect: NSRect(x: xs, y: track.minY + 1, width: xe - xs, height: track.height - 2))
        frame.lineWidth = 2
        frame.stroke()
        NSColor.systemYellow.setFill()
        for hx in [xs - Self.handleWidth, xe] {
            let handle = NSRect(x: hx, y: track.minY, width: Self.handleWidth, height: track.height)
            NSBezierPath(roundedRect: handle, xRadius: 3, yRadius: 3).fill()
            NSColor.black.withAlphaComponent(0.6).setFill()
            NSRect(x: handle.midX - 1, y: handle.midY - 6, width: 2, height: 12).fill()
            NSColor.systemYellow.setFill()
        }

        // 再生位置
        let px = x(playhead)
        NSColor.white.setFill()
        NSRect(x: px - 1, y: bounds.minY, width: 2, height: bounds.height).fill()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard isEnabled else { return nil }
        return menuProvider?(time(convert(event.locationInWindow, from: nil).x))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard isEnabled else { drag = .none; return }
        if event.modifierFlags.contains(.control), let menu = menu(for: event) { // Control + クリック
            drag = .none
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        mouseDownX = p.x
        let xs = x(edit.start), xe = x(edit.end)
        let onStart = p.x >= xs - Self.handleWidth - 2 && p.x <= xs + 2
        let onEnd = p.x >= xe - 2 && p.x <= xe + Self.handleWidth + 2
        if onStart && (!onEnd || abs(p.x - (xs - Self.handleWidth / 2)) <= abs(p.x - (xe + Self.handleWidth / 2))) {
            drag = .start
        } else if onEnd {
            drag = .end
        } else {
            let t = min(edit.end, max(edit.start, time(p.x)))
            drag = .select(anchor: t)
            selection = nil
            onSeek?(t)
            return
        }
        editBeforeDrag = edit
        selection = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        let p = convert(event.locationInWindow, from: nil)
        let t = time(p.x)
        var new = edit
        switch drag {
        case .start:
            new.start = min(t, edit.end - VideoEdit.minimumLength)
            guard new.keptLength >= VideoEdit.minimumLength else { return }
            edit = new
            onSeek?(new.start)
        case .end:
            new.end = max(t, edit.start + VideoEdit.minimumLength)
            guard new.keptLength >= VideoEdit.minimumLength else { return }
            edit = new
            onSeek?(new.end)
        case let .select(anchor):
            let c = min(edit.end, max(edit.start, t))
            selection = abs(p.x - mouseDownX) < 3 ? nil : min(anchor, c)...max(anchor, c)
            onSeek?(c)
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let before = editBeforeDrag, before != edit { onEditCommitted?(before) }
        editBeforeDrag = nil
        drag = .none
    }
}

/// 動画ウインドウの下に出す編集パネル(タイムライン・再生・削除・取り消し・キャンセル・完了)
final class VideoEditPanel: NSVisualEffectView {
    static let height: CGFloat = 88

    var onSeek: ((Double) -> Void)?
    var onTogglePlay: (() -> Void)?
    var onCancel: (() -> Void)?
    var onDone: ((VideoEdit) -> Void)?
    var onEditChanged: (() -> Void)?

    let timeline = VideoTimelineView()
    private var undoStack: [VideoEdit] = []
    private var redoStack: [VideoEdit] = []
    private let timeLabel = NSTextField(labelWithString: "")
    private let lengthLabel = NSTextField(labelWithString: "")
    private var playButton: NSButton!
    private var deleteButton: NSButton!
    private var undoButton: NSButton!
    private var cancelButton: NSButton!
    private var doneButton: NSButton!
    private let spinner = NSProgressIndicator()
    private var thumbnailTask: Task<Void, Never>?
    private(set) var isBusy = false

    var edit: VideoEdit { timeline.edit }

    /// 取り消し・やり直しの履歴。前回「完了」した時のものを引き継げるよう外に出す
    var history: (undo: [VideoEdit], redo: [VideoEdit]) { (undoStack, redoStack) }

    init(duration: Double, edit: VideoEdit, history: (undo: [VideoEdit], redo: [VideoEdit])) {
        undoStack = history.undo
        redoStack = history.redo
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: Self.height))
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .vibrantDark)
        timeline.duration = duration
        timeline.edit = edit
        buildUI()
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { thumbnailTask?.cancel() }

    private func icon(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(),
                         target: self, action: action)
        b.isBordered = false
        b.contentTintColor = .white
        b.toolTip = tip
        b.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        b.widthAnchor.constraint(equalToConstant: 24).isActive = true
        return b
    }

    private func buildUI() {
        timeline.toolTip = L("Drag the yellow handles to change the start and end. Drag across the video to select a part, then press Delete to remove it.")
        timeline.onSeek = { [weak self] t in self?.onSeek?(t) }
        timeline.onEditCommitted = { [weak self] before in self?.pushUndo(before) }
        timeline.onSelectionChanged = { [weak self] in self?.update() }
        timeline.onEditChanged = { [weak self] in self?.update(); self?.onEditChanged?() }
        timeline.menuProvider = { [weak self] t in self?.contextMenu(at: t) }

        playButton = icon("play.fill", L("Play / Pause (Space)"), #selector(playTapped))
        deleteButton = icon("trash", L("Delete selection (⌫)"), #selector(deleteTapped))
        undoButton = icon("arrow.uturn.backward", L("Undo (⌘Z)"), #selector(undoTapped))
        for l in [timeLabel, lengthLabel] {
            l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            l.lineBreakMode = .byClipping
        }
        timeLabel.textColor = .white
        lengthLabel.textColor = .secondaryLabelColor
        timeLabel.toolTip = L("Current position in the original video")
        lengthLabel.toolTip = L("Length after editing")

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        cancelButton = NSButton(title: L("Cancel"), target: self, action: #selector(cancelTapped))
        doneButton = NSButton(title: L("Done"), target: self, action: #selector(doneTapped))
        for b in [cancelButton!, doneButton!] {
            b.controlSize = .small
            b.bezelStyle = .rounded
        }
        doneButton.toolTip = L("Apply the edit (Return)")
        cancelButton.toolTip = L("Discard changes (Esc)")

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [playButton, timeLabel, lengthLabel, deleteButton, undoButton, spacer,
                                      spinner, cancelButton, doneButton])
        row.orientation = .horizontal
        row.spacing = 6
        row.setCustomSpacing(12, after: lengthLabel)

        for v in [timeline, row] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            timeline.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            timeline.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            timeline.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            timeline.heightAnchor.constraint(equalToConstant: 44),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            row.heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    /// コマ画像を作ってタイムラインに並べる(レイアウトが済んでから呼ぶ)
    func loadThumbnails(from url: URL) {
        thumbnailTask?.cancel()
        layoutSubtreeIfNeeded()
        let timeline = timeline
        thumbnailTask = Task { [weak timeline] in
            let asset = AVURLAsset(url: url)
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize), size.height > 0 {
                timeline?.thumbnailAspect = size.width / size.height
            }
            guard let timeline else { return }
            let count = timeline.thumbnailCount
            let times = (0..<count).map { timeline.thumbnailTime($0) }
            timeline.thumbnails = Array(repeating: nil, count: count)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            let scale = timeline.window?.backingScaleFactor ?? 2
            let h = timeline.trackRect.height * scale
            generator.maximumSize = CGSize(width: h * timeline.thumbnailAspect, height: h)
            for (i, t) in times.enumerated() {
                if Task.isCancelled { return }
                let image = try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
                if Task.isCancelled || i >= timeline.thumbnails.count { return }
                timeline.thumbnails[i] = image
            }
        }
    }

    func setPlayhead(_ t: Double, playing: Bool) {
        timeline.playhead = t
        timeLabel.stringValue = VideoEdit.format(t)
        playButton.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill",
                                   accessibilityDescription: L("Play / Pause (Space)"))
    }

    func setBusy(_ busy: Bool) {
        isBusy = busy
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        update()
    }

    private func update() {
        lengthLabel.stringValue = "→ " + VideoEdit.format(edit.keptLength)
        deleteButton.isEnabled = !isBusy && timeline.selection != nil
        undoButton.isEnabled = !isBusy && !undoStack.isEmpty
        for b in [playButton!, cancelButton!, doneButton!] { b.isEnabled = !isBusy }
        timeline.isEnabled = !isBusy
        timeline.alphaValue = isBusy ? 0.5 : 1
    }

    private func pushUndo(_ before: VideoEdit) {
        undoStack.append(before)
        redoStack.removeAll()
        update()
    }

    // MARK: 操作

    func deleteSelection() {
        guard !isBusy, let s = timeline.selection else { NSSound.beep(); return }
        let before = edit
        var new = edit
        guard new.cut(s) else { NSSound.beep(); return }
        timeline.clearSelection()
        guard new != before else { return } // すでに削ってある範囲だった
        timeline.edit = new
        pushUndo(before)
        onSeek?(new.nextKept(from: s.lowerBound) ?? new.start)
    }

    /// タイムラインの右クリックメニュー
    private func contextMenu(at t: Double) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let delete = NSMenuItem(title: L("Delete Selection"), action: #selector(deleteTapped), keyEquivalent: "")
        delete.target = self
        delete.isEnabled = timeline.selection != nil
        menu.addItem(delete)
        if timeline.selection == nil {
            let hint = NSMenuItem(title: L("Drag across the timeline to select a part to delete"), action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }
        if let cut = edit.cut(containing: t) {
            let restore = NSMenuItem(title: L("Restore This Part"), action: #selector(restoreTapped(_:)), keyEquivalent: "")
            restore.target = self
            restore.representedObject = [cut.lowerBound, cut.upperBound]
            menu.addItem(restore)
        }
        menu.addItem(.separator())
        let reset = NSMenuItem(title: L("Restore All"), action: #selector(resetTapped), keyEquivalent: "")
        reset.target = self
        reset.isEnabled = edit != .full(timeline.duration)
        menu.addItem(reset)
        return menu
    }

    private func change(to new: VideoEdit) {
        guard !isBusy, new != edit else { return }
        let before = edit
        timeline.edit = new
        timeline.clearSelection()
        pushUndo(before)
    }

    @objc private func restoreTapped(_ sender: NSMenuItem) {
        guard let b = sender.representedObject as? [Double], b.count == 2 else { return }
        var new = edit
        new.restore(b[0]...b[1])
        change(to: new)
    }

    @objc private func resetTapped() { change(to: .full(timeline.duration)) }

    func undo() {
        guard !isBusy, let last = undoStack.popLast() else { NSSound.beep(); return }
        redoStack.append(edit)
        timeline.edit = last
        timeline.clearSelection()
        update()
    }

    func redo() {
        guard !isBusy, let next = redoStack.popLast() else { NSSound.beep(); return }
        undoStack.append(edit)
        timeline.edit = next
        timeline.clearSelection()
        update()
    }

    /// 編集中のキー操作。処理したら true
    func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
        guard mods.isEmpty else { return false }
        switch event.keyCode {
        case 49: if !isBusy { onTogglePlay?() }; return true    // Space
        case 51, 117: deleteSelection(); return true            // Delete / Forward Delete
        case 36, 76: doneTapped(); return true                  // Return / Enter
        case 53: cancelTapped(); return true                    // Esc
        default: return false
        }
    }

    @objc private func playTapped() { onTogglePlay?() }
    @objc private func deleteTapped() { deleteSelection() }
    @objc private func undoTapped() { undo() }
    @objc private func cancelTapped() { cancel() }

    /// 編集をやめる(書き出し中は何もしない)
    func cancel() { if !isBusy { onCancel?() } }
    @objc private func doneTapped() { if !isBusy { onDone?(edit) } }

    // パネルの余白をドラッグしてもウインドウを動かせるようにはしない(タイムラインの操作と紛らわしいため)
    override func mouseDown(with event: NSEvent) {}
}

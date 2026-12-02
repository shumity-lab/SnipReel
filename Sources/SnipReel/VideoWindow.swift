import AppKit
import AVKit
import UniformTypeIdentifiers

/// 録画した動画を最前面で表示するウインドウ(上部に情報帯)
final class VideoWindow: NSWindow {
    var onClose: ((VideoWindow) -> Void)?
    /// コピー・保存の対象(編集後はその書き出し結果)
    private(set) var fileURL: URL
    /// 録画したままの動画。編集はいつもこれを元に書き出す
    private let originalURL: URL
    private let playerView = AVPlayerView()
    private let bar = VideoBarView()
    private var isSaved = false
    private var forceClose = false

    private var duration: Double = 0
    /// fileURL に反映済みの編集(未編集なら nil)
    private var appliedEdit: VideoEdit?
    private var editor: VideoEditPanel?
    /// appliedEdit に至るまでの取り消し履歴(もう一度編集した時に、前に削った部分も取り消せるように)
    private var appliedHistory: (undo: [VideoEdit], redo: [VideoEdit]) = ([], [])
    /// 編集を始める前と、編集用に広げた直後のウインドウの位置と大きさ(終わったら戻すため)
    private var framesForEditing: (before: NSRect, editing: NSRect)?
    private var timeObserver: Any?
    private var boundaryObserver: Any?
    /// 削る部分を飛ばすためのシーク先(完了するまでは同じシークを出し直さない)
    private var skipTarget: Double?
    /// 編集中に動画の上に重ねる透明なビュー(クリックで動画にフォーカスが移らないように)
    private let editShield = EditShieldView()

    /// - Parameter region: 録画した範囲(グローバル座標)。その位置に重ねて表示する
    init(fileURL: URL, region: NSRect) {
        self.fileURL = fileURL
        originalURL = fileURL
        super.init(contentRect: region, styleMask: [.borderless], backing: .buffered, defer: false)
        TitlebarStyle.apply(to: self)
        level = CaptureWindow.captureLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        playerView.player = AVPlayer(url: fileURL)
        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = false
        playerView.wantsLayer = true
        playerView.layer?.backgroundColor = NSColor.black.cgColor

        bar.onCopy = { [weak self] in self?.copyFile() }
        bar.onSave = { [weak self] in self?.saveFile() }
        bar.onEdit = { [weak self] in self?.beginEditing() }

        let container = NSView()
        container.addSubview(playerView)
        container.addSubview(bar)
        contentView = container
        initialFirstResponder = playerView

        // 大きすぎる場合は画面の 70% に収める
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(region) }) ?? NSScreen.main!
        let v = screen.visibleFrame
        var size = region.size
        let fit = min(1, v.width * 0.7 / size.width, (v.height * 0.7 - VideoBarView.height) / size.height)
        size = NSSize(width: (size.width * fit).rounded(), height: (size.height * fit).rounded())
        let width = max(size.width, bar.minimumWidth)
        var frame = NSRect(x: region.minX, y: region.minY, width: width, height: size.height + VideoBarView.height)
        if fit < 1 {
            frame.origin = NSPoint(x: v.midX - frame.width / 2, y: v.midY - frame.height / 2)
        } else if frame.maxY > v.maxY {
            frame.origin.y -= frame.maxY - v.maxY
        }
        setFrame(frame, display: false)
        layoutContent()

        Task { await loadInfo() }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 上に情報帯、編集中は下に編集パネル、残りに動画
    private func layoutContent() {
        let size = frame.size
        let editorHeight = editor == nil ? 0 : VideoEditPanel.height
        bar.frame = NSRect(x: 0, y: size.height - VideoBarView.height, width: size.width, height: VideoBarView.height)
        editor?.frame = NSRect(x: 0, y: 0, width: size.width, height: editorHeight)
        playerView.frame = NSRect(x: 0, y: editorHeight, width: size.width,
                                  height: size.height - VideoBarView.height - editorHeight)
        editShield.frame = playerView.frame
    }

    private func loadInfo() async {
        let url = fileURL
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        if url == originalURL { self.duration = duration }
        var pixel = CGSize.zero
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            pixel = (try? await track.load(.naturalSize)) ?? .zero
        }
        guard url == fileURL else { return } // 読み込み中に編集で差し替わった
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        bar.setInfo(duration: duration, width: Int(pixel.width), height: Int(pixel.height), bytes: bytes)
    }

    // MARK: 編集

    private var isEditing: Bool { editor != nil }

    func beginEditing() {
        guard editor == nil, duration > 0, let player = playerView.player else { NSSound.beep(); return }
        player.pause()
        let panel = VideoEditPanel(duration: duration, edit: appliedEdit ?? .full(duration), history: appliedHistory)
        panel.onSeek = { [weak self] t in self?.seek(t) }
        panel.onTogglePlay = { [weak self] in self?.togglePlay() }
        panel.onCancel = { [weak self] in self?.endEditing() }
        panel.onDone = { [weak self] edit in self?.applyEdit(edit) }
        panel.onEditChanged = { [weak self] in self?.updateBoundaryObserver() }
        editor = panel
        contentView?.addSubview(panel)
        editShield.onClick = { [weak self] in self?.togglePlay() }
        contentView?.addSubview(editShield, positioned: .above, relativeTo: playerView)

        // 編集中は元の動画を再生し、削る部分は飛ばす
        playerView.controlsStyle = .none
        player.replaceCurrentItem(with: AVPlayerItem(url: originalURL))
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
                                                      queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.playerTimeChanged(time.seconds) }
        }
        updateBoundaryObserver()

        // 下に編集パネルの分だけ広げる(幅が狭いとタイムラインが使いにくいので最低 440)
        let before = frame
        var f = frame
        f.size.width = max(f.width, 440)
        f.size.height += VideoEditPanel.height
        f.origin.y -= VideoEditPanel.height
        if let v = (screen ?? NSScreen.main)?.visibleFrame {
            if f.minY < v.minY { f.origin.y = v.minY }
            if f.maxX > v.maxX { f.origin.x = max(v.minX, v.maxX - f.width) }
        }
        setFrame(f, display: true)
        framesForEditing = (before, frame)
        layoutContent()
        bar.setEditing(true)
        panel.loadThumbnails(from: originalURL)
        let start = panel.edit.nextKept(from: 0) ?? 0
        seek(start)
        panel.setPlayhead(start, playing: false)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(panel.timeline)
    }

    /// 編集をやめて、fileURL の再生に戻す
    private func endEditing() {
        guard let panel = editor else { return }
        removePlayerObservers()
        playerView.player?.pause()
        playerView.player?.replaceCurrentItem(with: AVPlayerItem(url: fileURL))
        playerView.controlsStyle = .inline
        panel.removeFromSuperview()
        editShield.removeFromSuperview()
        editor = nil

        if let (before, editing) = framesForEditing {
            // 元の大きさに戻す。編集中にウインドウを動かしていたら、その分だけずらす
            setFrame(before.offsetBy(dx: frame.minX - editing.minX, dy: frame.minY - editing.minY), display: true)
        }
        framesForEditing = nil
        layoutContent()
        bar.setEditing(false)
        makeFirstResponder(playerView)
    }

    private func applyEdit(_ edit: VideoEdit) {
        guard let panel = editor else { return }
        if edit == (appliedEdit ?? .full(duration)) { // 変更なし
            endEditing()
            return
        }
        if edit == .full(duration) { // すべて元に戻した
            fileURL = originalURL
            appliedEdit = nil
            appliedHistory = panel.history
            isSaved = false
            endEditing()
            Task { await loadInfo() }
            return
        }
        playerView.player?.pause()
        panel.setBusy(true)
        bar.flash(L("Exporting…"), sticky: true)
        let source = originalURL
        Task {
            do {
                // コピーしたファイルを貼り付けた時の名前が変わらないよう、ファイル名は元と同じにする
                let out = try RecordingFiles.newWorkDirectory().appendingPathComponent(source.lastPathComponent)
                try await RecordingComposer.trim(source, keeping: edit.keptTimeRanges, output: out)
                fileURL = out
                appliedEdit = edit
                appliedHistory = panel.history
                isSaved = false
                panel.setBusy(false)
                endEditing()
                bar.flash(L("Edited"))
                await loadInfo()
            } catch {
                panel.setBusy(false)
                bar.flash(nil)
                let alert = NSAlert(error: error)
                ModalPresenter.run({ alert.runModal() })
            }
        }
    }

    private func seek(_ t: Double) {
        skipTarget = nil
        playerView.player?.seek(to: VideoEdit.cmTime(t),
                                toleranceBefore: .zero, toleranceAfter: .zero)
        editor?.setPlayhead(t, playing: playerView.player?.rate != 0)
    }

    /// 再生中に削る部分を飛ばして t へ移る。
    /// 時刻の通知はシークが終わるまで古い位置を返すので、その間に同じシークを出し直すと、
    /// 前のシークが取り消され続けて再生が止まってしまう。完了するまでは出し直さない
    private func skip(to t: Double) {
        guard let player = playerView.player, skipTarget != t else { return }
        skipTarget = t
        player.seek(to: VideoEdit.cmTime(t), toleranceBefore: .zero,
                    toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if self?.skipTarget == t { self?.skipTarget = nil }
                }
            }
        }
        editor?.setPlayhead(t, playing: player.rate != 0)
    }

    private func togglePlay() {
        guard let player = playerView.player, let panel = editor, !panel.isBusy else { return }
        if player.rate != 0 {
            player.pause()
        } else {
            let t = skipTarget ?? player.currentTime().seconds
            let kept = panel.edit.keptRanges
            // 最後まで来ていたら最初から、削る部分にいたら次に残る位置から再生する
            if t >= (kept.last?.upperBound ?? 0) - 0.05 {
                skip(to: kept.first?.lowerBound ?? 0)
            } else if let next = panel.edit.nextKept(from: t), next != t {
                skip(to: next)
            }
            player.play()
        }
        panel.setPlayhead(skipTarget ?? player.currentTime().seconds, playing: player.rate != 0)
    }

    /// 残す部分の終わりに来たら、すぐに次へ飛ぶ(定期的な時刻の通知だけだと、削った部分が一瞬映るため)
    private func updateBoundaryObserver() {
        guard let player = playerView.player else { return }
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        guard let edit = editor?.edit else { return }
        let times = edit.keptRanges.map { NSValue(time: CMTime(seconds: $0.upperBound, preferredTimescale: 600)) }
        guard !times.isEmpty else { return }
        boundaryObserver = player.addBoundaryTimeObserver(forTimes: times, queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let player = self.playerView.player else { return }
                // 通知は境界のわずかに手前で来ることがあるので、少し先の時刻として扱う
                self.playerTimeChanged(player.currentTime().seconds + 0.02)
            }
        }
    }

    private func removePlayerObservers() {
        if let timeObserver { playerView.player?.removeTimeObserver(timeObserver) }
        if let boundaryObserver { playerView.player?.removeTimeObserver(boundaryObserver) }
        timeObserver = nil
        boundaryObserver = nil
    }

    private func playerTimeChanged(_ t: Double) {
        guard let player = playerView.player, let panel = editor, t.isFinite else { return }
        if let target = skipTarget {
            // 飛ばしている途中(時刻はまだ古い位置のことがある)
            panel.setPlayhead(target, playing: player.rate != 0)
            return
        }
        if player.rate != 0, panel.edit.isRemoved(t) {
            if let next = panel.edit.nextKept(from: t) {
                skip(to: next)
                return
            }
            player.pause() // 最後まで再生した
        }
        panel.setPlayhead(t, playing: player.rate != 0)
    }

    // MARK: 操作

    func copyFile() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([fileURL as NSURL])
        bar.flash(L("Copied"))
    }

    func saveFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        panel.nameFieldStringValue = "SnipReel \(f.string(from: Date())).mp4"
        NSApp.activate(ignoringOtherApps: true)
        defer { makeKeyAndOrderFront(nil) }
        guard ModalPresenter.run({ panel.runModal() }) == .OK, let url = panel.url else { return }
        do {
            let fm = FileManager.default
            if url.standardizedFileURL.resolvingSymlinksInPath()
                == fileURL.standardizedFileURL.resolvingSymlinksInPath() {
                // 一時ファイル自身が選ばれた: 何もしなくてよい
            } else if fm.fileExists(atPath: url.path) {
                // 上書きは保存ダイアログで確認済み。
                // 先に一時ファイルへコピーしてから差し替え、失敗しても既存のファイルは残す
                let tmpDir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: url, create: true)
                defer { try? fm.removeItem(at: tmpDir) }
                let tmp = tmpDir.appendingPathComponent(url.lastPathComponent)
                try fm.copyItem(at: fileURL, to: tmp)
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.copyItem(at: fileURL, to: url)
            }
            isSaved = true
            bar.flash(L("Saved"))
        } catch {
            let alert = NSAlert(error: error)
            ModalPresenter.run({ alert.runModal() })
        }
    }

    /// 未保存なら確認してから閉じる
    override func close() {
        if editor?.isBusy == true { NSSound.beep(); return } // 書き出し中は閉じない
        if !isSaved && !forceClose && isVisible {
            playerView.player?.pause()
            let alert = NSAlert()
            alert.messageText = L("This recording hasn't been saved.")
            alert.informativeText = L("Close it anyway?")
            alert.addButton(withTitle: L("Close"))
            alert.addButton(withTitle: L("Cancel"))
            alert.buttons.first?.hasDestructiveAction = true
            NSApp.activate(ignoringOtherApps: true)
            guard ModalPresenter.run({ alert.runModal() }) == .alertFirstButtonReturn else { return }
        }
        removePlayerObservers()
        playerView.player?.pause()
        playerView.player = nil
        super.close()
        onClose?(self)
        onClose = nil
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(Shortcut.relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if let editor {
            switch (flags, key) {
            case ([.command], "z"): editor.undo(); return true
            case ([.command, .shift], "z"): editor.redo(); return true
            case ([.command], "w"): close(); return true
            case ([.command], "s"), ([.command], "c"), ([.command], "t"):
                NSSound.beep() // 編集中はコピー・保存はできない(編集を完了してから)
                return true
            default: return super.performKeyEquivalent(with: event)
            }
        }
        guard flags == [.command] else { return super.performKeyEquivalent(with: event) }
        switch key {
        case "t": beginEditing(); return true
        case "s": saveFile(); return true
        case "c": copyFile(); return true
        case "w": close(); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if let editor { editor.cancel() } else { close() }
    }

    override func keyDown(with event: NSEvent) {
        if let editor {
            if !editor.handleKey(event) { super.keyDown(with: event) }
        } else if event.keyCode == 53 {
            close()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// 編集中に動画の上に重ねる透明なビュー。
/// AVPlayerView にキー操作のフォーカスが移ると、Space などが編集用の処理を通らなくなるため、クリックをここで受ける
final class EditShieldView: NSView {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 動画ウインドウの上部の帯(長さ・解像度・ファイルサイズ・編集・コピー・保存)。
/// ウインドウのタイトルバーの位置に重ね、左端には標準の閉じるボタンなどが出る
final class VideoBarView: NSVisualEffectView {
    static var height: CGFloat { TitlebarStyle.height }

    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onEdit: (() -> Void)?

    private var editButton: NSButton!
    private var copyButton: NSButton!
    private var saveButton: NSButton!
    private let infoLabel = TitlebarStyle.infoLabel(primary: true)
    private let fileLabel = TitlebarStyle.infoLabel(primary: false)
    private let stack = NSStackView()
    private var fileText = ""
    private var flashItem: DispatchWorkItem?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: VideoBarView.height))
        TitlebarStyle.styleBackground(self)

        func icon(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
            TitlebarButton(symbol: symbol, tip: tip, target: self, action: action)
        }
        infoLabel.widthAnchor.constraint(equalToConstant: 160).isActive = true
        fileLabel.widthAnchor.constraint(equalToConstant: 82).isActive = true
        infoLabel.stringValue = "--:--"
        fileLabel.stringValue = L("Calculating…")

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let edit = icon("scissors", L("Trim / Edit (⌘T)"), #selector(editTapped))
        let copy = icon("doc.on.doc", L("Copy file (⌘C)"), #selector(copyTapped))
        let save = icon("square.and.arrow.down", L("Save (⌘S)"), #selector(saveTapped))
        editButton = edit
        copyButton = copy
        saveButton = save

        for v in [infoLabel, fileLabel, spacer, edit, copy, save] { stack.addArrangedSubview(v) }
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.setCustomSpacing(8, after: infoLabel)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: TitlebarStyle.leadingInset, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    var minimumWidth: CGFloat {
        layoutSubtreeIfNeeded()
        return ceil(stack.fittingSize.width)
    }

    func setInfo(duration: TimeInterval, width: Int, height: Int, bytes: Int) {
        infoLabel.stringValue = "\(RecordingController.format(duration))  ·  \(width) × \(height)"
        fileText = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        if flashItem == nil { fileLabel.stringValue = fileText }
    }

    /// 編集中はコピー・保存・編集のボタンを押せなくする
    func setEditing(_ editing: Bool) {
        for b in [editButton, copyButton, saveButton] { b?.isEnabled = !editing }
    }

    /// - Parameters:
    ///   - message: nil ならファイルサイズの表示に戻す
    ///   - sticky: true なら自動では消さない
    func flash(_ message: String?, sticky: Bool = false) {
        flashItem?.cancel()
        flashItem = nil
        guard let message else {
            fileLabel.textColor = .secondaryLabelColor
            fileLabel.stringValue = fileText
            return
        }
        fileLabel.stringValue = message
        fileLabel.textColor = .systemGreen
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.flashItem = nil
            self.fileLabel.textColor = .secondaryLabelColor
            self.fileLabel.stringValue = self.fileText
        }
        flashItem = item
        if !sticky { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item) }
    }

    @objc private func copyTapped() { onCopy?() }
    @objc private func saveTapped() { onSave?() }
    @objc private func editTapped() { onEdit?() }

    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

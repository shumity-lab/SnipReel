import AppKit

/// キャプチャ・動画ウインドウ共通の、Mac 標準のタイトルバー風の見た目
enum TitlebarStyle {
    private static let metrics: (height: CGFloat, buttonsMaxX: CGFloat) = MainActor.assumeIsolated {
        // 実際のタイトルバーの高さと、閉じる・しまう・拡大ボタンの右端を測る(macOS のバージョンで変わるため)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                         styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                         backing: .buffered, defer: true)
        let height = max(28, w.frame.height - w.contentLayoutRect.height)
        let maxX = w.standardWindowButton(.zoomButton)?.frame.maxX ?? 60
        return (height, maxX)
    }

    /// 帯の高さ(= タイトルバーの高さ)
    static var height: CGFloat { metrics.height }
    /// 帯の左端の余白(閉じる・しまう・拡大ボタンの分)
    static var leadingInset: CGFloat { metrics.buttonsMaxX + 14 }

    /// ウインドウを、標準のボタン付きで透明なタイトルバーにする(帯は中身の一番上に自分で置く)
    @MainActor
    static func apply(to window: NSWindow) {
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "SnipReel"
        // メニューバー常駐アプリなので、しまう(Dock へ)・拡大は使わない
        window.standardWindowButton(.miniaturizeButton)?.isEnabled = false
        window.standardWindowButton(.zoomButton)?.isEnabled = false
    }

    /// 帯の背景(ライト/ダークに合わせたタイトルバーの素材と、下端の区切り線)
    @MainActor
    static func styleBackground(_ view: NSVisualEffectView) {
        view.material = .titlebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// 情報の文字(長さ・サイズなど)
    @MainActor
    static func infoLabel(primary: Bool) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = .monospacedDigitSystemFont(ofSize: 12, weight: primary ? .semibold : .regular)
        l.textColor = primary ? .labelColor : .secondaryLabelColor
        l.lineBreakMode = .byClipping
        return l
    }
}

/// ツールバー風のアイコンボタン。マウスを乗せると角丸の背景が出る
final class TitlebarButton: NSButton {
    private var hovering = false {
        didSet {
            contentTintColor = hovering ? .labelColor : .secondaryLabelColor
            needsDisplay = true
        }
    }

    init(symbol: String, tip: String, target: AnyObject?, action: Selector) {
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 22))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        symbolConfiguration = .init(pointSize: 13, weight: .regular)
        imagePosition = .imageOnly
        isBordered = false
        contentTintColor = .secondaryLabelColor
        toolTip = tip
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override var isEnabled: Bool {
        didSet { if !isEnabled { hovering = false }; needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || isHighlighted) {
            (isHighlighted ? NSColor.tertiaryLabelColor : NSColor.quaternaryLabelColor).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

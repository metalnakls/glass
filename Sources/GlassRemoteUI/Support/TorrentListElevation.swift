import AppKit
import SwiftUI

/// Shared accessibility setting for SwiftUI and native animations.
public enum ReduceMotion {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    nonisolated(unsafe) private static var token: (any NSObjectProtocol)?

    public static var enabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    /// Re-read the setting. Called when the accessibility display options change.
    public static func refresh() {
        let value = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lock.lock()
        cached = value
        lock.unlock()
    }

    /// Observe `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification`.
    public static func startObserving() {
        let center = NSWorkspace.shared.notificationCenter
        lock.lock()
        if let token { center.removeObserver(token) }
        token = center.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                   object: nil, queue: .main) { _ in refresh() }
        lock.unlock()
        refresh()
    }
}

struct TorrentShadowSettings: Equatable {
    var topStrength = 0.12
    var topSoftness = 8.0
    var topLift = 4.0
    var bottomStrength = 0.22
    var bottomSoftness = 12.0
    var bottomLift = 7.0
    var easeIn = 0.25
    var easeOut = 0.30
    var hdrWhite = 0.0
    var hdrSoftness = 0.0
    var hdrSpread = 0.0
    var isDark = false
    var highlightColorLight = "FFFFFF"
    var highlightColorDark = "1F1F1F"
    var increasedContrast = false
    var highlightWidth = 0.0
}

struct TorrentCardGeometry: Equatable {
    static let verticalInset: CGFloat = 3

    var leading: CGFloat
    var trailing: CGFloat
}

/// The List owns selection. Resolve its native slot and section offsets together
/// from the same layout snapshot, even while AppKit is recycling row hosts.
struct TorrentSelectionTarget: Equatable {
    let id: String?
    let row: Int?
    let rowCount: Int
}

/// Discover the owning table when a row enters the window. This bridge has no
/// row identity, geometry callbacks or registration work during scrolling.
struct TorrentListTableAnchor: NSViewRepresentable {
    let controller: TorrentListElevationController

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.controller = controller
        if controller.table == nil { view.connect() }
    }

    final class Anchor: NSView {
        weak var controller: TorrentListElevationController?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect()
        }

        func connect() {
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let table = view as? NSTableView {
                    controller?.attach(table)
                    return
                }
                ancestor = view.superview
            }
        }
    }
}

@MainActor
final class TorrentListElevationController: NSObject {
    fileprivate private(set) weak var table: NSTableView?
    private let surface = TorrentSelectionSurface()
    private var target: TorrentSelectionTarget?
    private var settings = TorrentShadowSettings()
    private var cardGeometry: TorrentCardGeometry?
    private var isReordering = false
    private var swipingID: String?
    private var refreshTask: Task<Void, Never>?
    private var tableAttached: ((NSTableView) -> Void)?

    func setReordering(_ active: Bool) {
        isReordering = active
        update(animated: false)
    }

    func setSwiping(_ id: String?) {
        swipingID = id
        update(animated: false)
    }

    func configureGeometry(_ geometry: TorrentCardGeometry) {
        cardGeometry = geometry
        update(animated: false)
    }

    func configure(_ settings: TorrentShadowSettings) {
        self.settings = settings
        update(animated: false)
    }

    func setSelection(_ next: TorrentSelectionTarget) {
        let changed = target?.id != next.id
        target = next
        update(animated: changed)
        // Inserts and moves can publish their identity before native layout.
        if !changed || table?.numberOfRows != next.rowCount { scheduleRefresh() }
    }

    func observeTable(_ callback: @escaping (NSTableView) -> Void) {
        tableAttached = callback
        if let table { callback(table) }
    }

    func attach(_ table: NSTableView) {
        guard self.table !== table, let scroll = table.enclosingScrollView else { return }
        detach()
        self.table = table
        GlassNativeScrollerStyle.apply(to: scroll)
        tableAttached?(table)
        table.floatsGroupRows = false
        table.gridStyleMask = []
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.intercellSpacing.height = 0
        table.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleRefresh),
            name: NSView.frameDidChangeNotification, object: table)
        table.addSubview(surface, positioned: .below, relativeTo: nil)
        scheduleRefresh()
    }

    func detach() {
        refreshTask?.cancel()
        refreshTask = nil
        NotificationCenter.default.removeObserver(self)
        surface.hide(duration: 0)
        surface.removeFromSuperview()
        table = nil
    }

    @objc func scheduleRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.refreshTask = nil
            self.update(animated: false)
        }
    }

    static func resizedHighlight(_ rect: CGRect, adjustment: Double) -> CGRect {
        let width = max(1, rect.width + adjustment)
        return CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height)
    }

    private func update(animated: Bool) {
        guard let table else { return }
        guard !isReordering, let target, let id = target.id, id != swipingID,
              let row = target.row, table.numberOfRows == target.rowCount,
              (0..<target.rowCount).contains(row) else {
            surface.hide(duration: animated ? settings.easeOut : 0)
            return
        }
        var rect = table.rect(ofRow: row).insetBy(dx: 0, dy: TorrentCardGeometry.verticalInset)
        guard !rect.isEmpty else { surface.hide(duration: 0); return }
        if let geometry = cardGeometry {
            rect.origin.x = geometry.leading
            rect.size.width = max(1, table.bounds.width - geometry.leading - geometry.trailing)
        }
        rect = Self.resizedHighlight(rect, adjustment: settings.highlightWidth)
        surface.show(rect, settings: settings, animated: animated, viewport: table.visibleRect)
    }
}

/// One noninteractive card in document coordinates. AppKit scrolls and clips
/// it with the rows. Only its parent layer moves, including on interruption.
@MainActor
final class TorrentSelectionSurface: NSView {
    private let top = CALayer()
    private let bottom = CALayer()
    private let face = CALayer()
    private let glow = CALayer()
    private var style: TorrentShadowSettings?
    private static let radius: CGFloat = 12

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(false)
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        alphaValue = 0
        for child in [top, bottom, face, glow] { layer?.addSublayer(child) }
        face.cornerRadius = Self.radius
        glow.shadowOffset = .zero
        glow.preferredDynamicRange = .high
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func hide(duration: TimeInterval) {
        guard let layer else { return }
        if alphaValue == 0 {
            if duration == 0 { layer.removeAnimation(forKey: "fade") }
            return
        }
        let opacity = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.removeAnimation(forKey: "glide")
        layer.removeAnimation(forKey: "fade")
        alphaValue = 0
        if duration > 0, !ReduceMotion.enabled {
            animateOpacity(from: opacity, duration: duration)
        }
    }

    func show(_ rect: CGRect, settings: TorrentShadowSettings, animated: Bool, viewport: CGRect) {
        guard let layer else { return }
        let entering = alphaValue == 0
        let resized = frame.size != rect.size
        let moved = frame != rect
        guard entering || moved || style != settings else { return }

        let current = layer.presentation() ?? layer
        let previous = current.frame
        let position = current.position
        let canMove = !ReduceMotion.enabled && settings.easeIn > 0
        let glide = canMove && !entering && moved && (animated || layer.animation(forKey: "glide") != nil)
            && viewport.intersects(previous) && viewport.intersects(rect)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if moved { frame = rect }
        if resized || style != settings {
            apply(settings)
            style = settings
        }
        if moved || !canMove { layer.removeAnimation(forKey: "glide") }
        if entering || !canMove || animated { layer.removeAnimation(forKey: "fade") }
        alphaValue = 1
        if glide {
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = position
            move.toValue = layer.position
            let group = CAAnimationGroup()
            group.animations = [move]
            if previous.size != rect.size {
                let scale = CABasicAnimation(keyPath: "transform")
                scale.fromValue = CATransform3DMakeScale(previous.width / rect.width, previous.height / rect.height, 1)
                scale.toValue = CATransform3DIdentity
                group.animations?.append(scale)
            }
            group.duration = settings.easeIn
            group.timingFunction = Self.timing
            layer.add(group, forKey: "glide")
        } else if entering && canMove && viewport.intersects(rect) {
            animateOpacity(from: 0, duration: settings.easeIn)
        }
    }

    private static let timing = CAMediaTimingFunction(controlPoints: 1.0 / 3, 0, 2.0 / 3, 1)

    private func animateOpacity(from opacity: Float, duration: TimeInterval) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity
        fade.toValue = Float(alphaValue)
        fade.duration = duration
        fade.timingFunction = Self.timing
        layer?.add(fade, forKey: "fade")
    }

    private func apply(_ settings: TorrentShadowSettings) {
        let path = Self.roundedPath(bounds)
        for shadow in [top, bottom] {
            shadow.frame = bounds
            shadow.shadowPath = path
            shadow.shadowColor = NSColor.black.cgColor
        }
        top.shadowOpacity = Float(min(max(settings.topStrength, 0), 1))
        top.shadowRadius = max(settings.topSoftness, 0)
        top.shadowOffset = CGSize(width: 0, height: -max(settings.topLift, 0))
        bottom.shadowOpacity = Float(min(max(settings.bottomStrength, 0), 1))
        bottom.shadowRadius = max(settings.bottomSoftness, 0)
        bottom.shadowOffset = CGSize(width: 0, height: max(settings.bottomLift, 0))

        let color = HeaderFadeColor.decode(settings.isDark ? settings.highlightColorDark : settings.highlightColorLight)
        face.frame = bounds
        face.backgroundColor = color.cgColor
        // Draw the contrast stroke above the glow, including at maximum spread.
        glow.frame = bounds
        glow.cornerRadius = Self.radius
        glow.borderWidth = settings.increasedContrast ? 1 : 0
        glow.borderColor = settings.isDark ? NSColor.white.withAlphaComponent(0.45).cgColor
            : NSColor.black.withAlphaComponent(0.35).cgColor

        // An explicit path gives Core Animation the blurred silhouette without
        // a SwiftUI drawing group or a blur filter over the moving subtree.
        glow.isHidden = settings.hdrWhite <= 0 && !settings.increasedContrast
        glow.shadowOpacity = 0
        guard settings.hdrWhite > 0, let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let rgb = color.cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components else { return }
        let boost = min(settings.hdrWhite, 3)
        let r = rgb[0] + boost, g = rgb[1] + boost, b = rgb[2] + boost
        glow.shadowColor = CGColor(headroom: Float(max(1, r, g, b)), colorSpace: space, red: r, green: g, blue: b, alpha: 1)
        glow.shadowOpacity = 1
        glow.shadowRadius = max(settings.hdrSoftness, 2)
        glow.shadowPath = Self.roundedPath(bounds.insetBy(dx: -settings.hdrSpread, dy: -settings.hdrSpread))
    }

    private static func roundedPath(_ rect: CGRect) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}

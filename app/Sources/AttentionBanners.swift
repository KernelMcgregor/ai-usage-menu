import AppKit
import SwiftUI

/// "Input needed" banners drawn by the app in the top-right corner, below the menu bar.
/// They need no notification permission (an ad hoc signed build can lose it with every update),
/// and they go away after a few seconds, or sooner when clicked, closed, or the session stops waiting.
@MainActor
final class AttentionBanners {
    private struct Shown {
        let id: String
        let panel: NSPanel
    }

    private var shown: [Shown] = []
    /// The screen the banners are on, chosen when the first one appears.
    private var screen: NSScreen?
    static let size = NSSize(width: 360, height: 78)
    static let gap: CGFloat = 8
    static let limit = 4
    static let lifetime: Duration = .seconds(10)

    func show(id: String, title: String, body: String, open: @escaping @MainActor () -> Void, close: @escaping @MainActor () -> Void) {
        dismiss(id)
        if shown.count >= Self.limit { dismiss(shown[0].id) }
        // The screen with the pointer is the one you were last working on. NSScreen.main follows the
        // key window, which can be on any display while this menu bar app is in the background.
        if shown.isEmpty {
            let pointer = NSEvent.mouseLocation
            screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.screens.first
        }
        let view = AttentionBannerView(title: title, message: body, open: { [weak self] in
            self?.dismiss(id)
            open()
        }, close: { [weak self] in
            self?.dismiss(id)
            close()
        })
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: view)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        shown.append(Shown(id: id, panel: panel))
        layout()
        panel.orderFrontRegardless()
        Task { [weak self] in
            try? await Task.sleep(for: Self.lifetime)
            // Only this banner: the same session may have been shown again since.
            guard let self, self.shown.contains(where: { $0.panel === panel }) else { return }
            self.dismiss(id)
        }
    }

    func dismiss(_ id: String) {
        guard let index = shown.firstIndex(where: { $0.id == id }) else { return }
        shown[index].panel.orderOut(nil)
        shown.remove(at: index)
        layout()
    }

    func dismissAll(except keep: Set<String>) {
        for item in shown where !keep.contains(item.id) { dismiss(item.id) }
    }

    /// Newest at the top, on the screen you are using.
    private func layout() {
        guard let screen = screen.flatMap({ chosen in NSScreen.screens.first { $0 == chosen } }) ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        for (offset, item) in shown.reversed().enumerated() {
            let y = area.maxY - 10 - CGFloat(offset + 1) * Self.size.height - CGFloat(offset) * Self.gap
            item.panel.setFrame(NSRect(x: area.maxX - Self.size.width - 10, y: y, width: Self.size.width, height: Self.size.height), display: true)
        }
    }
}

private struct AttentionBannerView: View {
    let title: String
    let message: String
    let open: @MainActor () -> Void
    let close: @MainActor () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(message).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            Button { close() } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 18, height: 18)
                    .background(Color.primary.opacity(hovering ? 0.12 : 0.06), in: Circle())
            }.buttonStyle(.plain).help("Dismiss").accessibilityLabel("Dismiss")
        }
        .padding(12)
        .frame(width: AttentionBanners.size.width, height: AttentionBanners.size.height, alignment: .topLeading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.orange.opacity(0.6), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture { open() }
        .onHover { hovering = $0 }
        .help("Open this project in VS Code")
    }
}

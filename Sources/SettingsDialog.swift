import AppKit
import SwiftUI

// Ethan wants each gear to present its own dialog. Size the window from
// the whole editor, with just the body scrolling below its fixed title and actions.
struct SettingsDialogBounds: Equatable {
    let width: CGFloat
    let height: CGFloat
    init(screen: CGSize, idealWidth: CGFloat, contentHeight: CGFloat) {
        width = max(1, min(idealWidth, screen.width - 48))
        height = max(1, min(ceil(contentHeight), screen.height - 100))
    }
}

// The modal sheet used to take over the window's drag region and size itself
// to the monitor. Keep editors *inside* their own palette, below its native
// drag area. A nested spelling editor leaves the parent's draft alive. — GPT-6.3 Astra
@MainActor final class SettingsDeck: ObservableObject {
    struct Editor: Identifiable {
        let id: UUID
        let view: AnyView
        let close: () -> Void
    }
    @Published private(set) var editors: [Editor] = []
    func open(_ editor: Editor) {
        if let index = editors.firstIndex(where: { $0.id == editor.id }) {
            editors[index] = editor
        } else { editors.append(editor) }
    }
    func close(_ id: UUID) {
        guard let index = editors.firstIndex(where: { $0.id == id }) else { return }
        let removed = Array(editors[index...])
        editors.removeSubrange(index...)
        for entry in removed.reversed() { entry.close() }
    }
}

private extension EnvironmentValues {
    @Entry var settingsDeck: SettingsDeck?
    @Entry var paletteSize: CGSize?
    @Entry var currentEditorID: UUID?
    @Entry var settingsOutsideClick: UUID?
}

// Standalone editor previews can still be presented in a native sheet.
@propertyWrapper struct DismissSettings: DynamicProperty {
    @Environment(\.currentEditorID) private var editorID
    @Environment(\.settingsDeck) private var deck
    @Environment(\.dismiss) private var dismiss
    @MainActor var wrappedValue: () -> Void { { if let editorID, let deck { deck.close(editorID) } else { dismiss() } } }
}

private struct SettingsPresenter<ID: Hashable, Editor: View>: ViewModifier {
    @Environment(\.settingsDeck) private var deck
    @State private var id = UUID()
    @Binding var selection: ID?
    let close: () -> Void
    @ViewBuilder let editor: () -> Editor
    func body(content: Content) -> some View {
        content.onChange(of: selection, initial: true) { _, value in
            guard let deck else { return }
            if let value {
                deck.open(.init(id: id, view: AnyView(editor().id(value)), close: close))
            } else { deck.close(id) }
        }
    }
}

// “Click the background outside” closes one editor. Defer the native window
// drag until the pointer actually moves. Never forward the click to Home or
// close an editor because a drag ended over the shade. — GPT-6.3 Astra
struct SettingsBackdrop: NSViewRepresentable {
    let close: () -> Void
    final class Area: NSView {
        var close: (() -> Void)?
        private var press: NSEvent?
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) { press = event }
        override func mouseDragged(with event: NSEvent) {
            guard let start = press, !isClick(event) else { return }
            press = nil
            window?.performDrag(with: start)
        }
        override func mouseUp(with event: NSEvent) {
            let clicked = isClick(event)
            press = nil
            if clicked { close?() }
        }
        private func isClick(_ event: NSEvent) -> Bool {
            guard let press, press.window === window, event.window === window else { return false }
            let a = press.locationInWindow, b = event.locationInWindow
            return hypot(a.x - b.x, a.y - b.y) < 4 && bounds.contains(convert(b, from: nil))
        }
    }
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) { view.close = close }
}

struct SettingsPalette: ViewModifier {
    @StateObject private var deck = SettingsDeck()
    @State private var outside: (editor: UUID, click: UUID)?
    func body(content: Content) -> some View {
        let showing = !deck.editors.isEmpty
        content
            .disabled(showing).accessibilityHidden(showing)
            .overlay {
                if showing {
                    GeometryReader { geo in
                        ZStack {
                            if let target = deck.editors.last?.id {
                                SettingsBackdrop {
                                    guard deck.editors.last?.id == target else { return }
                                    outside = (target, UUID())
                                }
                                .id(target)
                                .background(Color.black.opacity(0.2))
                                .accessibilityHidden(true)
                            }
                            ForEach(deck.editors) { editor in
                                let top = deck.editors.last?.id == editor.id
                                editor.view
                                    .environment(\.paletteSize, geo.size)
                                    .environment(\.currentEditorID, editor.id)
                                    .environment(\.settingsOutsideClick, outside?.editor == editor.id ? outside?.click : nil)
                                    .contentShape(Rectangle())
                                    .background(.background, in: RoundedRectangle(cornerRadius: 15))
                                    .clipShape(RoundedRectangle(cornerRadius: 15))
                                    .overlay(RoundedRectangle(cornerRadius: 15).stroke(.primary.opacity(0.12)))
                                    .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
                                    .opacity(top ? 1 : 0).allowsHitTesting(top)
                                    .accessibilityHidden(!top).disabled(!top)
                            }
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                    }
                }
            }
            .environment(\.settingsDeck, deck)
            .onDisappear { if let first = deck.editors.first { deck.close(first.id) } }
    }
}

// Keep the exit and any Done action reachable at the bottom of a long form.
// Both exits use the editor’s own save policy and preserve its parent draft.
private struct SettingsDialog<Actions: View>: ViewModifier {
    let width: CGFloat
    let title: String
    let symbol: String
    let closeID: String
    let needsDiscard: Bool
    let beforeClose: () -> Void
    let actions: Actions
    @DismissSettings private var dismiss
    @Environment(\.settingsOutsideClick) private var outside
    @Environment(\.paletteSize) private var palette
    @State private var measuredHeight: CGFloat?
    @State private var viewportWidth: CGFloat?
    @State private var confirming = false

    private func requestClose() {
        if needsDiscard { confirming = true }
        else { beforeClose(); dismiss() }
    }

    func body(content: Content) -> some View {
        let size = palette ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 900, height: 700)
        let header: CGFloat = 54
        let bounds = SettingsDialogBounds(screen: size, idealWidth: width, contentHeight: (measuredHeight ?? 320) + header)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HChatSectionTitle(title: title, symbol: symbol).lineLimit(1)
                Spacer(minLength: 0)
                actions.fixedSize()
                Button("Close", systemImage: "xmark", action: requestClose)
                    .labelStyle(.iconOnly).fixedSize().keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(closeID)
                    .accessibilityLabel("Close " + title)
                    .help(needsDiscard ? "Close and check whether to discard your changes." : "Close these settings.")
            }
            .padding(.horizontal, 16)
            .frame(height: header)
            .overlay(alignment: .bottom) { Divider() }
            ScrollView([.vertical, .horizontal]) {
                content
                    .environment(\.inSettingsDialog, true)
                    .frame(width: min(viewportWidth ?? bounds.width, bounds.width), alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(DialogViewport(width: $viewportWidth))
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { value in
                        if value > 0 { measuredHeight = value }
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityIdentifier("settingsDialog")
        }
        .frame(width: bounds.width, height: bounds.height)
        .hchatSheet()
        .onChange(of: outside) { _, click in if click != nil { requestClose() } }
        .alert("Discard changes?", isPresented: $confirming) {
            Button("Keep editing", role: .cancel) {}
                .help("Return to your changes.")
            Button("Discard", role: .destructive) { dismiss() }
                .help("Close without saving your changes.")
        } message: { Text("Your changes to “\(title)” haven’t been saved.") }
    }
}

// Always-visible scroll bars take space inside the SwiftUI scroll view.
// Use the actual AppKit viewport so that fitting rows don't scroll sideways.
private struct DialogViewport: NSViewRepresentable {
    @Binding var width: CGFloat?

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.width = $width }

    final class Probe: NSView {
        var width: Binding<CGFloat?>?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
            guard window != nil, let clip = enclosingScrollView?.contentView else { return }
            clip.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: clip)
            resized()
        }
        @objc private func resized(_ notification: Notification? = nil) {
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, let value = enclosingScrollView?.contentSize.width,
                      value > 0, value != width?.wrappedValue else { return }
                width?.wrappedValue = value
            }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension View {
    func settingsDialog<Actions: View>(width: CGFloat, title: String, symbol: String,
                                       closeID: String = "settingsClose", needsDiscard: Bool = false,
                                       beforeClose: @escaping () -> Void = {},
                                       @ViewBuilder actions: () -> Actions = { EmptyView() }) -> some View {
        modifier(SettingsDialog(width: width, title: title, symbol: symbol, closeID: closeID,
                                needsDiscard: needsDiscard, beforeClose: beforeClose, actions: actions()))
    }
    func settingsSheet<Editor: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Editor) -> some View {
        modifier(SettingsPresenter(selection: Binding<Bool?>(get: { isPresented.wrappedValue ? true : nil },
                                                               set: { isPresented.wrappedValue = $0 == true }), close: {
            isPresented.wrappedValue = false
        }, editor: content))
    }
    func settingsSheet<Item: Identifiable, Editor: View>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
                                                        @ViewBuilder content: @escaping (Item) -> Editor) -> some View {
        modifier(SettingsPresenter(selection: Binding<Item.ID?>(get: { item.wrappedValue?.id },
                                                               set: { if $0 == nil { item.wrappedValue = nil } }), close: {
            item.wrappedValue = nil
            onDismiss?()
        }) {
            if let selected = item.wrappedValue { content(selected) }
        })
    }
}

struct AppOptionsDialog<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .padding(20).settingsDialog(width: 480, title: title, symbol: symbol)
    }
}

import SwiftUI
import UniformTypeIdentifiers

enum FinderDrop {
    static func singleItem(_ providers: [NSItemProvider]) -> NSItemProvider? {
        // NSString can advertise a derived file URL for text that looks like a path.
        guard providers.count == 1, let item = providers.first,
              let first = item.registeredTypeIdentifiers.first,
              first != UTType.utf8PlainText.identifier, first != UTType.plainText.identifier,
              item.registeredTypeIdentifiers.contains(UTType.fileURL.identifier) else { return nil }
        return item
    }

    /// Accept only an absolute local file URL. Leave disk checks to the same pick as the panel.
    static func target(_ data: Data, kind: LocalKind) -> URL? {
        guard let text = String(data: data, encoding: .utf8),
              !text.contains("%00"), !text.lowercased().contains("%2f"),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = URL(string: text), url.isFileURL,
              (url.host ?? "").isEmpty, url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, url.path.hasPrefix("/"),
              !url.path.hasPrefix("//"), !url.path.contains("\0"),
              (kind == .quit ? LocalKind.app : kind).action(for: url) != nil else { return nil }
        return url
    }
}

extension View {
    func finderDrop(kind: LocalKind, enabled: Bool, scope: some Equatable,
                    receive: @escaping @MainActor (URL) -> Void) -> some View {
        modifier(FinderDropArea(kind: kind, enabled: enabled, scope: scope, receive: receive))
    }
}

private struct FinderDropArea<Scope: Equatable>: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @State private var targeted = false
    @State private var pending: UUID?
    let kind: LocalKind
    let enabled: Bool
    let scope: Scope
    let receive: @MainActor (URL) -> Void

    private var active: Bool { enabled && isEnabled }

    func body(content: Content) -> some View {
        content
            .overlay {
                if active && targeted {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(0.14))
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
                targeted = false
                pending = nil
                guard active, let item = FinderDrop.singleItem(providers) else { return false }
                let id = UUID()
                pending = id
                // Begin loading inside onDrop while the provider is available. A later pick,
                // a different editor or dismissal invalidates the callback even if loading continues.
                let finish: @MainActor @Sendable (Data?) -> Void = { data in
                    guard pending == id else { return }
                    pending = nil
                    if let data, let url = FinderDrop.target(data, kind: kind) { receive(url) }
                }
                item.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    let result = error == nil ? data : nil
                    Task { @MainActor in finish(result) }
                }
                return true
            }
            .onChange(of: scope) { invalidate() }
            .onChange(of: kind) { invalidate() }
            .onChange(of: active) { invalidate() }
            .onDisappear { invalidate() }
    }

    private func invalidate() {
        pending = nil
        targeted = false
    }
}

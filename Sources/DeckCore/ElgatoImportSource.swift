import Foundation

extension ElgatoImport {
    /// The pages of a profile and the folders they lead to, checked but not yet interpreted.
    /// Panels that nothing leads to are never read.
    struct Source {
        struct RawKey {
            let index: Int
            let action: String
            let name: String
            let title: String
            let settings: [String: Any]
            let actions: Any?
            let multipleStates: Bool
            let image: String?
            var hasImage: Bool { image != nil }
            var icon: AppIcon?
            var imageIssue: String?
            /// The folder this key opens.
            let child: UUID?
        }

        struct RawPanel {
            let name: String
            var keys: [RawKey]
        }

        static let openFolder = "com.elgato.streamdeck.profile.openchild"
        static let back = "com.elgato.streamdeck.profile.backtoparent"

        private static let columns = 5
        private static let rows = 3
        private static let maxFiles = 512
        private static let maxFileSize = 4 * 1024 * 1024
        private static let maxTotalSize = 32 * 1024 * 1024
        /// The limits of `Board`, checked here so the preview already fails.
        private static let maxPanels = 64
        private static let maxDepth = 9

        let pages: [UUID]
        /// In the order the keys lead to them, each only once.
        private(set) var folders: [UUID] = []
        private(set) var panels: [UUID: RawPanel] = [:]
        /// The title of the first key that opens each folder.
        private(set) var openers: [UUID: String] = [:]

        private let files: [UUID: Data]
        /// The number of levels at and below each finished panel, as in `Board.validated()`.
        private var heights: [UUID: Int] = [:]
        private var active: Set<UUID> = []

        /// `grid` only decides how many pixels the pictures keep.
        init(_ manifests: [String: Data], resolveImages: Bool = true, grid: DeckGrid = .mk2) throws {
            guard manifests.count <= Self.maxFiles, manifests.values.allSatisfy({ $0.count <= Self.maxFileSize }),
                  manifests.values.reduce(0, { $0 + $1.count }) <= Self.maxTotalSize
            else { throw Failure.tooLarge }

            var files: [UUID: Data] = [:]
            for (path, data) in manifests {
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 3, parts[0] == "Profiles", parts[2] == "manifest.json",
                      let id = UUID(uuidString: String(parts[1])) else { continue }
                // Two spellings of one ID would make the result depend on the order.
                guard files.updateValue(data, forKey: id) == nil else { throw Failure.malformed }
            }
            self.files = files

            guard let data = manifests["manifest.json"] else { throw Failure.malformed }
            let root = try Self.object(data)
            guard let version = root["Version"] as? String else { throw Failure.malformed }
            guard version.split(separator: ".").first == "3" else { throw Failure.unsupportedVersion }
            guard let list = (root["Pages"] as? [String: Any])?["Pages"] as? [Any], !list.isEmpty else {
                throw Failure.malformed
            }
            guard list.count <= Self.maxPanels else { throw Failure.tooLarge }
            pages = try list.map { item in
                guard let id = (item as? String).flatMap(UUID.init(uuidString:)) else { throw Failure.malformed }
                return id
            }
            guard Set(pages).count == pages.count else { throw Failure.malformed }
            for page in pages { _ = try visit(page) }
            if resolveImages {
                var renderer = ElgatoImageRenderer(manifests)
                for id in pages + folders {
                    guard var panel = panels[id] else { continue }
                    for index in panel.keys.indices {
                        guard let name = panel.keys[index].image else { continue }
                        let limit = grid.iconLimit(at: panel.keys[index].index)
                        let result = renderer.render(name, page: id, limit: limit, in: manifests)
                        panel.keys[index].icon = result.icon
                        panel.keys[index].imageIssue = result.issue
                    }
                    panels[id] = panel
                }
            }
        }

        /// Returns the height of the panel. Each one is read once, however many keys share it.
        private mutating func visit(_ id: UUID) throws -> Int {
            if let height = heights[id] { return height }
            guard active.insert(id).inserted else { throw Failure.cycle }
            defer { active.remove(id) }
            guard active.count <= Self.maxDepth else { throw Failure.tooDeep }
            guard panels.count < Self.maxPanels else { throw Failure.tooLarge }
            guard let data = files[id] else { throw Failure.missingReference }

            let panel = try Self.panel(data)
            panels[id] = panel
            if !pages.contains(id) {
                folders.append(id)
                if let first = panel.keys.first(where: { $0.index == 0 }), first.action != Self.back {
                    throw Failure.protectedBack
                }
            }
            var height = 1
            for key in panel.keys {
                guard let child = key.child else { continue }
                guard !pages.contains(child) else { throw Failure.cycle }
                if openers[child] == nil { openers[child] = key.title }
                height = max(height, try visit(child) + 1)
            }
            // A shared folder can be deeper on a later route than on the one it was read from.
            guard height <= Self.maxDepth else { throw Failure.tooDeep }
            heights[id] = height
            return height
        }

        // MARK: - JSON

        private static func object(_ data: Data) throws -> [String: Any] {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure.malformed
            }
            return object
        }

        private static func panel(_ data: Data) throws -> RawPanel {
            let root = try object(data)
            guard let controllers = root["Controllers"] as? [Any] else { throw Failure.malformed }
            var keys: [RawKey] = []
            var hasKeypad = false
            for item in controllers {
                guard let controller = item as? [String: Any], let type = controller["Type"] as? String else {
                    throw Failure.malformed
                }
                var actions: [String: Any] = [:]
                if let value = controller["Actions"], !(value is NSNull) {
                    guard let stored = value as? [String: Any] else { throw Failure.malformed }
                    actions = stored
                }
                guard type == "Keypad" else {
                    // Dials have no place on 15 keys. Dropping them silently would hide a loss.
                    guard actions.isEmpty else { throw Failure.unsupportedDevice }
                    continue
                }
                guard !hasKeypad else { throw Failure.malformed }
                hasKeypad = true
                for (position, value) in actions {
                    let index = try slot(position)
                    if !(value is NSNull) { keys.append(try key(value, at: index)) }
                }
            }
            // Dictionaries have no order, but row IDs must not change between reads.
            return RawPanel(name: root["Name"] as? String ?? "", keys: keys.sorted { $0.index < $1.index })
        }

        /// Reads "column,row". Other spellings of a number could name the same key twice.
        private static func slot(_ position: String) throws -> Int {
            let parts = position.split(separator: ",", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { part in Int(part).flatMap { String($0) == part ? $0 : nil } }
            guard parts.count == 2, numbers.count == 2 else { throw Failure.malformed }
            guard (0..<columns).contains(numbers[0]), (0..<rows).contains(numbers[1]) else {
                throw Failure.unsupportedDevice
            }
            return numbers[1] * columns + numbers[0]
        }

        private static func key(_ value: Any, at index: Int) throws -> RawKey {
            guard let object = value as? [String: Any], let action = object["UUID"] as? String, !action.isEmpty else {
                throw Failure.malformed
            }
            let settings = object["Settings"] as? [String: Any] ?? [:]
            let states = object["States"] as? [Any] ?? []
            let stored = object["State"] as? Int ?? 0
            let current = states.indices.contains(stored) ? stored : 0
            let state = states.dropFirst(current).first as? [String: Any]
            let image = state?["Image"] as? String
            var child: UUID?
            if action == openFolder {
                child = (settings["ProfileUUID"] as? String).flatMap(UUID.init(uuidString:))
                guard child != nil else { throw Failure.missingReference }
            }
            return RawKey(index: index, action: action, name: object["Name"] as? String ?? "",
                          title: state?["Title"] as? String ?? "", settings: settings,
                          actions: object["Actions"], multipleStates: states.count > 1,
                          image: image?.isEmpty == false ? image : nil, child: child)
        }
    }
}

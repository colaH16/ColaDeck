import Foundation

/// AC-087. General settings that make sense on another Mac. The reader chooses which to apply.
public struct SharedLayoutSettings: Codable, Equatable, Sendable {
    public struct Brightness: Codable, Equatable, Sendable {
        public var enabled: Bool
        public var normal: Int
        public var locked: Int

        public init(enabled: Bool, normal: Int, locked: Int) {
            self.enabled = enabled
            self.normal = normal
            self.locked = locked
        }
    }

    public enum Feedback: String, Codable, Sendable { case subtle, standard, strong }

    /// Which services connect at launch. Never a login.
    public struct Startup: Codable, Equatable, Sendable {
        public var home: Bool
        public var discord: Bool
        public var obs: Bool

        public init(home: Bool, discord: Bool, obs: Bool) {
            self.home = home
            self.discord = discord
            self.obs = obs
        }
    }

    public var brightness: Brightness?
    public var feedback: Feedback?
    public var startup: Startup?
    public var usb: Bool?
    public var usbRecovery: Bool?

    public init(brightness: Brightness? = nil, feedback: Feedback? = nil, startup: Startup? = nil,
                usb: Bool? = nil, usbRecovery: Bool? = nil) {
        self.brightness = brightness
        self.feedback = feedback
        self.startup = startup
        self.usb = usb
        self.usbRecovery = usbRecovery
    }

    var isValid: Bool {
        guard let brightness else { return true }
        return (1...100).contains(brightness.normal) && (1...100).contains(brightness.locked)
    }
}

/// Everything a v2 file can say. Pages, folders, lists, servers, apps, battery devices and icons are
/// referred to by number, so no identifier of the sending Mac has a place to go.
struct SharedCompleteFile: Codable {
    struct Home: Codable {
        var server: Int
        var entity: String
    }

    /// Without the identity that ties an app to the sender's disk.
    struct App: Codable {
        var path: String
        /// Nil for a Safari web app, whose identifier is random for each Mac.
        var bundleID: String?
    }

    enum Receiver: Codable {
        case current
        case application(bundleID: String?, path: String)
    }

    enum Local: Codable {
        case app(String)
        case openApp(Int)
        case quit(Int)
        case file(String)
        case folder(String)
        /// `trimmed` if the sender's address had a part that looked secret.
        case url(String, trimmed: Bool)
        case media(MediaAction)
        case shortcut(ShortcutChord, Receiver)
    }

    enum Action: Codable {
        /// Toggles the device, or only shows a read-only entity.
        case home(Home)
        /// A fixed direction. A case of its own, so older versions refuse the file instead of toggling.
        case power(Home, HAPower)
        case discord(DiscordAction)
        case obs(OBSAction)
        case folder(Int)
        case preset(entity: String, title: String)
        case previousPage
        case nextPage
        case local(Local)
        case quota(QuotaTarget)
        case list(Int)
    }

    enum Command: Codable {
        case delay(Int)
        case home(Home, MultiPower)
        case discord(MultiVoice)
        case obs(MultiOutput)
        case folder(Int)
        case page(Int)
        case local(Local, wait: Bool)
        /// The step of the same list that opens the app.
        case shortcut(ShortcutChord, step: Int)
    }

    struct DraftStep: Codable {
        var kind: ImportDraftStep.Kind
        var command: Command?
        var chord: ShortcutChord?
    }

    enum Draft: Codable {
        case media(MediaAction?)
        case steps(DraftSteps)
    }

    struct DraftSteps: Codable {
        var steps: [DraftStep]
    }

    struct Display: Codable {
        var kind: DisplayKind
        var source: Home
        var attribute: String?
        var thresholdHours: Int?
    }

    struct Background: Codable {
        var app: Int
        var running: Int
        var stopped: Int
    }

    struct Battery: Codable {
        var device: Int
        var icon: Bool
        var palette: BatteryPalette?
    }

    /// How a key behaved on the sender's lock screen. Shown to the reader, and never granted.
    enum Lock: String, Codable, CaseIterable {
        case visible, control, holdControl, status, holdStatus, value, background, battery, service

        var title: String {
            switch self {
            case .visible: "키 표시"
            case .control: "짧게 실행"
            case .holdControl: "길게 실행"
            case .status: "짧게 대상 상태"
            case .holdStatus: "길게 대상 상태"
            case .value: "센서 값"
            case .background: "앱 실행 상태"
            case .battery: "배터리 잔량"
            case .service: "서비스 상태"
            }
        }
    }

    struct Key: Codable {
        var title: String
        var subtitle: String?
        var symbol: String
        var color: Int
        var icon: Int?
        var kind: KeyKind
        var folder: Int?
        var tap: Action?
        var hold: Action?
        var suppressDefaultHold: Bool?
        var cancelHold: Bool?
        var display: Display?
        var service: ServiceDisplay?
        var showStatus: Bool?
        var background: Background?
        var battery: Battery?
        var issue: ImportIssue?
        var draft: Draft?
        var locks: [Lock]?
    }

    struct Panel: Codable {
        var name: String?
        var climate: Home?
        /// Whether the sender switched the page on for the lock screen. Shown, never granted.
        var locked: Bool?
        var slots: [Key?]
    }

    struct Step: Codable {
        var command: Command
        var continueOnFailure: Bool
    }

    struct List: Codable {
        var name: String
        var preflight: Bool?
        var steps: [Step]
    }

    var format: String
    var formatVersion: Int
    var address: String?
    var addressServer: Int?
    var grid: DeckGrid
    var start: Int
    var lockedStart: Int?
    var usesCommonTiming: Bool
    var timing: LongPressSettings
    var pages: [Panel]
    var folders: [Panel]
    var lists: [List]
    var apps: [App]
    var devices: [BatteryTarget.Kind]
    var icons: [AppIcon]
    var settings: SharedLayoutSettings?
}

// MARK: - Bounded decoding

// Counts are checked before anything is stored. The file size alone would allow millions of nulls.
private extension KeyedDecodingContainer {
    func bounded<T: Decodable>(_ key: Key, count: ClosedRange<Int>, check: (T) throws -> Void = { _ in }) throws -> [T] {
        var elements = try nestedUnkeyedContainer(forKey: key)
        guard let n = elements.count, count.contains(n) else { throw SharedLayoutError.invalid }
        var result: [T] = []
        result.reserveCapacity(n)
        for _ in 0..<n {
            let element = try elements.decode(T.self)
            try check(element)
            result.append(element)
        }
        return result
    }
}

extension SharedCompleteFile.Panel {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        climate = try c.decodeIfPresent(SharedCompleteFile.Home.self, forKey: .climate)
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked)
        slots = try c.bounded(.slots, count: 15...15)
    }
}

extension SharedCompleteFile.List {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        preflight = try c.decodeIfPresent(Bool.self, forKey: .preflight)
        steps = try c.bounded(.steps, count: 2...10)
    }
}

extension SharedCompleteFile.DraftSteps {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        steps = try c.bounded(.steps, count: 2...10)
    }
}

extension SharedCompleteFile {
    static let maxLists = 4096
    /// Expanded pixels of all distinct icons. Tiny compressed icons could otherwise ask for much more.
    static let maxPixelBytes = 1 << 30

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        address = try c.decodeIfPresent(String.self, forKey: .address)
        addressServer = try c.decodeIfPresent(Int.self, forKey: .addressServer)
        grid = try c.decode(DeckGrid.self, forKey: .grid)
        start = try c.decode(Int.self, forKey: .start)
        lockedStart = try c.decodeIfPresent(Int.self, forKey: .lockedStart)
        usesCommonTiming = try c.decode(Bool.self, forKey: .usesCommonTiming)
        timing = try c.decode(LongPressSettings.self, forKey: .timing)
        pages = try c.bounded(.pages, count: 1...64)
        folders = try c.bounded(.folders, count: 0...(SharedLayout.maxPanels - pages.count))
        lists = try c.bounded(.lists, count: 0...Self.maxLists)
        // Each key names at most two actions and a background, and each step one app.
        let keys = (pages.count + folders.count) * 15
        apps = try c.bounded(.apps, count: 0...(keys * 12 + lists.count * 10))
        devices = try c.bounded(.devices, count: 0...keys)
        var pixels = 0
        icons = try c.bounded(.icons, count: 0...keys) { (icon: AppIcon) in
            pixels += icon.width * icon.height * 4
            guard pixels <= Self.maxPixelBytes else { throw SharedLayoutError.tooLarge }
        }
        // The on-disk board repeats images. Reject amplification before constructing a preview.
        var remaining = BoardStore.sizeLimit
        for panel in pages + folders {
            for slot in panel.slots {
                guard let id = slot?.icon else { continue }
                guard icons.indices.contains(id) else { throw SharedLayoutError.invalid }
                remaining -= icons[id].inlineBase64Bytes
                guard remaining >= 0 else { throw SharedLayoutError.tooLarge }
            }
        }
        settings = try c.decodeIfPresent(SharedLayoutSettings.self, forKey: .settings)
    }
}

import Foundation

extension ElgatoImport {
    /// What an import may know about this Mac. Replaced in tests.
    struct Environment: Sendable {
        /// The kind of a safe, existing target, or nil.
        var inspect: @Sendable (String) -> PathKind?
        /// Media actions by the `actionIdx` of Stream Deck. Only confirmed numbers belong here;
        /// keys with any other number are not imported.
        var media: [Int: MediaAction]
        var inspectApp: @Sendable (String) -> AppTarget? = AppTarget.inspect
        var isMissing: @Sendable (String) -> Bool = PathKind.isMissing
        var candidates: @Sendable (String) -> [AppTarget] = AppTarget.candidates(forBundleID:)

        // Stream Deck 8 system.multimedia settings-schema.json. Stop (3) is not play/pause.
        static let live = Environment(inspect: { PathKind.inspect($0) }, media: [
            0: .previous, 1: .playPause, 2: .next, 4: .mute, 5: .volumeUp, 6: .volumeDown
        ])
    }

    /// What becomes of one key.
    struct Mapping: Sendable {
        enum Place {
            case page(isFirst: Bool, isLast: Bool)
            case folder
        }

        enum Plan: Sendable {
            case nothing
            /// The key every folder already has.
            case back
            /// The position in the list of imported folders.
            case folder(Int)
            case action(KeyAction, suppressesLong: Bool)
            case app(AppLink)
            case draft(ImportDraft)
        }

        var draft: ImportDraft? {
            if case .draft(let draft) = plan { return draft }
            return nil
        }

        var appLink: AppLink? {
            if case .app(let link) = plan { return link }
            return nil
        }

        let status: Status
        let plan: Plan
        /// The second caption of a key that does nothing. At most 16 characters.
        let caption: String
        /// What the key does here, how that differs from the original, and what is left behind.
        let after: String
        let reasons: [Reason]
        /// Names a key without a title.
        let label: String?
        let symbol: String

        private static func ready(_ plan: Plan, _ after: String, label: String, symbol: String) -> Mapping {
            Mapping(status: .ready, plan: plan, caption: "", after: after, reasons: [],
                    label: label, symbol: symbol)
        }

        private static func review(
            _ action: KeyAction, suppressesLong: Bool = false, caption: String, _ after: String,
            reasons: [Reason], label: String, symbol: String
        ) -> Mapping {
            Mapping(status: .review, plan: .action(action, suppressesLong: suppressesLong),
                    caption: "미승인: " + caption, after: after, reasons: reasons,
                    label: label, symbol: symbol)
        }

        static func unsupported(_ caption: String, _ reason: String) -> Mapping {
            Mapping(status: .unsupported, plan: .nothing, caption: "미지원: " + caption,
                    after: "동작 없이 자리와 제목만 남습니다.",
                    reasons: [Reason(.unsupported, reason, legacy: .missing)],
                    label: nil, symbol: "nosign")
        }
    }
}

extension ElgatoImport.Mapping {
    init(_ key: ElgatoImport.Source.RawKey, place: Place, folder: (ordinal: Int, name: String)?,
         environment: ElgatoImport.Environment) {
        let settings = key.settings
        switch key.action {
        case ElgatoImport.Source.openFolder:
            if let folder {
                self = Self.ready(.folder(folder.ordinal), "새 폴더 열기 · \(folder.name)",
                                  label: folder.name, symbol: "folder.fill")
            } else {
                // Not expected, since the source has already checked every link.
                self = Self.unsupported("폴더", "연결된 폴더를 찾을 수 없습니다.")
            }
        case ElgatoImport.Source.back:
            self = Self.back(at: key.index, place)
        case "com.elgato.streamdeck.page.next":
            self = Self.turn(forward: true, place)
        case "com.elgato.streamdeck.page.previous":
            self = Self.turn(forward: false, place)
        case "com.elgato.streamdeck.multiactions.routine":
            self = Self.routine(key.actions, environment)
        case "com.elgato.streamdeck.system.openapp":
            self = Self.app(settings, environment)
        case "com.elgato.streamdeck.system.open":
            self = Self.open(settings, environment)
        case "com.elgato.streamdeck.system.website":
            self = Self.website(settings)
        case "com.elgato.streamdeck.system.multimedia":
            self = Self.media(settings, environment)
        case "com.elgato.discord.mute":
            self = Self.discord(.mute, "음소거", "마이크 음소거를 켜고 끕니다.", symbol: "mic.slash.fill")
        case "com.elgato.discord.deafen":
            self = Self.discord(.deafen, "듣기 차단", "듣기 차단을 켜고 끕니다.", symbol: "speaker.slash.fill")
        case "com.elgato.discord.pushto.talk":
            self = Self.discord(
                .talk, "말하기", "Discord를 눌러서 말하기로 전환합니다. 누르는 동안만 마이크를 열고, 떼면 음소거합니다.",
                symbol: "mic.fill"
            )
        case "com.elgato.discord.pushto.mute":
            self = Self.discord(
                .silence, "임시 음소거", "Discord를 음성 감지로 전환합니다. 원래 음소거였어도 떼면 마이크가 열립니다.",
                symbol: "mic.slash.fill"
            )
        case "com.elgato.obsstudio.replaybuffer":
            self = Self.replay(
                savesOnly: false,
                "짧게 누르면 버퍼를 시작하고, 이미 켜져 있으면 저장합니다. 길게 누르면 저장 없이 종료합니다.",
                difference: "원본은 짧게 눌러 끄지만, 여기서는 저장합니다. 누르기 시간은 ColaDeck 설정을 따릅니다."
            )
        case "com.elgato.obsstudio.replaybuffer.save":
            self = Self.replay(
                savesOnly: true,
                "리플레이를 저장합니다. 버퍼가 꺼져 있으면 저장 대신 버퍼를 시작합니다.",
                difference: "원본은 저장만 합니다. 길게 눌러 종료하는 기능은 끈 채로 가져옵니다."
            )
        default:
            self = Self.unknown(key)
        }
    }

    // MARK: - Original

    /// Says what the key was for. Uses only its type, a confirmed media number and the name of a plugin action,
    /// so no path, address, text or account from the profile can appear.
    static func original(_ key: ElgatoImport.Source.RawKey, environment: ElgatoImport.Environment) -> String {
        let id = key.action
        switch id {
        case ElgatoImport.Source.openFolder: return "폴더 열기"
        case ElgatoImport.Source.back: return "상위 폴더로 돌아가기"
        case "com.elgato.streamdeck.page.next": return "다음 페이지로 이동"
        case "com.elgato.streamdeck.page.previous": return "이전 페이지로 이동"
        case "com.elgato.streamdeck.system.openapp":
            return key.settings["long_press"] as? String == "quit" ? "짧게 앱 열기 · 길게 앱 종료" : "앱 열기"
        case "com.elgato.streamdeck.system.open": return "파일, 폴더, 앱 또는 주소 열기"
        case "com.elgato.streamdeck.system.website": return "웹사이트 열기"
        case "com.elgato.streamdeck.system.multimedia":
            return mediaAction(key.settings, environment).map { "미디어 · \(face(of: $0).label)" } ?? "미디어 키"
        case "com.elgato.streamdeck.system.text": return "텍스트 입력"
        case "com.elgato.discord.mute": return "Discord · 음소거"
        case "com.elgato.discord.deafen": return "Discord · 듣기 차단"
        case "com.elgato.discord.pushto.talk": return "Discord · 눌러서 말하기"
        case "com.elgato.discord.pushto.mute": return "Discord · 눌러서 음소거"
        case "com.elgato.obsstudio.replaybuffer": return "OBS · 리플레이 버퍼 켜고 끄기"
        case "com.elgato.obsstudio.replaybuffer.save": return "OBS · 리플레이 저장"
        default: break
        }
        if id.hasPrefix("com.elgato.streamdeck.multiactions") { return "다중 동작" }
        if id.hasPrefix("com.elgato.streamdeck.system.hotkey") { return "단축키" }
        if id.hasPrefix("com.elgato.streamdeck.page.") || id.hasPrefix("com.elgato.streamdeck.profile.") {
            return "페이지·프로필 이동"
        }
        if id.hasPrefix("com.elgato.discord.") { return "Discord 동작" }
        if id.hasPrefix("com.elgato.obsstudio.") { return "OBS 동작" }
        let name = ElgatoImport.Text.clean(key.name, limit: 40)
        return name.isEmpty ? "플러그인 동작" : "플러그인 동작 · \(name)"
    }

    // MARK: - Navigation

    private static func back(at index: Int, _ place: Place) -> Self {
        guard case .folder = place else { return .unsupported("뒤로", "페이지에는 돌아갈 상위 폴더가 없습니다.") }
        guard index == 0 else { return .unsupported("뒤로", "뒤로 키는 폴더의 1번 키에만 둘 수 있습니다.") }
        return .ready(.back, "이전 화면으로 돌아갑니다.", label: "뒤로", symbol: "chevron.left")
    }

    /// Imported pages follow the existing ones, and page keys go around all of them. So a key at
    /// either end of the profile leaves it, which nobody asked for.
    private static func turn(forward: Bool, _ place: Place) -> Self {
        let label = forward ? "다음" : "이전", symbol = forward ? "chevron.right" : "chevron.left"
        let action: KeyAction = forward ? .nextPage : .previousPage
        let warning: String
        switch place {
        case .page(isFirst: _, isLast: false) where forward, .page(isFirst: false, isLast: _) where !forward:
            return .ready(.action(action, suppressesLong: false), "가져온 \(label) 페이지로 이동합니다.",
                          label: label, symbol: symbol)
        case .page:
            warning = forward ? "가져온 마지막 페이지라서, 다음은 보드의 첫 페이지입니다."
                : "가져온 첫 페이지라서, 이전은 기존 보드의 페이지입니다."
        case .folder:
            warning = "폴더를 나가 \(label) 페이지로 이동하며, 기존 보드의 페이지일 수 있습니다."
        }
        return .review(action, caption: "페이지 이동", "보드의 \(label) 페이지로 이동합니다.",
                       reasons: [.init(.behaviorChange, warning, legacy: .difference)],
                       label: label, symbol: symbol)
    }

    // MARK: - Targets on this Mac

    static func app(_ settings: [String: Any], _ environment: ElgatoImport.Environment) -> Self {
        guard hasNoArguments(settings) else { return argumentsRefused }
        guard isTrue(settings["is_bundle"]), let path = settings["bundle_path"] as? String,
              LocalAction.app(path).isValid, ElgatoImport.Text.isPlain(path)
        else { return .unsupported("앱 형식", "일반 앱(.app)의 절대 경로가 아니어서 가져오지 않습니다.") }
        return launch(path, settings: settings, longPress: settings["long_press"], environment)
    }

    static func open(_ settings: [String: Any], _ environment: ElgatoImport.Environment) -> Self {
        guard hasNoArguments(settings) else { return argumentsRefused }
        let target = unquoted(settings["path"] as? String ?? "")
        if isWebAddress(target) { return web(target) }
        // Checked before looking at the disk, so nothing else ever gets there.
        guard LocalAction.folder(target).isValid, !target.contains("\""), ElgatoImport.Text.isPlain(target) else {
            return .unsupported("열기 대상", "단순한 절대 경로와 http(s) 주소만 가져올 수 있습니다.")
        }
        if LocalAction.app(target).isValid {
            return launch(target, settings: settings, longPress: nil, environment)
        }
        let name = (target as NSString).lastPathComponent
        switch environment.inspect(target) {
        case .file? where LocalAction.file(target).isValid:
            return .review(.local(.file(target)), caption: "파일 열기", "기본 앱으로 파일 열기 · \(target)",
                           reasons: [.init(.targetCheck, "열 파일의 경로를 확인하세요.")],
                           label: name, symbol: "doc.fill")
        case .folder?:
            return .review(.local(.folder(target)), caption: "폴더 열기", "Finder 폴더 열기 · \(target)",
                           reasons: [.init(.targetCheck, "열 폴더의 경로를 확인하세요.")],
                           label: name, symbol: "folder")
        default:
            return targetRefused
        }
    }

    static func website(_ settings: [String: Any]) -> Self {
        if let value = settings["openInBrowser"], !isTrue(value) {
            return .unsupported("웹 요청", "브라우저를 열지 않고 요청만 보내는 동작은 가져오지 않습니다.")
        }
        return web(unquoted(settings["path"] as? String ?? ""))
    }

    static func acceptsDraftAddress(_ address: String) -> Bool {
        web(address).status == .review
    }

    private static func web(_ address: String) -> Self {
        guard isWebAddress(address), LocalAction.url(address).isValid else {
            return .unsupported("웹 주소", "계정 정보가 없는 올바른 http(s) 주소만 가져올 수 있습니다.")
        }
        let plain = (address.removingPercentEncoding ?? address).lowercased()
        let secrets = ["token", "secret", "passw", "apikey", "api_key", "api-key", "auth=", "signature", "webhook"]
        guard !secrets.contains(where: { plain.contains($0) }) else {
            return .unsupported("비밀 값 의심", "주소에 토큰이나 암호로 보이는 값이 있어 가져오지 않습니다.")
        }
        // Persist origins only: paths, queries and fragments can all carry keys, signed links or login state.
        guard let path = URLComponents(string: address)?.percentEncodedPath, path.isEmpty || path == "/",
              !address.unicodeScalars.contains(where: { "?#%@\\".unicodeScalars.contains($0) }), address.count <= 200 else {
            return .unsupported("주소 재지정", "경로나 추가 값이 있거나 긴 주소입니다. 비밀 값이 없는지 확인한 뒤 직접 지정하세요.")
        }
        return .review(.local(.url(address)), caption: "웹사이트", "기본 브라우저로 열기 · \(address)",
                       reasons: [.init(.targetCheck, "브라우저에서 열 주소를 확인하세요.")],
                       label: URL(string: address)?.host() ?? "웹사이트", symbol: "globe")
    }

    static func media(_ settings: [String: Any], _ environment: ElgatoImport.Environment) -> Self {
        guard let action = mediaAction(settings, environment) else {
            return Self(status: .unsupported, plan: .draft(.media(nil)), caption: "미지원: 미디어 키",
                        after: "미디어 동작을 고르고 승인해야 실행할 수 있습니다.",
                        reasons: [.init(.unsupported, "원본 미디어 동작을 확인할 수 없습니다. 직접 선택하세요.", legacy: .missing)],
                        label: nil, symbol: "playpause.fill")
        }
        let face = Self.face(of: action)
        if action == .volumeUp || action == .volumeDown {
            return .review(.local(.media(action)), caption: "음량 조절", "시스템 \(face.label) · 한 번에 5%p씩",
                           reasons: [.init(.behaviorChange, "원래 키와 조절 폭이 다를 수 있습니다.", legacy: .difference)],
                           label: face.label, symbol: face.symbol)
        }
        return .ready(.action(.local(.media(action)), suppressesLong: false), "미디어 · \(face.label)",
                      label: face.label, symbol: face.symbol)
    }

    private static func mediaAction(_ settings: [String: Any],
                                    _ environment: ElgatoImport.Environment) -> MediaAction? {
        guard let value = settings["actionIdx"], !isBoolean(value), let index = value as? Int else { return nil }
        return environment.media[index]
    }

    private static func face(of action: MediaAction) -> (label: String, symbol: String) {
        switch action {
        case .playPause: ("재생·일시정지", "playpause.fill")
        case .previous: ("이전 곡", "backward.fill")
        case .next: ("다음 곡", "forward.fill")
        case .volumeUp: ("음량 높이기", "speaker.wave.3.fill")
        case .volumeDown: ("음량 낮추기", "speaker.wave.1.fill")
        case .mute: ("음소거", "speaker.slash.fill")
        }
    }

    private static func launch(_ path: String, settings: [String: Any], longPress: Any?,
                               _ environment: ElgatoImport.Environment) -> Self {
        let original = path.hasSuffix("/") ? String(path.dropLast()) : path
        let bundleID = settings["bundle_id"] as? String
        if settings["bundle_id"] != nil {
            guard let bundleID, ShortcutTarget.validBundleID(bundleID) else {
                return .unsupported("앱 식별자", "원본의 앱 식별자를 확인할 수 없습니다.")
            }
        }
        let target: AppTarget
        switch ElgatoImport.AppLink.resolve(original, bundleID: bundleID, environment) {
        case .success(let found): target = found
        case .failure(.ambiguous):
            return .unsupported("앱 후보 중복", "같은 식별자의 앱이 여러 개입니다. 가져온 뒤 직접 지정하세요.")
        case .failure(.mismatch):
            return .unsupported("앱 불일치", "원본과 앱의 식별자가 다릅니다. 가져온 뒤 직접 지정하세요.")
        case .failure(.unavailable):
            return .unsupported("앱 확인 불가", "앱이 없거나 실행 대상을 검증할 수 없습니다. 가져온 뒤 직접 지정하세요.")
        }
        let quit = longPress as? String == "quit"
        let moved = original != target.path
        var reasons: [ElgatoImport.Reason] = []
        if moved {
            reasons.append(.init(.targetCheck, "원래 경로에 앱이 없습니다. 새 경로를 확인하세요. 원래 경로 \(original)",
                                 legacy: .difference))
        } else {
            reasons.append(.init(.targetCheck, "앱 경로와 식별자를 확인하세요."))
        }
        switch longPress as? String {
        case "quit"?, ""?, "none"?: break
        case nil where longPress == nil || longPress is NSNull: break
        default: reasons.append(.init(.actionLoss, "길게 누르기 설정은 가져오지 않습니다.", legacy: .missing))
        }
        let link = ElgatoImport.AppLink(original: original, target: target, quit: quit)
        let name = ((target.path as NSString).lastPathComponent as NSString).deletingPathExtension
        let action = quit ? "짧게 열기 · 길게 같은 앱에 정상 종료 요청" : "앱 열기"
        let destination = moved ? "새 경로" : "대상"
        return Self(status: .review, plan: .app(link), caption: "미승인: 앱 실행",
                    after: "\(action) · \(destination) \(target.path) · \(target.bundleID)",
                    reasons: reasons, label: name, symbol: "app.fill")
    }

    private static var argumentsRefused: Self {
        .unsupported("실행 인수", "실행 인수가 있는 동작은 가져오지 않습니다.")
    }

    private static var targetRefused: Self {
        .unsupported("대상 확인 불가", "대상이 없거나, 읽을 수 없거나, 스크립트처럼 안전하게 열 수 없는 항목입니다.")
    }

    // MARK: - Services

    private static func discord(_ action: DiscordAction, _ label: String, _ effect: String, symbol: String) -> Self {
        .review(.discord(DiscordBinding(action)), caption: "Discord", effect,
                reasons: [
                    .init(.behaviorChange, "ColaDeck의 Discord 기능으로 바꿉니다. Discord PTB만 지원하며 꺼져 있으면 첫 누름에는 앱만 엽니다.",
                          legacy: .difference),
                    .init(.connection, "계정과 설정은 가져오지 않습니다. ColaDeck에서 따로 연결하세요.", legacy: .missing),
                ],
                label: label, symbol: symbol)
    }

    private static func replay(savesOnly: Bool, _ effect: String, difference: String) -> Self {
        .review(.obs(.buffer), suppressesLong: savesOnly, caption: "OBS 리플레이", effect,
                reasons: [
                    .init(.behaviorChange, "\(difference) OBS가 꺼져 있으면 첫 누름은 OBS를 실행합니다.",
                          legacy: .difference),
                    .init(.connection, "OBS 연결 정보는 가져오지 않습니다. ColaDeck에서 따로 연결하세요.", legacy: .missing),
                ],
                label: savesOnly ? "리플레이 저장" : "리플레이 버퍼", symbol: "arrow.triangle.2.circlepath")
    }

    // MARK: - Everything else

    private static func unknown(_ key: ElgatoImport.Source.RawKey) -> Self {
        let id = key.action
        if id.hasPrefix("com.elgato.streamdeck.multiactions") {
            return .unsupported("다중 동작", "안에 든 동작도 가져오지 않습니다. ColaDeck에서 다중 동작을 새로 만드세요.")
        }
        if id.hasPrefix("com.elgato.streamdeck.system.hotkey") {
            return .unsupported("단축키", "단축키는 자동으로 옮기지 않습니다. ColaDeck에서 직접 녹화하세요.")
        }
        if id == "com.elgato.streamdeck.system.text" {
            return .unsupported("텍스트 입력", "입력할 텍스트에 비밀 값이 있을 수 있어 가져오지 않습니다.")
        }
        if id.hasPrefix("com.elgato.streamdeck.page.") || id.hasPrefix("com.elgato.streamdeck.profile.") {
            return .unsupported("이동 동작", "이 이동 방식은 ColaDeck에서 지원하지 않습니다.")
        }
        if id.hasPrefix("com.elgato.discord.") {
            return .unsupported("Discord 동작", "이 Discord 동작은 ColaDeck에서 지원하지 않습니다.")
        }
        if id.hasPrefix("com.elgato.obsstudio.") {
            return .unsupported("OBS 동작", "이 OBS 동작은 자동으로 옮기지 않습니다.")
        }
        return .unsupported("플러그인", "지원하지 않는 동작입니다.")
    }

    // MARK: - Settings

    static func isBoolean(_ value: Any?) -> Bool {
        (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
    }

    /// Only a real `true`, not the number 1.
    private static func isTrue(_ value: Any?) -> Bool {
        isBoolean(value) && (value as? NSNumber)?.boolValue == true
    }

    private static func hasNoArguments(_ settings: [String: Any]) -> Bool {
        guard let value = settings["args"], !(value is NSNull) else { return true }
        return (value as? String)?.isEmpty == true || (value as? [Any])?.isEmpty == true
    }

    /// Stream Deck often stores paths in quotes. Only one pair around everything is removed.
    private static func unquoted(_ text: String) -> String {
        guard text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") else { return text }
        return String(text.dropFirst().dropLast())
    }

    private static func isWebAddress(_ text: String) -> Bool {
        let start = text.prefix(8).lowercased()
        return start.hasPrefix("http://") || start == "https://"
    }
}

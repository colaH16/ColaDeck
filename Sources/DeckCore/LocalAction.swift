import Foundation

public enum MediaAction: String, Codable, Hashable, Sendable, CaseIterable {
    case playPause, previous, next, volumeUp, volumeDown, mute
}

/// Something a key does on this Mac. Paths are absolute. Never holds arguments or commands.
public enum LocalAction: Codable, Hashable, Sendable {
    /// Existing layouts and multi-action launch steps keep their original path semantics.
    case app(String)
    case openApp(AppTarget)
    case quit(AppTarget)
    case file(String)
    case folder(String)
    case url(String)
    case media(MediaAction)
    case shortcut(ShortcutBinding)

    /// Syntax only. Does not look at the file system, so a missing target stays valid.
    public var isValid: Bool {
        switch self {
        case .app(let path):
            Self.validPath(path) && (path as NSString).pathExtension.lowercased() == "app"
        case .openApp(let target), .quit(let target): target.isValid
        case .file(let path): Self.validPath(path) && !path.hasSuffix("/")
        case .folder(let path): Self.validPath(path)
        case .url(let text): Self.validURL(text)
        case .media: true
        case .shortcut(let binding): binding.isValid
        }
    }

    private static func validPath(_ path: String) -> Bool {
        let slash = UInt8(ascii: "/")
        guard path.utf8.first == slash, path.utf8.count < 1024,
              path.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control })
        else { return false }
        var parts = path.utf8.dropFirst().split(separator: slash, omittingEmptySubsequences: false)
        // Directory URLs may end in a slash.
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts.allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
        }
    }

    private static func validURL(_ text: String) -> Bool {
        guard text.utf8.count <= 2048, text.unicodeScalars.allSatisfy(allowedInURL), validEscapes(text),
              let mark = text.range(of: "://"),
              ["http", "https"].contains(text[..<mark.lowerBound].lowercased()),
              let host = checkedHost(text[mark.upperBound...].prefix(while: { !"/?#".contains($0) })),
              let url = URL(string: text), url.user == nil, url.password == nil,
              let parsed = url.host() else { return false }
        // Both parsers must agree on where the request goes.
        return parsed.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased() == host.lowercased()
    }

    /// Rejects spaces, controls and invisible formatting such as text direction overrides.
    private static func allowedInURL(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator: false
        default: scalar != "\\"
        }
    }

    private static func validEscapes(_ text: String) -> Bool {
        text.utf8.split(separator: UInt8(ascii: "%"), omittingEmptySubsequences: false).dropFirst().allSatisfy {
            let code = $0.prefix(2)
            return code.count == 2 && code.allSatisfy { isDigit($0) || (97...102).contains($0 | 0x20) }
        }
    }

    /// The host without brackets or port. An `@` never passes, so credentials are refused here too.
    private static func checkedHost(_ authority: Substring) -> String? {
        guard authority.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        let name: Substring
        let rest: Substring
        if authority.hasPrefix("[") {
            guard let end = authority.firstIndex(of: "]") else { return nil }
            name = authority[..<end].dropFirst()
            rest = authority[end...].dropFirst()
            var address = in6_addr()
            guard !name.contains("%"), inet_pton(AF_INET6, String(name), &address) == 1 else { return nil }
        } else {
            let end = authority.firstIndex(of: ":") ?? authority.endIndex
            name = authority[..<end]
            rest = authority[end...]
            guard validName(name) else { return nil }
        }
        if !rest.isEmpty {
            let port = rest.dropFirst()
            guard rest.first == ":", port.utf8.allSatisfy(isDigit),
                  let number = Int(port), (1...65535).contains(number) else { return nil }
        }
        return String(name)
    }

    private static func validName(_ name: Substring) -> Bool {
        var labels = name.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count > 1, labels.last?.isEmpty == true { labels.removeLast() }
        guard name.utf8.count <= 253, let last = labels.last, labels.allSatisfy(validLabel) else { return false }
        // Browsers read a numeric last label as IPv4, including short, octal and hex forms.
        guard last.utf8.allSatisfy(isDigit) || last.lowercased().hasPrefix("0x") else { return true }
        return labels.count == 4 && labels.allSatisfy { label in
            UInt8(label).map { String($0) == label } ?? false
        }
    }

    private static func validLabel(_ label: Substring) -> Bool {
        guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-" else { return false }
        return label.utf8.allSatisfy { byte in
            isDigit(byte) || byte == UInt8(ascii: "-") || (97...122).contains(byte | 0x20)
        }
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
}

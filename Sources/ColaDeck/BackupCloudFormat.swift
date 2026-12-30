import CryptoKit
import Foundation

/// The icon key is scoped to an export folder and password. Recover it once per manifest, not per image.
struct BackupCloudSecret: Sendable {
    static let size = 32

    let encryption: SymmetricKey
    let naming: SymmetricKey

    init(_ key: Data) throws {
        guard key.count == Self.size else { throw BackupArchiveError.invalid }
        let input = SymmetricKey(data: key)
        func derived(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: input, info: Data("ColaDeck cloud 1 \(purpose)".utf8),
                                   outputByteCount: 32)
        }
        encryption = derived("icon encryption")
        naming = derived("icon name")
    }

    static func random() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
}

/// AC-088. Automatic exports with icons. A manifest lists the digest and size of every icon, never a
/// file name. Names are computed, so a manifest cannot point outside its own `icons` folder.
///
/// Encrypted manifests use the envelope of `BackupDocument` with their own magic. Inside it are the
/// folder secret and the manifest. Plain manifests can only use plain icons, encrypted ones only
/// encrypted icons.
enum BackupCloudFormat {
    static let plain = Data("ColaDeck1C".utf8)
    static let sealed = Data("ColaDeck1F".utf8)
    private static let sealedBody = Data("ColaDeck1K".utf8)
    private static let icon = Data("ColaDeck1B".utf8)
    private static let sealedIcon = Data("ColaDeck1G".utf8)

    static let maxIcons = 10_000
    /// What the container adds to the JSON of an icon.
    private static let wrapper = Data(#"{"document":,"icons":[]}"#.utf8).count

    static func isManifest(_ data: Data) -> Bool { data.starts(with: plain) || data.starts(with: sealed) }

    // MARK: - Manifests

    static func body(_ document: Any, icons: [BackupIconReceipt], encrypted: Bool) throws -> Data {
        guard let list = try BackupIconFormat.parsed(JSONEncoder().encode(icons)) as? [Any] else {
            throw BackupArchiveError.invalid
        }
        return try BackupIconFormat.pack(document, list: list, magic: encrypted ? sealedBody : plain)
    }

    /// Checks the number of icons and their total size before any of them is read.
    static func unpack(_ body: Data, encrypted: Bool) throws -> (document: Any, icons: [BackupIconReceipt]) {
        let (document, list) = try BackupIconFormat.unpack(body, magic: encrypted ? sealedBody : plain)
        guard (1...maxIcons).contains(list.count),
              let icons = try? JSONDecoder().decode([BackupIconReceipt].self, from: BackupIconFormat.serialized(list)),
              icons.allSatisfy(\.isValid), Set(icons.map(\.digest)).count == icons.count
        else { throw BackupArchiveError.invalid }
        _ = try icons.reduce(0) { try BackupIconFormat.adding($0, $1.size) }
        return (document, icons)
    }

    static func seal(_ body: Data, key: Data, password: String?) throws -> Data {
        try BackupDocument.seal(key + body, password: password, magic: sealed)
    }

    static func unseal(_ data: Data, password: String?) throws -> (body: Data, key: Data) {
        let opened = try BackupDocument.unlock(data, password: password, magic: sealed)
        guard opened.authenticated, opened.data.count > BackupCloudSecret.size else { throw BackupArchiveError.invalid }
        return (Data(opened.data.dropFirst(BackupCloudSecret.size)), Data(opened.data.prefix(BackupCloudSecret.size)))
    }

    // MARK: - Icons

    /// The name of an encrypted icon is keyed. It reveals nothing about a known picture.
    static func name(_ receipt: BackupIconReceipt, secret: BackupCloudSecret?) -> String {
        guard let secret else { return receipt.name }
        let code = HMAC<SHA256>.authenticationCode(for: receipt.digest, using: secret.naming)
        return code.map { String(format: "%02x", $0) }.joined() + ".sealed"
    }

    static func encode(_ value: BackupIconFormat.Icon, secret: BackupCloudSecret?) throws -> Data {
        let packed = try BackupIconFormat.pack(value.value, list: [], magic: icon)
        guard let secret else { return packed }
        let box = try AES.GCM.seal(packed, using: secret.encryption,
                                   authenticating: context(name(value.receipt, secret: secret)))
        guard let combined = box.combined else { throw BackupArchiveError.invalid }
        return sealedIcon + combined
    }

    /// Never more than incompressible data with its container and encryption.
    static func fileLimit(_ receipt: BackupIconReceipt) -> Int { receipt.size + receipt.size / 100 + 8192 }

    static func decode(_ data: Data, as receipt: BackupIconReceipt, secret: BackupCloudSecret?) throws -> Any {
        var packed = data
        if let secret {
            guard data.starts(with: sealedIcon),
                  let box = try? AES.GCM.SealedBox(combined: data.dropFirst(sealedIcon.count)),
                  let opened = try? AES.GCM.open(box, using: secret.encryption,
                                                 authenticating: context(name(receipt, secret: secret)))
            else { throw BackupArchiveError.invalid }
            packed = opened
        }
        // The size is known, so a small file cannot make us expand more than that.
        let declared = packed.dropFirst(icon.count + SHA256.byteCount).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard packed.starts(with: icon), declared == receipt.size + wrapper else { throw BackupArchiveError.invalid }
        let (value, list) = try BackupIconFormat.unpack(packed, magic: icon)
        guard list.isEmpty, BackupIconReceipt(try BackupIconFormat.serialized(value)) == receipt else {
            throw BackupArchiveError.invalid
        }
        return value
    }

    /// Binds an encrypted icon to its name, so two intact files cannot be swapped.
    private static func context(_ name: String) -> Data { sealedIcon + Data(name.utf8) }
}

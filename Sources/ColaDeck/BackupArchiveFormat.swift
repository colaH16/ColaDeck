import CommonCrypto
import CryptoKit
import Foundation

enum BackupArchiveError: LocalizedError {
    case password, keychain, invalid, unsupported, storage

    var errorDescription: String? {
        switch self {
        case .password: "백업 암호를 확인하세요. 암호가 다르거나 파일이 손상되었습니다."
        case .keychain: "키체인에서 백업 암호를 사용할 수 없습니다."
        case .invalid: "백업 파일의 크기나 내용이 올바르지 않습니다."
        case .unsupported: "지원하지 않는 백업 형식입니다."
        case .storage: "백업 위치에 접근하거나 파일 저장을 확인할 수 없습니다."
        }
    }
}

/// Version 1. A plaintext checksum detects damage only. Origin is checked separately
/// against the private local catalog, including for password-protected files.
struct BackupDocument: Codable, Equatable {
    let id: UUID
    let date: Date
    let kind: BackupKind
    let payload: BackupPayload

    static let limit = 20 * 1024 * 1024
    private static let plain = Data("ColaDeck1P".utf8)
    private static let protected = Data("ColaDeck1E".utf8)
    private static let saltSize = 16

    /// The JSON of version 1, with every icon inline.
    func body() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(self)
    }

    /// Always self-contained. Without icons this is version 1 as before. Otherwise each distinct
    /// icon is stored once, and everything is compressed; see `BackupIconFormat`.
    func encode() throws -> Data {
        try payload.validate()
        let body = try body()
        let (stripped, icons) = try BackupIconFormat.split(body)
        let data: Data
        if icons.isEmpty {
            data = Self.plain + Data(SHA256.hash(data: body)) + body
        } else {
            data = try BackupIconFormat.encodePortable(stripped, icons: icons)
        }
        guard data.count <= Self.limit - 64, try Self.decode(data) == self else {
            throw BackupArchiveError.invalid
        }
        return data
    }

    /// Reads self-contained files only. A local snapshot with shared icons is unsupported here, so
    /// neither an imported nor an encrypted file can make the archive look up its blobs.
    static func decode(_ data: Data) throws -> Self {
        if data.starts(with: BackupIconFormat.portable) { return try parse(BackupIconFormat.portableBody(data)) }
        guard data.starts(with: plain) else { throw BackupArchiveError.unsupported }
        let body = data.dropFirst(plain.count + SHA256.byteCount)
        guard data.dropFirst(plain.count).prefix(SHA256.byteCount).elementsEqual(SHA256.hash(data: body))
        else { throw BackupArchiveError.invalid }
        return try parse(body)
    }

    static func parse(_ body: Data) throws -> Self {
        guard let result = try? JSONDecoder().decode(Self.self, from: body),
              (0...253402300799).contains(result.date.timeIntervalSince1970)
        else { throw BackupArchiveError.invalid }
        try result.payload.validate()
        return result
    }

    static func seal(_ data: Data, password: String?) throws -> Data {
        var salt = Data(count: saltSize)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, saltSize, $0.baseAddress!) }) == errSecSuccess
        else { throw BackupArchiveError.storage }
        let key = try key(password, salt: salt)
        let box = try AES.GCM.seal(data, using: key, authenticating: protected)
        guard let combined = box.combined,
              try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: key, authenticating: protected) == data
        else { throw BackupArchiveError.invalid }
        return protected + salt + combined
    }

    static func open(_ data: Data, password: String?) throws -> Data {
        try unlock(data, password: password).data
    }

    /// `authenticated` is true only when the password opened an encrypted envelope.
    /// A password supplied for a plain file proves nothing.
    static func unlock(_ data: Data, password: String?) throws -> (data: Data, authenticated: Bool) {
        guard data.starts(with: protected) else { return (data, false) }
        let contents = data.dropFirst(protected.count)
        let salt = contents.prefix(saltSize)
        guard salt.count == saltSize,
              let box = try? AES.GCM.SealedBox(combined: contents.dropFirst(saltSize)),
              let result = try? AES.GCM.open(box, using: key(password, salt: salt), authenticating: protected)
        else { throw BackupArchiveError.password }
        return (result, true)
    }

    // PBKDF2-HMAC-SHA256. Work factor and algorithm are fixed by the file version,
    // never read from an untrusted input. Each copy gets a new random salt and nonce.
    private static func key(_ password: String?, salt: Data) throws -> SymmetricKey {
        guard let password, !password.isEmpty else { throw BackupArchiveError.password }
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { out in
            salt.withUnsafeBytes { raw in
                password.withCString { string in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), string, password.utf8.count,
                        raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                        out.bindMemory(to: UInt8.self).baseAddress, out.count)
                }
            }
        }
        guard status == kCCSuccess else { throw BackupArchiveError.password }
        return SymmetricKey(data: bytes)
    }
}

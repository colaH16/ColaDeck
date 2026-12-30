import Foundation
import Security

public enum PeerRequirement {
    /// Requirement for `peerID`, signed by the same Developer ID team as this process.
    /// Throws unless this process itself is validly signed that way as `ownID`.
    public static func forPeer(_ peerID: String, ownID: String) throws -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(
                  staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info
              ) == errSecSuccess,
              let values = info as? [String: Any],
              // Missing on ad hoc signatures.
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              let own = text(identifier: ownID, team: team),
              let peer = text(identifier: peerID, team: team)
        else { throw DeckGuardError.untrustedSignature }

        // The team above is only a claim until the running code satisfies it.
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(own as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        else { throw DeckGuardError.untrustedSignature }
        return peer
    }

    /// Nil unless both values are safe to embed in a requirement.
    package static func text(identifier: String, team: String) -> String? {
        let upper = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard team.count == 10, team.allSatisfy(upper.contains),
              identifier == DeckGuard.appID || identifier == DeckGuard.helperID else { return nil }
        // The two fields mark the Developer ID intermediate and leaf certificates.
        return "anchor apple generic and identifier \"\(identifier)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(team)\""
    }
}

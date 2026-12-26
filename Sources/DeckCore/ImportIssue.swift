/// Why an imported key does nothing. Set only by an import, and never guessed from a key's captions.
/// Holds no detail from the profile.
public enum ImportIssue: String, Codable, Sendable {
    /// ColaDeck has no safe equivalent for the original action.
    case unsupported
    /// The action could have been imported, but the user did not approve it.
    case unapproved
}

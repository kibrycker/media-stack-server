import CryptoKit
import Foundation

/// One component release advertised by the signed update manifest.
struct ComponentUpdate: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var version: String
    var url: String
    var sha256: String
    var sizeBytes: Int?
    var minimumAppVersion: String?
    var channel: UpdateChannel?
    var requires: [String: String]
    var releaseNotesURL: String?

    var componentID: ComponentID { ComponentID(id) }

    init(
        id: String,
        version: String,
        url: String,
        sha256: String,
        sizeBytes: Int? = nil,
        minimumAppVersion: String? = nil,
        channel: UpdateChannel? = nil,
        requires: [String: String] = [:],
        releaseNotesURL: String? = nil
    ) {
        self.id = id
        self.version = version
        self.url = url
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.minimumAppVersion = minimumAppVersion
        self.channel = channel
        self.requires = requires
        self.releaseNotesURL = releaseNotesURL
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        version = try container.decode(String.self, forKey: .version)
        url = try container.decode(String.self, forKey: .url)
        sha256 = try container.decode(String.self, forKey: .sha256)
        sizeBytes = try container.decodeIfPresent(Int.self, forKey: .sizeBytes)
        minimumAppVersion = try container.decodeIfPresent(String.self, forKey: .minimumAppVersion)
        channel = try container.decodeIfPresent(UpdateChannel.self, forKey: .channel)
        requires = try container.decodeIfPresent([String: String].self, forKey: .requires) ?? [:]
        releaseNotesURL = try container.decodeIfPresent(String.self, forKey: .releaseNotesURL)
    }
}

/// Root document of the signed component update feed.
struct ComponentUpdateManifest: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var generatedAt: Date?
    var components: [ComponentUpdate]

    init(
        schemaVersion: Int = 1,
        generatedAt: Date? = nil,
        components: [ComponentUpdate]
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.components = components
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        generatedAt = try container.decodeIfPresent(Date.self, forKey: .generatedAt)
        components = try container.decodeIfPresent([ComponentUpdate].self, forKey: .components) ?? []
    }

    /// Canonical bytes signed by the release key. Sorted keys and no pretty
    /// printing are mandatory: the same payload must produce identical bytes
    /// on the signing machine and in the app.
    func canonicalData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

/// Signed envelope downloaded by the app.
struct SignedUpdateManifest: Codable, Sendable, Equatable {
    var manifest: ComponentUpdateManifest
    /// Base64 Ed25519 signature over `manifest.canonicalData()`.
    var signature: String
    var keyID: String?
}

enum UpdateManifestError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedSchema(Int)
    case invalidSignature
    case missingPublicKey
    case missingFeedURL
    case invalidSHA256(String)
    case invalidVersion(String)

    var errorDescription: String? {
        switch self {
        case let .unsupportedSchema(version):
            return MSLocalization.text(
                "Версия схемы манифеста обновлений \(version) не поддерживается.",
                "Update manifest schema version \(version) is not supported."
            )
        case .invalidSignature:
            return MSLocalization.text(
                "Подпись манифеста обновлений недействительна.",
                "The update manifest signature is invalid."
            )
        case .missingPublicKey:
            return MSLocalization.text(
                "Публичный ключ обновлений не настроен.",
                "The update public key is not configured."
            )
        case .missingFeedURL:
            return MSLocalization.text(
                "Адрес канала обновлений не настроен.",
                "The update feed URL is not configured."
            )
        case let .invalidSHA256(value):
            return MSLocalization.text(
                "Некорректная контрольная сумма обновления: \(value)",
                "Invalid update checksum: \(value)"
            )
        case let .invalidVersion(value):
            return MSLocalization.text(
                "Некорректная версия обновления: \(value)",
                "Invalid update version: \(value)"
            )
        }
    }
}

/// Ed25519 verification and SHA-256 helpers used by the update pipeline.
enum UpdateSignature {
    static func verify(
        manifest: ComponentUpdateManifest,
        signatureBase64: String,
        publicKeyBase64: String
    ) -> Bool {
        guard let publicKeyData = Data(base64Encoded: publicKeyBase64),
              let signatureData = Data(base64Encoded: signatureBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(
                  rawRepresentation: publicKeyData
              ) else { return false }
        guard let payload = try? manifest.canonicalData() else { return false }
        return publicKey.isValidSignature(signatureData, for: payload)
    }

    static func verify(
        _ envelope: SignedUpdateManifest,
        publicKeyBase64: String?
    ) throws {
        guard envelope.manifest.schemaVersion == 1 else {
            throw UpdateManifestError.unsupportedSchema(envelope.manifest.schemaVersion)
        }
        guard let publicKeyBase64, !publicKeyBase64.isEmpty else {
            throw UpdateManifestError.missingPublicKey
        }
        guard verify(
            manifest: envelope.manifest,
            signatureBase64: envelope.signature,
            publicKeyBase64: publicKeyBase64
        ) else {
            throw UpdateManifestError.invalidSignature
        }
        for update in envelope.manifest.components {
            guard isSHA256(update.sha256) else {
                throw UpdateManifestError.invalidSHA256(update.sha256)
            }
            guard SemanticVersion(update.version) != nil else {
                throw UpdateManifestError.invalidVersion(update.version)
            }
        }
    }

    static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }

    static func sha256(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Parses ranges such as `>=4.0.0 <5.0.0` and `>=3.1,<4`.
struct VersionRange: Sendable, Equatable {
    struct Bound: Sendable, Equatable {
        var version: SemanticVersion
        var inclusive: Bool
    }

    var lower: Bound?
    var upper: Bound?
    var exact: SemanticVersion?

    init?(_ expression: String) {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let exact = SemanticVersion(trimmed) {
            self.exact = exact
            return
        }

        let tokens = trimmed
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return nil }

        var lower: Bound?
        var upper: Bound?
        for token in tokens {
            let (operatorText, versionText) = Self.split(token)
            guard let version = SemanticVersion(versionText) else { return nil }
            switch operatorText {
            case ">=", "=>":
                lower = Bound(version: version, inclusive: true)
            case ">":
                lower = Bound(version: version, inclusive: false)
            case "<=", "=<":
                upper = Bound(version: version, inclusive: true)
            case "<":
                upper = Bound(version: version, inclusive: false)
            case "=", "==":
                exact = version
            default:
                return nil
            }
        }
        self.lower = lower
        self.upper = upper
    }

    func allows(_ version: SemanticVersion) -> Bool {
        if let exact, version != exact { return false }
        if let lower {
            if lower.inclusive ? version < lower.version : version <= lower.version {
                return false
            }
        }
        if let upper {
            if upper.inclusive ? version > upper.version : version >= upper.version {
                return false
            }
        }
        return true
    }

    private static func split(_ token: String) -> (String, String) {
        for op in [">=", "<=", "==", "=>", "=<", ">", "<", "="] where token.hasPrefix(op) {
            return (op, String(token.dropFirst(op.count)))
        }
        return ("", token)
    }
}

struct BlockedUpdate: Sendable, Equatable, Identifiable {
    var update: ComponentUpdate
    var reasons: [String]

    var id: String { update.id }
}

/// Update that can be installed as part of a plan.
struct PlannedUpdate: Sendable, Equatable, Identifiable {
    var update: ComponentUpdate
    var fromVersion: String

    var id: String { update.id }
}

struct UpdatePlan: Sendable, Equatable {
    var updates: [PlannedUpdate]
    var blocked: [BlockedUpdate]
    var checkedAt: Date

    var hasUpdates: Bool { !updates.isEmpty }
}

/// Chooses component updates that are compatible with the app and with each
/// other. No network access happens here, which keeps the decision testable.
struct UpdatePlanner: Sendable {
    var appVersion: String
    var channel: UpdateChannel

    init(appVersion: String, channel: UpdateChannel = .stable) {
        self.appVersion = appVersion
        self.channel = channel
    }

    func plan(
        manifest: ComponentUpdateManifest,
        installedVersions: [String: String],
        checkedAt: Date = Date()
    ) -> UpdatePlan {
        let app = SemanticVersion(appVersion)

        var candidates: [ComponentUpdate] = []
        for update in manifest.components {
            guard update.channel == nil || update.channel == channel || channel == .beta else {
                continue
            }
            guard let version = SemanticVersion(update.version) else { continue }
            if let installed = installedVersions[update.id],
               let installedVersion = SemanticVersion(installed),
               version <= installedVersion {
                continue
            }
            candidates.append(update)
        }

        // Assume every candidate will be installed, then check each
        // requirement against that target map. A component is only accepted
        // when its own dependency set is satisfied in the same pass.
        var targetVersions = installedVersions
        for candidate in candidates {
            targetVersions[candidate.id] = candidate.version
        }

        var accepted: [ComponentUpdate] = []
        var blocked: [BlockedUpdate] = []
        for candidate in candidates {
            var reasons: [String] = []
            if let minimumApp = candidate.minimumAppVersion,
               let minimum = SemanticVersion(minimumApp),
               let app,
               app < minimum {
                reasons.append(
                    MSLocalization.text(
                        "Требуется приложение \(minimum) или новее (установлено \(appVersion)).",
                        "App \(minimum) or newer is required (installed \(appVersion))."
                    )
                )
            }
            for (dependency, expression) in candidate.requires.sorted(by: { $0.key < $1.key }) {
                guard let range = VersionRange(expression) else {
                    reasons.append(MSLocalization.text(
                        "Некорректное ограничение \(dependency) \(expression).",
                        "Invalid constraint \(dependency) \(expression)."
                    ))
                    continue
                }
                guard let target = targetVersions[dependency],
                      let version = SemanticVersion(target) else {
                    reasons.append(MSLocalization.text(
                        "Не указана версия зависимого компонента \(dependency).",
                        "The version of dependency \(dependency) is not specified."
                    ))
                    continue
                }
                if !range.allows(version) {
                    reasons.append(
                        MSLocalization.text(
                        "\(dependency) \(target) не подходит под \(expression); "
                            + "обновите компоненты вместе.",
                        "\(dependency) \(target) does not satisfy \(expression); "
                            + "update the components together."
                    )
                    )
                }
            }
            if reasons.isEmpty {
                accepted.append(candidate)
            } else {
                blocked.append(BlockedUpdate(update: candidate, reasons: reasons))
            }
        }

        let acceptedIDs = Set(accepted.map(\.id))
        var acceptedTargets = installedVersions
        for candidate in accepted {
            acceptedTargets[candidate.id] = candidate.version
        }
        // A component may have been accepted because a candidate that is now
        // blocked provided the required version. Re-check with accepted only.
        accepted = accepted.filter { candidate in
            candidate.requires.allSatisfy { dependency, expression in
                guard let range = VersionRange(expression),
                      let raw = acceptedTargets[dependency],
                      let version = SemanticVersion(raw) else { return false }
                return range.allows(version)
            }
        }
        let finalIDs = Set(accepted.map(\.id))
        for candidate in candidates where acceptedIDs.contains(candidate.id)
            && !finalIDs.contains(candidate.id) {
            blocked.append(
                BlockedUpdate(
                    update: candidate,
                    reasons: [MSLocalization.text(
                        "Зависимости не будут обновлены в этом плане.",
                        "Dependencies will not be updated by this plan."
                    )]
                )
            )
        }

        let updates = accepted.compactMap { candidate -> PlannedUpdate? in
            guard let from = installedVersions[candidate.id] else { return nil }
            return PlannedUpdate(update: candidate, fromVersion: from)
        }
        return UpdatePlan(
            updates: updates.sorted { $0.id < $1.id },
            blocked: blocked.sorted { $0.id < $1.id },
            checkedAt: checkedAt
        )
    }
}

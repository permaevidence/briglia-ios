import BrigliaLink
import Foundation

/// The optional schema-1 status extension. A bad field drops just this
/// extension. The ordinary status and the old update line remain usable.
struct UpdateBlock: Equatable, Sendable, Decodable {
    enum Assistant: String, Decodable, Sendable { case `default`, other }
    enum Check: String, Decodable, Sendable { case ok, failed, off, none }
    enum Kind: String, Decodable, Sendable {
        case managed, none
        case legacyHost = "legacy_host"
        case hostUnreported = "host_unreported"
    }
    enum Security: String, Decodable, Sendable { case critical, fixes, none, unknown }
    struct Latest: Equatable, Sendable, Decodable {
        var version: String
        var security: Security
    }
    struct CLI: Equatable, Sendable, Decodable {
        var version: String
        var latest: Latest?
        var check: Check
        var checkedAt: Int64?
    }
    struct Offer: Equatable, Sendable, Decodable { var version: String }
    struct App: Equatable, Sendable, Decodable {
        var kind: Kind
        var version: String?
        var offer: Offer?
        var check: Check
        var checkedAt: Int64?
    }
    struct Step: Equatable, Sendable, Decodable {
        enum Part: String, Decodable, Sendable { case cli, app }
        var kind: Part
        // Future states and outcomes are valid codes, never display text.
        var state: String
        var outcome: String?
        var stepGen: Int64

        var terminal: Bool { ["done", "failed", "cancelled", "revoked", "superseded"].contains(state) }
    }
    struct Intent: Equatable, Sendable, Decodable {
        enum Waiting: String, Decodable, Sendable { case free, host }
        var id: String
        var steps: [Step]
        var outcome: String?
        var waitingFor: Waiting?

        var valid: Bool {
            UpdateBlock.hex(id) && steps.count <= 2 && UpdateBlock.word(outcome)
                && steps.allSatisfy { $0.stepGen >= 0 && UpdateBlock.word($0.state) && UpdateBlock.word($0.outcome) }
        }
    }

    var schema: Int
    var assistant: Assistant
    var token: String?
    var upgradeToken: String?
    var generation: Int64?
    var cli: CLI
    var app: App
    var active: Intent?
    var settled: Intent?
    var canUpdate: Bool
    var canCancel: Bool

    static func hex(_ value: String, length: Int = 32) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func word(_ value: String?) -> Bool {
        guard let value else { return true }
        return (1...32).contains(value.count) && !value.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }
    }

    static func read(_ value: LinkJSON?) -> Self? {
        guard let value, value.member("schema")?.integerValue == 1 else { return nil }
        let bytes = value.encoded().utf8
        // Nullable fields are present as null. Only settled is omitted
        // altogether in a normal snapshot.
        guard bytes.count <= 768,
              ["token", "upgrade_token", "generation", "active"].allSatisfy({ value.member($0) != nil }),
              let cli = value.member("cli"), cli.member("latest") != nil, cli.member("checked_at") != nil,
              let app = value.member("app"), app.member("version") != nil,
              app.member("offer") != nil, app.member("checked_at") != nil else { return nil }
        for name in ["active", "settled"] {
            guard let intent = value.member(name), intent != .null else { continue }
            guard intent.member("outcome") != nil, intent.member("waiting_for") != nil,
                  let steps = intent.member("steps")?.arrayValue,
                  steps.allSatisfy({ $0.member("outcome") != nil }) else { return nil }
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let block = try? decoder.decode(Self.self, from: Data(bytes)),
              word(block.cli.version), word(block.cli.latest?.version), word(block.app.version), word(block.app.offer?.version),
              (block.generation ?? 0) >= 0, (block.cli.checkedAt ?? 0) >= 0, (block.app.checkedAt ?? 0) >= 0,
              block.token.map({ hex($0, length: 16) }) != false, block.upgradeToken.map({ hex($0) }) != false,
              !block.canUpdate || (block.token != nil && block.upgradeToken != nil),
              block.active?.valid != false, block.settled?.valid != false,
              block.active == nil || block.settled == nil,
              !block.canCancel || block.active != nil else { return nil }
        return block
    }
}

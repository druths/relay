import Foundation

struct Session: Codable, Identifiable, Equatable {
    let sessionId: String
    let agentId: String
    var agentName: String
    var status: String
    var createdAt: String
    var lastActive: String
    var name: String?
    var summary: String?
    var labels: [String]
    var hasUnread: Bool
    var starred: Bool
    /// External-system session ids keyed by provider name. For ark this is
    /// the server-side session id used by `post_to_session` and cron entries.
    var providerState: [String: String]
    /// Optional ark project binding. `projectServerId` is the normalized base
    /// URL of the ark backend hosting `projectId` (both nil when not bound).
    var projectId: String?
    var projectServerId: String?
    /// Search results only: the best-matching message, as plain and
    /// highlighted runs. Nil when only the title/summary matched.
    var match: SessionSearchMatch?

    var id: String { sessionId }

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case agentId = "agent_id"
        case agentName = "agent_name"
        case status
        case createdAt = "created_at"
        case lastActive = "last_active"
        case name
        case summary
        case labels
        case hasUnread = "has_unread"
        case starred
        case providerState = "provider_state"
        case projectId = "project_id"
        case projectServerId = "project_server_id"
        case match
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        agentId = try container.decode(String.self, forKey: .agentId)
        agentName = try container.decode(String.self, forKey: .agentName)
        status = try container.decode(String.self, forKey: .status)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        lastActive = try container.decode(String.self, forKey: .lastActive)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        labels = try container.decodeIfPresent([String].self, forKey: .labels) ?? []
        hasUnread = try container.decodeIfPresent(Bool.self, forKey: .hasUnread) ?? false
        starred = try container.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        providerState = try container.decodeIfPresent([String: String].self, forKey: .providerState) ?? [:]
        projectId = try container.decodeIfPresent(String.self, forKey: .projectId)
        projectServerId = try container.decodeIfPresent(String.self, forKey: .projectServerId)
        match = try container.decodeIfPresent(SessionSearchMatch.self, forKey: .match)
    }
}

/// Why a session matched a search: a snippet of its best-matching
/// message, split into plain and highlighted runs.
struct SessionSearchMatch: Codable, Equatable {
    struct Segment: Codable, Equatable {
        let text: String
        let hit: Bool
    }

    let messageId: String
    let role: String
    let createdAt: String
    let segments: [Segment]

    enum CodingKeys: String, CodingKey {
        case messageId = "message_id"
        case role
        case createdAt = "created_at"
        case segments
    }
}

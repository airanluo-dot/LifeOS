import Foundation

/// Owner-only, lightweight projection. Identity remains the pinned revision, never a filename or a path.
public struct AtlasItem: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID { ref.object }
    public let ref: Reference
    public let title: String
    public let kind: String
    public let space: Space
    public let parent: UUID?
    public let occurredMS: Int64?
    public let recordedMS: Int64

    public init(ref: Reference, title: String, kind: String, space: Space = .personal,
                parent: UUID? = nil, occurredMS: Int64? = nil, recordedMS: Int64) {
        self.ref = ref
        self.title = title
        self.kind = kind
        self.space = space
        self.parent = parent
        self.occurredMS = occurredMS
        self.recordedMS = recordedMS
    }
}

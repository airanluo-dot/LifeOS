import Foundation

/// An additional restriction on a reviewed selection. Links and provenance cannot
/// be used to move derived material into a space unavailable to this worker.
public struct ScopedSelection: Encodable, Sendable, Equatable {
    public let inputs: [Reference]
    public let spaces: [Space]

    public init(_ inputs: [Reference], spaces: [Space]) {
        self.inputs = inputs
        self.spaces = spaces
    }
}

/// Unlike a change's own base, the unmodified prerequisites must remain live
/// both before and after the command. Omitted for legacy v1 request fingerprints.
public struct CommitConstraints: Encodable, Sendable, Equatable {
    public let current: [Reference]
    public let selections: [ScopedSelection]
    public let absent: [UUID]

    public init(current: [Reference] = [], selections: [ScopedSelection] = [], absent: [UUID] = []) {
        self.current = current
        self.selections = selections
        self.absent = absent
    }
}

extension Library {
    public func checkConstraints(_ constraints: CommitConstraints) throws {
        try db.transaction {
            if !constraints.absent.isEmpty {
                let absent = Set(constraints.absent)
                guard try !erasureMarkers().contains(where: { !$0.objects.isDisjoint(with: absent) })
                else { throw LibraryError.conflict }
            }
            for object in constraints.absent {
                if try db.scalar("SELECT 1 FROM revisions WHERE object=? LIMIT 1", [.id(object)]) != nil {
                    throw LibraryError.conflict
                }
            }
            for pin in constraints.current {
                guard pin.revision != nil, pin.fragment == nil,
                      let live = try? fetch(pin.latest), live.ref == pin, !live.content.excluded
                else { throw LibraryError.conflict }
            }
            for scope in constraints.selections { _ = try projected(scope) }
        }
    }

    /// Caller is a trusted host. Only excerpts can leave this API.
    public func projected(_ scope: ScopedSelection) throws -> [Excerpt] {
        let spaces = Set(scope.spaces)
        guard !spaces.isEmpty, !spaces.contains(.restricted),
              scope.inputs.count <= 512, Set(scope.inputs).count == scope.inputs.count
        else { throw LibraryError.unavailable }
        return try db.transaction {
            try scope.inputs.map { pin in
                try Task.checkCancellation()
                return try project(pin, as: .selection(scope.inputs), spaces: spaces)
            }
        }
    }
}

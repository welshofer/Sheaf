import Foundation

/// A value snapshot for a three-way, user-authored metadata edit.
public struct MetadataEdit: Equatable, Sendable {
    public enum Field: String, CaseIterable, Identifiable, Sendable {
        case title, context, tags, collections
        public var id: String { rawValue }

        /// The name the editor shows for this field.
        public var displayName: String {
            switch self {
            case .title: "Title"
            case .context: "Notes"
            case .tags: "Tags"
            case .collections: "Collections"
            }
        }
    }

    public var title: String
    public var context: String
    public var tags: [String]
    public var collectionIDs: Set<UUID>

    public init(title: String, context: String, tags: [String], collectionIDs: Set<UUID>) {
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.context = context
        self.tags = TagNormalizer.normalize(tags)
        self.collectionIDs = collectionIDs
    }

    public struct Reconciliation: Sendable {
        public let value: MetadataEdit
        public let conflicts: Set<Field>
    }

    /// Untouched fields retain current values. Conflicting writes require a human choice.
    public static func reconcile(baseline: Self, edited: Self, current: Self) -> Reconciliation {
        var value = current
        var conflicts: Set<Field> = []
        func apply<Value: Equatable>(_ field: Field, _ key: WritableKeyPath<Self, Value>) {
            guard edited[keyPath: key] != baseline[keyPath: key] else { return }
            if current[keyPath: key] != baseline[keyPath: key], current[keyPath: key] != edited[keyPath: key] {
                conflicts.insert(field)
            } else { value[keyPath: key] = edited[keyPath: key] }
        }
        apply(.title, \.title)
        apply(.context, \.context)
        apply(.tags, \.tags)
        apply(.collections, \.collectionIDs)
        return Reconciliation(value: value, conflicts: conflicts)
    }
}

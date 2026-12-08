import SwiftData

/// The migration plan for the on-device store; every `DataStack` location passes it.
///
/// Every shape `SchemaV1` had on main (``SchemaV1History``) reaches `SchemaV1` through
/// lightweight stages (#835). With a stage in the plan, SwiftData opens only a store whose
/// entity hashes match a listed schema, so a shipped schema is never edited again.
///
/// To change the schema: copy the models into a new `SchemaV2` (`Schema.Version(2, 0, 0)`),
/// append it to ``schemas``, add a stage (`.lightweight` for additive changes, `.custom` when
/// data must be transformed), point ``CurrentSchema`` at it, and add a test that migrates a
/// store populated with the previous version.
public enum ABSMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        SchemaV1History.schemas + [SchemaV1.self]
    }

    public static var stages: [MigrationStage] {
        zip(schemas, schemas.dropFirst()).map { .lightweight(fromVersion: $0, toVersion: $1) }
    }
}

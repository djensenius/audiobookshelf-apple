import ABSCore
import SwiftData

/// The migration plan for the on-device store; every `DataStack` location passes it.
///
/// To change the schema after a store has shipped: copy the models into a new schema
/// (`SchemaV3`, `Schema.Version(3, 0, 0)`), append it to ``schemas``, add a stage
/// (`.lightweight` for additive changes, `.custom` when data must be transformed), point
/// ``CurrentSchema`` at it, and add a test that migrates a store populated with the previous
/// version. Never change a schema in place: a store whose model matches no schema in the plan
/// fails to open (Core Data 134504).
///
/// Every shape `SchemaV1` had on main (``SchemaV1History``) reaches `SchemaV1` through
/// lightweight stages before the V1 → V2 stage.
///
/// V1 → V2 is lightweight: it adds `DownloadRecord.storeVersion`, which every record V2 creates
/// sets, and `DownloadPart.attemptID`, both `nil` on a migrated row. An older build kept no
/// record of which transfer moved a file, so a migrated download's state is unknown: the
/// download engine resets such a record to download again before anything else on each
/// activation (`DownloadStore.resetLegacyRecords(now:)`), replacing its files in place and
/// never deleting them, and no survivor of an older build's transfer is adopted (it carries no
/// attempt). Nothing waits for the listener, and the reset is safe to repeat after a crash.
///
/// Accepted risk (owner decision, #835): nothing stops a process of the previous build that is
/// still running after the upgrade, such as a background download relaunch, from writing to
/// the store after it migrated. Its new records have no `storeVersion`, so they aren't handed
/// over and are reset by the next activation, but it can still change or delete existing
/// records, save local items, or move a finished transfer's file into place. There is no
/// copy-forward store or startup barrier.
public enum ABSMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        SchemaV1History.schemas + [SchemaV1.self, SchemaV2.self]
    }

    public static var stages: [MigrationStage] {
        zip(schemas, schemas.dropFirst()).map { .lightweight(fromVersion: $0, toVersion: $1) }
    }
}

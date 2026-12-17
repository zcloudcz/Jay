using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CallType.Api.Migrations
{
    /// <summary>
    /// Data only, no schema change (review 8 of 1.5.0). Until 1.5.0 a device
    /// could be linked as a companion while it held member rows of ordinary
    /// groups. Groups are authorized by IDENTITY now and only the identity's
    /// row counts (GroupEndpoints.AuthorizeIdentityAsync), so the stored
    /// rows of companions move to their identity, by the same rule the link
    /// itself applies from now on
    /// (DeviceListEndpoints.MoveGroupRowsToIdentityAsync): the identity gets
    /// a row when it has none, becomes admin when a device of it was one
    /// (never a bot, never over an auditor row), and the companion's row is
    /// deleted. Auditor rows and channels of a space are not touched.
    ///
    /// WHY three statements and not one with data-modifying CTEs: the
    /// parts of one statement all read the snapshot from before it, so the
    /// UPDATE would not see the rows the INSERT just made.
    ///
    /// Idempotent: a second run finds no companion row left.
    /// </summary>
    public partial class MoveCompanionGroupRowsToIdentity : Migration
    {
        /// <summary>Public for the test that runs it against seeded rows.</summary>
        public const string MoveSql = """
            INSERT INTO "GroupMembers" ("GroupId", "DeviceId", "Role", "JoinedAt")
            SELECT m."GroupId", l."PrimaryDeviceId", 'member', MIN(m."JoinedAt")
            FROM "GroupMembers" m
            JOIN "DeviceListMembers" l ON l."DeviceId" = m."DeviceId"
            JOIN "Groups" g ON g."GroupId" = m."GroupId"
            WHERE g."SpaceId" IS NULL AND m."Role" <> 'auditor'
            GROUP BY m."GroupId", l."PrimaryDeviceId"
            ON CONFLICT ("GroupId", "DeviceId") DO NOTHING;

            UPDATE "GroupMembers" p SET "Role" = 'admin'
            FROM "GroupMembers" m
            JOIN "DeviceListMembers" l ON l."DeviceId" = m."DeviceId"
            JOIN "Groups" g ON g."GroupId" = m."GroupId"
            JOIN "Devices" d ON d."DeviceId" = l."PrimaryDeviceId"
            WHERE g."SpaceId" IS NULL AND m."Role" = 'admin'
              AND p."GroupId" = m."GroupId" AND p."DeviceId" = l."PrimaryDeviceId"
              AND p."Role" = 'member' AND NOT d."IsBot";

            DELETE FROM "GroupMembers" m
            USING "DeviceListMembers" l, "Groups" g
            WHERE l."DeviceId" = m."DeviceId" AND g."GroupId" = m."GroupId"
              AND g."SpaceId" IS NULL AND m."Role" <> 'auditor';
            """;

        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.Sql(MoveSql);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            // Nothing to undo: which device a row used to name is not kept,
            // and the older code reads identity rows as well.
        }
    }
}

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
    /// Business groups are not touched either (review 9): a row there
    /// belongs to the device the organization enrolled, and the enrollment
    /// revocation looks for that device. Moving it would carry membership
    /// and admin rights to an identity outside the organization.
    ///
    /// One row is kept on purpose (review 9): the admin row of a companion
    /// whose identity is a BOT, when the group has no other admin. A bot
    /// cannot become admin, so deleting the row would leave the group
    /// without one. The link itself refuses that case from now on
    /// (409 companion_last_admin); for stored data the row stays as the
    /// record of who the admin was. It authorizes nobody while the device
    /// is linked (as before 1.5.0, when companions could not manage at
    /// all) and counts again once the device is unlinked. The bot identity
    /// still gets its member row, like every other identity here.
    ///
    /// The bot-talk allowlist of a group loses the ids of companions that
    /// have no row in it afterwards (review 10), like at a live link.
    ///
    /// WHY separate statements and not one with data-modifying CTEs: the
    /// parts of one statement all read the snapshot from before it, so the
    /// UPDATE would not see the rows the INSERT just made.
    ///
    /// Idempotent: a second run finds no companion row left to move (a
    /// kept row is kept again, its identity row already exists, the
    /// allowlists hold no such id any more).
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
            WHERE g."SpaceId" IS NULL AND g."OrganizationId" IS NULL AND m."Role" <> 'auditor'
            GROUP BY m."GroupId", l."PrimaryDeviceId"
            ON CONFLICT ("GroupId", "DeviceId") DO NOTHING;

            UPDATE "GroupMembers" p SET "Role" = 'admin'
            FROM "GroupMembers" m
            JOIN "DeviceListMembers" l ON l."DeviceId" = m."DeviceId"
            JOIN "Groups" g ON g."GroupId" = m."GroupId"
            JOIN "Devices" d ON d."DeviceId" = l."PrimaryDeviceId"
            WHERE g."SpaceId" IS NULL AND g."OrganizationId" IS NULL AND m."Role" = 'admin'
              AND p."GroupId" = m."GroupId" AND p."DeviceId" = l."PrimaryDeviceId"
              AND p."Role" = 'member' AND NOT d."IsBot";

            -- An admin row survives this statement when its holder is not a
            -- companion of a bot: identities (promoted above) and devices
            -- in no list. Only when no such row exists are the admin rows
            -- of bot companions kept.
            DELETE FROM "GroupMembers" m
            USING "DeviceListMembers" l, "Groups" g, "Devices" d
            WHERE l."DeviceId" = m."DeviceId" AND g."GroupId" = m."GroupId"
              AND d."DeviceId" = l."PrimaryDeviceId"
              AND g."SpaceId" IS NULL AND g."OrganizationId" IS NULL AND m."Role" <> 'auditor'
              AND NOT (m."Role" = 'admin' AND d."IsBot" AND NOT EXISTS (
                SELECT 1 FROM "GroupMembers" a
                WHERE a."GroupId" = m."GroupId" AND a."Role" = 'admin'
                  AND NOT EXISTS (
                    SELECT 1 FROM "DeviceListMembers" la
                    JOIN "Devices" da ON da."DeviceId" = la."PrimaryDeviceId"
                    WHERE la."DeviceId" = a."DeviceId" AND da."IsBot")));

            -- Bot-talk allowlists (review 10): a companion that has no member
            -- row in the group any more must not stay "allowed" there, the
            -- rule the live link applies (GroupBotTalkPruning). Otherwise a
            -- bot device that is unlinked and added again later would be
            -- allowed without any admin choosing it. After the DELETE, so a
            -- kept row keeps its entry; the order of the others is kept.
            UPDATE "Groups" g SET "BotTalkAllowedBotDeviceIds" = ARRAY(
                SELECT u.id FROM unnest(g."BotTalkAllowedBotDeviceIds") WITH ORDINALITY AS u(id, n)
                WHERE NOT EXISTS (SELECT 1 FROM "DeviceListMembers" l WHERE l."DeviceId" = u.id)
                   OR EXISTS (SELECT 1 FROM "GroupMembers" m
                              WHERE m."GroupId" = g."GroupId" AND m."DeviceId" = u.id)
                ORDER BY u.n)
            WHERE g."SpaceId" IS NULL AND g."OrganizationId" IS NULL
              AND EXISTS (
                SELECT 1 FROM unnest(g."BotTalkAllowedBotDeviceIds") AS x(id)
                JOIN "DeviceListMembers" l ON l."DeviceId" = x.id
                WHERE NOT EXISTS (SELECT 1 FROM "GroupMembers" m
                                  WHERE m."GroupId" = g."GroupId" AND m."DeviceId" = x.id));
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

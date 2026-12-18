using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CallType.Api.Migrations
{
    /// <summary>
    /// A data move (review 8 of 1.5.0) plus one marker column (review 11,
    /// see below). Until 1.5.0 a device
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
    /// `DeviceListMembers.FormerIdentity` (review 11): the companions whose
    /// rows move are marked, first, while the rows still tell which ones
    /// they are. The move makes the hub require the whole identity where
    /// it required that one device, and a sender on an app before 1.5.0
    /// that has the device as a contact cannot verify the list naming it.
    /// The hub lets such a sender leave a marked device out (see the
    /// model). The column is added here and not in a migration of its own
    /// because the mark must be taken before the rows are deleted.
    ///
    /// A group the move would push over the hub's fan-out cap of 256
    /// devices is not touched at all (review 12): after the move the hub
    /// requires every device of the identity where it required the one
    /// device, and a send to more than 256 devices is refused for
    /// everybody (`fanout_too_many_devices`). The live link refuses to
    /// create that state (409 group_device_limit), so the migration must
    /// not create it either. Such a group stays exactly as it was before
    /// 1.5.0: the row names the device, which keeps reading and, as
    /// before 1.5.0, manages nothing. The row moves when the device is
    /// linked again while the group fits (the link applies the same move
    /// with the same count). The count is the one of the live check
    /// (GroupEndpoints.GroupOverDeviceLimitAfterLinkAsync): identities
    /// after the move, each with all its devices.
    ///
    /// Not checked here: the organization policy the link checks since
    /// review 12 (business_conversation_required). Enrollments live in
    /// the other database, and for stored memberships the rule is the one
    /// of a policy that changed later: nobody is removed, the hub refuses
    /// the affected sends.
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
            -- Groups the move would push over the fan-out cap (review 12):
            -- one row per identity AFTER the move, each counted with all
            -- its devices (1 + its list). Read once, before anything
            -- changes, and left out by every statement below.
            DROP TABLE IF EXISTS "_MoveSkipGroups";
            CREATE TEMP TABLE "_MoveSkipGroups" AS
            SELECT x."GroupId" FROM (
                SELECT DISTINCT m."GroupId", COALESCE(l."PrimaryDeviceId", m."DeviceId") AS "Identity"
                FROM "GroupMembers" m
                JOIN "Groups" g ON g."GroupId" = m."GroupId"
                LEFT JOIN "DeviceListMembers" l ON l."DeviceId" = m."DeviceId"
                WHERE g."SpaceId" IS NULL AND g."OrganizationId" IS NULL) x
            GROUP BY x."GroupId"
            HAVING SUM(1 + (SELECT COUNT(*) FROM "DeviceListMembers" c
                            WHERE c."PrimaryDeviceId" = x."Identity")) > 256;

            -- First: after the DELETE nothing tells which companions had rows.
            UPDATE "DeviceListMembers" l SET "FormerIdentity" = TRUE
            WHERE NOT l."FormerIdentity" AND EXISTS (
                SELECT 1 FROM "GroupMembers" m
                JOIN "Groups" g ON g."GroupId" = m."GroupId"
                WHERE m."DeviceId" = l."DeviceId" AND g."SpaceId" IS NULL
                  AND g."OrganizationId" IS NULL AND m."Role" <> 'auditor'
                  AND m."GroupId" NOT IN (SELECT s."GroupId" FROM "_MoveSkipGroups" s));

            -- The device keeps the mark when its list row goes (review 16).
            UPDATE "Devices" d SET "FormerIdentity" = TRUE
            FROM "DeviceListMembers" l
            WHERE l."DeviceId" = d."DeviceId" AND l."FormerIdentity" AND NOT d."FormerIdentity";

            INSERT INTO "GroupMembers" ("GroupId", "DeviceId", "Role", "JoinedAt")
            SELECT m."GroupId", l."PrimaryDeviceId", 'member', MIN(m."JoinedAt")
            FROM "GroupMembers" m
            JOIN "DeviceListMembers" l ON l."DeviceId" = m."DeviceId"
            JOIN "Groups" g ON g."GroupId" = m."GroupId"
            WHERE g."SpaceId" IS NULL AND g."OrganizationId" IS NULL AND m."Role" <> 'auditor'
              AND m."GroupId" NOT IN (SELECT s."GroupId" FROM "_MoveSkipGroups" s)
            GROUP BY m."GroupId", l."PrimaryDeviceId"
            ON CONFLICT ("GroupId", "DeviceId") DO NOTHING;

            UPDATE "GroupMembers" p SET "Role" = 'admin'
            FROM "GroupMembers" m
            JOIN "DeviceListMembers" l ON l."DeviceId" = m."DeviceId"
            JOIN "Groups" g ON g."GroupId" = m."GroupId"
            JOIN "Devices" d ON d."DeviceId" = l."PrimaryDeviceId"
            WHERE g."SpaceId" IS NULL AND g."OrganizationId" IS NULL AND m."Role" = 'admin'
              AND p."GroupId" = m."GroupId" AND p."DeviceId" = l."PrimaryDeviceId"
              AND p."Role" = 'member' AND NOT d."IsBot"
              AND m."GroupId" NOT IN (SELECT s."GroupId" FROM "_MoveSkipGroups" s);

            -- An admin row survives this statement when its holder is not a
            -- companion of a bot: identities (promoted above) and devices
            -- in no list. Only when no such row exists are the admin rows
            -- of bot companions kept.
            DELETE FROM "GroupMembers" m
            USING "DeviceListMembers" l, "Groups" g, "Devices" d
            WHERE l."DeviceId" = m."DeviceId" AND g."GroupId" = m."GroupId"
              AND d."DeviceId" = l."PrimaryDeviceId"
              AND g."SpaceId" IS NULL AND g."OrganizationId" IS NULL AND m."Role" <> 'auditor'
              AND m."GroupId" NOT IN (SELECT s."GroupId" FROM "_MoveSkipGroups" s)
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

            DROP TABLE "_MoveSkipGroups";
            """;

        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<bool>(
                name: "FormerIdentity",
                table: "DeviceListMembers",
                type: "boolean",
                nullable: false,
                defaultValue: false);
            // The same mark on the device, which outlives the list row
            // (review 16, see Device.FormerIdentity).
            migrationBuilder.AddColumn<bool>(
                name: "FormerIdentity",
                table: "Devices",
                type: "boolean",
                nullable: false,
                defaultValue: false);
            migrationBuilder.Sql(MoveSql);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            // The rows are not moved back: which device a row used to name is
            // not kept, and the older code reads identity rows as well.
            migrationBuilder.DropColumn(name: "FormerIdentity", table: "DeviceListMembers");
            migrationBuilder.DropColumn(name: "FormerIdentity", table: "Devices");
        }
    }
}

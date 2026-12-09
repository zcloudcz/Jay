using System;
using System.Collections.Generic;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CallType.Api.Migrations
{
    /// <inheritdoc />
    public partial class AddSpaces : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<DateTimeOffset>(
                name: "ArchivedAt",
                table: "Groups",
                type: "timestamp with time zone",
                nullable: true);

            migrationBuilder.AddColumn<int>(
                name: "KeyEpoch",
                table: "Groups",
                type: "integer",
                nullable: false,
                defaultValue: 0);

            migrationBuilder.AddColumn<bool>(
                name: "RekeyPending",
                table: "Groups",
                type: "boolean",
                nullable: false,
                defaultValue: false);

            migrationBuilder.AddColumn<DateTimeOffset>(
                name: "RekeyPendingSince",
                table: "Groups",
                type: "timestamp with time zone",
                nullable: true);

            migrationBuilder.AddColumn<Guid>(
                name: "SpaceId",
                table: "Groups",
                type: "uuid",
                nullable: true);

            migrationBuilder.AddColumn<string>(
                name: "Visibility",
                table: "Groups",
                type: "character varying(10)",
                maxLength: 10,
                nullable: true);

            migrationBuilder.AddColumn<List<string>>(
                name: "Capabilities",
                table: "Devices",
                type: "text[]",
                nullable: true);

            migrationBuilder.CreateTable(
                name: "Spaces",
                columns: table => new
                {
                    SpaceId = table.Column<Guid>(type: "uuid", nullable: false),
                    CreatedBy = table.Column<Guid>(type: "uuid", nullable: false),
                    CreatedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false),
                    DeletedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: true),
                    DefaultChannelId = table.Column<Guid>(type: "uuid", nullable: false),
                    KeyEpoch = table.Column<int>(type: "integer", nullable: false, defaultValue: 1),
                    RekeyPending = table.Column<bool>(type: "boolean", nullable: false, defaultValue: false),
                    RekeyPendingSince = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: true),
                    MemberVersion = table.Column<long>(type: "bigint", nullable: false, defaultValue: 1L),
                    MembersCanCreateChannels = table.Column<bool>(type: "boolean", nullable: false, defaultValue: true),
                    MembersCanInvite = table.Column<bool>(type: "boolean", nullable: false, defaultValue: false),
                    CanvasEdit = table.Column<string>(type: "character varying(10)", maxLength: 10, nullable: false, defaultValue: "admins"),
                    BotsEditCanvas = table.Column<bool>(type: "boolean", nullable: false, defaultValue: false)
                },
                constraints: table =>
                {
                    table.PrimaryKey("PK_Spaces", x => x.SpaceId);
                });

            migrationBuilder.CreateTable(
                name: "SpaceBlobs",
                columns: table => new
                {
                    SpaceId = table.Column<Guid>(type: "uuid", nullable: false),
                    ScopeId = table.Column<Guid>(type: "uuid", nullable: false),
                    Kind = table.Column<string>(type: "character varying(6)", maxLength: 6, nullable: false),
                    Version = table.Column<long>(type: "bigint", nullable: false),
                    KeyKind = table.Column<string>(type: "character(1)", fixedLength: true, maxLength: 1, nullable: false),
                    KeyEpoch = table.Column<int>(type: "integer", nullable: false),
                    UpdatedBy = table.Column<Guid>(type: "uuid", nullable: false),
                    AuthorRole = table.Column<string>(type: "character varying(10)", maxLength: 10, nullable: false),
                    UpdatedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false),
                    Ciphertext = table.Column<byte[]>(type: "bytea", nullable: false)
                },
                constraints: table =>
                {
                    table.PrimaryKey("PK_SpaceBlobs", x => new { x.SpaceId, x.ScopeId, x.Kind });
                    table.ForeignKey(
                        name: "FK_SpaceBlobs_Spaces_SpaceId",
                        column: x => x.SpaceId,
                        principalTable: "Spaces",
                        principalColumn: "SpaceId",
                        onDelete: ReferentialAction.Cascade);
                });

            migrationBuilder.CreateTable(
                name: "SpaceKeyEpochs",
                columns: table => new
                {
                    SpaceId = table.Column<Guid>(type: "uuid", nullable: false),
                    ScopeId = table.Column<Guid>(type: "uuid", nullable: false),
                    Epoch = table.Column<int>(type: "integer", nullable: false),
                    Commitment = table.Column<byte[]>(type: "bytea", maxLength: 32, nullable: false),
                    Signature = table.Column<byte[]>(type: "bytea", maxLength: 64, nullable: false),
                    SignerDeviceId = table.Column<Guid>(type: "uuid", nullable: false),
                    SignerRole = table.Column<string>(type: "character varying(10)", maxLength: 10, nullable: false),
                    CreatedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false)
                },
                constraints: table =>
                {
                    table.PrimaryKey("PK_SpaceKeyEpochs", x => new { x.SpaceId, x.ScopeId, x.Epoch });
                    table.ForeignKey(
                        name: "FK_SpaceKeyEpochs_Spaces_SpaceId",
                        column: x => x.SpaceId,
                        principalTable: "Spaces",
                        principalColumn: "SpaceId",
                        onDelete: ReferentialAction.Cascade);
                });

            migrationBuilder.CreateTable(
                name: "SpaceMembers",
                columns: table => new
                {
                    SpaceId = table.Column<Guid>(type: "uuid", nullable: false),
                    DeviceId = table.Column<Guid>(type: "uuid", nullable: false),
                    Role = table.Column<string>(type: "character varying(10)", maxLength: 10, nullable: false),
                    JoinedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false),
                    AddedBy = table.Column<Guid>(type: "uuid", nullable: true),
                    InviteId = table.Column<Guid>(type: "uuid", nullable: true)
                },
                constraints: table =>
                {
                    table.PrimaryKey("PK_SpaceMembers", x => new { x.SpaceId, x.DeviceId });
                    table.ForeignKey(
                        name: "FK_SpaceMembers_Devices_DeviceId",
                        column: x => x.DeviceId,
                        principalTable: "Devices",
                        principalColumn: "DeviceId",
                        onDelete: ReferentialAction.Cascade);
                    table.ForeignKey(
                        name: "FK_SpaceMembers_Spaces_SpaceId",
                        column: x => x.SpaceId,
                        principalTable: "Spaces",
                        principalColumn: "SpaceId",
                        onDelete: ReferentialAction.Cascade);
                });

            migrationBuilder.CreateIndex(
                name: "IX_Groups_SpaceId",
                table: "Groups",
                column: "SpaceId");

            migrationBuilder.CreateIndex(
                name: "IX_SpaceMembers_DeviceId",
                table: "SpaceMembers",
                column: "DeviceId");

            migrationBuilder.AddForeignKey(
                name: "FK_Groups_Spaces_SpaceId",
                table: "Groups",
                column: "SpaceId",
                principalTable: "Spaces",
                principalColumn: "SpaceId",
                onDelete: ReferentialAction.Cascade);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropForeignKey(
                name: "FK_Groups_Spaces_SpaceId",
                table: "Groups");

            migrationBuilder.DropTable(
                name: "SpaceBlobs");

            migrationBuilder.DropTable(
                name: "SpaceKeyEpochs");

            migrationBuilder.DropTable(
                name: "SpaceMembers");

            migrationBuilder.DropTable(
                name: "Spaces");

            migrationBuilder.DropIndex(
                name: "IX_Groups_SpaceId",
                table: "Groups");

            migrationBuilder.DropColumn(
                name: "ArchivedAt",
                table: "Groups");

            migrationBuilder.DropColumn(
                name: "KeyEpoch",
                table: "Groups");

            migrationBuilder.DropColumn(
                name: "RekeyPending",
                table: "Groups");

            migrationBuilder.DropColumn(
                name: "RekeyPendingSince",
                table: "Groups");

            migrationBuilder.DropColumn(
                name: "SpaceId",
                table: "Groups");

            migrationBuilder.DropColumn(
                name: "Visibility",
                table: "Groups");

            migrationBuilder.DropColumn(
                name: "Capabilities",
                table: "Devices");
        }
    }
}

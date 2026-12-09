using System;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CallType.Api.Migrations
{
    /// <inheritdoc />
    public partial class AddSpaceInvitesAndRekey : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.CreateTable(
                name: "SpaceInvites",
                columns: table => new
                {
                    InviteId = table.Column<Guid>(type: "uuid", nullable: false),
                    SpaceId = table.Column<Guid>(type: "uuid", nullable: false),
                    CreatedBy = table.Column<Guid>(type: "uuid", nullable: false),
                    CreatedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false),
                    ExpiresAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: true),
                    MaxUses = table.Column<int>(type: "integer", nullable: true),
                    Uses = table.Column<int>(type: "integer", nullable: false),
                    LastUsedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: true),
                    RevokedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: true),
                    AllowBots = table.Column<bool>(type: "boolean", nullable: false, defaultValue: false),
                    AuthTokenHash = table.Column<byte[]>(type: "bytea", maxLength: 32, nullable: false),
                    WrappedKey = table.Column<byte[]>(type: "bytea", maxLength: 320, nullable: false),
                    KeyEpoch = table.Column<int>(type: "integer", nullable: false)
                },
                constraints: table =>
                {
                    table.PrimaryKey("PK_SpaceInvites", x => x.InviteId);
                    table.ForeignKey(
                        name: "FK_SpaceInvites_Spaces_SpaceId",
                        column: x => x.SpaceId,
                        principalTable: "Spaces",
                        principalColumn: "SpaceId",
                        onDelete: ReferentialAction.Cascade);
                });

            migrationBuilder.CreateTable(
                name: "SpaceRekeys",
                columns: table => new
                {
                    RekeyId = table.Column<Guid>(type: "uuid", nullable: false),
                    SpaceId = table.Column<Guid>(type: "uuid", nullable: false),
                    ScopeId = table.Column<Guid>(type: "uuid", nullable: false),
                    Epoch = table.Column<int>(type: "integer", nullable: false),
                    Commitment = table.Column<byte[]>(type: "bytea", maxLength: 32, nullable: true),
                    Signature = table.Column<byte[]>(type: "bytea", maxLength: 64, nullable: true),
                    TargetVisibility = table.Column<string>(type: "character varying(10)", maxLength: 10, nullable: true),
                    StartedBy = table.Column<Guid>(type: "uuid", nullable: false),
                    StartedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false),
                    ExpiresAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false)
                },
                constraints: table =>
                {
                    table.PrimaryKey("PK_SpaceRekeys", x => x.RekeyId);
                    table.ForeignKey(
                        name: "FK_SpaceRekeys_Spaces_SpaceId",
                        column: x => x.SpaceId,
                        principalTable: "Spaces",
                        principalColumn: "SpaceId",
                        onDelete: ReferentialAction.Cascade);
                });

            migrationBuilder.CreateTable(
                name: "SpaceRekeyBlobs",
                columns: table => new
                {
                    RekeyId = table.Column<Guid>(type: "uuid", nullable: false),
                    ScopeId = table.Column<Guid>(type: "uuid", nullable: false),
                    Kind = table.Column<string>(type: "character varying(6)", maxLength: 6, nullable: false),
                    BaseVersion = table.Column<long>(type: "bigint", nullable: false),
                    Ciphertext = table.Column<byte[]>(type: "bytea", nullable: false),
                    StagedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false)
                },
                constraints: table =>
                {
                    table.PrimaryKey("PK_SpaceRekeyBlobs", x => new { x.RekeyId, x.ScopeId, x.Kind });
                    table.ForeignKey(
                        name: "FK_SpaceRekeyBlobs_SpaceRekeys_RekeyId",
                        column: x => x.RekeyId,
                        principalTable: "SpaceRekeys",
                        principalColumn: "RekeyId",
                        onDelete: ReferentialAction.Cascade);
                });

            migrationBuilder.CreateIndex(
                name: "IX_SpaceInvites_SpaceId_CreatedBy",
                table: "SpaceInvites",
                columns: new[] { "SpaceId", "CreatedBy" });

            migrationBuilder.CreateIndex(
                name: "IX_SpaceRekeys_ExpiresAt",
                table: "SpaceRekeys",
                column: "ExpiresAt");

            migrationBuilder.CreateIndex(
                name: "IX_SpaceRekeys_SpaceId_ScopeId",
                table: "SpaceRekeys",
                columns: new[] { "SpaceId", "ScopeId" });
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropTable(
                name: "SpaceInvites");

            migrationBuilder.DropTable(
                name: "SpaceRekeyBlobs");

            migrationBuilder.DropTable(
                name: "SpaceRekeys");
        }
    }
}

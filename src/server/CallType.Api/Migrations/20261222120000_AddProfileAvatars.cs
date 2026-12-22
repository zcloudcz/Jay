using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CallType.Api.Migrations;

public partial class AddProfileAvatars : Migration
{
    protected override void Up(MigrationBuilder migrationBuilder)
    {
        migrationBuilder.CreateTable(
            name: "ProfileAvatars",
            columns: table => new
            {
                IdentityId = table.Column<Guid>(type: "uuid", nullable: false),
                AvatarId = table.Column<Guid>(type: "uuid", nullable: true),
                Version = table.Column<long>(type: "bigint", nullable: false),
                Ciphertext = table.Column<byte[]>(type: "bytea", nullable: true),
                UpdatedAt = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false),
                ChangeWindowStart = table.Column<DateTimeOffset>(type: "timestamp with time zone", nullable: false),
                ChangeCount = table.Column<int>(type: "integer", nullable: false)
            },
            constraints: table =>
            {
                table.PrimaryKey("PK_ProfileAvatars", x => x.IdentityId);
                table.ForeignKey("FK_ProfileAvatars_Devices_IdentityId", x => x.IdentityId,
                    "Devices", "DeviceId", onDelete: ReferentialAction.Cascade);
            });
        migrationBuilder.CreateIndex("IX_ProfileAvatars_AvatarId", "ProfileAvatars", "AvatarId", unique: true);
    }

    protected override void Down(MigrationBuilder migrationBuilder) => migrationBuilder.DropTable("ProfileAvatars");
}

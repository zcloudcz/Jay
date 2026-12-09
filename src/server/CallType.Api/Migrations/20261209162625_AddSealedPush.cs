using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CallType.Api.Migrations
{
    /// <summary>
    /// Private push (arch-private-push.md section 4). ADDITIVE: five nullable
    /// columns on Devices, nothing renamed, dropped or rewritten, so a server
    /// rollback keeps every row (sealed devices just get no push until they
    /// register again, section 4.3). PushToken stays "text".
    /// </summary>
    public partial class AddSealedPush : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<string>(
                name: "PushGatewayKeyId",
                table: "Devices",
                type: "character varying(16)",
                maxLength: 16,
                nullable: true);

            migrationBuilder.AddColumn<byte[]>(
                name: "PushKey",
                table: "Devices",
                type: "bytea",
                nullable: true);

            migrationBuilder.AddColumn<string>(
                name: "PushProviderClass",
                table: "Devices",
                type: "character varying(10)",
                maxLength: 10,
                nullable: true);

            migrationBuilder.AddColumn<string>(
                name: "VoipGatewayKeyId",
                table: "Devices",
                type: "character varying(16)",
                maxLength: 16,
                nullable: true);

            migrationBuilder.AddColumn<string>(
                name: "VoipPushSealed",
                table: "Devices",
                type: "character varying(1024)",
                maxLength: 1024,
                nullable: true);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropColumn(
                name: "PushGatewayKeyId",
                table: "Devices");

            migrationBuilder.DropColumn(
                name: "PushKey",
                table: "Devices");

            migrationBuilder.DropColumn(
                name: "PushProviderClass",
                table: "Devices");

            migrationBuilder.DropColumn(
                name: "VoipGatewayKeyId",
                table: "Devices");

            migrationBuilder.DropColumn(
                name: "VoipPushSealed",
                table: "Devices");
        }
    }
}

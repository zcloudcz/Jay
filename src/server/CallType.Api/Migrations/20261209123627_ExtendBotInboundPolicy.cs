using System;
using System.Collections.Generic;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CallType.Api.Migrations
{
    /// <inheritdoc />
    public partial class ExtendBotInboundPolicy : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<List<Guid>>(
                name: "BotInboundDirectSpaceIds",
                table: "Devices",
                type: "uuid[]",
                nullable: true);

            migrationBuilder.AddColumn<List<Guid>>(
                name: "BotInboundGroupIds",
                table: "Devices",
                type: "uuid[]",
                nullable: true);

            migrationBuilder.AddColumn<List<Guid>>(
                name: "BotInboundSpaceIds",
                table: "Devices",
                type: "uuid[]",
                nullable: true);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropColumn(
                name: "BotInboundDirectSpaceIds",
                table: "Devices");

            migrationBuilder.DropColumn(
                name: "BotInboundGroupIds",
                table: "Devices");

            migrationBuilder.DropColumn(
                name: "BotInboundSpaceIds",
                table: "Devices");
        }
    }
}

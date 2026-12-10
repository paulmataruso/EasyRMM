using EasyPatch.Infrastructure.Data;
using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace EasyPatch.Infrastructure.Data.Migrations
{
    /// <summary>Whether Windows Update is broken on an endpoint (a service it needs is disabled, or a scan or installation failed with a
    /// broken-component HRESULT) and why; the console offers the Repair Windows Update job then.</summary>
    [DbContext(typeof(EasyPatchDbContext))]
    [Migration("20261210120000_WindowsUpdateHealth")]
    public partial class WindowsUpdateHealthColumns : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<string>(
                name: "windows_update_health",
                table: "endpoints",
                type: "character varying(16)",
                maxLength: 16,
                nullable: true);

            migrationBuilder.AddColumn<string>(
                name: "windows_update_health_detail",
                table: "endpoints",
                type: "character varying(1000)",
                maxLength: 1000,
                nullable: true);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropColumn(
                name: "windows_update_health_detail",
                table: "endpoints");

            migrationBuilder.DropColumn(
                name: "windows_update_health",
                table: "endpoints");
        }
    }
}

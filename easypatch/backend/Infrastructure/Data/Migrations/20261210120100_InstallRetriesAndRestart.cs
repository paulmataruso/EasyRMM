using EasyPatch.Infrastructure.Data;
using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace EasyPatch.Infrastructure.Data.Migrations
{
    /// <summary>Two policy values: how many more times automatic installations try an update that failed, and whether they queue a restart
    /// when an installation ends needing one.</summary>
    [DbContext(typeof(EasyPatchDbContext))]
    [Migration("20261210120100_InstallRetriesAndRestart")]
    public partial class InstallRetriesAndRestart : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<int>(
                name: "max_install_retries",
                table: "policies",
                type: "integer",
                nullable: true);

            migrationBuilder.AddColumn<bool>(
                name: "restart_after_install",
                table: "policies",
                type: "boolean",
                nullable: true);

            // The global policy defines every value.
            migrationBuilder.Sql("UPDATE policies SET max_install_retries = 2, restart_after_install = false WHERE scope = 'Global';");
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropColumn(
                name: "restart_after_install",
                table: "policies");

            migrationBuilder.DropColumn(
                name: "max_install_retries",
                table: "policies");
        }
    }
}

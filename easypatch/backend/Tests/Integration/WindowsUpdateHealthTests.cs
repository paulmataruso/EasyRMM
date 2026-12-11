using System.Net;
using EasyPatch.Api.Contracts;
using EasyPatch.Contracts;
using EasyPatch.Contracts.Agent;
using Microsoft.EntityFrameworkCore;
using Xunit;

namespace EasyPatch.Tests.Integration;

/// <summary>Windows Update health: a disabled service or a failed scan with a broken-component HRESULT marks Windows Update broken, a
/// network error does not, and the Repair Windows Update job (agents that declare the capability only) clears the mark and queues a scan.</summary>
public sealed class WindowsUpdateHealthTests(PostgresFixture postgres) : IntegrationTest(postgres)
{
    private AdminClient root = null!;
    private OrganizationDto org = null!;
    private SiteDto site = null!;

    public override async ValueTask InitializeAsync()
    {
        await base.InitializeAsync();
        root = SuperAdmin();
        (org, site) = await CreateOrgAsync(root);
    }

    private static Task<CheckInResponse> CheckInAsync(SignedAgent agent, bool capable = true) => agent.CheckInAsync(new CheckInRequest
    {
        AgentVersion = "1.14.0",
        ActiveJobIds = [],
        Capabilities = capable ? [AgentCapabilities.Restart, AgentCapabilities.RepairWindowsUpdate] : [AgentCapabilities.Restart],
    });

    private async Task InventoryAsync(SignedAgent agent, string wuauservStartMode)
    {
        using var response = await agent.PostAsync(AgentRoutes.Inventory, new InventoryReport
        {
            Hostname = "PC-WU",
            AgentVersion = "1.14.0",
            WindowsUpdateServiceStartMode = wuauservStartMode,
            WindowsUpdateServices =
            [
                new("cryptsvc", "Automatic", "Running"), new("bits", "Manual", "Stopped"), new("wuauserv", wuauservStartMode, "Stopped"), new("UsoSvc", "Manual", "Stopped"),
            ],
        });
        await AdminClient.EnsureAsync(response, HttpStatusCode.NoContent);
    }

    private async Task ScanAsync(SignedAgent agent, bool succeeded, string? errorCode = null)
    {
        var now = Clock.GetUtcNow();
        using var response = await agent.PostAsync(AgentRoutes.ScanResults, new ScanResultReport
        {
            ScanId = Guid.NewGuid(),
            Trigger = ScanTrigger.Scheduled,
            StartedAt = now.AddMinutes(-1),
            CompletedAt = now,
            Succeeded = succeeded,
            ErrorCode = errorCode,
            ErrorMessage = succeeded ? null : "The scan failed.",
        });
        await AdminClient.EnsureAsync(response, HttpStatusCode.NoContent);
    }

    private Task<WindowsUpdateHealthDto?> HealthAsync(SignedAgent agent) =>
        root.GetAsync<EndpointDetailDto>($"/api/v1/endpoints/{agent.EndpointId}").ContinueWith(t => t.Result.WindowsUpdateHealth, TaskScheduler.Default);

    [Fact]
    public async Task A_disabled_service_marks_Windows_Update_broken_until_the_services_are_fine_again()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-WU-SVC");
        await InventoryAsync(agent, "Manual");
        Assert.Null(await HealthAsync(agent));

        await InventoryAsync(agent, "Disabled");
        var broken = await HealthAsync(agent);
        Assert.Equal("services", broken?.Cause);
        Assert.Contains("wuauserv is disabled", broken!.Detail);

        await InventoryAsync(agent, "Manual");
        Assert.Null(await HealthAsync(agent));
    }

    private static Task<CheckInResponse> CheckInWithServicesAsync(SignedAgent agent, string wuauservStartMode) => agent.CheckInAsync(new CheckInRequest
    {
        AgentVersion = "1.14.0",
        ActiveJobIds = [],
        Capabilities = [AgentCapabilities.Restart, AgentCapabilities.RepairWindowsUpdate],
        WindowsUpdateServices =
        [
            new("cryptsvc", "Automatic", "Running"), new("bits", "Manual", "Stopped"), new("wuauserv", wuauservStartMode, "Stopped"), new("UsoSvc", "Manual", "Stopped"),
        ],
    });

    [Fact]
    public async Task A_disabled_service_in_a_check_in_marks_Windows_Update_broken_without_waiting_for_an_inventory()
    {
        // The inventory comes once a day by default and Windows turns a disabled wuauserv back on within minutes. The check-in carries the
        // services, so the mark appears at the next check-in and goes at the one after the service is fine again.
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-WU-CHECKIN");
        await CheckInWithServicesAsync(agent, "Manual");
        Assert.Null(await HealthAsync(agent));

        await CheckInWithServicesAsync(agent, "Disabled");
        var broken = await HealthAsync(agent);
        Assert.Equal("services", broken?.Cause);
        Assert.Contains("wuauserv is disabled", broken!.Detail);

        await CheckInAsync(agent); // an older agent's check-in says nothing about the services and changes nothing
        Assert.NotNull(await HealthAsync(agent));

        await CheckInWithServicesAsync(agent, "Manual");
        Assert.Null(await HealthAsync(agent));
    }

    [Fact]
    public async Task A_scan_that_fails_with_a_broken_component_code_marks_it_and_a_network_error_does_not()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-WU-SCAN");
        await ScanAsync(agent, succeeded: false, errorCode: "0x8024402C");
        Assert.Null(await HealthAsync(agent));

        await ScanAsync(agent, succeeded: false, errorCode: "0x80070422");
        var broken = await HealthAsync(agent);
        Assert.Equal("error", broken?.Cause);
        Assert.Contains("0x80070422", broken!.Detail);

        // The mark stays through another failure of the network kind and goes with the first scan that works.
        await ScanAsync(agent, succeeded: false, errorCode: "0x8024402C");
        Assert.NotNull(await HealthAsync(agent));
        await ScanAsync(agent, succeeded: true);
        Assert.Null(await HealthAsync(agent));
    }

    [Fact]
    public async Task A_service_problem_is_not_overwritten_by_a_scan_error_and_does_not_clear_when_a_scan_works()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-WU-BOTH");
        await InventoryAsync(agent, "Disabled");
        await ScanAsync(agent, succeeded: false, errorCode: "0x80073712");
        Assert.Equal("services", (await HealthAsync(agent))?.Cause);
        await ScanAsync(agent, succeeded: true);
        Assert.Equal("services", (await HealthAsync(agent))?.Cause);
    }

    [Fact]
    public async Task Only_agents_that_declare_the_capability_are_sent_the_repair_and_it_reaches_them_with_its_payload()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-WU-JOB");
        var path = $"/api/v1/endpoints/{agent.EndpointId}/repair-windows-update";
        await CheckInAsync(agent, capable: false);
        await root.ExpectAsync(HttpMethod.Post, path, new RepairWindowsUpdateRequest(), HttpStatusCode.Conflict, "agent_upgrade_required");
        Assert.False(await WithDbAsync(db => db.Jobs.AnyAsync(j => j.Type == JobType.RepairWindowsUpdate)));

        await CheckInAsync(agent);
        var job = await root.SendAsync<JobSummaryDto>(HttpMethod.Post, path, new RepairWindowsUpdateRequest(ResetStore: true), HttpStatusCode.Accepted);
        Assert.Equal(JobType.RepairWindowsUpdate, job.Type);
        await root.ExpectAsync(HttpMethod.Post, path, new RepairWindowsUpdateRequest(), HttpStatusCode.Conflict, "duplicate_job");

        var delivered = Assert.Single((await CheckInAsync(agent)).Jobs);
        Assert.Equal(job.Id, delivered.JobId);
        Assert.True(delivered.RepairWindowsUpdate?.ResetStore);
        Assert.True(delivered.ExpiresAt - Clock.GetUtcNow() <= TimeSpan.FromMinutes(31));
    }

    [Fact]
    public async Task A_completed_repair_returns_its_steps_clears_the_mark_and_queues_a_scan_a_failed_one_does_neither()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-WU-DONE");
        await CheckInAsync(agent);
        await InventoryAsync(agent, "Disabled");
        Assert.NotNull(await HealthAsync(agent));

        var failed = await FinishRepairAsync(agent, JobStatus.Failed, "[failed] Start wuauserv: sc start: 1058");
        Assert.Equal("[failed] Start wuauserv: sc start: 1058", (await root.GetAsync<JobDetailDto>($"/api/v1/jobs/{failed}")).Diagnostics);
        Assert.NotNull(await HealthAsync(agent));
        Assert.False(await WithDbAsync(db => db.Jobs.AnyAsync(j => j.Type == JobType.UpdateScan)));

        var done = await FinishRepairAsync(agent, JobStatus.Completed, "[ok] Start wuauserv: Running.");
        Assert.Equal(JobStatus.Completed, (await root.GetAsync<JobDetailDto>($"/api/v1/jobs/{done}")).Summary.Status);
        Assert.Null(await HealthAsync(agent));
        Assert.True(await WithDbAsync(db => db.Jobs.AnyAsync(j => j.Type == JobType.UpdateScan && j.EndpointId == agent.EndpointId)));
    }

    private async Task<Guid> FinishRepairAsync(SignedAgent agent, JobStatus status, string diagnostics)
    {
        var job = await root.SendAsync<JobSummaryDto>(HttpMethod.Post, $"/api/v1/endpoints/{agent.EndpointId}/repair-windows-update",
            new RepairWindowsUpdateRequest(), HttpStatusCode.Accepted);
        Assert.Single((await CheckInAsync(agent)).Jobs);
        using (var ack = await agent.PostAsync($"api/v1/agents/jobs/{job.Id}/ack", new { }))
        {
            await AdminClient.EnsureAsync(ack, HttpStatusCode.OK);
        }

        using var report = await agent.PostAsync($"api/v1/agents/jobs/{job.Id}/status",
            new JobStatusReport
            {
                Sequence = 1, Status = status, Phase = status.ToString(), Message = "Done.", Diagnostics = diagnostics,
                ErrorCode = status == JobStatus.Failed ? "repair_failed" : null,
            });
        await AdminClient.EnsureAsync(report, HttpStatusCode.NoContent);
        return job.Id;
    }
}

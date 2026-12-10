using System.Globalization;
using System.Net;
using EasyPatch.Api.Contracts;
using EasyPatch.Contracts;
using EasyPatch.Contracts.Agent;
using EasyPatch.Contracts.Updates;
using EasyPatch.Core.Entities;
using EasyPatch.Infrastructure.Maintenance;
using EasyPatch.Infrastructure.Services;
using Microsoft.EntityFrameworkCore;
using Xunit;

namespace EasyPatch.Tests.Integration;

/// <summary>Automatic installations try a failed update a bounded number of times (policy MaxInstallRetries, default 2) and queue a restart
/// when they end needing one (policy RestartAfterInstall). Installations an administrator starts do neither.</summary>
public sealed class InstallRetryAndRestartTests(PostgresFixture postgres) : IntegrationTest(postgres)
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

    private static Task<CheckInResponse> CheckInAsync(SignedAgent agent) => agent.CheckInAsync(new CheckInRequest
    {
        AgentVersion = "1.14.0",
        ActiveJobIds = [],
        Capabilities = [AgentCapabilities.Restart],
    });

    private async Task ScanAsync(SignedAgent agent, params ReportedUpdate[] missing)
    {
        var now = Clock.GetUtcNow();
        using var response = await agent.PostAsync(AgentRoutes.ScanResults, new ScanResultReport
        {
            ScanId = Guid.NewGuid(),
            Trigger = ScanTrigger.Scheduled,
            StartedAt = now.AddMinutes(-1),
            CompletedAt = now,
            Succeeded = true,
            Source = new UpdateSourceInfo { Type = UpdateSourceType.WindowsUpdate },
            Missing = missing,
            Installed = [],
        });
        await AdminClient.EnsureAsync(response, HttpStatusCode.NoContent);
    }

    private Task SetPolicyAsync(int? retries = null, bool? restart = null) =>
        root.SendAsync<PolicyDto>(HttpMethod.Put, $"/api/v1/organizations/{org.Id}/policy",
            new PolicyRequest(null, null, null, null, null, null, null, null, AutoInstallEnabled: true, MaintenanceDays: [0, 1, 2, 3, 4, 5, 6],
                MaintenanceStart: Clock.GetUtcNow().AddMinutes(-10).ToString("HH:mm", CultureInfo.InvariantCulture), MaintenanceDurationMinutes: 120, null, null,
                MaxInstallRetries: retries, RestartAfterInstall: restart), HttpStatusCode.OK);

    private Task FailedAsync(Guid endpoint, Guid update, int attempts) => WithDbAsync(async db =>
    {
        var row = await db.EndpointUpdates.SingleAsync(u => u.EndpointId == endpoint && u.UpdateGuid == update);
        row.State = EndpointUpdateState.Failed;
        row.FailedAttempts = attempts;
        await db.SaveChangesAsync();
    });

    [Fact]
    public async Task A_scheduled_installation_leaves_an_update_that_failed_more_often_than_the_limit_to_an_administrator()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-RETRY");
        var tried = JobQueueTests.SecurityUpdate("KB5070001");
        var given_up = JobQueueTests.SecurityUpdate("KB5070002");
        await ScanAsync(agent, tried, given_up);
        // The default is two retries: an update that has failed three times is not tried again by the schedule, one that failed twice is.
        await FailedAsync(agent.EndpointId, tried.UpdateGuid, 2);
        await FailedAsync(agent.EndpointId, given_up.UpdateGuid, 3);

        await SetPolicyAsync();
        await RunMaintenanceAsync<ScheduledInstallTask>();
        var delivered = Assert.Single((await CheckInAsync(agent)).Jobs);
        Assert.Equal([given_up.UpdateGuid], delivered.Install!.Filter.ExcludedUpdateGuids);

        // An administrator's installation still installs it: the preview lists it and the job excludes nothing.
        var preview = await root.GetAsync<InstallPreview>($"/api/v1/endpoints/{agent.EndpointId}/install-preview?mode=all");
        Assert.Contains(preview.Items, i => i.UpdateGuid == given_up.UpdateGuid);
    }

    [Fact]
    public async Task The_limit_is_the_policys_and_zero_means_each_update_is_tried_once()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-ONCE");
        var update = JobQueueTests.SecurityUpdate("KB5070003");
        await ScanAsync(agent, update);
        await FailedAsync(agent.EndpointId, update.UpdateGuid, 1);

        await SetPolicyAsync(retries: 0);
        await RunMaintenanceAsync<ScheduledInstallTask>();
        Assert.Equal([update.UpdateGuid], Assert.Single((await CheckInAsync(agent)).Jobs).Install!.Filter.ExcludedUpdateGuids);

        await root.ExpectAsync(HttpMethod.Put, $"/api/v1/organizations/{org.Id}/policy",
            new PolicyRequest(null, null, null, null, null, null, null, null, null, null, null, null, null, null, MaxInstallRetries: 11), HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task A_new_revision_of_the_update_starts_the_count_again()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-REVISION");
        var update = JobQueueTests.SecurityUpdate("KB5070004");
        await ScanAsync(agent, update);
        await FailedAsync(agent.EndpointId, update.UpdateGuid, 3);

        await ScanAsync(agent, update with { RevisionNumber = update.RevisionNumber + 1 });
        var row = await WithDbAsync(db => db.EndpointUpdates.AsNoTracking().SingleAsync(u => u.EndpointId == agent.EndpointId));
        Assert.Equal(0, row.FailedAttempts);
    }

    private async Task<Guid> FinishScheduledInstallAsync(SignedAgent agent, bool rebootRequired)
    {
        await RunMaintenanceAsync<ScheduledInstallTask>();
        var job = Assert.Single((await CheckInAsync(agent)).Jobs);
        using (var ack = await agent.PostAsync($"api/v1/agents/jobs/{job.JobId}/ack", new { }))
        {
            await AdminClient.EnsureAsync(ack, HttpStatusCode.OK);
        }

        using var report = await agent.PostAsync($"api/v1/agents/jobs/{job.JobId}/status", new JobStatusReport
        {
            Sequence = 1, Status = JobStatus.Completed, Phase = "Completed", RebootRequired = rebootRequired,
            Result = new JobResultSummary { Planned = 1, Succeeded = 1 },
        });
        await AdminClient.EnsureAsync(report, HttpStatusCode.NoContent);
        return job.JobId;
    }

    private Task<List<Job>> RestartsAsync() => WithDbAsync(db => db.Jobs.AsNoTracking().Where(j => j.Type == JobType.Restart).ToListAsync());

    [Fact]
    public async Task A_scheduled_installation_that_needs_a_restart_queues_one_with_a_countdown_when_the_policy_says_so()
    {
        var agent = await EnrollAgentAsync(root, org.Id, site.Id, "PC-RESTART");
        await ScanAsync(agent, JobQueueTests.SecurityUpdate("KB5070005"));
        await SetPolicyAsync(restart: true);

        await FinishScheduledInstallAsync(agent, rebootRequired: true);

        var restart = Assert.Single(await RestartsAsync());
        Assert.Equal(("Restart after installation", agent.EndpointId), (restart.RequestedBy, restart.EndpointId));
        var delivered = Assert.Single((await CheckInAsync(agent)).Jobs);
        Assert.Equal((RestartMode.Countdown, RestartCondition.OnlyIfPending, 15), (delivered.Restart!.Mode, delivered.Restart.Condition, delivered.Restart.CountdownMinutes));
    }

    [Fact]
    public async Task No_restart_is_queued_without_the_policy_without_a_pending_restart_or_for_an_administrators_installation()
    {
        var off = await EnrollAgentAsync(root, org.Id, site.Id, "PC-NORESTART");
        await ScanAsync(off, JobQueueTests.SecurityUpdate("KB5070006"));
        await SetPolicyAsync(restart: false);
        await FinishScheduledInstallAsync(off, rebootRequired: true);
        Assert.Empty(await RestartsAsync());

        var none = await EnrollAgentAsync(root, org.Id, site.Id, "PC-NOREBOOT");
        await ScanAsync(none, JobQueueTests.SecurityUpdate("KB5070007"));
        await SetPolicyAsync(restart: true);
        await FinishScheduledInstallAsync(none, rebootRequired: false);
        Assert.Empty(await RestartsAsync());

        // An administrator's installation never restarts the computer on its own.
        var manual = await EnrollAgentAsync(root, org.Id, site.Id, "PC-MANUAL");
        await CheckInAsync(manual);
        await ScanAsync(manual, JobQueueTests.SecurityUpdate("KB5070008"));
        var job = await root.SendAsync<JobSummaryDto>(HttpMethod.Post, $"/api/v1/endpoints/{manual.EndpointId}/install-updates",
            new InstallUpdatesRequest(InstallMode.AllEligible, null, false), HttpStatusCode.Accepted);
        Assert.Single((await CheckInAsync(manual)).Jobs);
        using (var ack = await manual.PostAsync($"api/v1/agents/jobs/{job.Id}/ack", new { }))
        {
            await AdminClient.EnsureAsync(ack, HttpStatusCode.OK);
        }

        using var report = await manual.PostAsync($"api/v1/agents/jobs/{job.Id}/status",
            new JobStatusReport { Sequence = 1, Status = JobStatus.Completed, Phase = "Completed", RebootRequired = true });
        await AdminClient.EnsureAsync(report, HttpStatusCode.NoContent);
        Assert.Empty(await RestartsAsync());
    }
}

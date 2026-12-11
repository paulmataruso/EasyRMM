using EasyPatch.Agent.Core.Companion;
using EasyPatch.Agent.Core.WindowsUpdateRepair;
using EasyPatch.Agent.Tests.Infrastructure;
using EasyPatch.Contracts;
using EasyPatch.Contracts.Agent;
using EasyPatch.Contracts.Updates;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace EasyPatch.Agent.Tests;

/// <summary>The Repair Windows Update job: services enabled and started, the download store and catalog cache renamed on request, and
/// every step reported in the job's diagnostics.</summary>
public sealed class WindowsUpdateRepairTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), "easypatch-wurepair-tests", Guid.NewGuid().ToString("N"));

    public WindowsUpdateRepairTests() => Directory.CreateDirectory(_dir);

    public void Dispose()
    {
        try
        {
            Directory.Delete(_dir, recursive: true);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // Left behind in the temp directory.
        }
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private sealed class FakeServices : IWindowsServiceControl
    {
        public Dictionary<string, ServiceStatus> Status { get; } = new(StringComparer.OrdinalIgnoreCase)
        {
            ["cryptsvc"] = new(true, "Automatic", "Running"),
            ["bits"] = new(true, "Manual", "Stopped"),
            ["wuauserv"] = new(true, "Manual", "Stopped"),
            ["UsoSvc"] = new(true, "Manual", "Stopped"),
        };

        public HashSet<string> CannotStart { get; } = new(StringComparer.OrdinalIgnoreCase);
        public HashSet<string> CannotStop { get; } = new(StringComparer.OrdinalIgnoreCase);

        /// <summary>What depends on a service and runs, in stop order, as sc enumdepend lists them (on Windows 11 the driver applockerfltr needs AppIDSvc, which needs cryptsvc).</summary>
        public Dictionary<string, string[]> Dependents { get; } = new(StringComparer.OrdinalIgnoreCase);
        public List<string> Calls { get; } = [];

        public Task<IReadOnlyList<string>> RunningDependentsAsync(string service, CancellationToken cancellationToken) =>
            Task.FromResult<IReadOnlyList<string>>(Dependents.TryGetValue(service, out var list) ? list : []);

        public Task<ServiceStatus> QueryAsync(string service, CancellationToken cancellationToken) =>
            Task.FromResult(Status.TryGetValue(service, out var s) ? s : new ServiceStatus(false, null, null));

        public Task<string?> SetManualAsync(string service, CancellationToken cancellationToken)
        {
            Calls.Add("manual " + service);
            Status[service] = Status[service] with { StartMode = "Manual" };
            return Task.FromResult<string?>(null);
        }

        public Task<string?> StopAsync(string service, CancellationToken cancellationToken)
        {
            Calls.Add("stop " + service);
            if (CannotStop.Contains(service))
            {
                return Task.FromResult<string?>("sc stop: [SC] ControlService FAILED 1051:");
            }

            Status[service] = Status.GetValueOrDefault(service, new(true, "Manual", "Running")) with { State = "Stopped" };
            return Task.FromResult<string?>(null);
        }

        public Task<string?> StartAsync(string service, CancellationToken cancellationToken)
        {
            Calls.Add("start " + service);
            if (CannotStart.Contains(service))
            {
                return Task.FromResult<string?>("sc start: [SC] StartService FAILED 1058");
            }

            Status[service] = Status.GetValueOrDefault(service, new(true, "Manual", "Stopped")) with { State = "Running" };
            return Task.FromResult<string?>(null);
        }
    }

    private WindowsUpdateRepairLayout Layout()
    {
        var layout = new WindowsUpdateRepairLayout(Path.Combine(_dir, "SoftwareDistribution"), Path.Combine(_dir, "catroot2"));
        Directory.CreateDirectory(Path.Combine(layout.SoftwareDistribution, "Download"));
        File.WriteAllText(Path.Combine(layout.SoftwareDistribution, "Download", "x.bin"), "x");
        Directory.CreateDirectory(layout.Catroot2);
        return layout;
    }

    private static WindowsUpdateRepairService Service(FakeServices services, WindowsUpdateRepairLayout layout) =>
        new(services, layout, new ManualTimeProvider(new DateTimeOffset(2026, 12, 10, 3, 4, 5, TimeSpan.Zero)), NullLogger<WindowsUpdateRepairService>.Instance);

    [Fact]
    public async Task A_disabled_service_is_enabled_and_every_service_is_started_and_the_store_is_left_alone()
    {
        var services = new FakeServices();
        services.Status["wuauserv"] = new(true, "Disabled", "Stopped");
        var layout = Layout();

        var outcome = await Service(services, layout).RepairAsync(resetStore: false, Ct);

        Assert.True(outcome.Succeeded);
        Assert.Equal(["manual wuauserv", "start cryptsvc", "start bits", "start wuauserv", "start UsoSvc"], services.Calls);
        Assert.True(Directory.Exists(layout.SoftwareDistribution));
        Assert.Contains(outcome.Steps, s => s.Name == "Enable wuauserv" && s.Succeeded);
        Assert.Contains("[ok]", outcome.Diagnostics());
    }

    [Fact]
    public async Task A_store_reset_stops_the_services_renames_both_folders_and_starts_the_services()
    {
        var services = new FakeServices();
        var layout = Layout();

        var outcome = await Service(services, layout).RepairAsync(resetStore: true, Ct);

        Assert.True(outcome.Succeeded);
        Assert.Equal(["stop UsoSvc", "stop wuauserv", "stop bits", "stop cryptsvc"], services.Calls.Take(4));
        Assert.False(Directory.Exists(layout.SoftwareDistribution));
        Assert.True(File.Exists(Path.Combine(layout.SoftwareDistribution + ".old-20261210030405", "Download", "x.bin")));
        Assert.True(Directory.Exists(layout.Catroot2 + ".old-20261210030405"));
        Assert.Equal(["start cryptsvc", "start bits", "start wuauserv", "start UsoSvc"], services.Calls.Skip(4));
    }

    [Fact]
    public async Task A_store_reset_stops_what_depends_on_cryptsvc_first_and_starts_it_again_last()
    {
        // Proof on Windows 11: cryptsvc would not stop (error 1051) while AppIDSvc and the driver it needs ran, so catroot2 stayed open.
        var services = new FakeServices();
        services.Dependents["cryptsvc"] = ["applockerfltr", "AppIDSvc"];
        var layout = Layout();

        var outcome = await Service(services, layout).RepairAsync(resetStore: true, Ct);

        Assert.True(outcome.Succeeded);
        Assert.Equal(["stop applockerfltr", "stop AppIDSvc", "stop UsoSvc", "stop wuauserv", "stop bits", "stop cryptsvc"], services.Calls.Take(6));
        Assert.Equal(["start cryptsvc", "start bits", "start wuauserv", "start UsoSvc", "start AppIDSvc", "start applockerfltr"], services.Calls.Skip(6));
        Assert.True(Directory.Exists(layout.Catroot2 + ".old-20261210030405"));
    }

    [Fact]
    public async Task When_a_service_will_not_stop_nothing_is_renamed_the_repair_fails_and_every_service_runs_again()
    {
        var services = new FakeServices();
        services.Dependents["cryptsvc"] = ["AppIDSvc"];
        services.CannotStop.Add("cryptsvc");
        var layout = Layout();

        var outcome = await Service(services, layout).RepairAsync(resetStore: true, Ct);

        Assert.False(outcome.Succeeded);
        Assert.True(Directory.Exists(layout.SoftwareDistribution));
        Assert.True(Directory.Exists(layout.Catroot2));
        Assert.Contains("[failed] Stop cryptsvc", outcome.Diagnostics());
        Assert.Contains("[failed] Rename SoftwareDistribution and catroot2", outcome.Diagnostics());
        foreach (var name in new[] { "cryptsvc", "bits", "wuauserv", "UsoSvc", "AppIDSvc" })
        {
            Assert.Contains("start " + name, services.Calls);
        }
    }

    [Fact]
    public async Task The_running_dependents_of_a_service_are_read_from_sc_enumdepend_by_state_number()
    {
        var runner = new FakeRunner(_ => new ProgramResult(0,
            "[SC] EnumDependentServices: entriesread = 3\n\nSERVICE_NAME: PlutonQcService\nDISPLAY_NAME: x\n        TYPE               : 10  WIN32_OWN_PROCESS\n        STATE              : 1  STOPPED\n\n" +
            "SERVICE_NAME: applockerfltr\nDISPLAY_NAME: y\n        TYPE               : 1  KERNEL_DRIVER\n        STATE              : 4  RUNNING\n                                (STOPPABLE)\n\n" +
            "SERVICE_NAME: AppIDSvc\nDISPLAY_NAME: z\n        TYPE               : 30  WIN32\n        STATE              : 4  EN COURS\n", false));

        var running = await new ScServiceControl(runner).RunningDependentsAsync("cryptsvc", Ct);

        Assert.Equal(["applockerfltr", "AppIDSvc"], running);
        Assert.Equal(["enumdepend", "cryptsvc"], runner.Calls[0]);
    }

    [Fact]
    public async Task Only_the_newest_old_copy_of_a_folder_is_kept()
    {
        var layout = Layout();
        Directory.CreateDirectory(layout.SoftwareDistribution + ".old-20250101000000");

        await Service(new FakeServices(), layout).RepairAsync(resetStore: true, Ct);

        Assert.False(Directory.Exists(layout.SoftwareDistribution + ".old-20250101000000"));
        Assert.True(Directory.Exists(layout.SoftwareDistribution + ".old-20261210030405"));
    }

    [Fact]
    public async Task A_service_that_will_not_start_fails_the_repair_and_says_which()
    {
        var services = new FakeServices();
        services.CannotStart.Add("wuauserv");

        var outcome = await Service(services, Layout()).RepairAsync(resetStore: false, Ct);

        Assert.False(outcome.Succeeded);
        Assert.Contains("Start wuauserv", outcome.Message);
        Assert.Contains("[failed] Start wuauserv", outcome.Diagnostics());
        Assert.Contains(outcome.Steps, s => s.Name == "Start bits" && s.Succeeded);
    }

    [Fact]
    public async Task A_missing_update_orchestrator_is_skipped_and_a_missing_required_service_fails()
    {
        var services = new FakeServices();
        services.Status.Remove("UsoSvc");
        var layout = Layout();

        Assert.True((await Service(services, layout).RepairAsync(false, Ct)).Succeeded);

        services.Status.Remove("bits");
        var outcome = await Service(services, layout).RepairAsync(false, Ct);
        Assert.False(outcome.Succeeded);
        Assert.Contains("bits", outcome.Message);
    }

    [Fact]
    public async Task The_sc_output_is_read_without_depending_on_the_language_of_windows()
    {
        var runner = new FakeRunner(args => args[0] switch
        {
            "qc" => new ProgramResult(0, "SERVICE_NAME: wuauserv\n        TYPE               : 20  WIN32_SHARE_PROCESS\n        START_TYPE         : 4   DISABLED\n", false),
            _ => new ProgramResult(0, "SERVICE_NAME: wuauserv\n        TYPE               : 30  WIN32\n        STATE              : 1  STOPPED\n", false),
        });
        var status = await new ScServiceControl(runner).QueryAsync("wuauserv", Ct);
        Assert.Equal(new ServiceStatus(true, "Disabled", "Stopped"), status);

        var missing = new FakeRunner(_ => new ProgramResult(1060, "[SC] OpenService FAILED 1060:\nThe specified service does not exist as an installed service.", false));
        Assert.False((await new ScServiceControl(missing).QueryAsync("UsoSvc", Ct)).Exists);

        var config = new FakeRunner(_ => new ProgramResult(0, "[SC] ChangeServiceConfig SUCCESS", false));
        Assert.Null(await new ScServiceControl(config).SetManualAsync("wuauserv", Ct));
        Assert.Equal(["config", "wuauserv", "start=", "demand"], config.Calls[0]);
    }

    private sealed class FakeRunner(Func<IReadOnlyList<string>, ProgramResult> answer) : IProgramRunner
    {
        public List<IReadOnlyList<string>> Calls { get; } = [];

        public Task<ProgramResult> RunAsync(string program, IReadOnlyList<string> arguments, TimeSpan timeout, CancellationToken cancellationToken)
        {
            Calls.Add(arguments);
            return Task.FromResult(answer(arguments));
        }
    }

    // ---- the job, through the real runtime ---------------------------------------------------------------------------------------------

    private static AgentJob Job(bool reset) => AgentHarness.SimpleJob(JobType.RepairWindowsUpdate) with
    {
        RepairWindowsUpdate = new RepairWindowsUpdatePayload { ResetStore = reset },
    };

    [Fact]
    public async Task The_capability_is_declared_only_with_the_repair_service()
    {
        using var without = new AgentHarness();
        await without.EnrollWithTokenAsync();
        await without.Runtime.CheckInOnceAsync(Ct);
        Assert.DoesNotContain(AgentCapabilities.RepairWindowsUpdate, without.Server.CheckIns[^1].Capabilities);

        using var with = new AgentHarness(configurePlatform: p => p with { WuRepair = Service(new FakeServices(), Layout()) });
        await with.EnrollWithTokenAsync();
        await with.Runtime.CheckInOnceAsync(Ct);
        Assert.Contains(AgentCapabilities.RepairWindowsUpdate, with.Server.CheckIns[^1].Capabilities);
    }

    [Fact]
    public async Task Every_check_in_carries_the_services_Windows_Update_needs()
    {
        using var h = new AgentHarness(configurePlatform: p => p with
        {
            WindowsUpdateServices = () => [new WindowsServiceInfo("wuauserv", "Disabled", "Stopped")],
        });
        await h.EnrollWithTokenAsync();
        await h.Runtime.CheckInOnceAsync(Ct);

        Assert.Equal([new WindowsServiceInfo("wuauserv", "Disabled", "Stopped")], h.Server.CheckIns[^1].WindowsUpdateServices);
    }

    [Fact]
    public async Task A_repair_job_reports_every_step_in_its_diagnostics()
    {
        var services = new FakeServices();
        using var h = new AgentHarness(configurePlatform: p => p with { WuRepair = Service(services, Layout()) });
        await h.EnrollWithTokenAsync();
        var job = Job(reset: true);
        await h.DeliverAsync(job);
        await h.RunJobsAndFlushAsync();

        var reports = h.Server.StatusesFor(job.JobId);
        var final = reports[^1];
        Assert.Equal(JobStatus.Completed, final.Status);
        Assert.Contains("Rename SoftwareDistribution", final.Diagnostics);
        Assert.Contains("Start wuauserv", final.Diagnostics);
    }

    [Fact]
    public async Task A_failed_repair_fails_the_job_with_the_failed_step()
    {
        var services = new FakeServices();
        services.CannotStart.Add("bits");
        using var h = new AgentHarness(configurePlatform: p => p with { WuRepair = Service(services, Layout()) });
        await h.EnrollWithTokenAsync();
        var job = Job(reset: false);
        await h.DeliverAsync(job);
        await h.RunJobsAndFlushAsync();

        var final = h.Server.StatusesFor(job.JobId)[^1];
        Assert.Equal((JobStatus.Failed, WindowsUpdateRepairOutcome.ErrorCode), (final.Status, final.ErrorCode));
        Assert.Contains("[failed] Start bits", final.Diagnostics);
    }

    [Fact]
    public async Task An_agent_without_the_repair_service_refuses_the_job()
    {
        using var h = new AgentHarness();
        await h.EnrollWithTokenAsync();
        var job = Job(reset: false);
        // A job the agent does not support is not acknowledged: it is reported as failed when it arrives.
        h.Server.EnqueueJob(job);
        await h.Runtime.CheckInOnceAsync(Ct);
        await h.RunJobsAndFlushAsync();

        var final = h.Server.StatusesFor(job.JobId)[^1];
        Assert.Equal((JobStatus.Failed, "unsupported_job"), (final.Status, final.ErrorCode));
    }

    [Fact]
    public void The_health_rules_treat_a_disabled_service_and_a_damaged_store_as_broken_and_a_network_error_as_not()
    {
        Assert.True(WindowsUpdateHealth.FromServices([new("wuauserv", "Disabled", "Stopped")]).Broken);
        Assert.True(WindowsUpdateHealth.FromServices([new("bits", null, null)]).Broken);
        Assert.False(WindowsUpdateHealth.FromServices([new("UsoSvc", null, null), new("wuauserv", "Manual", "Stopped")]).Broken);
        Assert.False(WindowsUpdateHealth.FromServices([]).Broken);
        Assert.True(WindowsUpdateHealth.IsBrokenComponent("0x80070422"));
        Assert.True(WindowsUpdateHealth.IsBrokenComponent(0x80073712));
        Assert.False(WindowsUpdateHealth.IsBrokenComponent("0x8024402C"));
        Assert.False(WindowsUpdateHealth.IsBrokenComponent("agent_error"));
    }
}

using System.Globalization;
using System.Text;
using EasyPatch.Agent.Core.Companion;
using EasyPatch.Contracts.Updates;
using Microsoft.Extensions.Logging;

namespace EasyPatch.Agent.Core.WindowsUpdateRepair;

/// <summary>One step of a Windows Update repair and how it went.</summary>
public sealed record RepairStep(string Name, bool Succeeded, string Detail, bool Required = true);

/// <summary>How a Windows Update repair ended. <see cref="Steps"/> becomes the job's diagnostics, one line a step.</summary>
public sealed record WindowsUpdateRepairOutcome(bool Succeeded, string Message, IReadOnlyList<RepairStep> Steps)
{
    public const string ErrorCode = "repair_failed";

    public string Diagnostics()
    {
        var text = new StringBuilder();
        foreach (var step in Steps)
        {
            text.Append(step.Succeeded ? "[ok]" : step.Required ? "[failed]" : "[skipped]").Append(' ').Append(step.Name).Append(": ").AppendLine(step.Detail);
        }

        return text.ToString();
    }
}

/// <summary>What a service looks like to the repair. <see cref="StartMode"/> is Automatic, Manual, Disabled, Boot or System.</summary>
public sealed record ServiceStatus(bool Exists, string? StartMode, string? State)
{
    public bool IsRunning => string.Equals(State, "Running", StringComparison.Ordinal);
}

/// <summary>The Windows service operations a repair needs. Names come from <see cref="WindowsUpdateHealth.Services"/>, never from a job.</summary>
public interface IWindowsServiceControl
{
    Task<ServiceStatus> QueryAsync(string service, CancellationToken cancellationToken);

    /// <summary>Sets the start type to Manual (demand start). Returns why it could not, null when it did.</summary>
    Task<string?> SetManualAsync(string service, CancellationToken cancellationToken);

    /// <summary>The services (and drivers) that depend on <paramref name="service"/>, directly or not, and run now, in stop order (the order sc enumdepend lists them: a dependent before what it depends on): what a
    /// service cannot stop under (error 1051) until they have stopped.</summary>
    Task<IReadOnlyList<string>> RunningDependentsAsync(string service, CancellationToken cancellationToken);

    /// <summary>Stops the service if it runs and waits until it has stopped. Returns why it could not, null when it has.</summary>
    Task<string?> StopAsync(string service, CancellationToken cancellationToken);

    /// <summary>Starts the service and waits until it runs. Returns why it could not, null when it runs.</summary>
    Task<string?> StartAsync(string service, CancellationToken cancellationToken);
}

/// <summary>Where Windows keeps what a store reset renames.</summary>
public sealed record WindowsUpdateRepairLayout(string SoftwareDistribution, string Catroot2)
{
    public static WindowsUpdateRepairLayout ForWindows()
    {
        var windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows, Environment.SpecialFolderOption.DoNotVerify);
        return new WindowsUpdateRepairLayout(
            Path.Combine(windows, "SoftwareDistribution"),
            Path.Combine(Environment.SystemDirectory, "catroot2"));
    }
}

/// <summary>Repairs Windows Update with fixed steps (Microsoft's documented reset): enable the services Windows Update needs, optionally stop
/// them and rename the download store and the catalog cache so Windows rebuilds them, then start the services. Nothing a job says is
/// run, and no update is installed or removed.</summary>
public interface IWindowsUpdateRepair
{
    Task<WindowsUpdateRepairOutcome> RepairAsync(bool resetStore, CancellationToken cancellationToken);
}

public sealed class WindowsUpdateRepairService : IWindowsUpdateRepair
{
    /// <summary>Services whose failure to start fails the repair; UsoSvc is best effort because older Windows Server has none.</summary>
    private static readonly string[] RequiredServices = ["cryptsvc", "bits", "wuauserv"];

    private readonly IWindowsServiceControl _services;
    private readonly WindowsUpdateRepairLayout _layout;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;

    public WindowsUpdateRepairService(IWindowsServiceControl services, WindowsUpdateRepairLayout layout, TimeProvider time, ILogger<WindowsUpdateRepairService> logger)
    {
        _services = services;
        _layout = layout;
        _time = time;
        _logger = logger;
    }

    public async Task<WindowsUpdateRepairOutcome> RepairAsync(bool resetStore, CancellationToken cancellationToken)
    {
        var steps = new List<RepairStep>();
        var present = new List<string>();

        // 1. Every service Windows Update needs exists and can be started.
        foreach (var name in WindowsUpdateHealth.Services)
        {
            var required = Array.IndexOf(RequiredServices, name) >= 0;
            var status = await _services.QueryAsync(name, cancellationToken);
            if (!status.Exists)
            {
                steps.Add(new RepairStep($"Check {name}", !required, required ? "The service does not exist on this computer; it cannot be repaired here." : "Not present on this Windows; skipped.", required));
                continue;
            }

            present.Add(name);
            if (string.Equals(status.StartMode, "Disabled", StringComparison.OrdinalIgnoreCase))
            {
                var why = await _services.SetManualAsync(name, cancellationToken);
                steps.Add(new RepairStep($"Enable {name}", why is null, why ?? "Start type changed from Disabled to Manual.", required));
            }
            else
            {
                steps.Add(new RepairStep($"Check {name}", true, $"Start type is {status.StartMode ?? "unknown"}."));
            }
        }

        // 2. Optionally rebuild the download store and the catalog cache. Windows keeps both open while cryptsvc, bits and wuauserv run, and
        // cryptsvc cannot stop while services that depend on it run: those stop first and start again afterwards. When something will not stop,
        // nothing is renamed (a rename would fail or leave a half-reset store) and everything stopped so far is started again below.
        var dependents = new List<string>();
        if (resetStore)
        {
            foreach (var name in present)
            {
                foreach (var dependent in await _services.RunningDependentsAsync(name, cancellationToken))
                {
                    if (!present.Contains(dependent, StringComparer.OrdinalIgnoreCase) && !dependents.Contains(dependent, StringComparer.OrdinalIgnoreCase))
                    {
                        dependents.Add(dependent);
                    }
                }
            }

            var stopped = true;
            foreach (var name in dependents)
            {
                var why = await _services.StopAsync(name, cancellationToken);
                steps.Add(new RepairStep($"Stop {name}", why is null, why ?? "Stopped (it depends on a Windows Update service).", Required: true));
                stopped &= why is null;
            }

            foreach (var name in Reverse(present))
            {
                var why = await _services.StopAsync(name, cancellationToken);
                var required = Array.IndexOf(RequiredServices, name) >= 0;
                steps.Add(new RepairStep($"Stop {name}", why is null, why ?? "Stopped.", required));
                stopped &= why is null || !required;
            }

            if (stopped)
            {
                var stamp = _time.GetUtcNow().ToString("yyyyMMddHHmmss", CultureInfo.InvariantCulture);
                steps.Add(Rename("Rename SoftwareDistribution", _layout.SoftwareDistribution, stamp));
                steps.Add(Rename("Rename catroot2", _layout.Catroot2, stamp));
            }
            else
            {
                steps.Add(new RepairStep("Rename SoftwareDistribution and catroot2", false, "Not done: a service that uses them did not stop. The services are started again."));
            }
        }

        // 3. Start what Windows Update needs.
        foreach (var name in present)
        {
            var why = await _services.StartAsync(name, cancellationToken);
            steps.Add(new RepairStep($"Start {name}", why is null, why ?? "Running.", Array.IndexOf(RequiredServices, name) >= 0));
        }

        foreach (var name in Reverse(dependents))
        {
            var why = await _services.StartAsync(name, cancellationToken);
            steps.Add(new RepairStep($"Start {name}", why is null, why ?? "Running.", Required: true));
        }

        var failed = steps.Where(s => !s.Succeeded && s.Required).ToList();
        foreach (var step in failed)
        {
            _logger.LogWarning("Windows Update repair step failed: {Step}: {Detail}", step.Name, step.Detail);
        }

        var message = failed.Count == 0
            ? resetStore ? "Windows Update was repaired: its services run and its download store and catalog cache were renamed for Windows to rebuild."
                : "Windows Update was repaired: the services it needs are enabled and running."
            : $"Windows Update could not be fully repaired: {string.Join("; ", failed.Select(s => $"{s.Name}: {s.Detail}"))}";
        return new WindowsUpdateRepairOutcome(failed.Count == 0, Trim(message), steps);
    }

    private RepairStep Rename(string name, string directory, string stamp)
    {
        try
        {
            if (!Directory.Exists(directory))
            {
                return new RepairStep(name, true, "There was none to rename.");
            }

            // One older copy is kept for diagnosis, not a growing pile of them.
            var parent = Path.GetDirectoryName(directory)!;
            var leaf = Path.GetFileName(directory);
            foreach (var old in Directory.EnumerateDirectories(parent, leaf + ".old-*"))
            {
                try
                {
                    Directory.Delete(old, recursive: true);
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
                {
                    _logger.LogDebug(ex, "Could not delete {Directory}.", old);
                }
            }

            var target = directory + ".old-" + stamp;
            Directory.Move(directory, target);
            return new RepairStep(name, true, "Renamed to " + Path.GetFileName(target) + ".");
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return new RepairStep(name, false, ex.Message);
        }
    }

    private static IEnumerable<string> Reverse(List<string> names)
    {
        for (var i = names.Count - 1; i >= 0; i--)
        {
            yield return names[i];
        }
    }

    private static string Trim(string text) => text.Length <= 2000 ? text : text[..2000];
}

/// <summary>Service control through <c>sc.exe</c>, named by absolute path with fixed arguments, never a shell.</summary>
public sealed class ScServiceControl : IWindowsServiceControl
{
    private static readonly TimeSpan Short = TimeSpan.FromSeconds(30);
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(45);
    private readonly IProgramRunner _runner;

    public ScServiceControl(IProgramRunner runner) => _runner = runner;

    private static string Sc => Path.Combine(Environment.SystemDirectory, "sc.exe");

    public async Task<ServiceStatus> QueryAsync(string service, CancellationToken cancellationToken)
    {
        var config = await _runner.RunAsync(Sc, ["qc", service], Short, cancellationToken);
        if (config.Output.Contains("1060", StringComparison.Ordinal))
        {
            return new ServiceStatus(false, null, null);
        }

        var mode = Number(config.Output, "START_TYPE") switch
        {
            0 => "Boot",
            1 => "System",
            2 => "Automatic",
            3 => "Manual",
            4 => "Disabled",
            _ => null,
        };
        var query = await _runner.RunAsync(Sc, ["query", service], Short, cancellationToken);
        return new ServiceStatus(true, mode, StateName(Number(query.Output, "STATE")));
    }

    public async Task<string?> SetManualAsync(string service, CancellationToken cancellationToken)
    {
        var result = await _runner.RunAsync(Sc, ["config", service, "start=", "demand"], Short, cancellationToken);
        return result.Succeeded ? null : "sc config: " + Brief(result.Output);
    }

    public async Task<IReadOnlyList<string>> RunningDependentsAsync(string service, CancellationToken cancellationToken)
    {
        var result = await _runner.RunAsync(Sc, ["enumdepend", service], Short, cancellationToken);
        var list = new List<string>();
        string? name = null;
        foreach (var raw in result.Output.Split('\n'))
        {
            var line = raw.Trim();
            if (line.StartsWith("SERVICE_NAME", StringComparison.Ordinal))
            {
                var colon = line.IndexOf(':', StringComparison.Ordinal);
                name = colon < 0 ? null : line[(colon + 1)..].Trim();
            }
            else if (name is not null && line.StartsWith("STATE", StringComparison.Ordinal))
            {
                // The number, not the word, so it reads the same in every language of Windows.
                if (Number(line, "STATE") == 4)
                {
                    list.Add(name);
                }

                name = null;
            }
        }

        return list;
    }

    public async Task<string?> StopAsync(string service, CancellationToken cancellationToken)
    {
        var status = await QueryAsync(service, cancellationToken);
        if (status.State is "Stopped")
        {
            return null;
        }

        var stop = await _runner.RunAsync(Sc, ["stop", service], Short, cancellationToken);
        // 1062: the service has not been started.
        if (!stop.Succeeded && !stop.Output.Contains("1062", StringComparison.Ordinal))
        {
            return "sc stop: " + Brief(stop.Output);
        }

        return await WaitAsync(service, "Stopped", "did not stop", cancellationToken);
    }

    public async Task<string?> StartAsync(string service, CancellationToken cancellationToken)
    {
        var start = await _runner.RunAsync(Sc, ["start", service], Short, cancellationToken);
        // 1056: the service is running already.
        if (!start.Succeeded && !start.Output.Contains("1056", StringComparison.Ordinal))
        {
            return "sc start: " + Brief(start.Output);
        }

        return await WaitAsync(service, "Running", "is not running", cancellationToken);
    }

    private async Task<string?> WaitAsync(string service, string state, string failure, CancellationToken cancellationToken)
    {
        var deadline = DateTime.UtcNow + Wait;
        while (true)
        {
            var status = await QueryAsync(service, cancellationToken);
            if (status.State == state)
            {
                return null;
            }

            if (DateTime.UtcNow >= deadline)
            {
                return $"The service {failure} within {Wait.TotalSeconds:0} seconds.";
            }

            await Task.Delay(TimeSpan.FromSeconds(1), cancellationToken);
        }
    }

    private static int? Number(string output, string field)
    {
        foreach (var line in output.Split('\n'))
        {
            var trimmed = line.TrimStart();
            if (!trimmed.StartsWith(field, StringComparison.Ordinal))
            {
                continue;
            }

            var colon = trimmed.IndexOf(':', StringComparison.Ordinal);
            var rest = colon < 0 ? string.Empty : trimmed[(colon + 1)..].TrimStart();
            var digits = new string(rest.TakeWhile(char.IsAsciiDigit).ToArray());
            return int.TryParse(digits, NumberStyles.None, CultureInfo.InvariantCulture, out var value) ? value : null;
        }

        return null;
    }

    private static string? StateName(int? state) => state switch
    {
        1 => "Stopped",
        2 => "StartPending",
        3 => "StopPending",
        4 => "Running",
        5 => "ContinuePending",
        6 => "PausePending",
        7 => "Paused",
        _ => null,
    };

    private static string Brief(string output)
    {
        var line = output.Split('\n').Select(l => l.Trim()).FirstOrDefault(l => l.Length > 0) ?? "no output";
        return line.Length <= 200 ? line : line[..200];
    }
}

/// <summary>The Repair Windows Update job: runs <see cref="IWindowsUpdateRepair"/> and reports each step in the job's diagnostics.</summary>
public sealed class WindowsUpdateRepairHandler
{
    private readonly IWindowsUpdateRepair? _repair;
    private readonly Jobs.JobReporter _reporter;
    private readonly ILogger _logger;

    public WindowsUpdateRepairHandler(IWindowsUpdateRepair? repair, Jobs.JobReporter reporter, ILogger<WindowsUpdateRepairHandler> logger)
    {
        _repair = repair;
        _reporter = reporter;
        _logger = logger;
    }

    public bool CanRun => _repair is not null;

    public async Task<Jobs.JobOutcome> ExecuteAsync(State.JobRecord record, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(record);
        var jobId = record.Job.JobId;
        if (_repair is null || record.Job.RepairWindowsUpdate is not { } payload)
        {
            const string unsupported = "This agent cannot repair Windows Update.";
            _reporter.Report(jobId, Contracts.JobStatus.Failed, "Failed", null, unsupported, errorCode: "unsupported_job", errorMessage: unsupported);
            return Jobs.JobOutcome.Finished;
        }

        if (record.CancelRequested)
        {
            _reporter.Report(jobId, Contracts.JobStatus.Cancelled, "Cancelled", null, "Cancelled by an administrator before it started.");
            return Jobs.JobOutcome.Finished;
        }

        _reporter.Report(jobId, Contracts.JobStatus.Running, "Repairing", 10, "Repairing Windows Update.");
        _logger.LogWarning("Job {JobId}: repairing Windows Update for EasyRMM (reset store: {Reset}).", jobId, payload.ResetStore);
        WindowsUpdateRepairOutcome outcome;
        try
        {
            outcome = await _repair.RepairAsync(payload.ResetStore, cancellationToken);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            _logger.LogError(ex, "Job {JobId} failed.", jobId);
            outcome = new WindowsUpdateRepairOutcome(false, "The repair failed: " + ex.Message, []);
        }

        var diagnostics = outcome.Diagnostics();
        _reporter.Report(jobId, outcome.Succeeded ? Contracts.JobStatus.Completed : Contracts.JobStatus.Failed, outcome.Succeeded ? "Completed" : "Failed", 100, outcome.Message,
            errorCode: outcome.Succeeded ? null : WindowsUpdateRepairOutcome.ErrorCode, errorMessage: outcome.Succeeded ? null : outcome.Message,
            diagnostics: diagnostics.Length == 0 ? null : diagnostics);
        return Jobs.JobOutcome.Finished;
    }
}

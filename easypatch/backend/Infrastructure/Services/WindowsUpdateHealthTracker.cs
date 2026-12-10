using EasyPatch.Contracts.Agent;
using EasyPatch.Contracts.Updates;
using EasyPatch.Core.Entities;
using EasyPatch.Infrastructure.Data;

namespace EasyPatch.Infrastructure.Services;

/// <summary>
/// Keeps <see cref="Endpoint.WindowsUpdateHealth"/>: the services the agent reports and the HRESULTs of failed scans and installations
/// say whether Windows Update is broken. A broken service outranks a failed scan; each cause clears only on the evidence that set it
/// (the services are fine at the next inventory, a scan succeeds) or when a repair job completes.
/// </summary>
public static class WindowsUpdateHealthTracker
{
    /// <summary>The services as the agent reported them. An empty list (an older agent) changes nothing.</summary>
    public static void ApplyServices(EasyPatchDbContext db, Endpoint endpoint, IReadOnlyList<WindowsServiceInfo> services, DateTimeOffset now)
    {
        if (services.Count == 0)
        {
            return;
        }

        var result = WindowsUpdateHealth.FromServices(services);
        if (result.Broken)
        {
            Set(db, endpoint, WindowsUpdateHealthCauses.Services, result.Detail!, now);
        }
        else if (endpoint.WindowsUpdateHealth == WindowsUpdateHealthCauses.Services)
        {
            Clear(db, endpoint, now);
        }
    }

    /// <summary>A scan or an installation failed with <paramref name="code"/>. Codes that do not name a broken component change nothing.</summary>
    public static void ApplyFailure(EasyPatchDbContext db, Endpoint endpoint, string? code, DateTimeOffset now)
    {
        var result = WindowsUpdateHealth.FromErrorCode(code);
        if (result.Broken && endpoint.WindowsUpdateHealth != WindowsUpdateHealthCauses.Services)
        {
            Set(db, endpoint, WindowsUpdateHealthCauses.Error, result.Detail!, now);
        }
    }

    /// <summary>A scan succeeded: what a failed scan or installation showed is mended.</summary>
    public static void ScanSucceeded(EasyPatchDbContext db, Endpoint endpoint, DateTimeOffset now)
    {
        if (endpoint.WindowsUpdateHealth == WindowsUpdateHealthCauses.Error)
        {
            Clear(db, endpoint, now);
        }
    }

    /// <summary>A repair completed: the next inventory and scan decide again.</summary>
    public static void Repaired(EasyPatchDbContext db, Endpoint endpoint, DateTimeOffset now)
    {
        if (endpoint.WindowsUpdateHealth is not null)
        {
            Clear(db, endpoint, now);
        }
    }

    private static void Set(EasyPatchDbContext db, Endpoint endpoint, string cause, string detail, DateTimeOffset now)
    {
        detail = ScanIngestionService.Truncate(detail, 1000)!;
        if (endpoint.WindowsUpdateHealth == cause && endpoint.WindowsUpdateHealthDetail == detail)
        {
            return;
        }

        var announce = endpoint.WindowsUpdateHealth is null;
        endpoint.WindowsUpdateHealth = cause;
        endpoint.WindowsUpdateHealthDetail = detail;
        if (announce)
        {
            EndpointEvents.Add(db, endpoint, "WindowsUpdateBroken", "Windows Update is broken on this computer: " + detail, now, EventSeverity.Warning);
        }
    }

    private static void Clear(EasyPatchDbContext db, Endpoint endpoint, DateTimeOffset now)
    {
        endpoint.WindowsUpdateHealth = null;
        endpoint.WindowsUpdateHealthDetail = null;
        EndpointEvents.Add(db, endpoint, "WindowsUpdateHealthy", "Windows Update no longer shows a broken component.", now);
    }
}

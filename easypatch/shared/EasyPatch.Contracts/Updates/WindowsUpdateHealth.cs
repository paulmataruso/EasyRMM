using EasyPatch.Contracts.Agent;

namespace EasyPatch.Contracts.Updates;

/// <summary>Whether Windows Update itself is broken on a computer, as opposed to the network, a policy or a single update failing.</summary>
/// <param name="Broken">True when a Windows Update component is disabled, missing or damaged.</param>
/// <param name="Detail">What is wrong, in a sentence; null when nothing is.</param>
public sealed record WindowsUpdateHealthResult(bool Broken, string? Detail);

/// <summary>
/// Windows Update health: which services Windows Update needs and which HRESULTs mean a Windows Update component is broken. Only
/// what the Repair Windows Update job can plausibly mend counts as broken. A name that cannot be resolved (0x8024402C), a server that
/// is down or a policy that blocks Windows Update is not: repairing the computer would change nothing.
/// </summary>
public static class WindowsUpdateHealth
{
    /// <summary>The services Windows Update needs, in the order the repair starts them.</summary>
    public static IReadOnlyList<string> Services { get; } = ["cryptsvc", "bits", "wuauserv", "UsoSvc"];

    /// <summary>Services that every supported Windows has. UsoSvc (the Update Orchestrator) is absent from older Windows Server.</summary>
    private static readonly string[] Required = ["cryptsvc", "bits", "wuauserv"];

    private static readonly HashSet<uint> BrokenCodes =
    [
        0x80070422, // A required service is disabled.
        0x80246008, // Windows Update could not connect to BITS.
        0x80073712, // The component store is corrupted.
        0x800F0831, // The component store is missing a manifest.
        0x8024200D, // The update needs to be downloaded again (the download store is damaged).
        0x80246007, // The update was not downloaded (the download store is damaged).
        0x8024000E, // Invalid update metadata (the data store is damaged).
        0x8007000D, // Invalid data (the data store is damaged).
    ];

    /// <summary>True when the HRESULT means a Windows Update component is broken.</summary>
    public static bool IsBrokenComponent(uint hresult) => BrokenCodes.Contains(hresult);

    /// <summary>True when the code (<c>0x80070422</c> or a decimal HRESULT) means a Windows Update component is broken.</summary>
    public static bool IsBrokenComponent(string? code) => WindowsUpdateErrors.TryParse(code, out var value) && IsBrokenComponent(value);

    /// <summary>What a failed scan or installation says about Windows Update's health: broken for a code that names a broken component.</summary>
    public static WindowsUpdateHealthResult FromErrorCode(string? code) =>
        IsBrokenComponent(code)
            ? new WindowsUpdateHealthResult(true, $"{WindowsUpdateErrors.DescribeCode(code)} ({code})")
            : new WindowsUpdateHealthResult(false, null);

    /// <summary>
    /// Evaluates the services an agent reported. An empty list is unknown (an older agent or another platform) and is not broken.
    /// A required service that is disabled or does not exist is broken, and so is a disabled UsoSvc.
    /// </summary>
    public static WindowsUpdateHealthResult FromServices(IReadOnlyList<WindowsServiceInfo> services)
    {
        ArgumentNullException.ThrowIfNull(services);
        if (services.Count == 0)
        {
            return new WindowsUpdateHealthResult(false, null);
        }

        var problems = new List<string>();
        foreach (var name in Services)
        {
            var service = services.FirstOrDefault(s => string.Equals(s.Name, name, StringComparison.OrdinalIgnoreCase));
            if (service is null)
            {
                continue;
            }

            if (service.StartMode is null)
            {
                if (Required.Contains(name, StringComparer.OrdinalIgnoreCase))
                {
                    problems.Add($"{name} is missing");
                }
            }
            else if (string.Equals(service.StartMode, "Disabled", StringComparison.OrdinalIgnoreCase))
            {
                problems.Add($"{name} is disabled");
            }
        }

        return problems.Count == 0
            ? new WindowsUpdateHealthResult(false, null)
            : new WindowsUpdateHealthResult(true, "Windows Update needs services that are not available: " + string.Join(", ", problems) + ".");
    }
}

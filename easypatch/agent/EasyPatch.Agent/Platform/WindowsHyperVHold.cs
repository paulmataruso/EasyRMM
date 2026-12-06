using System.Runtime.Versioning;
using EasyPatch.Agent.Core.Abstractions;
using Microsoft.Win32;

namespace EasyPatch.Agent.Platform;

/// <summary>Reads EasyRMM's Hyper-V holds from the registry (64-bit view). No key means no hold.</summary>
[SupportedOSPlatform("windows")]
internal sealed class WindowsHyperVHold : IHyperVHold
{
    public IReadOnlyList<string> ReadHolds()
    {
        using var hklm = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64);
        using var holds = hklm.OpenSubKey(@"SOFTWARE\EasyRMM\HyperV\Hold");
        if (holds is null)
        {
            return [];
        }

        var all = new List<string>();
        foreach (var name in holds.GetSubKeyNames())
        {
            using var one = holds.OpenSubKey(name);
            // A hold whose value is missing or not text is still a hold: it is returned as it is and counts as live.
            all.Add(one?.GetValue("hold") as string ?? string.Empty);
        }

        return all;
    }
}

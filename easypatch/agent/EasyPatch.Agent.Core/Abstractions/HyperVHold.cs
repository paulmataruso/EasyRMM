using System.Globalization;
using System.Text.Json;

namespace EasyPatch.Agent.Core.Abstractions;

/// <summary>
/// The holds that EasyRMM's Hyper-V module writes on a computer while one of its operations runs or stopped half-way
/// (HKLM\SOFTWARE\EasyRMM\HyperV\Hold, one JSON value per operation). A restart must wait while one is live.
/// </summary>
public interface IHyperVHold
{
    /// <summary>The JSON text of every hold on the computer; empty when there is none. May throw when the store cannot be read.</summary>
    IReadOnlyList<string> ReadHolds();
}

/// <summary>When a hold is live. Only this computer's own clock is used, so a skewed clock elsewhere changes nothing.</summary>
public static class HyperVHoldRules
{
    /// <summary>
    /// Live when the operation is under its ceiling (seconds since it started) and has not stalled (seconds since its last progress).
    /// A clock that went back counts as live. A value that cannot be read counts as live: not holding is the mistake that matters.
    /// </summary>
    public static bool IsLive(string json, DateTimeOffset now)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var started = DateTimeOffset.Parse(root.GetProperty("startedAt").GetString()!, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal);
            var last = DateTimeOffset.Parse(root.GetProperty("lastProgressAt").GetString()!, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal);
            var ceiling = root.GetProperty("ceilingSeconds").GetDouble();
            var stalled = root.GetProperty("stalledLimitSeconds").GetDouble();
            return (now - started).TotalSeconds < ceiling && (now - last).TotalSeconds < stalled;
        }
        catch (Exception ex) when (ex is JsonException or KeyNotFoundException or InvalidOperationException or FormatException or ArgumentException)
        {
            return true;
        }
    }

    /// <summary>True when any hold is live. A store that cannot be read holds too.</summary>
    public static bool IsHeld(IHyperVHold source, DateTimeOffset now)
    {
        try
        {
            return source.ReadHolds().Any(h => IsLive(h, now));
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            return true;
        }
    }
}

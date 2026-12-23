namespace EasyPatch.Agent.Core.Help;

/// <summary>A screen the person can send a picture of.</summary>
public sealed record ScreenShotChoice(int Screen, bool Ticked, byte[] Jpeg);

/// <summary>The decisions of the Get help window that need no window.</summary>
public static class HelpRules
{
    public const int MaxText = 2000;
    public const int MaxShots = 4;
    public const int MaxShotBytes = 1024 * 1024;
    public const int MaxTotalBytes = 4 * 1024 * 1024;
    public const int MaxShotSide = 2560;
    public const string DefaultLabel = "Get help";

    public static string Label(HelpState state) => string.IsNullOrWhiteSpace(state.Label) ? DefaultLabel : state.Label;

    /// <summary>The size a picture is scaled to: the long side at most <paramref name="side"/>.</summary>
    public static (int Width, int Height) Fit(int width, int height, int side = MaxShotSide)
    {
        var longest = Math.Max(width, height);
        if (longest <= side)
        {
            return (width, height);
        }

        return (Math.Max(1, (int)((long)width * side / longest)), Math.Max(1, (int)((long)height * side / longest)));
    }

    /// <summary>The first encoding of a screen that fits in <see cref="MaxShotBytes"/>: lower quality first, then a
    /// smaller picture. Null when none does.</summary>
    public static byte[]? Encode(int width, int height, Func<int, int, long, byte[]> encode)
    {
        ArgumentNullException.ThrowIfNull(encode);
        var (w, h) = Fit(width, height);
        for (var step = 0; step < 4; step++)
        {
            foreach (var quality in new long[] { 80, 60, 40 })
            {
                var jpeg = encode(w, h, quality);
                if (jpeg.Length <= MaxShotBytes)
                {
                    return jpeg;
                }
            }

            (w, h) = (Math.Max(1, w * 3 / 4), Math.Max(1, h * 3 / 4));
        }

        return null;
    }

    /// <summary>One choice per screen, with only the screen the window was on ticked. The ticked screen comes first,
    /// so that it is never the one left out.</summary>
    public static IReadOnlyList<ScreenShotChoice> Choices(IReadOnlyList<byte[]?> screens, int current)
    {
        ArgumentNullException.ThrowIfNull(screens);
        return Enumerable.Range(0, screens.Count)
            .Where(i => screens[i] is not null)
            .OrderBy(i => i == current ? 0 : 1)
            .Select(i => new ScreenShotChoice(i, i == current, screens[i]!))
            .ToList();
    }

    /// <summary>The ticked pictures, as many as may be sent.</summary>
    public static IReadOnlyList<byte[]> ToSend(IEnumerable<ScreenShotChoice> choices)
    {
        var total = 0;
        return choices.Where(c => c.Ticked).Take(MaxShots).Select(c => c.Jpeg).TakeWhile(j => (total += j.Length) <= MaxTotalBytes).ToList();
    }

    /// <summary>Why the draft cannot be sent yet, or null.</summary>
    public static string? Problem(string text) =>
        string.IsNullOrWhiteSpace(text) ? "Write what you need help with."
        : text.Length > MaxText ? "Please make it shorter." : null;

    /// <summary>Where a request stands, in a sentence.</summary>
    public static string Describe(HelpRequestStatus request)
    {
        ArgumentNullException.ThrowIfNull(request);
        var who = string.IsNullOrWhiteSpace(request.Assignee) ? "Someone" : request.Assignee;
        return request.State switch
        {
            "in_progress" => $"{request.Reference}: {who} is looking at your request.",
            "closed" when !string.IsNullOrWhiteSpace(request.ClosingMessage) => $"{request.Reference}: Closed. {request.ClosingMessage}",
            "closed" => $"{request.Reference}: Closed.",
            _ => $"{request.Reference}: Received. Waiting for your IT team.",
        };
    }

    /// <summary>The sentences to tell the person about requests whose state changed since <paramref name="before"/>.
    /// A new request is not news: the window already said it was received.</summary>
    public static IReadOnlyList<string> Changes(HelpState before, HelpState now)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(now);
        var known = (before.Requests ?? []).ToDictionary(r => r.Id, r => r.State, StringComparer.Ordinal);
        return (now.Requests ?? [])
            .Where(r => known.TryGetValue(r.Id, out var state) && state != r.State && r.State != "open")
            .Select(Describe)
            .ToList();
    }

    public static string WhoReceives(HelpState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        var team = string.IsNullOrWhiteSpace(state.Organization) ? "Your IT team" : $"The IT team for {state.Organization}";
        return $"{team} receives this. A screenshot is kept for {state.ScreenshotDays} days.";
    }

    public static string ConnectQuestion(HelpConnectAsk ask)
    {
        ArgumentNullException.ThrowIfNull(ask);
        return $"{ask.Technician} from your IT team wants to see and control your screen.";
    }
}

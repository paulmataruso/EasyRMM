namespace EasyPatch.Agent.Core.Runtime;

/// <summary>
/// What the agent's command line can do, listed in <c>status --json</c> as <c>capabilities</c> so that a management
/// agent on the same computer (EasyRMM's) knows what it may ask for before it does.
/// </summary>
public static class CliCapabilities
{
    /// <summary>The <c>set-server &lt;url&gt;</c> command: change the server this agent talks to, after the engine
    /// at the new address accepted its credential (<see cref="AgentRuntime.SwitchServerAsync"/>).</summary>
    public const string SetServer = "set-server";

    public static IReadOnlyList<string> All { get; } = [SetServer];
}

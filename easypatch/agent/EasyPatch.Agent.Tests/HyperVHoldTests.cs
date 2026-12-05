using EasyPatch.Agent.Core.Abstractions;
using EasyPatch.Agent.Core.State;
using EasyPatch.Agent.Tests.Infrastructure;
using EasyPatch.Contracts;
using EasyPatch.Contracts.Agent;
using Xunit;

namespace EasyPatch.Agent.Tests;

/// <summary>A restart waits while a Hyper-V operation holds the computer (ADR-0099 section 1b.4), by this computer's own clock.</summary>
public sealed class HyperVHoldTests
{
    private sealed class FakeHold : IHyperVHold
    {
        public List<string> Holds { get; } = [];
        public bool Unreadable { get; set; }

        public IReadOnlyList<string> ReadHolds() => Unreadable ? throw new IOException("the registry cannot be read") : Holds;
    }

    private static string Hold(DateTimeOffset started, DateTimeOffset lastProgress, int stalled = 28800, int ceiling = 604800) =>
        $$"""{"startedAt":"{{started:O}}","lastProgressAt":"{{lastProgress:O}}","stalledLimitSeconds":{{stalled}},"ceilingSeconds":{{ceiling}},"kind":"apply","vm":"vm1"}""";

    private static AgentHarness Harness(FakeHold hold) => new(configurePlatform: p => p with { HyperVHold = hold });

    [Fact]
    public async Task A_restart_waits_while_a_hold_is_live_and_goes_ahead_when_it_lapses()
    {
        var hold = new FakeHold();
        using var h = Harness(hold);
        await h.EnrollWithTokenAsync();
        h.Users.SignedInUsers = 0;
        var now = h.Time.GetUtcNow();
        hold.Holds.Add(Hold(now, now));
        var job = AgentHarness.RestartJob(RestartMode.Immediate);

        await h.DeliverAsync(job);
        await h.RunJobsAndFlushAsync();
        await h.TickAsync(TimeSpan.FromMinutes(10));

        Assert.Empty(h.SystemRestart.Requests); // held
        Assert.Contains(h.Server.StatusesFor(job.JobId), r => r.Phase == "Held");
        Assert.Equal(JobRunState.WaitingForUser, h.Runtime.State.Read(s => s.FindJob(job.JobId)?.RunState));

        // No progress for longer than the stalled limit: the hold lapses by this computer's clock and the restart goes ahead.
        await h.TickAsync(TimeSpan.FromHours(9));
        Assert.Equal([TimeSpan.Zero], h.SystemRestart.Requests);
    }

    [Fact]
    public async Task A_hold_that_made_progress_keeps_the_restart_waiting_until_it_is_removed()
    {
        var hold = new FakeHold();
        using var h = Harness(hold);
        await h.EnrollWithTokenAsync();
        h.Users.SignedInUsers = 0;
        var job = AgentHarness.RestartJob(RestartMode.Immediate);
        hold.Holds.Add(Hold(h.Time.GetUtcNow(), h.Time.GetUtcNow()));
        await h.DeliverAsync(job);

        for (var i = 0; i < 20; i++)
        {
            await h.TickAsync(TimeSpan.FromHours(1));
            hold.Holds[0] = Hold(h.Time.GetUtcNow().AddHours(-20), h.Time.GetUtcNow()); // progress now
            Assert.Empty(h.SystemRestart.Requests);
        }

        hold.Holds.Clear();
        await h.TickAsync(TimeSpan.FromMinutes(1));
        Assert.Equal([TimeSpan.Zero], h.SystemRestart.Requests);
    }

    [Fact]
    public async Task A_hold_that_cannot_be_read_holds_and_a_job_still_fails_at_its_deadline()
    {
        var hold = new FakeHold { Unreadable = true };
        using var h = Harness(hold);
        await h.EnrollWithTokenAsync();
        h.Users.SignedInUsers = 0;
        var job = AgentHarness.RestartJob(RestartMode.Immediate);
        await h.DeliverAsync(job);
        await h.RunJobsAndFlushAsync();
        await h.TickAsync(TimeSpan.FromMinutes(5));
        Assert.Empty(h.SystemRestart.Requests);

        // The job's own deadline logic is unchanged: it fails after MaxWait.
        await h.TickAsync(Core.Jobs.RestartHandler.MaxWait + TimeSpan.FromMinutes(1));
        Assert.Equal("restart_not_performed", h.Server.StatusesFor(job.JobId)[^1].ErrorCode);
        Assert.Empty(h.SystemRestart.Requests);
    }

    [Fact]
    public async Task Without_a_hold_source_nothing_changes()
    {
        using var h = new AgentHarness();
        await h.EnrollWithTokenAsync();
        h.Users.SignedInUsers = 0;
        await h.DeliverAsync(AgentHarness.RestartJob(RestartMode.Immediate));
        await h.RunJobsAndFlushAsync();
        Assert.Equal([TimeSpan.Zero], h.SystemRestart.Requests);
    }

    [Fact]
    public void The_agent_declares_the_capability_only_with_a_hold_source_and_the_engine_keeps_it()
    {
        using var with = Harness(new FakeHold());
        using var without = new AgentHarness();
        Assert.Contains(AgentCapabilities.HyperVHold, with.Platform.Capabilities);
        Assert.DoesNotContain(AgentCapabilities.HyperVHold, without.Platform.Capabilities);
        Assert.Equal("hyperv-hold", AgentCapabilities.HyperVHold);
        Assert.Contains(AgentCapabilities.HyperVHold, AgentCapabilities.All); // the engine drops a capability that is not in All
    }

    [Theory]
    [InlineData(0, 0, true)]
    [InlineData(3600, 600, true)]
    [InlineData(40000, 40000, false)] // stalled: no progress for more than 8 hours
    [InlineData(700000, 10, false)] // over the ceiling
    [InlineData(-5000, -5000, true)] // a clock that went back
    public void The_rules_use_the_computers_own_clock(int startedSecondsAgo, int progressSecondsAgo, bool live)
    {
        var now = new DateTimeOffset(2026, 12, 5, 12, 0, 0, TimeSpan.Zero);
        Assert.Equal(live, HyperVHoldRules.IsLive(Hold(now.AddSeconds(-startedSecondsAgo), now.AddSeconds(-progressSecondsAgo)), now));
    }

    [Theory]
    [InlineData("")]
    [InlineData("not json")]
    [InlineData("{}")]
    [InlineData("""{"startedAt":"yesterday"}""")]
    public void A_hold_that_cannot_be_read_is_live(string json) =>
        Assert.True(HyperVHoldRules.IsLive(json, DateTimeOffset.UtcNow));
}

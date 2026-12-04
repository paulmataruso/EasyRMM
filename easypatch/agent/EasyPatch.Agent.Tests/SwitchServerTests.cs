using EasyPatch.Agent.Core.Runtime;
using EasyPatch.Agent.Core.State;
using EasyPatch.Agent.Tests.Infrastructure;
using EasyPatch.Communication;
using Xunit;

namespace EasyPatch.Agent.Tests;

/// <summary>Changing the server an enrolled agent talks to (EasyRMM moved to another name; ADR-0061).</summary>
public sealed class SwitchServerTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static readonly Uri NewServer = new("https://rmm.example.com");

    [Fact]
    public async Task The_agent_checks_in_at_the_new_address_and_then_keeps_it()
    {
        using var h = new AgentHarness();
        await h.EnrollWithTokenAsync();
        var before = h.Server.CheckIns.Count;

        Assert.True(await h.Runtime.SwitchServerAsync(NewServer, Ct));

        Assert.Equal(before + 1, h.Server.CheckIns.Count);
        Assert.Equal("https://rmm.example.com/", h.Runtime.State.Read(s => s.ServerUrl));
        Assert.Equal(AgentEnrollmentStatus.Active, h.Runtime.State.Read(s => s.Status));
        // What was written is read back after a restart.
        Assert.Equal("https://rmm.example.com/", h.Restart().State.Read(s => s.ServerUrl));
    }

    [Fact]
    public async Task The_check_in_is_a_probe_and_takes_no_job()
    {
        using var h = new AgentHarness();
        await h.EnrollWithTokenAsync();
        var job = h.Server.EnqueueJob(AgentHarness.SimpleJob(EasyPatch.Contracts.JobType.UpdateScan));

        Assert.True(await h.Runtime.SwitchServerAsync(NewServer, Ct));

        // The job was in the answer; the agent did not accept or acknowledge it, so the engine delivers it again.
        Assert.DoesNotContain(job.Job.JobId, h.Server.Acks);
        Assert.Empty(h.Runtime.State.Read(s => s.Jobs));
    }

    [Fact]
    public async Task Nothing_changes_when_the_new_address_does_not_answer()
    {
        using var h = new AgentHarness();
        await h.EnrollWithTokenAsync();
        var original = h.Runtime.State.Read(s => s.ServerUrl);
        h.Server.NetworkDown = true;

        await Assert.ThrowsAsync<AgentTransientException>(() => h.Runtime.SwitchServerAsync(NewServer, Ct));

        Assert.Equal(original, h.Runtime.State.Read(s => s.ServerUrl));
        Assert.Equal(AgentEnrollmentStatus.Active, h.Runtime.State.Read(s => s.Status));
    }

    [Fact]
    public async Task A_refused_credential_changes_nothing_and_does_not_revoke_the_agent()
    {
        using var h = new AgentHarness();
        await h.EnrollWithTokenAsync();
        var original = h.Runtime.State.Read(s => s.ServerUrl);
        var credential = h.Runtime.State.Read(s => s.CredentialId)!;
        h.Server.Revoke(credential);

        await Assert.ThrowsAsync<AgentAuthException>(() => h.Runtime.SwitchServerAsync(NewServer, Ct));

        // Another address refusing the credential says nothing about the server that issued it.
        Assert.Equal(original, h.Runtime.State.Read(s => s.ServerUrl));
        Assert.Equal(AgentEnrollmentStatus.Active, h.Runtime.State.Read(s => s.Status));
        Assert.Equal(credential, h.Runtime.State.Read(s => s.CredentialId));
    }

    [Fact]
    public async Task The_same_address_is_not_a_change_and_plain_http_is_refused()
    {
        using var h = new AgentHarness();
        await h.EnrollWithTokenAsync();
        var before = h.Server.CheckIns.Count;

        Assert.False(await h.Runtime.SwitchServerAsync(new Uri("https://easypatch.test"), Ct));
        Assert.Equal(before, h.Server.CheckIns.Count);

        await Assert.ThrowsAsync<ArgumentException>(() => h.Runtime.SwitchServerAsync(new Uri("http://rmm.example.com"), Ct));
        Assert.Equal(before, h.Server.CheckIns.Count);
    }

    [Fact]
    public async Task An_agent_that_is_not_enrolled_has_no_server_to_change()
    {
        using var h = new AgentHarness();
        await Assert.ThrowsAsync<InvalidOperationException>(() => h.Runtime.SwitchServerAsync(NewServer, Ct));
    }

    [Fact]
    public void The_command_is_listed_among_the_capabilities_status_reports()
    {
        Assert.Contains(CliCapabilities.SetServer, CliCapabilities.All);
        Assert.Equal("set-server", CliCapabilities.SetServer);
    }
}

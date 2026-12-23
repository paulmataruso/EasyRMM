using System.Buffers.Binary;
using System.IO.Pipes;
using EasyPatch.Agent.Core.Help;
using Xunit;

namespace EasyPatch.Agent.Tests;

public sealed class HelpTests
{
    private static HelpRequestStatus Request(string state, string? assignee = null, string? message = null) =>
        new() { Id = "1", Reference = "H-1", State = state, Assignee = assignee, ClosingMessage = message };

    [Fact]
    public void ScreensAreTickedOnlyWhereTheWindowWasAndCapped()
    {
        var one = new byte[] { 1 };
        var choices = HelpRules.Choices([one, null, one, one, one, one], current: 3);
        Assert.Equal([3, 0, 2, 4, 5], choices.Select(c => c.Screen));
        Assert.Equal([true, false, false, false, false], choices.Select(c => c.Ticked));
        Assert.Single(HelpRules.ToSend(choices));
        Assert.Equal(HelpRules.MaxShots, HelpRules.ToSend(choices.Select(c => c with { Ticked = true })).Count);

        var big = new ScreenShotChoice(0, true, new byte[HelpRules.MaxShotBytes]);
        Assert.Equal(4, HelpRules.ToSend(Enumerable.Repeat(big, 6)).Count);
    }

    [Theory]
    [InlineData(1920, 1080, 1920, 1080)]
    [InlineData(5120, 1440, 2560, 720)]
    [InlineData(1440, 5120, 720, 2560)]
    public void PicturesAreScaledToTheLongSide(int w, int h, int width, int height) =>
        Assert.Equal((width, height), HelpRules.Fit(w, h));

    [Fact]
    public void EncodingLowersTheQualityThenTheSize()
    {
        var tried = new List<(int, long)>();
        var fits = HelpRules.Encode(2560, 1440, (w, _, q) =>
        {
            tried.Add((w, q));
            return new byte[w < 2560 ? 10 : HelpRules.MaxShotBytes + 1];
        });
        Assert.Equal(10, fits!.Length);
        Assert.Equal([(2560, 80L), (2560, 60L), (2560, 40L), (1920, 80L)], tried);
        Assert.Null(HelpRules.Encode(100, 100, (_, _, _) => new byte[HelpRules.MaxShotBytes + 1]));
    }

    [Fact]
    public void WordsForThePerson()
    {
        Assert.Equal("Get help", HelpRules.Label(new HelpState()));
        Assert.Equal("Ask Contoso", HelpRules.Label(new HelpState { Label = "Ask Contoso" }));
        Assert.NotNull(HelpRules.Problem("  "));
        Assert.NotNull(HelpRules.Problem(new string('a', HelpRules.MaxText + 1)));
        Assert.Null(HelpRules.Problem("printer"));
        Assert.Equal("H-1: Anna is looking at your request.", HelpRules.Describe(Request("in_progress", "Anna")));
        Assert.Equal("H-1: Closed. Fixed.", HelpRules.Describe(Request("closed", message: "Fixed.")));
        Assert.Equal("H-1: Closed.", HelpRules.Describe(Request("closed")));
        Assert.Contains("Waiting", HelpRules.Describe(Request("open")));
        Assert.Contains("Contoso", HelpRules.WhoReceives(new HelpState { Organization = "Contoso", ScreenshotDays = 30 }));
        Assert.StartsWith("Anna from", HelpRules.ConnectQuestion(new HelpConnectAsk { Technician = "Anna" }));
    }

    [Fact]
    public void OnlyAChangeOfStateIsNews()
    {
        var open = new HelpState { Requests = [Request("open")] };
        var taken = new HelpState { Requests = [Request("in_progress", "Anna")] };
        Assert.Single(HelpRules.Changes(open, taken));
        Assert.Empty(HelpRules.Changes(open, open));
        Assert.Empty(HelpRules.Changes(new HelpState(), taken));
        Assert.Empty(HelpRules.Changes(taken, open));
    }

    [Fact]
    public async Task TheClientAsksAndTheServiceAnswers()
    {
        var name = "easyrmm-help-test-" + Guid.NewGuid().ToString("N");
        await using var server = new NamedPipeServerStream(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
        var asked = new List<HelpMessage>();
        var replies = new Queue<HelpMessage>([
            new() { Type = HelpMessage.State, Current = new HelpState { Enabled = true, Logo = "aGk=", LogoHash = "h" } },
            new() { Type = HelpMessage.State, Current = new HelpState { Enabled = true, LogoHash = "h" } },
            new() { Type = HelpMessage.Submitted, Reference = "H-7" },
            new() { Type = HelpMessage.Error, Problem = "Wait a few minutes." },
            new() { Type = HelpMessage.Ok },
        ]);
        var serve = Task.Run(async () =>
        {
            await server.WaitForConnectionAsync(TestContext.Current.CancellationToken);
            while (replies.TryDequeue(out var reply))
            {
                asked.Add(await HelpFrames.ReadAsync(server, TestContext.Current.CancellationToken));
                await HelpFrames.WriteAsync(server, reply, TestContext.Current.CancellationToken);
            }

            server.Disconnect();
        }, TestContext.Current.CancellationToken);

        var connects = 0;
        using var client = new HelpClient(async ct =>
        {
            if (connects++ > 0)
            {
                return null;
            }

            var pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous);
            await pipe.ConnectAsync(5000, ct);
            return pipe;
        });
        var token = TestContext.Current.CancellationToken;
        Assert.Equal("aGk=", (await client.RefreshAsync(token)).Logo);
        Assert.Equal("aGk=", (await client.RefreshAsync(token)).Logo);
        var id = Guid.NewGuid();
        var sent = await client.SubmitAsync(id, "help", [[1, 2, 3]], token);
        Assert.True(sent.Sent);
        Assert.Contains("H-7", sent.Text);
        Assert.Equal("Wait a few minutes.", (await client.SubmitAsync(id, "help", [], token)).Text);
        Assert.True(await client.AnswerAsync("ask", allow: false, token));
        await serve;

        Assert.Equal("h", asked[1].LogoHash);
        Assert.Equal(id.ToString(), asked[2].Id);
        Assert.Equal<byte>([1, 2, 3], asked[2].Screenshots![0]);
        Assert.Null(asked[3].Screenshots);
        Assert.Equal("refuse", asked[4].Choice);

        // The service is gone: Get help is off and nothing is claimed sent.
        Assert.False((await client.RefreshAsync(token)).Enabled);
        Assert.False((await client.SubmitAsync(id, "help", [], token)).Sent);
    }

    [Fact]
    public async Task BadFramesAreRefused()
    {
        foreach (var length in new[] { 0, -1, HelpFrames.MaxAnswerBytes + 1 })
        {
            var header = new byte[4];
            BinaryPrimitives.WriteInt32LittleEndian(header, length);
            await Assert.ThrowsAsync<InvalidDataException>(() => HelpFrames.ReadAsync(new MemoryStream(header), CancellationToken.None));
        }

        await Assert.ThrowsAsync<InvalidDataException>(() => HelpFrames.ReadAsync(new MemoryStream([1, 0, 0, 0, (byte)'x']), CancellationToken.None));
        await Assert.ThrowsAsync<EndOfStreamException>(() => HelpFrames.ReadAsync(new MemoryStream([9, 0, 0, 0]), CancellationToken.None));
    }
}

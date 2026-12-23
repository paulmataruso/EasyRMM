namespace EasyPatch.Agent.Core.Help;

/// <summary>What a request came to.</summary>
public sealed record HelpResult(bool Sent, string Text);

/// <summary>
/// The tray's side of the Get help pipe: one connection, one question at a time. <paramref name="connect"/> opens it
/// and returns null when there is no service to trust, such as on a computer whose EasyRMM agent is too old.
/// </summary>
public sealed class HelpClient(Func<CancellationToken, Task<Stream?>> connect) : IDisposable
{
    private const string NotReached = "It could not be sent. Check the computer is connected, then try again.";

    private readonly SemaphoreSlim _one = new(1, 1);
    private Stream? _stream;
    private HelpState _state = new();

    /// <summary>The last state read; off when the service cannot be reached.</summary>
    public HelpState State => _state;

    /// <summary>Reads where things stand. A lost service means Get help is off until it is back.</summary>
    public async Task<HelpState> RefreshAsync(CancellationToken cancellationToken)
    {
        var answer = await AskAsync(new HelpMessage { Type = HelpMessage.State, LogoHash = _state.LogoHash }, cancellationToken);
        if (answer?.Current is not { } now)
        {
            return _state = new HelpState();
        }

        // The logo is sent only when it changed.
        _state = now.Logo is null && now.LogoHash is not null && now.LogoHash == _state.LogoHash ? now with { Logo = _state.Logo } : now;
        return _state;
    }

    /// <summary>Sends a request. <paramref name="id"/> stays the same when the person tries again, so that it is taken
    /// once.</summary>
    public async Task<HelpResult> SubmitAsync(Guid id, string text, IReadOnlyList<byte[]> screenshots, CancellationToken cancellationToken)
    {
        var answer = await AskAsync(new HelpMessage
        {
            Type = HelpMessage.Submit,
            Id = id.ToString(),
            Text = text,
            Screenshots = screenshots.Count == 0 ? null : screenshots,
        }, cancellationToken);
        return answer switch
        {
            { Type: HelpMessage.Submitted, Reference: { } reference } => new(true, $"Your request was received. Its number is {reference}."),
            { Problem: { Length: > 0 } problem } => new(false, problem),
            _ => new(false, NotReached),
        };
    }

    /// <summary>Carries the person's Allow or Not now. False when it did not reach the server.</summary>
    public async Task<bool> AnswerAsync(string askId, bool allow, CancellationToken cancellationToken)
    {
        var answer = await AskAsync(new HelpMessage { Type = HelpMessage.Answer, AskId = askId, Choice = allow ? "allow" : "refuse" }, cancellationToken);
        return answer?.Type == HelpMessage.Ok;
    }

    private async Task<HelpMessage?> AskAsync(HelpMessage question, CancellationToken cancellationToken)
    {
        await _one.WaitAsync(cancellationToken);
        try
        {
            _stream ??= await connect(cancellationToken);
            if (_stream is null)
            {
                return null;
            }

            await HelpFrames.WriteAsync(_stream, question, cancellationToken);
            return await HelpFrames.ReadAsync(_stream, cancellationToken);
        }
        catch (Exception ex) when (ex is IOException or InvalidDataException or ObjectDisposedException or TimeoutException or UnauthorizedAccessException)
        {
            _stream?.Dispose();
            _stream = null;
            return null;
        }
        finally
        {
            _one.Release();
        }
    }

    public void Dispose()
    {
        _stream?.Dispose();
        _one.Dispose();
    }
}

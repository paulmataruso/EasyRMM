using System.Buffers.Binary;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace EasyPatch.Agent.Core.Help;

/// <summary>One frame of the Get help pipe (<c>\\.\pipe\EasyRMMHelp</c>), which the EasyRMM agent's service serves: a
/// 32-bit little-endian length and this as JSON. The tray asks and the service answers; nothing is pushed.</summary>
public sealed record HelpMessage
{
    public const string State = "state";
    public const string Submit = "submit";
    public const string Submitted = "submitted";
    public const string Answer = "answer";
    public const string Ok = "ok";
    public const string Error = "error";

    public required string Type { get; init; }
    public string? LogoHash { get; init; }

    [JsonPropertyName("state")]
    public HelpState? Current { get; init; }

    public string? Id { get; init; }
    public string? Text { get; init; }
    public IReadOnlyList<byte[]>? Screenshots { get; init; }
    public string? Reference { get; init; }
    public string? AskId { get; init; }

    [JsonPropertyName("answer")]
    public string? Choice { get; init; }

    [JsonPropertyName("error")]
    public string? Problem { get; init; }
}

/// <summary>What this user's tray shows.</summary>
public sealed record HelpState
{
    public bool Enabled { get; init; }
    public string? Label { get; init; }
    public string? Organization { get; init; }
    public string? Title { get; init; }
    public string? Logo { get; init; }
    public string? LogoHash { get; init; }
    public int ScreenshotDays { get; init; }
    public IReadOnlyList<HelpRequestStatus>? Requests { get; init; }
    public HelpConnectAsk? Connect { get; init; }
}

public sealed record HelpRequestStatus
{
    public string Id { get; init; } = "";
    public string Reference { get; init; } = "";
    public string State { get; init; } = "";
    public string? Assignee { get; init; }
    public string? ClosingMessage { get; init; }
    public DateTimeOffset CreatedAt { get; init; }
}

public sealed record HelpConnectAsk
{
    public string Id { get; init; } = "";
    public string Technician { get; init; } = "";
    public DateTimeOffset ExpiresAt { get; init; }
}

public static class HelpFrames
{
    public const string PipeName = "EasyRMMHelp";

    /// <summary>Largest answer accepted from the service (it carries the logo).</summary>
    public const int MaxAnswerBytes = 2 * 1024 * 1024;

    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    public static async Task WriteAsync(Stream stream, HelpMessage message, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(stream);
        var json = JsonSerializer.SerializeToUtf8Bytes(message, Json);
        var frame = new byte[4 + json.Length];
        BinaryPrimitives.WriteInt32LittleEndian(frame, json.Length);
        json.CopyTo(frame, 4);
        await stream.WriteAsync(frame, cancellationToken);
        await stream.FlushAsync(cancellationToken);
    }

    /// <summary>Reads one answer. Throws <see cref="InvalidDataException"/> on a bad or cut frame and
    /// <see cref="EndOfStreamException"/> when the service has gone.</summary>
    public static async Task<HelpMessage> ReadAsync(Stream stream, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(stream);
        var header = new byte[4];
        await stream.ReadExactlyAsync(header, cancellationToken);
        var length = BinaryPrimitives.ReadInt32LittleEndian(header);
        if (length <= 0 || length > MaxAnswerBytes)
        {
            throw new InvalidDataException("Invalid Get help frame length.");
        }

        var body = new byte[length];
        await stream.ReadExactlyAsync(body, cancellationToken);
        try
        {
            return JsonSerializer.Deserialize<HelpMessage>(body, Json) ?? throw new InvalidDataException("Empty Get help frame.");
        }
        catch (JsonException ex)
        {
            throw new InvalidDataException("Malformed Get help frame.", ex);
        }
    }
}

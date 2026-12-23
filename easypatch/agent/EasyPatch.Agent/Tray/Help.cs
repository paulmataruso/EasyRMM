using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO.Pipes;
using System.Security.Principal;
using EasyPatch.Agent.Core.Help;
using EasyPatch.Agent.Platform;

namespace EasyPatch.Agent.Tray;

/// <summary>
/// Get help in the tray. The tray talks to the EasyRMM agent's service over its own pipe: it shows the window, takes a
/// screenshot only when the person asks, and puts a technician's connect question to them.
/// </summary>
internal sealed class HelpController : IDisposable
{
    private readonly HelpClient _client = new(ConnectAsync);
    private readonly System.Windows.Forms.Timer _timer = new() { Interval = 5000 };
    private readonly CancellationTokenSource _cts = new();
    private readonly Action<string, string> _notify;
    private readonly Action _changed;
    private HelpForm? _form;
    private ConnectForm? _connect;
    private string? _asked;
    private bool _busy;

    public HelpController(Action<string, string> notify, Action changed)
    {
        _notify = notify;
        _changed = changed;
        _timer.Tick += async (_, _) => await RefreshAsync();
        _timer.Start();
    }

    public HelpState State => _client.State;

    public void Open()
    {
        if (!State.Enabled)
        {
            return;
        }

        if (_form is null || _form.IsDisposed)
        {
            _form = new HelpForm(_client, _cts.Token);
        }

        _form.Display(State);
        _form.Show();
        _form.Activate();
    }

    private async Task RefreshAsync()
    {
        if (_busy)
        {
            return;
        }

        _busy = true;
        try
        {
            var before = _client.State;
            var now = await _client.RefreshAsync(_cts.Token);
            foreach (var news in HelpRules.Changes(before, now))
            {
                _notify(HelpRules.Label(now), news);
            }

            if (_form is { IsDisposed: false, Visible: true })
            {
                _form.Display(now);
            }

            Ask(now.Connect);
            _changed();
        }
        catch (OperationCanceledException) when (_cts.IsCancellationRequested)
        {
        }
        finally
        {
            _busy = false;
        }
    }

    private void Ask(HelpConnectAsk? ask)
    {
        if (ask is null)
        {
            _connect?.Withdraw();
            _connect = null;
            return;
        }

        if (ask.Id == _asked)
        {
            return;
        }

        _asked = ask.Id;
        _connect?.Withdraw();
        _connect = new ConnectForm(ask, async allow =>
        {
            if (!await _client.AnswerAsync(ask.Id, allow, _cts.Token))
            {
                _notify(HelpRules.Label(State), "Your answer could not be sent.");
            }
        });
        _connect.Show();
        _connect.Activate();
    }

    private static async Task<Stream?> ConnectAsync(CancellationToken cancellationToken)
    {
        var pipe = new NamedPipeClientStream(".", HelpFrames.PipeName, EasyPatch.Agent.Core.Ipc.TrayFrames.ClientAccess, PipeOptions.Asynchronous,
            TokenImpersonationLevel.Identification, HandleInheritability.None);
        try
        {
            await pipe.ConnectAsync(500, cancellationToken);

            // Only a service may serve the pipe: a user program that took the name first is told nothing.
            if (NativeMethods.GetNamedPipeServerSessionId(pipe.SafePipeHandle, out var session) && session == 0)
            {
                return pipe;
            }
        }
        catch (Exception ex) when (ex is IOException or TimeoutException or UnauthorizedAccessException)
        {
        }

        await pipe.DisposeAsync();
        return null;
    }

    public void Dispose()
    {
        _cts.Cancel();
        _timer.Dispose();
        _form?.Dispose();
        _connect?.Dispose();
        _client.Dispose();
        _cts.Dispose();
    }
}

/// <summary>Pictures of the screens, as the signed-in user sees them.</summary>
internal static class ScreenCapture
{
    /// <summary>One JPEG per screen, null for a screen that cannot be captured (a locked screen, a Windows security
    /// prompt).</summary>
    public static IReadOnlyList<byte[]?> All() => Screen.AllScreens.Select(s => One(s.Bounds)).ToList();

    private static byte[]? One(Rectangle bounds)
    {
        try
        {
            using var full = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format24bppRgb);
            using (var g = Graphics.FromImage(full))
            {
                g.CopyFromScreen(bounds.Location, Point.Empty, bounds.Size);
            }

            return HelpRules.Encode(full.Width, full.Height, (width, height, quality) => Jpeg(full, width, height, quality));
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or System.Runtime.InteropServices.ExternalException or ArgumentException)
        {
            return null;
        }
    }

    private static byte[] Jpeg(Bitmap source, int width, int height, long quality)
    {
        using var scaled = new Bitmap(width, height, PixelFormat.Format24bppRgb);
        using (var g = Graphics.FromImage(scaled))
        {
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.DrawImage(source, 0, 0, width, height);
        }

        var codec = ImageCodecInfo.GetImageEncoders().First(c => c.FormatID == ImageFormat.Jpeg.Guid);
        using var parameters = new EncoderParameters(1);
        parameters.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, quality);
        using var stream = new MemoryStream();
        scaled.Save(stream, codec, parameters);
        return stream.ToArray();
    }

    public static Image Load(byte[] jpeg)
    {
        using var stream = new MemoryStream(jpeg);
        using var image = Image.FromStream(stream);
        return new Bitmap(image);
    }
}

/// <summary>The Get help window.</summary>
internal sealed class HelpForm : Form
{
    private readonly HelpClient _client;
    private readonly CancellationToken _cancellation;
    private readonly PictureBox _logo = new() { SizeMode = PictureBoxSizeMode.Zoom, Size = new Size(48, 48), Visible = false };
    private readonly Label _title = Line(bold: true);
    private readonly Label _organization = Line();
    private readonly Label _question = Line();
    private readonly TextBox _text = new()
    {
        Multiline = true,
        AcceptsReturn = true,
        ScrollBars = ScrollBars.Vertical,
        MaxLength = HelpRules.MaxText,
        Height = 130,
        Width = 440,
        AccessibleName = "What do you need help with?",
    };

    private readonly Label _count = Line();
    private readonly Button _add = new() { Text = "Add a screenshot", AutoSize = true };
    private readonly FlowLayoutPanel _shots = new() { AutoSize = true, MaximumSize = new Size(440, 0), WrapContents = true };
    private readonly Label _who = Line();
    private readonly Label _result = Line(bold: true);
    private readonly Label _requests = Line();
    private readonly Button _send = new() { Text = "Send", AutoSize = true };
    private readonly Button _cancel = new() { Text = "Close", AutoSize = true, DialogResult = DialogResult.Cancel };
    private readonly List<ScreenShotChoice> _choices = [];
    private Guid _id = Guid.NewGuid();
    private string? _logoHash;

    public HelpForm(HelpClient client, CancellationToken cancellation)
    {
        _client = client;
        _cancellation = cancellation;
        AutoScaleMode = AutoScaleMode.Dpi;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = true;
        StartPosition = FormStartPosition.CenterScreen;
        Icon = AppIcons.Small;
        _question.Text = "What do you need help with?";

        var buttons = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.RightToLeft, Width = 440, MinimumSize = new Size(440, 0) };
        buttons.Controls.AddRange([_cancel, _send]);
        var column = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.TopDown, WrapContents = false, Padding = new Padding(16) };
        column.Controls.AddRange([_logo, _title, _organization, _question, _text, _count, _add, _shots, _who, _result, buttons, _requests]);
        Controls.Add(column);

        AcceptButton = _send;
        CancelButton = _cancel;
        _cancel.Click += (_, _) => Close();
        _text.TextChanged += (_, _) => _count.Text = $"{_text.TextLength} of {HelpRules.MaxText} characters";
        _add.Click += async (_, _) => await CaptureAsync();
        _send.Click += async (_, _) => await SendAsync();
        _count.Text = $"0 of {HelpRules.MaxText} characters";
        Shown += (_, _) => _text.Focus();
    }

    private static Label Line(bool bold = false)
    {
        var label = new Label { AutoSize = true, MaximumSize = new Size(440, 0), Margin = new Padding(3, 3, 3, 6), UseMnemonic = false };
        if (bold)
        {
            label.Font = new Font(label.Font, FontStyle.Bold);
        }

        return label;
    }

    public void Display(HelpState state)
    {
        Text = HelpRules.Label(state);
        _title.Text = string.IsNullOrWhiteSpace(state.Title) ? HelpRules.Label(state) : state.Title;
        _organization.Text = state.Organization ?? "";
        _who.Text = HelpRules.WhoReceives(state);
        _requests.Text = string.Join(Environment.NewLine, (state.Requests ?? []).Take(5).Select(HelpRules.Describe));
        if (state.Logo is { Length: > 0 } logo && state.LogoHash != _logoHash)
        {
            try
            {
                _logo.Image?.Dispose();
                _logo.Image = ScreenCapture.Load(Convert.FromBase64String(logo));
                _logo.Visible = true;
                _logoHash = state.LogoHash;
            }
            catch (Exception ex) when (ex is FormatException or ArgumentException)
            {
                _logo.Visible = false;
            }
        }
    }

    private async Task CaptureAsync()
    {
        var current = Array.IndexOf(Screen.AllScreens, Screen.FromControl(this));
        _add.Enabled = false;
        Hide();
        try
        {
            await Task.Delay(400, _cancellation); // let the window leave the screen
            var choices = HelpRules.Choices(ScreenCapture.All(), current);
            _choices.Clear();
            _choices.AddRange(choices);
            _result.Text = choices.Count == 0 ? "The screen cannot be captured now. It may be locked or showing a Windows security prompt." : "";
            ShowChoices();
        }
        finally
        {
            Show();
            Activate();
            _add.Enabled = true;
        }
    }

    private void ShowChoices()
    {
        foreach (Control old in _shots.Controls.Cast<Control>().ToList())
        {
            old.Dispose();
        }

        _shots.Controls.Clear();
        foreach (var choice in _choices.ToList())
        {
            var box = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.TopDown, WrapContents = false };
            var image = ScreenCapture.Load(choice.Jpeg);
            var preview = new PictureBox
            {
                Image = image,
                SizeMode = PictureBoxSizeMode.Zoom,
                Size = new Size(200, 120),
                Cursor = Cursors.Hand,
                AccessibleName = $"Picture of screen {choice.Screen + 1}",
            };
            preview.Disposed += (_, _) => image.Dispose();
            preview.Click += (_, _) => ShowLarge(choice);
            var tick = new CheckBox { Text = $"Send screen {choice.Screen + 1}", Checked = choice.Ticked, AutoSize = true };
            tick.CheckedChanged += (_, _) =>
            {
                var at = _choices.FindIndex(c => c.Screen == choice.Screen);
                if (at >= 0)
                {
                    _choices[at] = _choices[at] with { Ticked = tick.Checked };
                }
            };
            var large = new LinkLabel { Text = "Show larger", AutoSize = true };
            large.LinkClicked += (_, _) => ShowLarge(choice);
            var remove = new LinkLabel { Text = "Remove", AutoSize = true };
            remove.LinkClicked += (_, _) =>
            {
                _choices.RemoveAll(c => c.Screen == choice.Screen);
                ShowChoices();
            };
            box.Controls.AddRange([preview, tick, large, remove]);
            _shots.Controls.Add(box);
        }
    }

    private void ShowLarge(ScreenShotChoice choice)
    {
        using var image = ScreenCapture.Load(choice.Jpeg);
        var area = Screen.FromControl(this).WorkingArea;
        using var window = new Form
        {
            Text = $"Screen {choice.Screen + 1}",
            Size = new Size(area.Width * 8 / 10, area.Height * 8 / 10),
            StartPosition = FormStartPosition.CenterScreen,
            KeyPreview = true,
        };
        window.KeyDown += (_, e) =>
        {
            if (e.KeyCode == Keys.Escape)
            {
                window.Close();
            }
        };
        window.Controls.Add(new PictureBox { Image = image, SizeMode = PictureBoxSizeMode.Zoom, Dock = DockStyle.Fill });
        window.ShowDialog(this);
    }

    private async Task SendAsync()
    {
        if (HelpRules.Problem(_text.Text) is { } problem)
        {
            _result.Text = problem;
            _text.Focus();
            return;
        }

        _send.Enabled = false;
        _send.Text = "Sending…";
        try
        {
            // The text stays in the window until the server has it, and the ID stays the same so that a second try is
            // not a second request.
            var result = await _client.SubmitAsync(_id, _text.Text, HelpRules.ToSend(_choices), _cancellation);
            _result.Text = result.Text;
            if (result.Sent)
            {
                _id = Guid.NewGuid();
                _text.Clear();
                _choices.Clear();
                ShowChoices();
            }

            _send.Text = result.Sent ? "Send" : "Try again";
        }
        finally
        {
            _send.Enabled = true;
        }
    }
}

/// <summary>"Someone wants to see your screen": Allow or Not now. Closing the window, Escape and Enter mean Not now.</summary>
internal sealed class ConnectForm : Form
{
    private readonly System.Windows.Forms.Timer _expiry = new();
    private bool _answered;

    public ConnectForm(HelpConnectAsk ask, Func<bool, Task> answer)
    {
        Text = "Your IT team";
        AutoScaleMode = AutoScaleMode.Dpi;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        TopMost = true;
        StartPosition = FormStartPosition.CenterScreen;
        Icon = AppIcons.Small;

        var question = new Label
        {
            Text = HelpRules.ConnectQuestion(ask),
            AutoSize = true,
            MaximumSize = new Size(380, 0),
            UseMnemonic = false,
            Margin = new Padding(3, 3, 3, 12),
        };
        var allow = new Button { Text = "&Allow", AutoSize = true };
        var notNow = new Button { Text = "&Not now", AutoSize = true };
        var buttons = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.RightToLeft, MinimumSize = new Size(380, 0) };
        buttons.Controls.AddRange([notNow, allow]);
        var column = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.TopDown, WrapContents = false, Padding = new Padding(16) };
        column.Controls.AddRange([question, buttons]);
        Controls.Add(column);

        AcceptButton = notNow;
        CancelButton = notNow;
        ActiveControl = notNow;
        allow.Click += async (_, _) => await AnswerAsync(true);
        notNow.Click += async (_, _) => await AnswerAsync(false);
        FormClosing += async (_, e) =>
        {
            if (e.CloseReason == CloseReason.UserClosing && !_answered)
            {
                _answered = true;
                await answer(false);
            }
        };

        async Task AnswerAsync(bool yes)
        {
            _answered = true;
            Close();
            await answer(yes);
        }

        var left = ask.ExpiresAt - DateTimeOffset.UtcNow;
        _expiry.Interval = (int)Math.Clamp(left.TotalMilliseconds, 1000, 130_000);
        _expiry.Tick += (_, _) => Withdraw();
        _expiry.Start();
    }

    /// <summary>Takes the question away without answering it: it is no longer open.</summary>
    public void Withdraw()
    {
        _answered = true;
        if (!IsDisposed)
        {
            Close();
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _expiry.Dispose();
        }

        base.Dispose(disposing);
    }
}

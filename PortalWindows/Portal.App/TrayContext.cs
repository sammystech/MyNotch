using System.Diagnostics;
using Portal.Core;

namespace Portal.App;

/// The tray app: receives from iPhone / Mac / other PCs and sends to them.
sealed class TrayContext : ApplicationContext
{
    readonly Control _ui = new();                 // marshals Core events onto the UI thread
    readonly NotifyIcon _tray;
    readonly PortalReceiver _receiver;
    readonly DropStrip _strip;
    readonly System.Windows.Forms.Timer _browseTimer = new() { Interval = 15_000 };
    List<PortalPeer> _peers = [];
    string? _selected;
    bool _sending;

    public TrayContext()
    {
        _ui.CreateControl();
        _receiver = new PortalReceiver(Environment.MachineName);
        _tray = new NotifyIcon { Icon = Previews.AppIcon(), Text = "Portal", Visible = true, ContextMenuStrip = new ContextMenuStrip() };
        _tray.ContextMenuStrip.Opening += (_, _) => BuildMenu();
        _tray.BalloonTipClicked += (_, _) => OpenFolder();
        _tray.DoubleClick += (_, _) => OpenFolder();
        BuildMenu();

        _strip = new DropStrip(files => Send(files.Select(f => SendItem.FromFile(f, SafePreview)).ToList()));
        _strip.Show();

        _receiver.PairingRequested += (who, code) => Ui(() => new ShowCodeWindow(who, code).Show());
        _receiver.PairedWith += who => Ui(() => Balloon("Paired", $"{who} can now send to this PC."));
        _receiver.Completed += a => Ui(() => Arrived(a));
        _receiver.Aborted += m => Ui(() => Balloon("Transfer interrupted", $"{m.Name} from {m.From} didn't finish."));
        try { _receiver.Start(); }
        catch (Exception e) { Balloon("Portal can't receive", e.Message); }

        _browseTimer.Tick += (_, _) => Refresh();
        _browseTimer.Start();
        Refresh();
    }

    void Ui(Action a) { if (!_ui.IsDisposed) _ui.BeginInvoke(a); }

    static byte[]? SafePreview(string path) { try { return Previews.Jpeg(path); } catch (Exception) { return null; } }

    // ---------- discovery + menu ----------

    async void Refresh()
    {
        try
        {
            var found = await Task.Run(() => Mdns.BrowseAsync(TimeSpan.FromSeconds(2)));
            _peers = found.Where(p => p.Name != _receiver.Name).ToList();
            if (_selected != null && _peers.All(p => p.Name != _selected)) _selected = null;
        }
        catch (Exception) { }
    }

    PortalPeer? Target => _peers.FirstOrDefault(p => p.Name == _selected) ?? _peers.FirstOrDefault();

    void BuildMenu()
    {
        var m = _tray.ContextMenuStrip!;
        m.Items.Clear();
        var target = Target;
        m.Items.Add(new ToolStripMenuItem($"Receiving as {_receiver.Name}") { Enabled = false });
        m.Items.Add(new ToolStripSeparator());
        m.Items.Add(new ToolStripMenuItem(target is null ? "Send files…" : $"Send files to {target.Name}…", null, (_, _) => PickAndSend()) { Enabled = target != null && !_sending });
        m.Items.Add(new ToolStripMenuItem("Send clipboard", null, (_, _) => SendClipboard()) { Enabled = target != null && !_sending });
        var devices = new ToolStripMenuItem("Devices");
        if (_peers.Count == 0) devices.DropDownItems.Add(new ToolStripMenuItem("Searching…") { Enabled = false });
        foreach (var p in _peers)
        {
            var name = p.Name;
            devices.DropDownItems.Add(new ToolStripMenuItem($"{p.Name}  ({p.Platform})", null, (_, _) => _selected = name)
            { Checked = target?.Name == p.Name });
        }
        devices.DropDownItems.Add(new ToolStripSeparator());
        devices.DropDownItems.Add("Refresh", null, (_, _) => Refresh());
        m.Items.Add(devices);
        m.Items.Add(new ToolStripSeparator());
        m.Items.Add(new ToolStripMenuItem("Drop strip", null, (_, _) => { if (_strip.Visible) _strip.Hide(); else _strip.Show(); }) { Checked = _strip.Visible });
        m.Items.Add("Open Portal folder", null, (_, _) => OpenFolder());
        m.Items.Add("Quit", null, (_, _) => ExitThread());
    }

    // ---------- sending ----------

    void PickAndSend()
    {
        using var d = new OpenFileDialog { Multiselect = true, Title = "Send with Portal" };
        if (d.ShowDialog() == DialogResult.OK) Send(d.FileNames.Select(f => SendItem.FromFile(f, SafePreview)).ToList());
    }

    void SendClipboard()
    {
        var items = new List<SendItem>();
        if (Clipboard.ContainsFileDropList())
            foreach (var f in Clipboard.GetFileDropList()) { if (f != null && File.Exists(f)) items.Add(SendItem.FromFile(f, SafePreview)); }
        else if (Clipboard.ContainsText()) items.Add(SendItem.FromText(Clipboard.GetText()));
        if (items.Count == 0) { Balloon("Clipboard is empty", "Copy some text or files first."); return; }
        Send(items);
    }

    async void Send(List<SendItem> items)
    {
        var peer = Target;
        if (peer is null) { Balloon("No devices found", "Open Portal on your iPhone or Mac on the same network."); return; }
        if (_sending || items.Count == 0) return;
        _sending = true;
        try
        {
            int n = await Task.Run(async () =>
            {
                await using var s = await PortalSender.ConnectAsync(peer, AskCode);
                return await s.SendAsync(items);
            });
            Balloon(n == items.Count ? "Sent" : "Some items didn't arrive",
                    $"{n} of {items.Count} item{(items.Count == 1 ? "" : "s")} to {peer.Name}");
        }
        catch (OperationCanceledException) { }
        catch (Exception e) { Balloon($"Couldn't send to {peer.Name}", e.Message); }
        finally { _sending = false; }
    }

    /// Called on the network thread; shows the code dialog on the UI thread and waits for it.
    Task<string?> AskCode(string peer, bool retry) =>
        Task.FromResult((string?)_ui.Invoke(() =>
        {
            using var d = new CodeDialog(peer, retry);
            return d.ShowDialog() == DialogResult.OK && d.Code.Length == 4 ? d.Code : null;
        }));

    // ---------- arrivals ----------

    void Arrived(Arrival a)
    {
        if (a.Text != null)
        {
            try { Clipboard.SetText(a.Text); } catch (System.Runtime.InteropServices.ExternalException) { }
            LandingWindow.Land(null, "Copied to clipboard", $"from {a.Meta.From}");
            Balloon($"Text from {a.Meta.From}", a.Text.Length > 120 ? a.Text[..120] + "…" : a.Text);
            return;
        }
        var preview = Previews.Load(a.Meta.Preview) ?? Previews.Thumb(a.FilePath);
        var name = Path.GetFileName(a.FilePath) ?? a.Meta.Name;
        LandingWindow.Land(preview, name, $"from {a.Meta.From}");
        Balloon($"{name}", $"From {a.Meta.From}. Click to open the Portal folder.");
    }

    void Balloon(string title, string text) => _tray.ShowBalloonTip(4000, title, text, ToolTipIcon.None);

    void OpenFolder()
    {
        Directory.CreateDirectory(_receiver.DropFolder);
        Process.Start(new ProcessStartInfo("explorer.exe", $"\"{_receiver.DropFolder}\"") { UseShellExecute = true });
    }

    protected override void ExitThreadCore()
    {
        _browseTimer.Stop();
        _receiver.Dispose();
        _tray.Visible = false;
        _tray.Dispose();
        _strip.Close();
        _ui.Dispose();
        base.ExitThreadCore();
    }
}

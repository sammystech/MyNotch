namespace Portal.App;

/// Sender side: asks for the 4-digit code the receiver shows on its own screen.
sealed class CodeDialog : Form
{
    readonly TextBox _box = new() { MaxLength = 4, Font = new Font("Segoe UI", 20), TextAlign = HorizontalAlignment.Center, Width = 140 };
    public string Code => _box.Text.Trim();

    public CodeDialog(string peer, bool retry)
    {
        Text = "Pair with " + peer;
        Icon = Previews.AppIcon();
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        TopMost = true;
        AutoSize = true; AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Padding = new Padding(16);
        var label = new Label
        {
            AutoSize = true, MaximumSize = new Size(300, 0),
            Text = retry ? $"That code didn't match. Enter the code {peer} shows now."
                         : $"{peer} is showing a 4-digit code. Enter it to pair this PC.",
        };
        var ok = new Button { Text = "Pair", DialogResult = DialogResult.OK, AutoSize = true };
        var cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, AutoSize = true };
        var buttons = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.RightToLeft, Dock = DockStyle.Fill };
        buttons.Controls.AddRange([cancel, ok]);
        var layout = new TableLayoutPanel { AutoSize = true, ColumnCount = 1, Dock = DockStyle.Fill };
        layout.Controls.Add(label);
        layout.Controls.Add(_box);
        layout.Controls.Add(buttons);
        Controls.Add(layout);
        AcceptButton = ok; CancelButton = cancel;
        _box.KeyPress += (_, e) => { if (!char.IsDigit(e.KeyChar) && !char.IsControl(e.KeyChar)) e.Handled = true; };
    }
}

/// Receiver side: shows this PC's pairing code to whoever is trying to pair.
sealed class ShowCodeWindow : Form
{
    public ShowCodeWindow(string sender, string code)
    {
        Text = "Portal pairing";
        Icon = Previews.AppIcon();
        FormBorderStyle = FormBorderStyle.FixedToolWindow;
        StartPosition = FormStartPosition.Manual;
        TopMost = true; ShowInTaskbar = false;
        ClientSize = new Size(280, 130);
        var area = Screen.PrimaryScreen!.WorkingArea;
        Location = new Point(area.Right - Width - 16, area.Bottom - Height - 16);
        Controls.Add(new Label { Text = $"{sender} wants to pair. Enter this code there:", Dock = DockStyle.Top, Height = 40, Padding = new Padding(10, 10, 10, 0) });
        Controls.Add(new Label
        {
            Text = code, Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter,
            Font = new Font("Segoe UI Semibold", 30),
        });
        var close = new System.Windows.Forms.Timer { Interval = 60_000 };
        close.Tick += (_, _) => { close.Dispose(); Close(); };
        close.Start();
    }
}

/// The drop strip: a slim, always-on-top tab on the right screen edge. Drag files onto it to send
/// them to the selected device; it widens while something is dragged over it.
sealed class DropStrip : Form
{
    readonly Action<string[]> _onDrop;
    const int Thin = 10, Wide = 120;

    public DropStrip(Action<string[]> onDrop)
    {
        _onDrop = onDrop;
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false; TopMost = true;
        StartPosition = FormStartPosition.Manual;
        BackColor = Color.FromArgb(120, 90, 220);
        Opacity = 0.75;
        AllowDrop = true;
        Place(Thin);
        var tip = new ToolTip();
        tip.SetToolTip(this, "Drop files here to send them with Portal");
        DragEnter += (_, e) =>
        {
            if (e.Data?.GetDataPresent(DataFormats.FileDrop) == true) { e.Effect = DragDropEffects.Copy; Place(Wide); Opacity = 0.92; }
        };
        DragLeave += (_, _) => { Place(Thin); Opacity = 0.75; };
        DragDrop += (_, e) =>
        {
            Place(Thin); Opacity = 0.75;
            if (e.Data?.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0) _onDrop(files);
        };
    }

    protected override bool ShowWithoutActivation => true;

    protected override CreateParams CreateParams
    {
        get { var cp = base.CreateParams; cp.ExStyle |= 0x80 | 0x8000000; return cp; }   // tool window, no-activate
    }

    void Place(int width)
    {
        var area = Screen.PrimaryScreen!.WorkingArea;
        int h = Math.Min(260, area.Height / 3);
        SetBounds(area.Right - width, area.Top + (area.Height - h) / 2, width, h);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        if (Width < Wide) return;
        TextRenderer.DrawText(e.Graphics, "Drop to\nsend", new Font("Segoe UI Semibold", 11), ClientRectangle, Color.White,
                              TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
    }
}

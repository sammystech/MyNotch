using System.Diagnostics;
using System.Drawing.Drawing2D;

namespace Portal.App;

/// The landing: a borderless, click-through, topmost card near the cursor. It flies in from the
/// nearest screen edge, settles, then shrinks and fades toward the tray.
sealed class LandingWindow : Form
{
    const int W = 220, H = 250;
    readonly Image? _preview;
    readonly string _title, _subtitle;
    readonly System.Windows.Forms.Timer _timer = new() { Interval = 15 };
    readonly Stopwatch _clock = new();
    Point _from, _to, _tray;

    LandingWindow(Image? preview, string title, string subtitle)
    {
        _preview = preview; _title = title; _subtitle = subtitle;
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
        BackColor = Color.FromArgb(28, 28, 32);
        Size = new Size(W, H);
        DoubleBuffered = true;
        Opacity = 0.97;
        Region = Rounded(new Rectangle(0, 0, W, H), 22);
        _timer.Tick += (_, _) => Step();
    }

    protected override bool ShowWithoutActivation => true;

    protected override CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            // layered | click-through | tool window (no Alt-Tab) | no-activate | topmost
            cp.ExStyle |= 0x80000 | 0x20 | 0x80 | 0x8000000 | 0x8;
            return cp;
        }
    }

    public static void Land(Image? preview, string title, string subtitle)
    {
        var w = new LandingWindow(preview, title, subtitle);
        var cur = Cursor.Position;
        var area = Screen.FromPoint(cur).WorkingArea;
        bool fromRight = cur.X > area.Left + area.Width / 2;
        int tx = Math.Clamp(cur.X + (fromRight ? -W - 24 : 24), area.Left + 8, area.Right - W - 8);
        int ty = Math.Clamp(cur.Y - H / 2, area.Top + 8, area.Bottom - H - 8);
        w._to = new Point(tx, ty);
        w._from = new Point(fromRight ? area.Right + 10 : area.Left - W - 10, ty);
        w._tray = new Point(area.Right - W / 4, area.Bottom - H / 4);
        w.Location = w._from;
        w.Show();
        w._clock.Start();
        w._timer.Start();
    }

    static double EaseOutBack(double t) { const double c = 1.4; t -= 1; return 1 + (c + 1) * t * t * t + c * t * t; }
    static double EaseIn(double t) => t * t * t;
    static Point Lerp(Point a, Point b, double t) => new((int)(a.X + (b.X - a.X) * t), (int)(a.Y + (b.Y - a.Y) * t));

    void Step()
    {
        double ms = _clock.Elapsed.TotalMilliseconds;
        const double fly = 480, hold = 1100, away = 520;
        if (ms < fly)
        {
            Location = Lerp(_from, _to, EaseOutBack(ms / fly));
        }
        else if (ms < fly + hold)
        {
            Location = _to;
        }
        else if (ms < fly + hold + away)
        {
            double t = EaseIn((ms - fly - hold) / away);
            double s = 1 - 0.75 * t;
            int w = Math.Max(8, (int)(W * s)), h = Math.Max(8, (int)(H * s));
            var p = Lerp(_to, _tray, t);
            SetBounds(p.X, p.Y, w, h);
            Region = Rounded(new Rectangle(0, 0, w, h), Math.Max(4, (int)(22 * s)));
            Opacity = 0.97 * (1 - t);
            Invalidate();
        }
        else
        {
            _timer.Stop();
            Close();
        }
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        float s = Width / (float)W;
        g.ScaleTransform(s, s);
        var box = new Rectangle(14, 14, W - 28, 170);
        using (var bg = new SolidBrush(Color.FromArgb(44, 44, 50))) g.FillPath(bg, RoundedPath(box, 14));
        if (_preview != null)
        {
            double k = Math.Min(box.Width / (double)_preview.Width, box.Height / (double)_preview.Height);
            int iw = (int)(_preview.Width * k), ih = (int)(_preview.Height * k);
            var r = new Rectangle(box.X + (box.Width - iw) / 2, box.Y + (box.Height - ih) / 2, iw, ih);
            g.SetClip(RoundedPath(box, 14));
            g.DrawImage(_preview, r);
            g.ResetClip();
        }
        else
        {
            using var f = new Font("Segoe UI Symbol", 44);
            TextRenderer.DrawText(g, "\U0001F4C4", f, box, Color.FromArgb(200, 200, 210),
                                  TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
        }
        using var tf = new Font("Segoe UI Semibold", 10.5f);
        using var sf = new Font("Segoe UI", 9f);
        TextRenderer.DrawText(g, _title, tf, new Rectangle(14, 192, W - 28, 22), Color.White,
                              TextFormatFlags.HorizontalCenter | TextFormatFlags.EndEllipsis);
        TextRenderer.DrawText(g, _subtitle, sf, new Rectangle(14, 214, W - 28, 20), Color.FromArgb(160, 160, 170),
                              TextFormatFlags.HorizontalCenter | TextFormatFlags.EndEllipsis);
    }

    static GraphicsPath RoundedPath(Rectangle r, int rad)
    {
        var p = new GraphicsPath(); int d = rad * 2;
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    static Region Rounded(Rectangle r, int rad) => new(RoundedPath(r, rad));

    protected override void Dispose(bool disposing)
    {
        if (disposing) { _timer.Dispose(); _preview?.Dispose(); }
        base.Dispose(disposing);
    }
}

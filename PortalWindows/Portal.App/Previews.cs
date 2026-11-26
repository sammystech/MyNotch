using System.Drawing.Drawing2D;
using System.Drawing.Imaging;

namespace Portal.App;

static class Previews
{
    /// ≤ 360 px JPEG, shrunk in quality until it is ≤ 40 KB (keeps the meta line small).
    public static byte[]? Jpeg(string path)
    {
        using var src = Image.FromFile(path);
        double scale = Math.Min(1, 360.0 / Math.Max(src.Width, src.Height));
        int w = Math.Max(1, (int)(src.Width * scale)), h = Math.Max(1, (int)(src.Height * scale));
        using var bmp = new Bitmap(w, h);
        using (var g = Graphics.FromImage(bmp))
        {
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.DrawImage(src, 0, 0, w, h);
        }
        var codec = ImageCodecInfo.GetImageEncoders().First(c => c.FormatID == ImageFormat.Jpeg.Guid);
        foreach (long q in new long[] { 60, 45, 30 })
        {
            using var ms = new MemoryStream();
            using var ep = new EncoderParameters(1);
            ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, q);
            bmp.Save(ms, codec, ep);
            if (ms.Length <= 40_000) return ms.ToArray();
        }
        return null;
    }

    public static Image? Load(byte[]? jpeg)
    {
        if (jpeg is null) return null;
        try { return Image.FromStream(new MemoryStream(jpeg)); } catch (ArgumentException) { return null; }
    }

    public static Image? Thumb(string? path)
    {
        if (path is null || SendKind(path) != "image") return null;
        try { var b = Jpeg(path); return Load(b); } catch (Exception) { return null; }
    }

    static string SendKind(string p) => Core.SendItem.KindOf(p);

    /// The tray / window icon: a ring, drawn at runtime so there is no binary asset.
    public static Icon AppIcon()
    {
        using var bmp = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using var br = new LinearGradientBrush(new Rectangle(0, 0, 32, 32), Color.FromArgb(90, 200, 250), Color.FromArgb(175, 82, 222), 45f);
            using var pen = new Pen(br, 6);
            g.DrawEllipse(pen, 5, 5, 22, 22);
        }
        return Icon.FromHandle(bmp.GetHicon());
    }
}

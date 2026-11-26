using System.Diagnostics;
using System.Net;
using Portal.Core;

// portal-cli: headless test tool for the Portal protocol v2.
//   portal-cli list [--timeout 3]
//   portal-cli send <files…> [--text "hi"] [--to name] [--host ip:port] [--code 1234] [--style rainbow]
//   portal-cli receive [--code 1234] [--name "Portal CLI"] [--out dir] [--port 0] [--count N]

Console.OutputEncoding = System.Text.Encoding.UTF8;
var opts = new Dictionary<string, string>();
var pos = new List<string>();
for (int i = 1; i < args.Length; i++)
{
    if (args[i].StartsWith("--") && i + 1 < args.Length) { opts[args[i][2..]] = args[++i]; }
    else pos.Add(args[i]);
}
string? Opt(string k) => opts.TryGetValue(k, out var v) ? v : null;

try
{
    switch (args.FirstOrDefault())
    {
        case "list": return await List();
        case "send": return await Send();
        case "receive": return await Receive();
        case "id": Console.WriteLine(Identity.DeviceId); return 0;
        default:
            Console.Error.WriteLine("usage: portal-cli list | send <files…> [--text t] [--to name] [--host ip:port] [--code 1234] | receive [--code 1234] [--out dir] [--count n] | id");
            return 2;
    }
}
catch (Exception e)
{
    Console.Error.WriteLine($"error: {e.Message}");
    return 1;
}

async Task<int> List()
{
    var peers = await Mdns.BrowseAsync(TimeSpan.FromSeconds(double.Parse(Opt("timeout") ?? "3")));
    if (peers.Count == 0) { Console.WriteLine("no Portal receivers found"); return 1; }
    foreach (var p in peers) Console.WriteLine(p);
    return 0;
}

async Task<int> Send()
{
    PortalPeer peer;
    if (Opt("host") is string host)
    {
        var ep = IPEndPoint.Parse(host);
        peer = new PortalPeer(host, [ep.Address], ep.Port, new Dictionary<string, string>());
    }
    else
    {
        var peers = await Mdns.BrowseAsync(TimeSpan.FromSeconds(3));
        var to = Opt("to");
        var pick = to is null ? peers.FirstOrDefault()
                 : peers.FirstOrDefault(p => p.Name.Equals(to, StringComparison.OrdinalIgnoreCase))
                   ?? peers.FirstOrDefault(p => p.Name.Contains(to, StringComparison.OrdinalIgnoreCase));
        if (pick is null) { Console.Error.WriteLine(to is null ? "no Portal receivers found" : $"no receiver matching '{to}' (found: {string.Join(", ", peers.Select(p => p.Name))})"); return 1; }
        peer = pick;
    }

    var items = new List<SendItem>();
    if (Opt("text") is string text) items.Add(SendItem.FromText(text));
    foreach (var f in pos) items.Add(SendItem.FromFile(f, OperatingSystem.IsMacOS() ? SipsPreview : null));
    if (items.Count == 0) { Console.Error.WriteLine("nothing to send"); return 2; }

    Console.WriteLine($"connecting to {peer}");
    var sw = Stopwatch.StartNew();
    await using var s = await PortalSender.ConnectAsync(peer, (name, retry) =>
    {
        if (Opt("code") is string c && !retry) return Task.FromResult<string?>(c);
        Console.Write(retry ? "wrong code, try again: " : $"{name} shows a pairing code, enter it: ");
        return Task.FromResult(Console.ReadLine()?.Trim());
    });
    Console.WriteLine($"connected to {s.PeerName}, protocol v{(s.PeerV2 ? 2 : 1)}");
    int lastPct = -1;
    var prog = new Progress<double>(p =>
    {
        int pct = (int)(p * 100) / 10 * 10;
        if (pct != lastPct) { lastPct = pct; Console.WriteLine($"  sent {pct}%"); }
    });
    int n = await s.SendAsync(items, Opt("style") ?? "rainbow", prog);
    long bytes = items.Sum(i => i.Size);
    Console.WriteLine($"landed {n}/{items.Count} items, {bytes:N0} bytes in {sw.Elapsed.TotalSeconds:F2}s");
    return n == items.Count ? 0 : 1;
}

async Task<int> Receive()
{
    using var r = new PortalReceiver(Opt("name") ?? $"Portal CLI ({Environment.MachineName})", Opt("out"),
                                     int.Parse(Opt("port") ?? "0"), Opt("code"));
    int want = int.Parse(Opt("count") ?? "0"), got = 0;
    var finished = new TaskCompletionSource();
    r.Log += m => Console.WriteLine($"  {m}");
    r.PairingRequested += (name, code) => Console.WriteLine($"pair request from {name}: code {code}");
    r.PairedWith += name => Console.WriteLine($"paired {name}");
    r.Connected += name => Console.WriteLine($"connected: {name}");
    r.Carry += (m, p) => Console.WriteLine($"carry {p:F2}{(m is null ? "" : $" top={m.Name} preview={(m.Preview?.Length ?? 0)}B")}");
    r.Launched += m => Console.WriteLine($"launch {m.Index + 1}/{m.Count} {m.Kind} {m.Name} ({m.Size:N0} B)");
    r.Completed += a =>
    {
        Console.WriteLine(a.Text != null ? $"text → clipboard: {a.Text}" : $"saved {a.FilePath} ({new FileInfo(a.FilePath!).Length:N0} B)");
        if (want > 0 && Interlocked.Increment(ref got) >= want) finished.TrySetResult();
    };
    r.Aborted += m => Console.WriteLine($"aborted {m.Name}");
    r.Start();
    Console.WriteLine($"receiving as '{r.Name}' on port {r.Port}, pairing code {r.PairCode}, saving to {r.DropFolder}");
    Console.CancelKeyPress += (_, e) => { e.Cancel = true; finished.TrySetResult(); };
    await finished.Task;
    await Task.Delay(300);
    return 0;
}

// macOS only: `sips` makes the ≤ 360 px JPEG preview, so previews can be tested against the Mac.
static byte[]? SipsPreview(string path)
{
    var tmp = Path.Combine(Path.GetTempPath(), $"portal-preview-{Guid.NewGuid():N}.jpg");
    try
    {
        foreach (var q in new[] { "60", "40", "25" })
        {
            var psi = new ProcessStartInfo("sips", ["-Z", "360", "-s", "format", "jpeg", "-s", "formatOptions", q, path, "--out", tmp])
            { RedirectStandardOutput = true, RedirectStandardError = true };
            using var p = Process.Start(psi)!;
            p.WaitForExit(10_000);
            if (p.ExitCode == 0 && File.Exists(tmp) && new FileInfo(tmp).Length <= 40_000) return File.ReadAllBytes(tmp);
        }
        return null;
    }
    finally { try { File.Delete(tmp); } catch (IOException) { } }
}

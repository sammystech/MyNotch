using System.Net.Sockets;
using System.Text;
using System.Text.Json.Nodes;

namespace Portal.Core;

/// Something to send: a file on disk or a piece of text.
public sealed record SendItem(string Kind, string Name, string? FilePath, string? Text, byte[]? Preview)
{
    public string Id { get; } = Guid.NewGuid().ToString().ToUpperInvariant();

    public long Size => Text != null ? Encoding.UTF8.GetByteCount(Text) : new FileInfo(FilePath!).Length;

    static readonly HashSet<string> Images = [".jpg", ".jpeg", ".png", ".heic", ".heif", ".gif", ".bmp", ".webp", ".tif", ".tiff"];
    static readonly HashSet<string> Videos = [".mp4", ".mov", ".m4v", ".avi", ".mkv", ".webm", ".wmv"];

    public static string KindOf(string path)
    {
        var ext = Path.GetExtension(path).ToLowerInvariant();
        return Images.Contains(ext) ? "image" : Videos.Contains(ext) ? "video" : "file";
    }

    /// `preview` makes the small JPEG (≤ 360 px, ≤ ~40 KB) for images; null = no preview.
    public static SendItem FromFile(string path, Func<string, byte[]?>? preview = null)
    {
        var kind = KindOf(path);
        byte[]? p = null;
        if (preview != null && kind == "image") { try { p = preview(path); } catch (Exception) { } }
        if (p is { Length: > 40_000 }) p = null;         // keeps the meta line well under the receiver's 64 KB cap
        return new SendItem(kind, Path.GetFileName(path), Path.GetFullPath(path), null, p);
    }

    public static SendItem FromText(string text) => new("text", "Clipboard.txt", null, text, null);
}

/// Portal sender (PORTAL_PROTOCOL.md). v2: release → metas → bodies pipelined with ≤ 4 MB in
/// flight → one `done` per item. Falls back to v1 `item` messages when the receiver's `ok` lacks v:2.
public sealed class PortalSender : IAsyncDisposable
{
    public PortalPeer Peer { get; }
    public string PeerName { get; private set; }
    public bool PeerV2 { get; private set; }

    readonly TcpClient _client;
    readonly NetworkStream _stream;
    readonly FrameReader _reader;
    readonly Dictionary<string, TaskCompletionSource<bool>> _waiting = new();
    readonly Queue<TaskCompletionSource<bool>> _v1Waiting = new();
    Task? _readLoop;

    PortalSender(PortalPeer peer, TcpClient c)
    {
        Peer = peer; PeerName = peer.Name; _client = c;
        _stream = c.GetStream();
        _reader = new FrameReader(_stream);
    }

    /// Connects and does hello/pairing. `askCode(peerName, retry)` returns the 4-digit code shown on
    /// the receiver, or null to give up.
    public static async Task<PortalSender> ConnectAsync(PortalPeer peer, Func<string, bool, Task<string?>> askCode,
                                                        CancellationToken ct = default)
    {
        TcpClient? client = null;
        Exception? last = null;
        foreach (var addr in peer.Addresses)
        {
            var c = new TcpClient(addr.AddressFamily) { NoDelay = true, SendBufferSize = 4 << 20 };
            using var to = CancellationTokenSource.CreateLinkedTokenSource(ct);
            to.CancelAfter(TimeSpan.FromSeconds(4));
            try { await c.ConnectAsync(addr, peer.Port, to.Token); client = c; break; }
            catch (Exception e) when (e is SocketException or OperationCanceledException) { last = e; c.Dispose(); }
        }
        if (client is null) throw new IOException($"can't reach {peer.Name}: {last?.Message}");

        var s = new PortalSender(peer, client);
        try { await s.Handshake(askCode, ct); }
        catch { await s.DisposeAsync(); throw; }
        s._readLoop = Task.Run(s.ReadLoop);
        return s;
    }

    async Task Write(JsonObject o, CancellationToken ct = default) => await _stream.WriteAsync(Frame.Encode(o), ct);

    async Task Handshake(Func<string, bool, Task<string?>> askCode, CancellationToken ct)
    {
        await Write(new JsonObject
        {
            ["t"] = "hello", ["v"] = 2, ["id"] = Identity.DeviceId, ["name"] = Identity.DeviceName, ["platform"] = Identity.Platform,
        }, ct);
        bool retry = false;
        while (true)
        {
            var m = await _reader.ReadMessageAsync(ct) ?? throw new IOException("receiver closed the connection");
            switch (m.Str("t"))
            {
                case "ok":
                    PeerV2 = (m.Num("v") ?? 1) >= 2;
                    PeerName = m.Str("mac") ?? m.Str("name") ?? PeerName;
                    return;
                case "bad":
                    retry = true; goto case "pair";
                case "pair":
                    var code = await askCode(PeerName, retry) ?? throw new OperationCanceledException("pairing cancelled");
                    await Write(new JsonObject { ["t"] = "pair", ["code"] = code }, ct);
                    break;
            }
        }
    }

    async Task ReadLoop()
    {
        try
        {
            while (await _reader.ReadMessageAsync() is JsonObject m)
            {
                if (m.Str("t") != "done") continue;
                TaskCompletionSource<bool>? tcs = null;
                lock (_waiting)
                {
                    if (m.Str("id") is string id) { if (_waiting.Remove(id, out var t)) tcs = t; }
                    else if (_v1Waiting.Count > 0) tcs = _v1Waiting.Dequeue();
                }
                tcs?.TrySetResult(true);
            }
        }
        catch (Exception e) when (e is IOException or SocketException or ObjectDisposedException) { }
        lock (_waiting)                                   // connection gone: everything without a `done` failed
        {
            foreach (var t in _waiting.Values) t.TrySetResult(false);
            foreach (var t in _v1Waiting) t.TrySetResult(false);
            _waiting.Clear(); _v1Waiting.Clear();
        }
    }

    JsonObject MetaFor(SendItem it, int index, int count, string style)
    {
        var m = new JsonObject
        {
            ["t"] = "meta", ["id"] = it.Id, ["index"] = index, ["count"] = count, ["kind"] = it.Kind,
            ["name"] = it.Name, ["size"] = it.Size, ["style"] = style,
        };
        if (it.Preview != null) m["preview"] = Convert.ToBase64String(it.Preview);
        return m;
    }

    async Task WriteBody(SendItem it, Action<long> sent, CancellationToken ct)
    {
        if (it.Text != null) { var b = Encoding.UTF8.GetBytes(it.Text); await _stream.WriteAsync(b, ct); sent(b.Length); return; }
        // 1 MB writes; each await returns once the kernel took the bytes, and the socket send buffer
        // is 4 MB, so at most ~4 MB is ever in flight and memory stays flat for any file size.
        await using var fs = new FileStream(it.FilePath!, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20, true);
        var buf = new byte[1 << 20];
        int n;
        while ((n = await fs.ReadAsync(buf, ct)) > 0) { await _stream.WriteAsync(buf.AsMemory(0, n), ct); sent(n); }
    }

    /// Sends every item; returns how many the receiver confirmed saved.
    public async Task<int> SendAsync(IReadOnlyList<SendItem> items, string style = "rainbow",
                                     IProgress<double>? progress = null, CancellationToken ct = default)
    {
        if (items.Count == 0) return 0;
        long total = Math.Max(1, items.Sum(i => i.Size)), sentBytes = 0;
        void Sent(long n) { sentBytes += n; progress?.Report((double)sentBytes / total); }

        if (!PeerV2)
        {
            int landed = 0;
            foreach (var it in items)
            {
                var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                lock (_waiting) _v1Waiting.Enqueue(tcs);
                await Write(new JsonObject
                {
                    ["t"] = "item", ["kind"] = it.Kind, ["name"] = it.Name, ["size"] = it.Size, ["style"] = style,
                }, ct);
                await WriteBody(it, Sent, ct);
                if (!await tcs.Task) break;
                landed++;
            }
            return landed;
        }

        var dones = new List<Task<bool>>();
        lock (_waiting)
            foreach (var it in items)
            {
                var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                _waiting[it.Id] = tcs; dones.Add(tcs.Task);
            }
        // the top card's meta goes out at `begin` so the receiver can show it peeking in
        await Write(new JsonObject { ["t"] = "carry", ["phase"] = "begin", ["p"] = 0.0 }, ct);
        await Write(MetaFor(items[0], 0, items.Count, style), ct);
        await Write(new JsonObject { ["t"] = "carry", ["phase"] = "release" }, ct);
        for (int i = 1; i < items.Count; i++) await Write(MetaFor(items[i], i, items.Count, style), ct);
        try
        {
            foreach (var it in items)                    // back to back, no waiting between items
            {
                await Write(new JsonObject { ["t"] = "body", ["id"] = it.Id, ["size"] = it.Size }, ct);
                await WriteBody(it, Sent, ct);
            }
        }
        catch (Exception e) when (e is IOException or SocketException) { }
        var results = await Task.WhenAll(dones);
        return results.Count(ok => ok);
    }

    public async ValueTask DisposeAsync()
    {
        _client.Dispose();
        if (_readLoop != null) { try { await _readLoop; } catch (Exception) { } }
    }
}

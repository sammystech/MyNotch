using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json.Nodes;

namespace Portal.Core;

public sealed record ItemMeta(string Id, int Index, int Count, string Kind, string Name, long Size,
                              string Style, byte[]? Preview, string From);

/// One item fully received. FilePath is null for text (Text then goes to the clipboard).
public sealed record Arrival(ItemMeta Meta, string? FilePath, string? Text);

/// Portal receiver (PORTAL_PROTOCOL.md): TCP listener + DNS-SD advertisement, protocol v2
/// with v1 (`item` / `approach`) accepted for old senders. Bodies stream straight to disk.
/// Events fire on thread-pool threads.
public sealed class PortalReceiver : IDisposable
{
    const long MaxItem = 4L << 30, MaxText = 8 << 20;

    public string Name { get; }
    public string DropFolder { get; }
    public int Port { get; private set; }
    public PairedStore Paired { get; } = new();
    /// Current 4-digit pairing code (single use unless fixed in the constructor).
    public string PairCode { get; private set; }

    public event Action<string, string>? PairingRequested;   // sender name, code to show
    public event Action<string>? PairedWith;
    public event Action<string>? Connected;
    public event Action<ItemMeta?, double>? Carry;             // top card peeking in, 0…1
    public event Action? CarryCancelled;
    public event Action<ItemMeta>? Launched;                   // released: start the landing now
    public event Action<ItemMeta, double>? Progress;
    public event Action<Arrival>? Completed;
    public event Action<ItemMeta>? Aborted;
    public event Action<string>? Log;

    readonly string? _fixedCode;
    readonly int _wantPort;
    TcpListener? _listener;
    Mdns.Advertiser? _adv;
    readonly CancellationTokenSource _cts = new();

    public PortalReceiver(string? name = null, string? dropFolder = null, int port = 0, string? fixedCode = null)
    {
        Name = name ?? Identity.DeviceName;
        DropFolder = dropFolder ?? Identity.DropFolder;
        _wantPort = port;
        _fixedCode = fixedCode;
        PairCode = fixedCode ?? NewCode();
    }

    static string NewCode() => Random.Shared.Next(0, 10000).ToString("D4");

    public void Start()
    {
        _listener = new TcpListener(IPAddress.Any, _wantPort);
        _listener.Start();
        Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
        _adv = new Mdns.Advertiser(Name, Port, new Dictionary<string, string>
        {
            ["v"] = "2", ["platform"] = Identity.Platform, ["name"] = Name,
        });
        _ = Task.Run(AcceptLoop);
    }

    async Task AcceptLoop()
    {
        while (!_cts.IsCancellationRequested)
        {
            TcpClient c;
            try { c = await _listener!.AcceptTcpClientAsync(_cts.Token); }
            catch (Exception) when (_cts.IsCancellationRequested) { return; }
            catch (SocketException) { continue; }
            _ = Task.Run(() => Session(c));
        }
    }

    bool CheckCode(string code, string id, string name)
    {
        lock (this)
        {
            if (code != PairCode) return false;
            Paired.Add(id, name);
            if (_fixedCode is null) PairCode = NewCode();
            return true;
        }
    }

    JsonObject Ok() => new() { ["t"] = "ok", ["v"] = 2, ["platform"] = Identity.Platform, ["mac"] = Name, ["name"] = Name };

    async Task Session(TcpClient client)
    {
        using var _c = client;
        client.NoDelay = true;
        var stream = client.GetStream();
        var reader = new FrameReader(stream);
        var writeLock = new SemaphoreSlim(1);
        async Task Send(JsonObject o)
        {
            await writeLock.WaitAsync();
            try { await stream.WriteAsync(Frame.Encode(o)); } finally { writeLock.Release(); }
        }

        string? deviceId = null; string deviceName = "Device";
        bool authed = false, carrying = false, released = false;
        var metas = new Dictionary<string, ItemMeta>();
        var launched = new HashSet<string>(); var completed = new HashSet<string>();
        string? partial = null;
        void Launch(ItemMeta m) { if (launched.Add(m.Id)) Launched?.Invoke(m); }

        try
        {
            while (!_cts.IsCancellationRequested)
            {
                var m = await reader.ReadMessageAsync(_cts.Token);
                if (m is null) break;
                switch (m.Str("t"))
                {
                    case "hello":
                        deviceId = m.Str("id"); deviceName = m.Str("name") ?? "Device";
                        if (deviceId is null) return;
                        Log?.Invoke($"hello from {deviceName} ({m.Str("platform") ?? "?"}, v{m.Num("v") ?? 1})");
                        if (Paired.IsPaired(deviceId)) { authed = true; Connected?.Invoke(deviceName); await Send(Ok()); }
                        else { PairingRequested?.Invoke(deviceName, PairCode); await Send(new JsonObject { ["t"] = "pair" }); }
                        break;

                    case "pair":
                        if (deviceId is null || m.Str("code") is not string code) break;
                        if (CheckCode(code, deviceId, deviceName))
                        {
                            authed = true; PairedWith?.Invoke(deviceName); Connected?.Invoke(deviceName);
                            await Send(Ok());
                        }
                        else await Send(new JsonObject { ["t"] = "bad" });
                        break;

                    case "ping": await Send(new JsonObject { ["t"] = "pong" }); break;

                    case "approach":                       // v1 carry move
                        if (authed) Carry?.Invoke(null, Math.Clamp(m.Dbl("p") ?? 0, 0, 1));
                        break;

                    case "meta":
                        {
                            if (!authed || m.Str("id") is not string id) break;
                            var meta = ParseMeta(m, id, deviceName);
                            metas[id] = meta;
                            if (released) Launch(meta);
                            else if (carrying && meta.Index == 0) Carry?.Invoke(meta, 0);
                            break;
                        }

                    case "carry":
                        {
                            if (!authed) break;
                            var top = metas.Values.FirstOrDefault(x => x.Index == 0 && !launched.Contains(x.Id));
                            switch (m.Str("phase"))
                            {
                                case "begin": carrying = true; released = false; Carry?.Invoke(top, m.Dbl("p") ?? 0); break;
                                case "move": Carry?.Invoke(top, Math.Clamp(m.Dbl("p") ?? 0, 0, 1)); break;
                                case "release":
                                    carrying = false; released = true;
                                    foreach (var x in metas.Values.OrderBy(x => x.Index)) Launch(x);
                                    break;
                                case "cancel":
                                    carrying = false; released = false;
                                    foreach (var k in metas.Keys.Where(k => !launched.Contains(k)).ToList()) metas.Remove(k);
                                    CarryCancelled?.Invoke();
                                    break;
                            }
                            break;
                        }

                    case "body":
                        {
                            if (!authed || m.Str("id") is not string id || !metas.TryGetValue(id, out var meta)) return;
                            long size = m.Num("size") ?? -1;
                            if (size < 0 || size > MaxItem) return;
                            var (file, text) = await ReceiveBody(reader, meta, size, p => partial = p);
                            partial = null;
                            completed.Add(id);
                            Launch(meta);
                            Completed?.Invoke(new Arrival(meta, file, text));
                            await Send(new JsonObject { ["t"] = "done", ["id"] = id });
                            break;
                        }

                    case "item":                            // v1: meta + body in one, ack without id
                        {
                            if (!authed) return;
                            long size = m.Num("size") ?? -1;
                            if (size < 0 || size > MaxItem) return;
                            var meta = ParseMeta(m, Guid.NewGuid().ToString().ToUpperInvariant(), deviceName);
                            Launch(meta);
                            var (file, text) = await ReceiveBody(reader, meta, size, p => partial = p);
                            partial = null;
                            completed.Add(meta.Id);
                            if (file != null && m.Str("clip") is string clip) text = clip;
                            Completed?.Invoke(new Arrival(meta, file, text));
                            await Send(new JsonObject { ["t"] = "done" });
                            break;
                        }
                }
            }
        }
        catch (Exception e) when (e is IOException or SocketException or OperationCanceledException or ObjectDisposedException)
        {
            Log?.Invoke($"connection from {deviceName} ended: {e.Message}");
        }
        finally
        {
            if (partial != null) { try { File.Delete(partial); } catch (IOException) { } }   // no half files
            foreach (var id in launched.Except(completed)) if (metas.TryGetValue(id, out var mm)) Aborted?.Invoke(mm);
        }
    }

    static ItemMeta ParseMeta(JsonObject m, string id, string from)
    {
        byte[]? preview = null;
        if (m.Str("preview") is string b64) { try { preview = Convert.FromBase64String(b64); } catch (FormatException) { } }
        return new ItemMeta(id, (int)(m.Num("index") ?? 0), (int)(m.Num("count") ?? 1), m.Str("kind") ?? "file",
                            m.Str("name") ?? "Portal", m.Num("size") ?? 0, m.Str("style") ?? "rainbow", preview, from);
    }

    async Task<(string? file, string? text)> ReceiveBody(FrameReader reader, ItemMeta meta, long size, Action<string> setPartial)
    {
        var last = DateTime.MinValue;
        void Prog(long got)
        {
            if (size <= 0 || (DateTime.UtcNow - last).TotalMilliseconds < 50) return;
            last = DateTime.UtcNow;
            Progress?.Invoke(meta, (double)got / size);
        }
        if (meta.Kind == "text")
        {
            if (size > MaxText) throw new IOException("text too large");
            using var ms = new MemoryStream();
            await reader.CopyBodyAsync(ms, size, null, _cts.Token);
            return (null, Encoding.UTF8.GetString(ms.ToArray()));
        }
        Directory.CreateDirectory(DropFolder);
        var path = UniquePath(DropFolder, SafeName(meta.Name));
        setPartial(path);
        await using (var fs = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 1 << 20, true))
            await reader.CopyBodyAsync(fs, size, Prog, _cts.Token);
        return (path, null);
    }

    public static string SafeName(string s)
    {
        var bad = Path.GetInvalidFileNameChars().Concat(new[] { '/', '\\', ':', '*', '?', '"', '<', '>', '|' }).ToHashSet();
        var cleaned = new string(s.Select(c => bad.Contains(c) || char.IsControl(c) ? '-' : c).ToArray()).Trim().TrimEnd('.');
        return cleaned.Length == 0 || cleaned.StartsWith('.') ? $"Portal-{DateTimeOffset.UtcNow.ToUnixTimeSeconds()}" : cleaned;
    }

    public static string UniquePath(string dir, string name)
    {
        var path = Path.Combine(dir, name);
        var stem = Path.GetFileNameWithoutExtension(name); var ext = Path.GetExtension(name);
        for (int n = 2; File.Exists(path); n++) path = Path.Combine(dir, $"{stem} {n}{ext}");
        return path;
    }

    public void Dispose()
    {
        _cts.Cancel();
        _adv?.Dispose();
        _listener?.Stop();
    }
}

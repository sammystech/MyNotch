using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace Portal.Core;

/// A Portal receiver found on the network (DNS-SD `_mynotchportal._tcp`).
public sealed record PortalPeer(string Name, IReadOnlyList<IPAddress> Addresses, int Port,
                                IReadOnlyDictionary<string, string> Txt)
{
    public string Platform => Txt.TryGetValue("platform", out var p) ? p : "?";
    public string Version => Txt.TryGetValue("v", out var v) ? v : "1";
    public override string ToString() => $"{Name}  [{Platform}, v{Version}]  {string.Join(", ", Addresses)}:{Port}";
}

/// Minimal multicast DNS / DNS-SD (RFC 6762/6763), IPv4 only: enough to browse for and
/// advertise `_mynotchportal._tcp.local` next to Bonjour (Mac/iPhone) and Windows' own mDNS.
public static class Mdns
{
    public static readonly IPAddress Group = IPAddress.Parse("224.0.0.251");
    public const int Port = 5353;
    public const string Service = Identity.ServiceType + ".local";
    const ushort A = 1, PTR = 12, TXT = 16, SRV = 33, ANY = 255;

    // ---------- interfaces ----------

    public sealed record Iface(IPAddress Address, IPAddress Mask);

    public static List<Iface> Interfaces()
    {
        var list = new List<Iface>();
        foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (ni.OperationalStatus != OperationalStatus.Up || ni.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            if (!ni.SupportsMulticast) continue;
            foreach (var ua in ni.GetIPProperties().UnicastAddresses)
            {
                if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                var b = ua.Address.GetAddressBytes();
                if (b[0] == 169 && b[1] == 254) continue;                // link-local
                if (b[0] == 100 && b[1] >= 64 && b[1] < 128) continue;   // CGNAT / Tailscale: no multicast
                list.Add(new Iface(ua.Address, ua.IPv4Mask ?? IPAddress.Parse("255.255.255.0")));
            }
        }
        return list;
    }

    static bool SameSubnet(IPAddress a, IPAddress b, IPAddress mask)
    {
        var x = a.GetAddressBytes(); var y = b.GetAddressBytes(); var m = mask.GetAddressBytes();
        for (int i = 0; i < 4; i++) if ((x[i] & m[i]) != (y[i] & m[i])) return false;
        return true;
    }

    static readonly bool Dbg = Environment.GetEnvironmentVariable("PORTAL_DEBUG") == "1";
    static void Debug(string s) { if (Dbg) Console.Error.WriteLine(s); }

    static void SetIface(Socket s, IPAddress ip) =>
        s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, ip.GetAddressBytes());

    // ---------- wire format ----------

    sealed class Writer
    {
        readonly MemoryStream _m = new();
        public void U8(int v) => _m.WriteByte((byte)v);
        public void U16(int v) { U8(v >> 8); U8(v); }
        public void U32(uint v) { U16((int)(v >> 16)); U16((int)(v & 0xFFFF)); }
        public void Bytes(byte[] b) => _m.Write(b);
        public void Name(string name)
        {
            foreach (var label in SplitName(name))
            {
                var b = Encoding.UTF8.GetBytes(label);
                if (b.Length > 63) b = b[..63];
                U8(b.Length); Bytes(b);
            }
            U8(0);
        }
        public byte[] ToArray() => _m.ToArray();
    }

    /// Splits on dots, except the instance label (the part before "._mynotchportal") may contain dots.
    static IEnumerable<string> SplitName(string name)
    {
        int i = name.IndexOf("." + Identity.ServiceType, StringComparison.OrdinalIgnoreCase);
        if (i > 0)
        {
            yield return name[..i];
            name = name[(i + 1)..];
        }
        foreach (var l in name.Split('.', StringSplitOptions.RemoveEmptyEntries)) yield return l;
    }

    public sealed record Rr(string Name, ushort Type, uint Ttl, object? Value);   // Value: string | Srv | string[] | IPAddress
    public sealed record Srv(int Port, string Target);
    public sealed record Message(ushort Id, bool IsResponse, List<(string Name, ushort Type, bool Unicast)> Questions, List<Rr> Records);

    static string ReadName(byte[] d, ref int p)
    {
        var sb = new StringBuilder();
        int jumps = 0, q = p; bool jumped = false;
        while (true)
        {
            if (q >= d.Length) throw new FormatException();
            int len = d[q];
            if (len == 0) { q++; break; }
            if ((len & 0xC0) == 0xC0)
            {
                int ptr = ((len & 0x3F) << 8) | d[q + 1];
                if (!jumped) p = q + 2;
                jumped = true; q = ptr;
                if (++jumps > 20) throw new FormatException();
                continue;
            }
            if (sb.Length > 0) sb.Append('.');
            sb.Append(Encoding.UTF8.GetString(d, q + 1, len));
            q += 1 + len;
        }
        if (!jumped) p = q;
        return sb.ToString();
    }

    static int U16(byte[] d, int p) => (d[p] << 8) | d[p + 1];

    public static Message? Parse(byte[] d, int length)
    {
        try
        {
            if (length < 12) return null;
            d = d[..length];
            ushort id = (ushort)U16(d, 0);
            bool resp = (d[2] & 0x80) != 0;
            int qd = U16(d, 4), rr = U16(d, 6) + U16(d, 8) + U16(d, 10);
            int p = 12;
            var qs = new List<(string, ushort, bool)>();
            for (int i = 0; i < qd; i++)
            {
                var n = ReadName(d, ref p);
                ushort t = (ushort)U16(d, p); bool uni = (d[p + 2] & 0x80) != 0;
                p += 4;
                qs.Add((n, t, uni));
            }
            var recs = new List<Rr>();
            for (int i = 0; i < rr; i++)
            {
                var n = ReadName(d, ref p);
                ushort t = (ushort)U16(d, p);
                uint ttl = (uint)((d[p + 4] << 24) | (d[p + 5] << 16) | (d[p + 6] << 8) | d[p + 7]);
                int rdlen = U16(d, p + 8);
                p += 10;
                int rd = p; object? v = null;
                switch (t)
                {
                    case PTR: { int x = rd; v = ReadName(d, ref x); break; }
                    case SRV: { int x = rd + 6; v = new Srv(U16(d, rd + 4), ReadName(d, ref x)); break; }
                    case A when rdlen == 4: v = new IPAddress(d[rd..(rd + 4)]); break;
                    case TXT:
                        {
                            var parts = new List<string>(); int x = rd;
                            while (x < rd + rdlen) { int l = d[x]; parts.Add(Encoding.UTF8.GetString(d, x + 1, l)); x += 1 + l; }
                            v = parts.ToArray(); break;
                        }
                }
                recs.Add(new Rr(n, t, ttl, v));
                p = rd + rdlen;
            }
            return new Message(id, resp, qs, recs);
        }
        catch (Exception e) when (e is FormatException or IndexOutOfRangeException or ArgumentException) { return null; }
    }

    static byte[] Query(IEnumerable<(string Name, ushort Type)> questions)
    {
        var qs = questions.ToList();
        var w = new Writer();
        w.U16(0); w.U16(0); w.U16(qs.Count); w.U16(0); w.U16(0); w.U16(0);
        foreach (var (n, t) in qs) { w.Name(n); w.U16(t); w.U16(1); }
        return w.ToArray();
    }

    static Socket NewSocket()
    {
        var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
        s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, 255);
        s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastLoopback, true);
        return s;
    }

    // ---------- browse ----------

    /// A socket on port 5353 shared with the system responder (Bonjour / Windows mDNS), joined to the group.
    static Socket Shared5353(List<Iface> ifaces)
    {
        var s = NewSocket();
        s.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
        if (OperatingSystem.IsMacOS() || OperatingSystem.IsFreeBSD())
        {
            try { s.SetRawSocketOption(0xFFFF, 0x0200, BitConverter.GetBytes(1)); } catch (SocketException) { }   // SO_REUSEPORT
        }
        s.Bind(new IPEndPoint(IPAddress.Any, Port));
        foreach (var ifc in ifaces)
        {
            try { s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership, new MulticastOption(Group, ifc.Address)); }
            catch (SocketException) { }
        }
        return s;
    }

    /// One-shot browse. Sends legacy unicast queries (RFC 6762 §6.7) from an ephemeral port, whose
    /// replies come straight back, and the same queries from port 5353, whose replies are multicast.
    /// Both are needed: macOS doesn't loop ephemeral-port queries back to another local responder.
    public static async Task<List<PortalPeer>> BrowseAsync(TimeSpan timeout, CancellationToken ct = default)
    {
        var ifaces = Interfaces();
        using var uni = NewSocket();
        uni.Bind(new IPEndPoint(IPAddress.Any, 0));
        Socket? mc = null;
        try { mc = Shared5353(ifaces); } catch (SocketException e) { Debug($"mdns: can't share port 5353: {e.Message}"); }
        using var _mc = mc;
        var socks = mc is null ? new[] { uni } : new[] { uni, mc };
        var ptrs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var srvs = new Dictionary<string, Srv>(StringComparer.OrdinalIgnoreCase);
        var txts = new Dictionary<string, string[]>(StringComparer.OrdinalIgnoreCase);
        var hosts = new Dictionary<string, HashSet<IPAddress>>(StringComparer.OrdinalIgnoreCase);
        var sources = new Dictionary<string, IPAddress>(StringComparer.OrdinalIgnoreCase);

        void SendQueries()
        {
            var q = new List<(string, ushort)> { (Service, PTR) };
            foreach (var inst in ptrs)
            {
                if (!srvs.ContainsKey(inst)) q.Add((inst, SRV));
                if (!txts.ContainsKey(inst)) q.Add((inst, TXT));
                if (srvs.TryGetValue(inst, out var sv) && !hosts.ContainsKey(sv.Target)) q.Add((sv.Target, A));
            }
            var pkt = Query(q);
            foreach (var s in socks)
            {
                foreach (var ifc in ifaces)
                {
                    try { SetIface(s, ifc.Address); s.SendTo(pkt, new IPEndPoint(Group, Port)); Debug($"mdns query via {ifc.Address} from :{((IPEndPoint)s.LocalEndPoint!).Port}"); }
                    catch (SocketException e) { Debug($"mdns query via {ifc.Address} failed: {e.Message}"); }
                }
                if (ifaces.Count == 0) { try { s.SendTo(pkt, new IPEndPoint(Group, Port)); } catch (SocketException) { } }
            }
        }

        var start = DateTime.UtcNow;
        var resendAt = new[] { 0, 300, 900, 1800 }.Select(ms => start.AddMilliseconds(ms)).ToList();
        var buf = new byte[9000];
        while (DateTime.UtcNow - start < timeout && !ct.IsCancellationRequested)
        {
            if (resendAt.Count > 0 && DateTime.UtcNow >= resendAt[0]) { resendAt.RemoveAt(0); SendQueries(); }
            var ready = socks.FirstOrDefault(x => x.Available > 0);
            if (ready is null) { await Task.Delay(20, CancellationToken.None); continue; }
            EndPoint ep = new IPEndPoint(IPAddress.Any, 0);
            int got;
            try { got = ready.ReceiveFrom(buf, ref ep); }
            catch (SocketException) { continue; }
            var m = Parse(buf, got);
            if (m is null || !m.IsResponse) continue;
            var from = ((IPEndPoint)ep).Address;
            Debug($"mdns response {got}B from {ep} ({m.Records.Count} records)");
            foreach (var rec in m.Records)
            {
                switch (rec.Type)
                {
                    case PTR when rec.Name.Equals(Service, StringComparison.OrdinalIgnoreCase) && rec.Value is string inst:
                        if (rec.Ttl == 0) { ptrs.Remove(inst); break; }
                        ptrs.Add(inst); sources.TryAdd(inst, from); break;
                    case SRV when rec.Value is Srv sv: srvs[rec.Name] = sv; sources.TryAdd(rec.Name, from); break;
                    case TXT when rec.Value is string[] t: txts[rec.Name] = t; break;
                    case A when rec.Value is IPAddress ip:
                        if (!hosts.TryGetValue(rec.Name, out var set)) hosts[rec.Name] = set = new();
                        set.Add(ip); break;
                }
            }
            // got everything for every instance? one more short listen for stragglers, then stop
            if (ptrs.Count > 0 && ptrs.All(i => srvs.ContainsKey(i) && txts.ContainsKey(i)) && resendAt.Count > 1)
                resendAt = resendAt.Take(1).ToList();
        }

        var peers = new List<PortalPeer>();
        foreach (var inst in ptrs)
        {
            if (!srvs.TryGetValue(inst, out var sv)) continue;
            var addrs = new List<IPAddress>();
            if (hosts.TryGetValue(sv.Target, out var hs))
            {
                // prefer addresses on one of our subnets
                addrs.AddRange(hs.OrderBy(a => ifaces.Any(i => SameSubnet(a, i.Address, i.Mask)) ? 0 : 1));
            }
            if (sources.TryGetValue(inst, out var src) && !addrs.Contains(src)) addrs.Add(src);
            if (addrs.Count == 0) continue;
            var txt = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var kv in txts.GetValueOrDefault(inst) ?? [])
            {
                int eq = kv.IndexOf('=');
                if (eq > 0) txt[kv[..eq]] = kv[(eq + 1)..]; else if (kv.Length > 0) txt[kv] = "";
            }
            var name = inst.EndsWith("." + Service, StringComparison.OrdinalIgnoreCase) ? inst[..^(Service.Length + 1)] : inst;
            if (txt.TryGetValue("name", out var n) && n.Length > 0 && name.Length == 0) name = n;
            peers.Add(new PortalPeer(name, addrs, sv.Port, txt));
        }
        return peers.OrderBy(p => p.Name).ToList();
    }

    // ---------- advertise ----------

    /// Answers DNS-SD queries for one Portal receiver and announces it on start.
    public sealed class Advertiser : IDisposable
    {
        readonly string _instance, _host;
        readonly int _port;
        readonly string[] _txt;
        readonly Socket _s;
        readonly CancellationTokenSource _cts = new();
        List<Iface> _ifaces = Interfaces();

        public string InstanceName { get; }

        public Advertiser(string name, int port, IDictionary<string, string> txt)
        {
            InstanceName = name;
            _instance = $"{name}.{Service}";
            var hostLabel = new string(Environment.MachineName.Select(c => char.IsLetterOrDigit(c) ? c : '-').ToArray());
            _host = $"portal-{hostLabel}.local";
            _port = port;
            _txt = txt.Select(kv => $"{kv.Key}={kv.Value}").ToArray();

            _s = Shared5353(_ifaces);
            _ = Task.Run(ListenLoop);
            _ = Task.Run(async () =>
            {
                foreach (var delay in new[] { 0, 1000, 3000 })
                {
                    await Task.Delay(delay, _cts.Token).ConfigureAwait(false);
                    Announce(120);
                }
            });
        }

        IPAddress AddressFor(IPAddress querier)
        {
            var hit = _ifaces.FirstOrDefault(i => SameSubnet(querier, i.Address, i.Mask));
            return hit?.Address ?? _ifaces.FirstOrDefault()?.Address ?? IPAddress.Loopback;
        }

        byte[] Response(ushort id, IList<(string Name, ushort Type, bool Unicast)>? questions, IPAddress addr, uint ttl, bool legacy)
        {
            var w = new Writer();
            int qn = legacy && questions != null ? questions.Count : 0;
            w.U16(legacy ? id : 0); w.U16(0x8400);           // response, authoritative
            w.U16(qn); w.U16(4); w.U16(0); w.U16(0);
            if (qn > 0) foreach (var q in questions!) { w.Name(q.Name); w.U16(q.Type); w.U16(1); }
            int flush = legacy ? 1 : 0x8001;                  // cache-flush bit on unique records (not in legacy replies)

            w.Name(Service); w.U16(PTR); w.U16(1); w.U32(ttl);
            var pw = new Writer(); pw.Name(_instance); var pb = pw.ToArray();
            w.U16(pb.Length); w.Bytes(pb);

            w.Name(_instance); w.U16(SRV); w.U16(flush); w.U32(ttl);
            var sw = new Writer(); sw.U16(0); sw.U16(0); sw.U16(_port); sw.Name(_host); var sb = sw.ToArray();
            w.U16(sb.Length); w.Bytes(sb);

            w.Name(_instance); w.U16(TXT); w.U16(flush); w.U32(ttl);
            var tw = new Writer();
            foreach (var t in _txt) { var b = Encoding.UTF8.GetBytes(t); tw.U8(b.Length); tw.Bytes(b); }
            var tb = tw.ToArray();
            w.U16(tb.Length); w.Bytes(tb);

            w.Name(_host); w.U16(A); w.U16(flush); w.U32(ttl);
            w.U16(4); w.Bytes(addr.GetAddressBytes());
            return w.ToArray();
        }

        void Announce(uint ttl)
        {
            _ifaces = Interfaces();
            foreach (var ifc in _ifaces)
            {
                try
                {
                    SetIface(_s, ifc.Address);
                    _s.SendTo(Response(0, null, ifc.Address, ttl, false), new IPEndPoint(Group, Port));
                }
                catch (SocketException) { }
            }
        }

        bool Matches(string name, ushort type) =>
            (name.Equals(Service, StringComparison.OrdinalIgnoreCase) && type is PTR or ANY) ||
            (name.Equals(_instance, StringComparison.OrdinalIgnoreCase) && type is SRV or TXT or ANY) ||
            (name.Equals(_host, StringComparison.OrdinalIgnoreCase) && type is A or ANY);

        async Task ListenLoop()
        {
            var buf = new byte[9000];
            while (!_cts.IsCancellationRequested)
            {
                SocketReceiveFromResult r;
                try { r = await _s.ReceiveFromAsync(buf, SocketFlags.None, new IPEndPoint(IPAddress.Any, 0), _cts.Token); }
                catch (OperationCanceledException) { return; }
                catch (ObjectDisposedException) { return; }
                catch (SocketException) { continue; }
                var m = Parse(buf, r.ReceivedBytes);
                Debug($"mdns rx {r.ReceivedBytes}B from {r.RemoteEndPoint} parsed={m != null} resp={m?.IsResponse} q={string.Join(",", m?.Questions.Select(q => q.Name + "/" + q.Type) ?? [])}");
                if (m is null || m.IsResponse) continue;
                var hits = m.Questions.Where(q => Matches(q.Name, q.Type)).ToList();
                if (hits.Count == 0) continue;
                var from = (IPEndPoint)r.RemoteEndPoint;
                var addr = AddressFor(from.Address);
                try
                {
                    if (from.Port != Port)            // legacy one-shot query: answer it directly
                        _s.SendTo(Response(m.Id, hits, addr, 10, true), from);
                    else if (hits.Any(h => h.Unicast))
                        _s.SendTo(Response(0, null, addr, 120, false), from);
                    else
                    {
                        SetIface(_s, addr);
                        _s.SendTo(Response(0, null, addr, 120, false), new IPEndPoint(Group, Port));
                    }
                }
                catch (SocketException e) { Debug($"mdns tx failed: {e.Message}"); }
            }
        }

        public void Dispose()
        {
            try { Announce(0); } catch (Exception) { }     // goodbye
            _cts.Cancel();
            _s.Dispose();
        }
    }
}

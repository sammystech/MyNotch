using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Portal.Core;

/// Protocol v2 framing (PORTAL_PROTOCOL.md): one line of UTF-8 JSON ending in "\n";
/// a `body` / v1 `item` line is followed by exactly `size` raw bytes.
public sealed class FrameReader
{
    const int MaxLine = 64 << 10;          // a header line is never this long (same cap as the Mac)
    readonly Stream _s;
    readonly byte[] _buf = new byte[1 << 20];
    int _start, _end;

    public FrameReader(Stream s) { _s = s; }

    async Task<bool> FillAsync(CancellationToken ct)
    {
        if (_start == _end) { _start = _end = 0; }
        else if (_end == _buf.Length)
        {
            Buffer.BlockCopy(_buf, _start, _buf, 0, _end - _start);
            _end -= _start; _start = 0;
        }
        int n = await _s.ReadAsync(_buf.AsMemory(_end, _buf.Length - _end), ct);
        if (n <= 0) return false;
        _end += n;
        return true;
    }

    /// Next JSON message, or null at end of stream. Lines that aren't JSON objects are skipped.
    public async Task<JsonObject?> ReadMessageAsync(CancellationToken ct = default)
    {
        while (true)
        {
            int nl = Array.IndexOf(_buf, (byte)'\n', _start, _end - _start);
            if (nl < 0)
            {
                if (_end - _start > MaxLine) throw new IOException("header line too long");
                if (!await FillAsync(ct)) return null;
                continue;
            }
            var line = Encoding.UTF8.GetString(_buf, _start, nl - _start);
            _start = nl + 1;
            try
            {
                if (JsonNode.Parse(line) is JsonObject o && o["t"] is JsonValue) return o;
            }
            catch (JsonException) { }
        }
    }

    /// Copies exactly `size` raw bytes to `dest` as they arrive.
    public async Task CopyBodyAsync(Stream dest, long size, Action<long>? progress, CancellationToken ct = default)
    {
        long left = size;
        while (left > 0)
        {
            if (_start == _end && !await FillAsync(ct)) throw new EndOfStreamException("connection dropped mid-body");
            int n = (int)Math.Min(left, _end - _start);
            await dest.WriteAsync(_buf.AsMemory(_start, n), ct);
            _start += n; left -= n;
            progress?.Invoke(size - left);
        }
    }
}

public static class Frame
{
    public static byte[] Encode(JsonObject o) => Encoding.UTF8.GetBytes(o.ToJsonString() + "\n");

    public static string? Str(this JsonObject o, string k) =>
        o[k] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;

    public static long? Num(this JsonObject o, string k)
    {
        if (o[k] is not JsonValue v) return null;
        if (v.TryGetValue<long>(out var l)) return l;
        if (v.TryGetValue<double>(out var d)) return (long)d;
        return null;
    }

    public static double? Dbl(this JsonObject o, string k) =>
        o[k] is JsonValue v && v.TryGetValue<double>(out var d) ? d : null;
}

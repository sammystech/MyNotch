using System.Text.Json;

namespace Portal.Core;

/// Stable device id + paired list, stored in %AppData%\Portal (~/.config/Portal elsewhere).
public static class Identity
{
    public const string ServiceType = "_mynotchportal._tcp";

    public static string DataDir
    {
        get
        {
            var dir = Environment.GetEnvironmentVariable("PORTAL_DATA_DIR");
            if (string.IsNullOrEmpty(dir))
                dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Portal");
            Directory.CreateDirectory(dir);
            return dir;
        }
    }

    public static string Platform =>
        OperatingSystem.IsWindows() ? "windows" : OperatingSystem.IsMacOS() ? "mac" : "linux";

    public static string DeviceName => Environment.MachineName;

    public static string DeviceId
    {
        get
        {
            var path = Path.Combine(DataDir, "device-id.txt");
            try
            {
                var s = File.ReadAllText(path).Trim();
                if (Guid.TryParse(s, out _)) return s;
            }
            catch (IOException) { }
            var id = Guid.NewGuid().ToString().ToUpperInvariant();
            File.WriteAllText(path, id);
            return id;
        }
    }

    public static string DropFolder
    {
        get
        {
            var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return Path.Combine(home, "Downloads", "Portal");
        }
    }
}

/// Receiver side: device id → name of every sender that paired with this machine.
public sealed class PairedStore
{
    readonly string _path = Path.Combine(Identity.DataDir, "paired.json");
    readonly object _lock = new();
    Dictionary<string, string> _map;

    public PairedStore()
    {
        try { _map = JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(_path)) ?? new(); }
        catch (Exception e) when (e is IOException or JsonException) { _map = new(); }
    }

    public bool IsPaired(string id) { lock (_lock) return _map.ContainsKey(id); }

    public IReadOnlyDictionary<string, string> All { get { lock (_lock) return new Dictionary<string, string>(_map); } }

    public void Add(string id, string name)
    {
        lock (_lock) { _map[id] = name; File.WriteAllText(_path, JsonSerializer.Serialize(_map)); }
    }

    public void Forget(string id)
    {
        lock (_lock) { _map.Remove(id); File.WriteAllText(_path, JsonSerializer.Serialize(_map)); }
    }
}

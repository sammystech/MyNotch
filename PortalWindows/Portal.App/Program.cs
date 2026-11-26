namespace Portal.App;

static class Program
{
    [STAThread]
    static void Main()
    {
        using var single = new Mutex(true, "PortalForWindows.SingleInstance", out bool first);
        if (!first) return;
        ApplicationConfiguration.Initialize();
        Application.Run(new TrayContext());
    }
}

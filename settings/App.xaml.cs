using Microsoft.UI.Xaml;

namespace VozSettings;

public partial class App : Application
{
    Window? window;

    public App()
    {
        InitializeComponent();
        UnhandledException += (_, e) => Log(e.Exception);
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        try
        {
            window = new MainWindow();
            window.Activate();
        }
        catch (System.Exception e) { Log(e); throw; }
    }

    // POC: there's no console, so startup failures go to %TEMP%\voz-settings.log.
    static void Log(System.Exception e) =>
        System.IO.File.WriteAllText(System.IO.Path.Combine(System.IO.Path.GetTempPath(), "voz-settings.log"), e.ToString());
}

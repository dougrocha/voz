using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace VozSettings;

public sealed partial class MainWindow : Window
{
    const double MeterFloorDb = -60; // bottom of the meter
    const double FallDbPerSec = 24;  // same ballistics as the Odin meter

    readonly DispatcherTimer tick = new() { Interval = TimeSpan.FromMilliseconds(33) };
    CoreLink? link;
    int retryTicks;
    double shownDb = MeterFloorDb, outDb = MeterFloorDb;

    public MainWindow()
    {
        InitializeComponent();
        SystemBackdrop = new MicaBackdrop();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBar);

        double scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        AppWindow.Resize(new SizeInt32((int)(780 * scale), (int)(680 * scale)));

        MeterTrack.SizeChanged += (_, _) => PlaceThresholds();
        tick.Tick += (_, _) => Step(tick.Interval.TotalSeconds);
        tick.Start();
        Closed += (_, _) => { tick.Stop(); link?.Dispose(); };
    }

    void Step(double dt)
    {
        if (link is { CoreAlive: false }) { link.Dispose(); link = null; }
        if (link is null && --retryTicks <= 0)
        {
            retryTicks = 30; // look for voz about once a second
            link = CoreLink.TryOpen(out string? error);
            StatusText.Text = link is not null ? "Connected to voz" : error ?? "voz isn't running";
        }

        var m = link?.ReadMeters() ?? new MeterSnapshot(0, 0, 0, 0, -1, false);

        // Instant attack, fixed fall.
        shownDb = Math.Max(ToDb(m.InPeak), shownDb - FallDbPerSec * dt);
        outDb = Math.Max(ToDb(m.OutPeak), outDb - FallDbPerSec * dt);

        double h = MeterTrack.ActualHeight;
        InBar.Height = Frac(shownDb) * h;
        OutBar.Height = Frac(outDb) * h;
        LevelText.Text = shownDb <= MeterFloorDb + 0.5 ? "-∞ dB" : $"{shownDb:0} dB";
        VoicePill.Opacity = m.Vad >= 0.5f ? 1.0 : 0.25;
        if (link is not null && m.NsSuspended) StatusText.Text = "Noise suppression paused: CPU overloaded";
    }

    static double ToDb(float x) => x > 1e-6f ? 20 * Math.Log10(x) : MeterFloorDb;

    void Thresholds_Changed(object sender, RangeBaseValueChangedEventArgs e) => PlaceThresholds();

    void PlaceThresholds()
    {
        if (GateSlider is null || CompSlider is null) return; // ValueChanged fires during InitializeComponent
        double h = MeterTrack.ActualHeight;
        GateLine.Margin = new Thickness(0, 0, 0, Frac(GateSlider.Value) * h);
        CompLine.Margin = new Thickness(0, 0, 0, Frac(CompSlider.Value) * h);
    }

    static double Frac(double db) => Math.Clamp((db - MeterFloorDb) / -MeterFloorDb, 0, 1);

    [System.Runtime.InteropServices.LibraryImport("user32.dll")]
    private static partial uint GetDpiForWindow(nint hwnd);
}

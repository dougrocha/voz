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
    readonly Random rng = new(3);
    double t, shownDb = MeterFloorDb, outDb = MeterFloorDb;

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
        Closed += (_, _) => tick.Stop();
    }

    // POC: a fake speech-like signal (syllables in phrases, room noise between them).
    void Step(double dt)
    {
        t += dt;
        bool talking = (t % 5.0) < 3.2;
        double db = -68 + rng.NextDouble() * 4;
        if (talking)
        {
            double syllable = Math.Abs(Math.Sin(t * 9.0)) * (0.6 + 0.4 * Math.Sin(t * 1.7));
            db = -42 + 36 * syllable + rng.NextDouble() * 3;
        }

        // Instant attack, fixed fall.
        shownDb = Math.Max(db, shownDb - FallDbPerSec * dt);
        bool gateOpen = !GateToggle.IsOn || db > GateSlider.Value;
        double compOver = CompToggle.IsOn ? Math.Max(0, db - CompSlider.Value) * (1 - 1 / 3.0) : 0;
        double outTarget = gateOpen ? db - compOver : MeterFloorDb;
        outDb = Math.Max(outTarget, outDb - FallDbPerSec * dt);

        double h = MeterTrack.ActualHeight;
        InBar.Height = Frac(shownDb) * h;
        OutBar.Height = Frac(outDb) * h;
        LevelText.Text = shownDb <= MeterFloorDb + 0.5 ? "-∞ dB" : $"{shownDb:0} dB";
        VoicePill.Opacity = talking && NsToggle.IsOn ? 1.0 : 0.25;
    }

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

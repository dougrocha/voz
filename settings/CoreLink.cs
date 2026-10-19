using System;
using System.Diagnostics;
using System.IO.MemoryMappedFiles;
using System.Threading;

namespace VozSettings;

// Live meters from voz.exe: a read-and-reset snapshot, same as the core's meters_load.
public readonly record struct MeterSnapshot(
    float InPeak, float OutPeak, float GateGain, float CompGrDb, float Vad, bool NsSuspended);

// The shared block the core creates (shared/link.odin, PLAN §14). Mirrors must match the
// header's sizes and offsets; anything else is a different voz version and is refused.
public sealed unsafe class CoreLink : IDisposable
{
    const string Name = @"Local\voz.link";
    const uint Magic = 0x6B6E_6C76, Version = 1;
    const uint MetersSize = 7 * sizeof(uint);

    // Header field offsets (u32 each), as in shared.Link.
    const int OffMagic = 0, OffVersion = 4, OffMetersOffset = 12, OffMetersSize = 16, OffCorePid = 28;

    readonly MemoryMappedFile file;
    readonly MemoryMappedViewAccessor view;
    readonly byte* basePtr;
    readonly uint* meters;
    readonly Process? core;

    CoreLink(MemoryMappedFile file, MemoryMappedViewAccessor view, byte* basePtr, Process? core)
    {
        this.file = file;
        this.view = view;
        this.basePtr = basePtr;
        this.core = core;
        meters = (uint*)(basePtr + *(uint*)(basePtr + OffMetersOffset));
    }

    // Null when voz isn't running; `error` says why when it's running but incompatible.
    public static CoreLink? TryOpen(out string? error)
    {
        error = null;
        MemoryMappedFile file;
        try { file = MemoryMappedFile.OpenExisting(Name, MemoryMappedFileRights.ReadWrite); }
        catch (System.IO.FileNotFoundException) { return null; }

        var view = file.CreateViewAccessor(0, 0, MemoryMappedFileAccess.ReadWrite);
        byte* p = null;
        view.SafeMemoryMappedViewHandle.AcquirePointer(ref p);
        p += view.PointerOffset;

        uint U(int off) => *(uint*)(p + off);
        if (Volatile.Read(ref *(uint*)(p + OffMagic)) != Magic || U(OffVersion) != Version || U(OffMetersSize) != MetersSize)
        {
            error = "voz and voz-settings are different versions";
            view.SafeMemoryMappedViewHandle.ReleasePointer();
            view.Dispose();
            file.Dispose();
            return null;
        }

        Process? core = null;
        try { core = Process.GetProcessById((int)U(OffCorePid)); } catch (ArgumentException) { }
        return new CoreLink(file, view, p, core);
    }

    public bool CoreAlive => core is { HasExited: false };

    public MeterSnapshot ReadMeters()
    {
        // Field order of shared.Meters: in_peak, out_peak, gate_gain, comp_gr_db, vad, ns_suspended, xruns.
        static float F(uint bits) => BitConverter.UInt32BitsToSingle(bits);
        return new MeterSnapshot(
            InPeak: F(Interlocked.Exchange(ref meters[0], 0)),
            OutPeak: F(Interlocked.Exchange(ref meters[1], 0)),
            GateGain: F(Volatile.Read(ref meters[2])),
            CompGrDb: F(Volatile.Read(ref meters[3])),
            Vad: F(Volatile.Read(ref meters[4])),
            NsSuspended: Volatile.Read(ref meters[5]) != 0);
    }

    public void Dispose()
    {
        view.SafeMemoryMappedViewHandle.ReleasePointer();
        view.Dispose();
        file.Dispose();
        core?.Dispose();
    }
}

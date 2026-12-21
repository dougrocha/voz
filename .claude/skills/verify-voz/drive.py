import ctypes as C, ctypes.wintypes as W, subprocess, time, os, sys
from PIL import Image
exe,tag,S=sys.argv[1:4]
for d in ('cfg','live'): os.makedirs(os.path.join(S,d),exist_ok=True)
u=C.windll.user32; g=C.windll.gdi32; k=C.windll.kernel32; ps=C.windll.psapi
u.SetProcessDpiAwarenessContext(C.c_void_p(-4))
for f in (u.PostMessageW,u.SendMessageW): f.argtypes=[W.HWND,W.UINT,W.WPARAM,W.LPARAM]
for f in (g.CreateCompatibleDC,g.CreateCompatibleBitmap,g.SelectObject,u.GetDC,k.OpenProcess): f.restype=C.c_void_p
class PMC(C.Structure): _fields_=[('cb',W.DWORD),('f',W.DWORD)]+[(n,C.c_size_t) for n in 'pws ws a b c d pf ppf priv'.split()]
cfg=os.path.join(S,'cfg'); open(os.path.join(cfg,'voz.toml'),'w').write('[hotkeys]\npush_to_talk = "Ctrl+Alt+Shift+F22"\n[app]\nclose_quits = false\nstart_minimized = false\n')
u.CreateDesktopW.restype=C.c_void_p
desk=u.CreateDesktopW('voztest',None,None,0,0x10000000,None)
assert desk and u.SetThreadDesktop(C.c_void_p(desk)),'no hidden desktop: not launching'
class SI(C.Structure): _fields_=[('cb',W.DWORD),('r',W.LPWSTR),('desktop',W.LPWSTR),('title',W.LPWSTR)]+[(n,W.DWORD) for n in 'x y xs ys xc yc fa fl'.split()]+[('sw',W.WORD),('r2',W.WORD),('r3',C.c_void_p),('i',C.c_void_p),('o',C.c_void_p),('e',C.c_void_p)]
class PI(C.Structure): _fields_=[('p',C.c_void_p),('t',C.c_void_p),('pid',W.DWORD),('tid',W.DWORD)]
k.WaitForSingleObject.argtypes=[C.c_void_p,W.DWORD]; k.TerminateProcess.argtypes=[C.c_void_p,W.UINT]
class Proc:
    def __init__(s):
        si=SI(); si.cb=C.sizeof(si); si.desktop='voztest'; pi=PI()
        assert k.CreateProcessW(exe,None,None,None,False,0,None,None,C.byref(si),C.byref(pi))
        s.h,s.pid=pi.p,pi.pid
    def poll(s): return 0 if k.WaitForSingleObject(s.h,0)==0 else None
    def kill(s): k.TerminateProcess(s.h,1)
os.environ['VOZ_CONFIG_DIR']=cfg
t0=time.perf_counter()
p=Proc(); q=None
h=k.OpenProcess(0x1F0FFF,False,p.pid)
def mem():
    m=PMC(); m.cb=C.sizeof(m); ps.GetProcessMemoryInfo(C.c_void_p(h),C.byref(m),m.cb); return f'ws {m.ws/1048576:.1f} MB, private {m.priv/1048576:.1f} MB'
def cpu():
    a=[C.c_ulonglong() for _ in range(4)]; k.GetProcessTimes(C.c_void_p(h),*[C.byref(x) for x in a]); return (a[2].value+a[3].value)/1e7
def kids():
    o=subprocess.run(['powershell','-NoProfile','-c',f'(Get-CimInstance Win32_Process -Filter "ParentProcessId={p.pid}").ProcessId'],capture_output=True,text=True,creationflags=0x08000000).stdout.split(); return [int(x) for x in o]
class H:
    def __init__(s,pid): s.h=k.OpenProcess(0x400,False,pid); s.pid=pid
NAMES={}
def name(pid):
    if pid not in NAMES:
        q=k.OpenProcess(0x1000,False,pid); b=C.create_unicode_buffer(300); n=W.DWORD(300); k.QueryFullProcessImageNameW(C.c_void_p(q),0,b,C.byref(n)); NAMES[pid]=os.path.basename(b.value).lower(); k.CloseHandle(C.c_void_p(q))
    return NAMES[pid]
def wins():
    r=[]
    def cb(w,_):
        pid=W.DWORD(); u.GetWindowThreadProcessId(w,C.byref(pid))
        if name(pid.value)==os.path.basename(exe).lower():
            b=C.create_unicode_buffer(99); u.GetClassNameW(w,b,99); r.append((w,b.value,bool(u.IsWindowVisible(w))))
        return True
    u.EnumDesktopWindows(C.c_void_p(desk),C.WINFUNCTYPE(C.c_bool,W.HWND,W.LPARAM)(cb),0); return r
def main(): return next((w for w,c,v in wins() if c in('veil_platform_window','voz') and v),None)
def host(): return next(w for w,c,v in wins() if c=='voz')
def shown(want,s=8):
    t=time.perf_counter()
    while bool(main())!=want and time.perf_counter()-t<s and p.poll() is None: time.sleep(.002)
    return time.perf_counter()-t
def shot(name):
    w=main(); r=W.RECT(); u.GetClientRect(w,C.byref(r)); W_,H_=r.right,r.bottom
    d=C.c_void_p(u.GetDC(None)); m=C.c_void_p(g.CreateCompatibleDC(d)); b=C.c_void_p(g.CreateCompatibleBitmap(d,W_,H_)); g.SelectObject(m,b)
    u.PrintWindow(w,m,3); buf=C.create_string_buffer(W_*H_*4)
    hdr=(C.c_int32*10)(40,W_,-H_,1|(32<<16),0,0,0,0,0,0); g.GetDIBits(m,b,0,H_,buf,hdr,0)
    f=os.path.join(S,'live',f'{tag}-{name}.png'); Image.frombuffer('RGB',(W_,H_),buf,'raw','BGRX',0,1).save(f); print('shot',f,(W_,H_))
def scale(): return u.GetDpiForWindow(main())/96
def click(x,y):
    w=main(); s=scale(); lp=(int(y*s)<<16)|int(x*s)
    for m,wp in ((0x200,0),(0x201,1),(0x202,0)): u.PostMessageW(w,m,wp,lp)
    time.sleep(.5)
try:
    shown(True); print(f'window after {time.perf_counter()-t0:.3f}s'); time.sleep(2)
    if p.poll() is not None: sys.exit('voz exited at once: is another voz running?')
    print('windows',wins()); print('open host:',mem())
    hh=h; ks=kids(); print('window processes',len(ks))
    if ks:
        h=k.OpenProcess(0x1F0FFF,False,ks[0]); print('open window process:',mem())
    r=W.RECT(); u.GetWindowRect(main(),C.byref(r)); print('outer',r.left,r.top,r.right-r.left,r.bottom-r.top,'scale',scale())
    shot('main')
    c=cpu(); time.sleep(5); print(f'open cpu {(cpu()-c)/5*100:.2f}% of a core (window process if there is one)'); h=hh
    click(148,22); shot('eq'); click(284,22); shot('settings')
    for i in range(6):
        u.PostMessageW(main(),0x10,0,0); a=shown(False); time.sleep(.6)
        if i in(0,5): print(f'hidden #{i}:',mem())
        u.PostMessageW(host(),0x8000+3,0,0); a=shown(True); print(f'reopen #{i} {a*1000:.0f} ms',end='  '); time.sleep(.6)
    print(); r2=W.RECT(); u.GetWindowRect(main(),C.byref(r2)); print('same place',(r.left,r.top)==(r2.left,r2.top)); shot('reopened')
    u.PostMessageW(main(),0x112,0xF020,0); shown(False); print('taskbar minimize hides:',not main())
    time.sleep(3); print('tray:',mem()); c=cpu(); time.sleep(5); print(f'tray cpu {(cpu()-c)/5*100:.2f}% of a core')
    q=Proc(); shown(True); print('second launch shows it:',bool(main()))
    u.PostMessageW(host(),0x2,0,0) if False else None
finally:
    alive=p.poll() is None; print('alive at end:',alive)
    for x in (p,q):
        if x and x.poll() is None: x.kill()
print(open(os.path.join(cfg,'voz.toml'),encoding='utf-8').read()[:150])

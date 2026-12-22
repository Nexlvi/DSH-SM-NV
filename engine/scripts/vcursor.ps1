<#
  vcursor.ps1 - the synthetic ("virtual") mouse pointer for dsh-cvc.

  WHY THIS EXISTS
  -----------------------------------------------------------------------------
  SendInput + SetCursorPos move the USER'S pointer. Whenever the agent clicks,
  the human loses their cursor and any hover/selection state they had. That is
  "fighting for the mouse". This script draws an *additional* pointer that only
  the agent uses:

    - a separate, long-lived host process owns a layered, click-through,
      always-on-top window and paints a cursor sprite with UpdateLayeredWindow
    - the agent moves that sprite; the physical pointer never moves at all
      (input.ps1 injects through UI Automation / window messages, not SendInput)

  The technique is the one OpenAI's Codex desktop app uses on Windows (see
  docs/research/codex-virtual-mouse.md): suppress the hardware cursor, composite
  your own, drive the app underneath. We keep the useful half (own drawn cursor)
  and drop the taking-over half (we do not move the system pointer).

  Commands (a small JSON line protocol over a named pipe):
    start   [-X -Y]      launch the host (idempotent) and return its pid
    move    -X -Y [-Ms]  animate the virtual pointer to a screen coordinate
    press | release      visual pressed state (does not click anything)
    hide | show          toggle the sprite
    status               is the host alive, where is the sprite
    stop                 shut the host down
    host                 internal: the resident process (do not call directly)

  IDLE POLICY: the sprite is feedback for an action in flight, not a resident
  pointer, so it hides itself 1.5 s after the last command and the host process
  exits after 5 minutes of silence (both overridable):
    DSH_CVC_VCURSOR_IDLE_MS   default 1500
    DSH_CVC_VCURSOR_EXIT_MS   default 300000
  Any move/jump/press/show wakes it again.

  The sprite is excluded from nothing: capture.ps1 WILL see it, which is the
  point - a screenshot shows the agent where it is working.

  Exit 0 on success, 2 on failure.
#>
[CmdletBinding()]
param(
  [ValidateSet('start', 'move', 'press', 'release', 'hide', 'show', 'status', 'stop', 'host')]
  [string]$Action = 'status',
  [int]$X = 0,
  [int]$Y = 0,
  [int]$Ms = 140
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Fail([string]$Message) {
  [Console]::Error.WriteLine("vcursor.ps1: $Message")
  exit 2
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$runtimeDir = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..\runtime'))
$stateDir = Join-Path $runtimeDir 'vmouse'
$statePath = Join-Path $stateDir 'state.json'
$logPath = Join-Path $stateDir 'host.log'
$pipeName = 'dsh-cvc-vcursor'

if (-not [System.IO.Directory]::Exists($stateDir)) { [void][System.IO.Directory]::CreateDirectory($stateDir) }

# ---------------------------------------------------------------------------
# native interop + resident host (compiled once per process)
# ---------------------------------------------------------------------------
if (-not ('DshCvcVcursor' -as [type])) {
  Add-Type -ErrorAction Stop -ReferencedAssemblies 'System.Drawing' -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class DshCvcVcursor
{
    // ---- Win32 ----------------------------------------------------------
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; public POINT(int x, int y) { X = x; Y = y; } }
    [StructLayout(LayoutKind.Sequential)] public struct SIZE { public int cx, cy; public SIZE(int x, int y) { cx = x; cy = y; } }
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential, Pack = 1)] public struct BLENDFUNCTION { public byte BlendOp, BlendFlags, SourceConstantAlpha, AlphaFormat; }
    [StructLayout(LayoutKind.Sequential)] public struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public POINT pt; }

    public delegate IntPtr WndProc(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct WNDCLASSEX
    {
        public int cbSize; public uint style; public WndProc lpfnWndProc;
        public int cbClsExtra, cbWndExtra; public IntPtr hInstance, hIcon, hCursor, hbrBackground;
        public string lpszMenuName, lpszClassName; public IntPtr hIconSm;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern ushort RegisterClassExW(ref WNDCLASSEX c);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateWindowExW(uint exStyle, string cls, string name, uint style,
        int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll")] public static extern IntPtr DefWindowProcW(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern void PostQuitMessage(int code);
    [DllImport("user32.dll")] public static extern int GetMessageW(out MSG msg, IntPtr h, uint min, uint max);
    [DllImport("user32.dll")] public static extern bool TranslateMessage(ref MSG msg);
    [DllImport("user32.dll")] public static extern IntPtr DispatchMessageW(ref MSG msg);
    [DllImport("user32.dll")] public static extern IntPtr SetTimer(IntPtr h, IntPtr id, uint ms, IntPtr proc);
    [DllImport("user32.dll")] public static extern bool KillTimer(IntPtr h, IntPtr id);
    [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
    [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr obj);
    [DllImport("user32.dll")] public static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr hdcDst,
        ref POINT pptDst, ref SIZE psize, IntPtr hdcSrc, ref POINT pptSrc, int crKey, ref BLENDFUNCTION pblend, int flags);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    public const uint SWP_NOSIZE = 0x1, SWP_NOMOVE = 0x2, SWP_NOACTIVATE = 0x10, SWP_SHOWWINDOW = 0x40;
    [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
    [DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandleW(string name);
    [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")] public static extern void RtlMoveMemory(IntPtr dst, IntPtr src, UIntPtr len);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr hdc, ref BITMAPINFO bmi, uint usage, out IntPtr bits, IntPtr hSection, uint offset);

    [StructLayout(LayoutKind.Sequential)]
    public struct BITMAPINFOHEADER
    {
        public int biSize, biWidth, biHeight;
        public short biPlanes, biBitCount;
        public int biCompression, biSizeImage, biXPelsPerMeter, biYPelsPerMeter, biClrUsed, biClrImportant;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct BITMAPINFO { public BITMAPINFOHEADER bmiHeader; public int bmiColors0; }

    public const int WS_EX_LAYERED = 0x80000, WS_EX_TRANSPARENT = 0x20, WS_EX_TOOLWINDOW = 0x80,
                     WS_EX_NOACTIVATE = 0x08000000, WS_EX_TOPMOST = 0x8;
    public const uint WS_POPUP = 0x80000000;
    public const int WM_TIMER = 0x0113, WM_DESTROY = 0x0002;
    public const int ULW_ALPHA = 2;
    public const byte AC_SRC_OVER = 0, AC_SRC_ALPHA = 1;

    // ---- shared state ---------------------------------------------------
    static readonly object gate = new object();
    static int curX = 0, curY = 0, dstX = 0, dstY = 0;
    static bool pressed = false, visible = true, running = true;
    static IntPtr hwnd = IntPtr.Zero;
    static string pipeName = "dsh-cvc-vcursor";
    static WndProc procRef; // must stay rooted or the GC collects the delegate
    static int tick = 0;
    static Mutex singleton;   // keeps the single-instance mutex rooted
    static DateTime lastActive = DateTime.UtcNow;
    static int IdleHideMs = 1500;    // sprite disappears this long after the last command
    static int IdleExitMs = 300000;  // host exits this long after the last command
    static bool Diag = Environment.GetEnvironmentVariable("DSH_CVC_VCURSOR_DIAG") == "1";

    static readonly int W = 40, H = 40;     // sprite canvas
    static readonly int HOT_X = 3, HOT_Y = 3; // arrow tip inside the canvas

    static Bitmap MakeSprite(bool isPressed)
    {
        Bitmap bmp = new Bitmap(W, H, PixelFormat.Format32bppPArgb);
        using (Graphics g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.Transparent);

            // classic arrow outline, normalised into the 40x40 canvas
            PointF[] arrow = new PointF[] {
                new PointF(3, 3), new PointF(3, 24), new PointF(9, 18),
                new PointF(13, 30), new PointF(17, 28), new PointF(13, 17),
                new PointF(21, 17)
            };
            if (isPressed)
            {
                // slight shrink + nudge so a press reads as a press
                for (int i = 0; i < arrow.Length; i++)
                {
                    arrow[i].X = 3 + (arrow[i].X - 3) * 0.88f;
                    arrow[i].Y = 3 + (arrow[i].Y - 3) * 0.88f;
                }
            }

            // soft shadow for contrast on both light and dark backgrounds
            using (GraphicsPath shadow = new GraphicsPath())
            {
                shadow.AddPolygon(new PointF[] {
                    new PointF(arrow[0].X + 2, arrow[0].Y + 2), new PointF(arrow[1].X + 2, arrow[1].Y + 2),
                    new PointF(arrow[2].X + 2, arrow[2].Y + 2), new PointF(arrow[3].X + 2, arrow[3].Y + 2),
                    new PointF(arrow[4].X + 2, arrow[4].Y + 2), new PointF(arrow[5].X + 2, arrow[5].Y + 2),
                    new PointF(arrow[6].X + 2, arrow[6].Y + 2)
                });
                using (SolidBrush sb = new SolidBrush(Color.FromArgb(70, 0, 0, 0))) g.FillPath(sb, shadow);
            }

            using (SolidBrush white = new SolidBrush(Color.White))
            using (Pen outline = new Pen(Color.FromArgb(255, 20, 20, 20), 1.6f))
            {
                g.FillPolygon(white, arrow);
                g.DrawPolygon(outline, arrow);
            }

            // the agent ring: tells the user this pointer is synthetic
            using (Pen ring = new Pen(Color.FromArgb(220, 40, 160, 255), 1.8f))
            {
                g.DrawEllipse(ring, 22, 22, 12, 12);
            }
            using (SolidBrush dot = new SolidBrush(Color.FromArgb(235, 40, 160, 255)))
            {
                g.FillEllipse(dot, 26, 26, 4, 4);
            }
        }
        if (Environment.GetEnvironmentVariable("DSH_CVC_VCURSOR_TEST") == "1")
        {
            // diagnostic: an opaque block proves whether the window/composition
            // path works at all, independent of the alpha channel
            using (Graphics g2 = Graphics.FromImage(bmp))
            using (SolidBrush magenta = new SolidBrush(Color.Magenta))
            { g2.FillRectangle(magenta, 0, 0, W, H); }
        }
        return bmp;
    }

    static void Log(string m)
    {
        try { File.AppendAllText(LogPath, DateTime.Now.ToString("HH:mm:ss.fff") + " " + m + "\r\n"); } catch { }
    }
    public static string LogPath = "";

    // ---- status pill -----------------------------------------------------
    // A tiny "what the agent is doing" chip next to the pointer. Ported idea
    // from Terminator's action overlay and Windows-MCP's control indicator,
    // but scoped down: no full-screen dim (that hides the very UI being driven).
    static IntPtr pillHwnd = IntPtr.Zero;
    static string pillText = "";
    static readonly int PW = 220, PH = 30;

    static void EnsurePill()
    {
        if (pillHwnd != IntPtr.Zero) return;
        pillHwnd = CreateWindowExW(
            WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST,
            "DshCvcVirtualCursor", "dsh-cvc status pill", WS_POPUP,
            0, 0, PW, PH, IntPtr.Zero, IntPtr.Zero, GetModuleHandleW(null), IntPtr.Zero);
    }

    static void PaintPill()
    {
        EnsurePill();
        if (pillHwnd == IntPtr.Zero) return;
        Bitmap bmp = new Bitmap(PW, PH, PixelFormat.Format32bppPArgb);
        using (Graphics g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.Transparent);
            using (GraphicsPath path = new GraphicsPath())
            {
                int r = 8;
                path.AddArc(0, 0, r * 2, r * 2, 180, 90);
                path.AddArc(PW - r * 2, 0, r * 2, r * 2, 270, 90);
                path.AddArc(PW - r * 2, PH - r * 2, r * 2, r * 2, 0, 90);
                path.AddArc(0, PH - r * 2, r * 2, r * 2, 90, 90);
                path.CloseFigure();
                using (SolidBrush bg = new SolidBrush(Color.FromArgb(232, 24, 24, 28))) g.FillPath(bg, path);
                using (Pen edge = new Pen(Color.FromArgb(210, 40, 160, 255), 1.4f)) g.DrawPath(edge, path);
            }
            using (Font f = new Font("Segoe UI", 9f, FontStyle.Regular, GraphicsUnit.Point))
            using (SolidBrush fg = new SolidBrush(Color.FromArgb(245, 245, 250)))
            {
                StringFormat sf = new StringFormat();
                sf.LineAlignment = StringAlignment.Center;
                sf.Trimming = StringTrimming.EllipsisCharacter;
                g.DrawString(pillText, f, fg, new RectangleF(10, 0, PW - 20, PH), sf);
            }
        }
        IntPtr screenDc = GetDC(IntPtr.Zero);
        IntPtr memDc = CreateCompatibleDC(screenDc);
        IntPtr dib = IntPtr.Zero, old = IntPtr.Zero;
        BitmapData bd = null;
        try
        {
            BITMAPINFO bi = new BITMAPINFO();
            bi.bmiHeader.biSize = Marshal.SizeOf(typeof(BITMAPINFOHEADER));
            bi.bmiHeader.biWidth = PW;
            bi.bmiHeader.biHeight = -PH;
            bi.bmiHeader.biPlanes = 1;
            bi.bmiHeader.biBitCount = 32;
            IntPtr bits;
            dib = CreateDIBSection(screenDc, ref bi, 0, out bits, IntPtr.Zero, 0);
            if (dib == IntPtr.Zero) return;
            bd = bmp.LockBits(new Rectangle(0, 0, PW, PH), ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
            for (int y = 0; y < PH; y++)
                RtlMoveMemory(new IntPtr(bits.ToInt64() + (long)y * PW * 4),
                              new IntPtr(bd.Scan0.ToInt64() + (long)y * bd.Stride), (UIntPtr)(PW * 4));
            bmp.UnlockBits(bd); bd = null;
            old = SelectObject(memDc, dib);
            POINT dst = new POINT(curX + 18, curY + 10);
            SIZE size = new SIZE(PW, PH);
            POINT src = new POINT(0, 0);
            BLENDFUNCTION blend = new BLENDFUNCTION();
            blend.BlendOp = AC_SRC_OVER; blend.SourceConstantAlpha = 255; blend.AlphaFormat = AC_SRC_ALPHA;
            UpdateLayeredWindow(pillHwnd, screenDc, ref dst, ref size, memDc, ref src, 0, ref blend, ULW_ALPHA);
            SetWindowPos(pillHwnd, new IntPtr(-1), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
        }
        finally
        {
            if (bd != null) { try { bmp.UnlockBits(bd); } catch { } }
            if (old != IntPtr.Zero) SelectObject(memDc, old);
            if (dib != IntPtr.Zero) DeleteObject(dib);
            if (memDc != IntPtr.Zero) DeleteDC(memDc);
            if (screenDc != IntPtr.Zero) ReleaseDC(IntPtr.Zero, screenDc);
            bmp.Dispose();
        }
    }

    static void HidePill() { if (pillHwnd != IntPtr.Zero) ShowWindow(pillHwnd, 0); }

    static void Raise()
    {
        // Topmost is a band, not a guarantee: any window created later with
        // WS_EX_TOPMOST (a dialog, another overlay, a media player) sits above us.
        // Measured: the sprite was invisible over a later-created topmost window
        // until it was re-raised. Codex does the same on foreground changes.
        if (hwnd == IntPtr.Zero) return;
        SetWindowPos(hwnd, new IntPtr(-1), 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }

    static void Paint()
    {
        if (hwnd == IntPtr.Zero) return;
        Bitmap bmp = MakeSprite(pressed);
        IntPtr dib = IntPtr.Zero, memDc = IntPtr.Zero, screenDc = IntPtr.Zero, old = IntPtr.Zero;
        BitmapData bd = null;
        try
        {
            screenDc = GetDC(IntPtr.Zero);
            memDc = CreateCompatibleDC(screenDc);

            // Build the surface ourselves: GetHbitmap() drops the alpha channel on
            // some GDI+ paths, which produced a perfectly successful
            // UpdateLayeredWindow() that painted nothing. A 32bpp top-down DIB
            // filled with premultiplied BGRA is deterministic.
            BITMAPINFO bi = new BITMAPINFO();
            bi.bmiHeader.biSize = Marshal.SizeOf(typeof(BITMAPINFOHEADER));
            bi.bmiHeader.biWidth = W;
            bi.bmiHeader.biHeight = -H;          // negative = top-down
            bi.bmiHeader.biPlanes = 1;
            bi.bmiHeader.biBitCount = 32;
            bi.bmiHeader.biCompression = 0;
            IntPtr bits;
            dib = CreateDIBSection(screenDc, ref bi, 0, out bits, IntPtr.Zero, 0);
            if (dib == IntPtr.Zero)
            {
                if (Diag) Log("CreateDIBSection failed err=" + Marshal.GetLastWin32Error());
                return;
            }

            bd = bmp.LockBits(new Rectangle(0, 0, W, H), ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
            for (int y = 0; y < H; y++)
                RtlMoveMemory(new IntPtr(bits.ToInt64() + (long)y * W * 4),
                              new IntPtr(bd.Scan0.ToInt64() + (long)y * bd.Stride), (UIntPtr)(W * 4));
            bmp.UnlockBits(bd); bd = null;

            old = SelectObject(memDc, dib);

            POINT dst = new POINT(curX - HOT_X, curY - HOT_Y);
            SIZE size = new SIZE(W, H);
            POINT src = new POINT(0, 0);
            BLENDFUNCTION blend = new BLENDFUNCTION();
            blend.BlendOp = AC_SRC_OVER; blend.BlendFlags = 0;
            blend.SourceConstantAlpha = 255;
            blend.AlphaFormat = AC_SRC_ALPHA;

            bool ulw = UpdateLayeredWindow(hwnd, screenDc, ref dst, ref size, memDc, ref src, 0, ref blend, ULW_ALPHA);
            if (ulw) Raise();
            if (Diag) Log("paint ret=" + ulw + " err=" + Marshal.GetLastWin32Error() + " at " + dst.X + "," + dst.Y + " visible=" + visible);
        }
        catch (Exception e)
        {
            if (Diag) Log("paint threw: " + e.Message);
        }
        finally
        {
            if (bd != null) { try { bmp.UnlockBits(bd); } catch { } }
            if (old != IntPtr.Zero) SelectObject(memDc, old);
            if (dib != IntPtr.Zero) DeleteObject(dib);
            if (memDc != IntPtr.Zero) DeleteDC(memDc);
            if (screenDc != IntPtr.Zero) ReleaseDC(IntPtr.Zero, screenDc);
            bmp.Dispose();
        }
    }

    static IntPtr Proc(IntPtr h, uint msg, IntPtr w, IntPtr l)
    {
        if (msg == WM_TIMER)
        {
            int tx, ty; bool vis; bool wasPressed;
            lock (gate) { tx = dstX; ty = dstY; vis = visible; wasPressed = pressed; }
            tick++;

            // IDLE HIDE: the sprite is feedback for an action in flight, not a
            // resident pointer. Measured complaint: it stayed on screen forever
            // at the last click point. After IdleHideMs of silence it disappears;
            // the next command brings it back.
            if (vis && (DateTime.UtcNow - lastActive).TotalMilliseconds > IdleHideMs)
            {
                lock (gate) { visible = false; }
                if (wasPressed) { lock (gate) { pressed = false; } }
                ShowWindow(hwnd, 0);   // SW_HIDE
                HidePill();
                return IntPtr.Zero;
            }

            // IDLE EXIT: do not keep a ~80 MB PowerShell host alive forever.
            if ((DateTime.UtcNow - lastActive).TotalMilliseconds > IdleExitMs)
            {
                lock (gate) { running = false; }
                PostQuitMessage(0);
                return IntPtr.Zero;
            }

            // re-raise about once a second even when idle, so a newly created
            // topmost window cannot bury the sprite
            if (tick % 60 == 0 && vis) Raise();
            // ease toward the target; snap when close so we do not crawl forever
            int dx = tx - curX, dy = ty - curY;
            if (dx != 0 || dy != 0)
            {
                curX += (int)Math.Round(dx * 0.35);
                curY += (int)Math.Round(dy * 0.35);
                if (Math.Abs(tx - curX) <= 1) curX = tx;
                if (Math.Abs(ty - curY) <= 1) curY = ty;
                if (vis) Paint();
            }
            return IntPtr.Zero;
        }
        if (msg == WM_DESTROY) { PostQuitMessage(0); return IntPtr.Zero; }
        return DefWindowProcW(h, msg, w, l);
    }

    /// Bring the sprite back if the idle timer hid it, and repaint. Called by every
    /// mutating command, so "hidden" is always recoverable and never a dead state.
    static void Wake()
    {
        bool wasHidden;
        lock (gate) { wasHidden = !visible; visible = true; }
        if (wasHidden)
        {
            ShowWindow(hwnd, 8);   // SW_SHOWNA
            Paint();
        }
    }

    // ---- named-pipe command server --------------------------------------
    static void PipeLoop()
    {
        while (true)
        {
            bool alive;
            lock (gate) { alive = running; }
            if (!alive) break;
            try
            {
                using (NamedPipeServerStream srv = new NamedPipeServerStream(
                    pipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.None))
                {
                    srv.WaitForConnection();
                    using (StreamReader rd = new StreamReader(srv, Encoding.UTF8))
                    using (StreamWriter wr = new StreamWriter(srv, new UTF8Encoding(false)))
                    {
                        wr.NewLine = "\n"; wr.AutoFlush = true;
                        string line = rd.ReadLine();
                        if (line == null) continue;
                        string reply = Handle(line);
                        wr.WriteLine(reply);
                    }
                }
            }
            catch { Thread.Sleep(120); }
        }
    }

    static string Handle(string line)
    {
        string[] p = line.Trim().Split(' ');
        string cmd = p.Length > 0 ? p[0] : "";
        int x = 0, y = 0;
        if (p.Length >= 3) { int.TryParse(p[1], out x); int.TryParse(p[2], out y); }

        // Every mutating command counts as activity; "status" deliberately does not,
        // so that a poll cannot keep the sprite alive forever.
        if (cmd != "status" && cmd != "quit") lastActive = DateTime.UtcNow;
        switch (cmd)
        {
            case "move":
                lock (gate) { dstX = x; dstY = y; }
                Wake();
                return "ok move " + x + " " + y;
            case "jump":
                lock (gate) { dstX = x; dstY = y; curX = x; curY = y; }
                Wake();
                Paint();
                return "ok jump " + x + " " + y;
            case "press": Wake(); lock (gate) { pressed = true; } Paint(); return "ok press";
            case "release": lock (gate) { pressed = false; } Paint(); return "ok release";
            case "hide": lock (gate) { visible = false; } ShowWindow(hwnd, 0); return "ok hide";
            case "show": lock (gate) { visible = true; } ShowWindow(hwnd, 8); Paint(); return "ok show";
            case "pill":
                pillText = line.Length > 5 ? line.Substring(5).Trim() : "";
                lastActive = DateTime.UtcNow;
                PaintPill();
                return "ok pill";
            case "pillhide":
                HidePill();
                return "ok pillhide";
            case "status":
                lock (gate) { return "ok status " + curX + " " + curY + " " + (visible ? 1 : 0); }
            case "quit":
                lock (gate) { running = false; }
                PostQuitMessage(0);
                return "ok quit";
            default: return "err unknown " + cmd;
        }
    }

    // ---- entry point -----------------------------------------------------
    public static int Run(string pipe, int x, int y)
    {
        // Single instance: two hosts would paint two sprites and fight over the
        // pipe (observed: a racing `start` left two resident processes).
        bool createdNew;
        singleton = new Mutex(true, "Local\\dsh-cvc-vcursor-host", out createdNew);
        if (!createdNew) { Console.Error.WriteLine("another vcursor host is already running"); return 5; }
        pipeName = pipe;

        // MUST be per-monitor DPI aware before the first window call. Measured
        // failure: an unaware host asked for (297,297) and the sprite appeared at
        // (371,371) - every coordinate was multiplied by the 125% display scale,
        // and the 40x40 canvas was stretched to 50x50.
        try { if (!SetProcessDpiAwarenessContext(new IntPtr(-4))) SetProcessDpiAwareness(2); }
        catch { try { SetProcessDPIAware(); } catch { } }

        LogPath = Environment.GetEnvironmentVariable("DSH_CVC_VCURSOR_LOG");
        if (LogPath == null) LogPath = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "dsh-cvc-vcursor.log");

        // Idle policy: hide the sprite quickly, exit the host later.
        int parsed;
        string hide = Environment.GetEnvironmentVariable("DSH_CVC_VCURSOR_IDLE_MS");
        if (hide != null && int.TryParse(hide, out parsed) && parsed >= 250) IdleHideMs = parsed;
        string exit = Environment.GetEnvironmentVariable("DSH_CVC_VCURSOR_EXIT_MS");
        if (exit != null && int.TryParse(exit, out parsed) && parsed >= 2000) IdleExitMs = parsed;
        lastActive = DateTime.UtcNow;
        curX = x; curY = y; dstX = x; dstY = y;
        Log("run start pipe=" + pipe + " at " + x + "," + y + " diag=" + Diag);

        IntPtr hInst = GetModuleHandleW(null);
        WNDCLASSEX wc = new WNDCLASSEX();
        wc.cbSize = Marshal.SizeOf(typeof(WNDCLASSEX));
        procRef = Proc;                 // root the delegate before native code keeps the pointer
        wc.lpfnWndProc = procRef;
        wc.hInstance = hInst;
        wc.lpszClassName = "DshCvcVirtualCursor";
        if (RegisterClassExW(ref wc) == 0)
        {
            int err = Marshal.GetLastWin32Error();
            Console.Error.WriteLine("RegisterClassExW failed: " + err);
            return 3;
        }

        hwnd = CreateWindowExW(
            WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST,
            "DshCvcVirtualCursor", "dsh-cvc virtual cursor", WS_POPUP,
            curX - HOT_X, curY - HOT_Y, W, H,
            IntPtr.Zero, IntPtr.Zero, hInst, IntPtr.Zero);
        if (hwnd == IntPtr.Zero)
        {
            Console.Error.WriteLine("CreateWindowExW failed: " + Marshal.GetLastWin32Error());
            return 4;
        }

        Paint();
        ShowWindow(hwnd, 8); // SW_SHOWNA
        SetTimer(hwnd, (IntPtr)1, 15, IntPtr.Zero);

        Thread tp = new Thread(new ThreadStart(PipeLoop));
        tp.IsBackground = true;
        tp.Start();

        MSG msg;
        while (true)
        {
            int r = GetMessageW(out msg, IntPtr.Zero, 0, 0);
            if (r == 0 || r == -1) break;
            TranslateMessage(ref msg);
            DispatchMessageW(ref msg);
        }
        KillTimer(hwnd, (IntPtr)1);
        DestroyWindow(hwnd);
        return 0;
    }
}
'@
}

# ---------------------------------------------------------------------------
# client helpers
# ---------------------------------------------------------------------------
function Read-State {
  if (-not (Test-Path -LiteralPath $statePath)) { return $null }
  try { return (Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Test-HostAlive {
  $st = Read-State
  if (-not $st) { return $null }
  try {
    $p = Get-Process -Id ([int]$st.pid) -ErrorAction Stop
    if ($p.HasExited) { return $null }
    return $st
  } catch { return $null }
}

function Send-Cmd([string]$Line) {
  $c = New-Object System.IO.Pipes.NamedPipeClientStream('.', $pipeName, [System.IO.Pipes.PipeDirection]::InOut)
  try {
    $c.Connect(1200)
    $sw = New-Object System.IO.StreamWriter($c, (New-Object System.Text.UTF8Encoding($false)))
    $sw.NewLine = "`n"; $sw.AutoFlush = $true
    $sr = New-Object System.IO.StreamReader($c, [System.Text.Encoding]::UTF8)
    $sw.WriteLine($Line)
    return $sr.ReadLine()
  } finally { $c.Dispose() }
}

function Start-Host([int]$sx, [int]$sy) {
  $existing = Test-HostAlive
  if ($existing) { return $existing }
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $args = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath,
            '-Action', 'host', '-X', "$sx", '-Y', "$sy")
  $p = Start-Process -FilePath $ps -ArgumentList $args -WindowStyle Hidden -PassThru
  # wait until the pipe answers (or the host dies trying)
  $deadline = (Get-Date).AddSeconds(6)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 120
    try {
      $r = Send-Cmd 'status'
      if ($r -and $r.StartsWith('ok')) {
        $st = [ordered]@{ pid = $p.Id; pipe = $pipeName; x = $sx; y = $sy; started = (Get-Date).ToString('o') }
        $st | ConvertTo-Json -Compress | Set-Content -LiteralPath $statePath -Encoding UTF8
        return $st
      }
    } catch { }
    if ($p.HasExited) {
      $log = if (Test-Path -LiteralPath $logPath) { Get-Content -LiteralPath $logPath -Raw } else { '' }
      Fail "virtual cursor host exited with code $($p.ExitCode). $log"
    }
  }
  Fail 'virtual cursor host did not answer on the pipe within 6s'
}

# ---------------------------------------------------------------------------
# dispatch
# ---------------------------------------------------------------------------
if ($Action -eq 'host') {
  # resident process: never writes JSON, runs until it gets `quit`.
  # Started with -WindowStyle Hidden, so stderr has no console to pollute.
  exit [DshCvcVcursor]::Run($pipeName, $X, $Y)
}

switch ($Action) {
  'start' {
    $st = Start-Host $X $Y
    [ordered]@{ ok = $true; action = 'start'; host = $st; note = 'synthetic pointer only - the physical cursor is untouched' } |
      ConvertTo-Json -Depth 5 -Compress
    exit 0
  }
  'move' {
    if (-not (Test-HostAlive)) { [void](Start-Host $X $Y) }
    $r = Send-Cmd "move $X $Y"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $Ms) { Start-Sleep -Milliseconds 15 }
    [ordered]@{ ok = ($r -like 'ok*'); action = 'move'; reply = $r; x = $X; y = $Y; physical_cursor_moved = $false } |
      ConvertTo-Json -Depth 4 -Compress
    exit 0
  }
  { $_ -in 'press', 'release', 'hide', 'show' } {
    if (-not (Test-HostAlive)) { Fail "virtual cursor host is not running; call -Action start first" }
    $r = Send-Cmd $Action
    [ordered]@{ ok = ($r -like 'ok*'); action = $Action; reply = $r } | ConvertTo-Json -Depth 4 -Compress
    exit 0
  }
  'status' {
    $st = Test-HostAlive
    if (-not $st) {
      [ordered]@{ ok = $true; running = $false; note = 'virtual cursor host is not running' } | ConvertTo-Json -Depth 4 -Compress
      exit 0
    }
    $r = $null
    try { $r = Send-Cmd 'status' } catch { }
    [ordered]@{ ok = $true; running = $true; host = $st; reply = $r } | ConvertTo-Json -Depth 5 -Compress
    exit 0
  }
  'stop' {
    $st = Test-HostAlive
    if (-not $st) {
      [ordered]@{ ok = $true; action = 'stop'; was_running = $false } | ConvertTo-Json -Depth 4 -Compress
      exit 0
    }
    $r = $null
    try { $r = Send-Cmd 'quit' } catch { }
    Start-Sleep -Milliseconds 250
    try { Stop-Process -Id ([int]$st.pid) -Force -ErrorAction SilentlyContinue } catch { }
    Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
    [ordered]@{ ok = $true; action = 'stop'; was_running = $true; reply = $r } | ConvertTo-Json -Depth 4 -Compress
    exit 0
  }
  default { Fail "unhandled action '$Action'" }
}


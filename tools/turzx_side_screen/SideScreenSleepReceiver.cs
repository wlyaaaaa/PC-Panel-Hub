using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Management.Automation;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

public sealed class SideScreenSleepReceiver : NativeWindow
{
    private readonly ConcurrentQueue<int> events = new ConcurrentQueue<int>();
    private readonly AutoResetEvent changed = new AutoResetEvent(false);
    private readonly string receiptPath;
    private PowerShell[] workers;
    public readonly object StackGate = new object();
    public Process StackProcess;
    public volatile bool Suspending;
    public volatile bool WorkAllowed;

    public SideScreenSleepReceiver(string receiptPath) { this.receiptPath = receiptPath; }

    public void Start(PowerShell[] workers)
    {
        this.workers = workers;
        var ready = new ManualResetEventSlim(false);
        Exception error = null;
        var thread = new Thread(() =>
        {
            try { CreateHandle(new CreateParams { Caption = "TURZX SideScreen Power " + Process.GetCurrentProcess().Id }); }
            catch (Exception ex) { error = ex; }
            ready.Set();
            if (error == null) Application.Run();
        });
        thread.IsBackground = true;
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        if (!ready.Wait(3000)) throw new TimeoutException("Power broadcast window did not start.");
        ready.Dispose();
        if (error != null) throw error;
    }

    public int WaitForEvent(int milliseconds)
    {
        int value;
        if (events.TryDequeue(out value)) return value;
        changed.WaitOne(milliseconds);
        return events.TryDequeue(out value) ? value : 0;
    }

    [DllImport("user32.dll")] private static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
    public void Stop()
    {
        if (Handle != IntPtr.Zero) PostMessage(Handle, 0x0010, IntPtr.Zero, IntPtr.Zero);
    }

    protected override void WndProc(ref Message message)
    {
        if (message.Msg == 0x0010)
        {
            DestroyHandle();
            Application.ExitThread();
            return;
        }
        if (message.Msg == 0x0218) // WM_POWERBROADCAST
        {
            int kind = message.WParam.ToInt32();
            if (kind == 4 && !Suspending) // PBT_APMSUSPEND, approximately 2 s before Windows continues.
            {
                Suspending = true;
                BlankForSuspend();
                events.Enqueue(kind);
                changed.Set();
            }
            if (kind == 7 || kind == 18) // Resume (user-present or automatic).
            {
                Suspending = false;
                events.Enqueue(kind);
                changed.Set();
            }
            message.Result = new IntPtr(1);
            return;
        }
        base.WndProc(ref message);
    }

    private void BlankForSuspend()
    {
        var clock = Stopwatch.StartNew();
        var started = DateTime.UtcNow;
        var pending = new IAsyncResult[workers.Length];
        var lines = new string[workers.Length];
        WorkAllowed = true;
        try
        {
            for (int index = 0; index < workers.Length; index++)
            {
                try { pending[index] = workers[index].BeginInvoke(); }
                catch (Exception ex) { lines[index] = "start failed: " + ex.Message; }
            }
            for (int index = 0; index < workers.Length; index++)
            {
                var run = pending[index];
                if (run == null) continue;
                try
                {
                    if (run.AsyncWaitHandle.WaitOne((int)Math.Max(0, 1650 - clock.ElapsedMilliseconds)))
                        lines[index] = string.Join(" | ", workers[index].EndInvoke(run));
                    else
                    {
                        lines[index] = "suspend action timed out";
                        workers[index].BeginStop(null, null);
                    }
                }
                catch (Exception ex) { lines[index] = "action failed: " + ex.Message; }
            }
        }
        finally { WorkAllowed = false; }
        try
        {
            File.WriteAllText(receiptPath, string.Format(
                "{0:o} elapsedMs={1} TURZX: {2}{3}HS2: {4}{3}", started, clock.ElapsedMilliseconds,
                lines[0], Environment.NewLine, lines[1]));
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}

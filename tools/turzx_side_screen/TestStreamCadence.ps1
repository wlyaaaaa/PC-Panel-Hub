Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$outDir = Join-Path $scriptDir "out\tests"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
Get-ChildItem -LiteralPath $outDir -Filter "TestStreamCadenceProgram.*" -File -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-1) } |
    Remove-Item -Force -ErrorAction SilentlyContinue

$programPath = Join-Path $outDir ("TestStreamCadenceProgram.{0}.cs" -f $PID)
$exePath = Join-Path $outDir ("TestStreamCadenceProgram.{0}.exe" -f $PID)

$program = @'
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using TURZX.SideScreen;

public static class TestStreamCadenceProgram
{
    public static int Main()
    {
        try
        {
            Run();
            VerifyHeartbeatsWithBlockedConsole();
            Console.WriteLine("OK stream cadence policy");
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("FAIL " + ex.GetType().Name + ": " + ex.Message);
            return 1;
        }
    }

    private static void Run()
    {
        var timing = new SideScreenStreamApp.SendTimings();
        timing.Record("full_200", false, "ok", 0, "dry-run");
        Equal("no dry-run timing", null, timing.FullUtc);
        timing.Record("full_200", true, "ok", 4400, "first");
        timing.Record("diff_204", true, "ok", 935, "slow");
        timing.Record("diff_204", true, "ok", 35, "last");
        timing.Record("full_200", true, "ok", 2210, "periodic");
        timing.Record("diff_204", true, "fatal", 9999, "failed");
        Equal("full last", 2210L, timing.FullMs);
        Equal("full peak", 4400L, timing.FullMaxMs);
        Equal("diff last", 35L, timing.DiffMs);
        Equal("diff peak", 935L, timing.DiffMaxMs);
        Equal("diff observed", "last", timing.DiffUtc);
        var row = new StringBuilder();
        timing.AppendTo(row);
        if (!row.ToString().Contains("\"diff_max_send_ms\": 935") ||
            !row.ToString().Contains("\"full_send_ms\": 2210")) throw new Exception("Missing split timing");
        Console.WriteLine("PASS full_200 / diff_204 latest and peak host writes");
        Equal("sleep keeps one-second start cadence", 980, SideScreenStreamApp.ComputeSleepMillisecondsForTest(1000, 1000, 1020, 1000));
        Equal("sleep clamps overruns", 0, SideScreenStreamApp.ComputeSleepMillisecondsForTest(1000, 1000, 2050, 1000));
        Equal("zero interval does not sleep", 0, SideScreenStreamApp.ComputeSleepMillisecondsForTest(1000, 0, 1001, 1000));
        Equal("explicit full-frame compatibility fallback remains three seconds", 3000,
            SideScreenStreamApp.ResolveRefreshIntervalMillisecondsForTest(false, 3000));
        Equal("explicit hybrid refresh owns a one-second clock cadence", 1000,
            SideScreenStreamApp.ResolveRefreshIntervalMillisecondsForTest(true, 3000));
        Equal("hybrid cadence cannot be slowed by a caller's full-frame interval", 1000,
            SideScreenStreamApp.ResolveRefreshIntervalMillisecondsForTest(true, 12000));

        Snapshot snapshot = new Snapshot
        {
            Time = new TimeSnapshot
            {
                Date = "1999-01-01",
                Weekday = "周五",
                Time = "00:00:00",
                UpdateIntervalSeconds = 0.5
            },
            Health = new HealthSnapshot { RefreshIntervalSeconds = 0.5 }
        };
        SideScreenStreamApp.ApplyStreamIntervalForTest(snapshot, 1000);
        EqualDouble("stream interval overrides health refresh", 1.0, snapshot.Health.RefreshIntervalSeconds.Value);
        EqualDouble("stream interval overrides time refresh", 1.0, ((TimeSnapshot)snapshot.Time).UpdateIntervalSeconds.Value);

        TimeSnapshot header = SideScreenRenderer.ResolveHeaderTimeForTest(
            (TimeSnapshot)snapshot.Time,
            new DateTime(2026, 7, 6, 11, 18, 42));
        Equal("header clock uses render time", "11:18:42", header.Time);
        Equal("header date uses render date", "2026-07-06", header.Date);
        Equal("header weekday uses render weekday", "\u5468\u4e00", header.Weekday);
        EqualDouble("header keeps actual refresh interval", 1.0, header.UpdateIntervalSeconds.Value);

        string fallbackStatus;
        Snapshot reused = SideScreenStreamApp.SelectSnapshotAfterFetchFailureForTest(
            new Snapshot { Sequence = 42 },
            new TimeoutException("slow snapshot"),
            out fallbackStatus);
        Equal("fetch timeout reuses previous snapshot", 42L, reused.Sequence.Value);
        StartsWith("fallback status marks stale data", "stale:TimeoutException", fallbackStatus);

        Snapshot empty = SideScreenStreamApp.SelectSnapshotAfterFetchFailureForTest(
            null,
            new TimeoutException("slow snapshot"),
            out fallbackStatus);
        Equal("missing cache returns empty snapshot sequence", 0L, empty.Sequence.Value);
        StartsWith("missing cache status marks empty data", "empty:TimeoutException", fallbackStatus);
        VerifySnapshotStatusDisplay();
        Equal("default metrics deadline covers the observed tail without consuming the full frame", 750,
            SideScreenStreamApp.DefaultHttpTimeoutMillisecondsForTest());

        VerifyMetricsFetchTotalDeadline();
        VerifyMetricsFetchDeadlineWithoutTimerCallback();

        Equal("device error is classified as send failure", true,
            SideScreenStreamApp.IsLikelyDeviceSendFailureForTest(
                new InvalidOperationException("SendReg false:204 Device Error")));
        Equal("generic render error is not classified as device send failure", false,
            SideScreenStreamApp.IsLikelyDeviceSendFailureForTest(
                new InvalidOperationException("Font render failed")));
        Equal("consecutive send failures below threshold continue", false,
            SideScreenStreamApp.ShouldAbortAfterConsecutiveSendFailuresForTest(2, 3));
        Equal("consecutive send failures at threshold abort", true,
            SideScreenStreamApp.ShouldAbortAfterConsecutiveSendFailuresForTest(3, 3));
        Equal("disabled send failure threshold never aborts", false,
            SideScreenStreamApp.ShouldAbortAfterConsecutiveSendFailuresForTest(99, 0));
        Equal("hybrid aborts on its first attempted send failure even when threshold is two", true,
            SideScreenStreamApp.ShouldAbortAfterSendFailureForTest(true, true, 1, 2));
        Equal("verified full transport still honors a configured threshold of two", false,
            SideScreenStreamApp.ShouldAbortAfterSendFailureForTest(false, true, 1, 2));
        Equal("verified full transport aborts when its configured threshold is reached", true,
            SideScreenStreamApp.ShouldAbortAfterSendFailureForTest(false, true, 2, 2));
        Equal("a non-send hybrid exception does not impersonate a poisoned serial session", false,
            SideScreenStreamApp.ShouldAbortAfterSendFailureForTest(true, false, 1, 2));
        Equal("hybrid startup always sends a full baseline even when periodic resync is disabled", true,
            SideScreenStreamApp.ShouldSendFullFrameForTest(1, false, 0));
        Equal("hybrid production schedules a host-side recovery attempt every fifteen minutes", 900,
            SideScreenStreamApp.DefaultHybridFullResyncEveryFramesForTest());
        Equal("hybrid startup recovery retries a hard baseline every minute", 60,
            SideScreenStreamApp.DefaultHybridWarmupFullResyncEveryFramesForTest());
        Equal("hybrid startup recovery ends after three minutes", 180,
            SideScreenStreamApp.DefaultHybridWarmupFullResyncUntilFrameForTest());
        Equal("startup recovery does not interrupt the frame before its first boundary", false,
            SideScreenStreamApp.ShouldSendHybridWarmupFullFrameForTest(59, true, true));
        Equal("startup recovery redraws the complete panel at one minute", true,
            SideScreenStreamApp.ShouldSendHybridWarmupFullFrameForTest(60, true, true));
        Equal("startup recovery redraws the complete panel at two minutes", true,
            SideScreenStreamApp.ShouldSendHybridWarmupFullFrameForTest(120, true, true));
        Equal("startup recovery redraws the complete panel at three minutes", true,
            SideScreenStreamApp.ShouldSendHybridWarmupFullFrameForTest(180, true, true));
        Equal("startup recovery stops interrupting one-second cadence after three minutes", false,
            SideScreenStreamApp.ShouldSendHybridWarmupFullFrameForTest(181, true, true));
        Equal("startup recovery never adds a second startup baseline", false,
            SideScreenStreamApp.ShouldSendHybridWarmupFullFrameForTest(1, true, false));
        Equal("full-frame compatibility fallback never inherits Hybrid warmup baselines", false,
            SideScreenStreamApp.ShouldSendHybridWarmupFullFrameForTest(60, false, true));
        Equal("frame before the production recovery boundary remains incremental", false,
            SideScreenStreamApp.ShouldSendFullFrameForTest(899, true, 900));
        Equal("production recovery boundary redraws the complete panel", true,
            SideScreenStreamApp.ShouldSendFullFrameForTest(900, true, 900));
        Equal("ordinary differential frame stays incremental", false,
            SideScreenStreamApp.ShouldSendFullFrameForTest(299, true, 300));
        Equal("an explicitly configured boundary sends an optional periodic full baseline", true,
            SideScreenStreamApp.ShouldSendFullFrameForTest(300, true, 300));
        Equal("frame after the periodic baseline returns to command 204", false,
            SideScreenStreamApp.ShouldSendFullFrameForTest(301, true, 300));
        Equal("zero disables periodic full baselines after startup", false,
            SideScreenStreamApp.ShouldSendFullFrameForTest(300, true, 0));
        Equal("hybrid startup follows the vendor duplicate baseline", 2,
            SideScreenStreamApp.ResolveFullBaselineRepeatCountForTest(true, false));
        Equal("periodic hybrid recovery uses one verified full baseline after rebuilding the session", 1,
            SideScreenStreamApp.ResolveFullBaselineRepeatCountForTest(true, true));
        Equal("hybrid startup primes the panel before its first baseline", true,
            SideScreenStreamApp.ShouldPrimeFullBaselineForTest(true, false));
        Equal("periodic hybrid recovery primes the rebuilt serial session", true,
            SideScreenStreamApp.ShouldPrimeFullBaselineForTest(true, true));
        Equal("periodic hybrid recovery rebuilds the serial session", true,
            SideScreenStreamApp.ShouldReopenDiffSessionBeforeFullForTest(true, true));
        Equal("periodic hybrid recovery restarts command-204 sequence with the rebuilt session", true,
            SideScreenStreamApp.ShouldResetDiffSequenceAfterFullForTest(true, true));
        Equal("a rebuilt legacy differential session restarts its sequence", true,
            SideScreenStreamApp.ShouldResetDiffSequenceAfterFullForTest(false, true));
        Equal("verified full-frame transport is always allowed", true,
            SideScreenStreamApp.IsDifferentialTransportAllowedForTest(false, false, false));
        Equal("live differential transport fails closed without explicit opt-in", false,
            SideScreenStreamApp.IsDifferentialTransportAllowedForTest(true, false, false));
        Equal("dry-run differential transport remains available for tests", true,
            SideScreenStreamApp.IsDifferentialTransportAllowedForTest(true, true, false));
        Equal("live differential transport requires explicit experimental opt-in", true,
            SideScreenStreamApp.IsDifferentialTransportAllowedForTest(true, false, true));
        Equal("explicit full-frame fallback heartbeat identifies command 200", "verified_full_200",
            SideScreenStreamApp.ResolveTransportModeForTest(false, false));
        Equal("explicit hybrid heartbeat identifies command 204 plus command 200 baselines", "hybrid_diff_204_full_200",
            SideScreenStreamApp.ResolveTransportModeForTest(true, false));
        Equal("legacy differential mode remains experimental rather than impersonating hybrid", "experimental_diff_204",
            SideScreenStreamApp.ResolveTransportModeForTest(false, true));
        Equal("preview writes the first frame", true,
            SideScreenStreamApp.ShouldWritePreviewForTest(-1, 1000, 1000, 45));
        Equal("preview is throttled before the configured interval", false,
            SideScreenStreamApp.ShouldWritePreviewForTest(1000, 45999, 1000, 45));
        Equal("preview refreshes at the configured interval", true,
            SideScreenStreamApp.ShouldWritePreviewForTest(1000, 46000, 1000, 45));
        Equal("non-positive preview interval keeps only the initial diagnostic frame", false,
            SideScreenStreamApp.ShouldWritePreviewForTest(1000, 1001, 1000, 0));
        Equal("default preview interval is diagnostic rather than per-frame", 45,
            SideScreenStreamApp.DefaultPreviewIntervalSecondsForTest());
        Equal("stream process uses a load-resistant priority without entering realtime", System.Diagnostics.ProcessPriorityClass.AboveNormal,
            SideScreenStreamApp.DesiredProcessPriorityForTest());
        Equal("stream main thread stays responsive under CPU saturation", System.Threading.ThreadPriority.AboveNormal,
            SideScreenStreamApp.DesiredMainThreadPriorityForTest());
        Equal("serial sender gets the strongest managed thread priority", System.Threading.ThreadPriority.Highest,
            TurzxHelperSender.DesiredSenderThreadPriorityForTest());
        Equal("full-frame send timeout is bounded", 10000,
            SideScreenStreamApp.DefaultSendTimeoutMillisecondsForTest());
        Equal("command 204 has a sub-second send budget", 900,
            SideScreenStreamApp.DefaultDifferentialSendTimeoutMillisecondsForTest());
        Equal("one timed-out full frame reopens the stack", 1,
            SideScreenStreamApp.DefaultMaxConsecutiveSendFailuresForTest());
        Equal("zero cannot disable the full-frame send timeout", false,
            SideScreenStreamApp.IsSendTimeoutMillisecondsValidForTest(0));
        Equal("a positive full-frame send timeout is valid", true,
            SideScreenStreamApp.IsSendTimeoutMillisecondsValidForTest(10000));
        Equal("zero cannot disable the command 204 timeout", false,
            SideScreenStreamApp.IsDifferentialSendTimeoutMillisecondsValidForTest(0));
        Equal("the production command 204 timeout is valid", true,
            SideScreenStreamApp.IsDifferentialSendTimeoutMillisecondsValidForTest(900));
        VerifyBoundedDifferentialSendTimeout();
        VerifyDiffCalculationBoundaries();
        VerifyFullSenderDiagnostics();
        Equal("preview worker accepts the first diagnostic write", true,
            SideScreenStreamApp.TryReservePreviewWorkerForTest());
        Equal("preview worker drops overlapping diagnostic writes", false,
            SideScreenStreamApp.TryReservePreviewWorkerForTest());
        SideScreenStreamApp.ReleasePreviewWorkerForTest();
        Equal("preview worker can accept a later diagnostic write", true,
            SideScreenStreamApp.TryReservePreviewWorkerForTest());
        SideScreenStreamApp.ReleasePreviewWorkerForTest();
        Equal("preview setup failure is isolated from the stream loop", false,
            SideScreenStreamApp.TryQueuePreviewForTest(null, "ignored.png"));
        Equal("preview setup failure releases the single-flight gate", true,
            SideScreenStreamApp.TryReservePreviewWorkerForTest());
        SideScreenStreamApp.ReleasePreviewWorkerForTest();

        string atomicDir = System.IO.Path.Combine(
            System.IO.Path.GetTempPath(),
            "turzx-stream-atomic-" + Guid.NewGuid().ToString("N"));
        System.IO.Directory.CreateDirectory(atomicDir);
        try
        {
            string atomicPath = System.IO.Path.Combine(atomicDir, "stream-heartbeat.json");
            SideScreenStreamApp.WriteUtf8TextAtomicallyForTest(atomicPath, "{\"frame\":1}");
            Equal("atomic heartbeat creates the target", "{\"frame\":1}", System.IO.File.ReadAllText(atomicPath));
            SideScreenStreamApp.WriteUtf8TextAtomicallyForTest(atomicPath, "{\"frame\":2}");
            Equal("atomic heartbeat replaces the complete target", "{\"frame\":2}", System.IO.File.ReadAllText(atomicPath));
            Equal("atomic heartbeat leaves no temporary files", 0, System.IO.Directory.GetFiles(atomicDir, "*.tmp").Length);

            Equal("redundant heartbeat writes a slot and legacy copy", true,
                SideScreenStreamApp.WriteHeartbeatCopiesForTest(atomicDir, 2, "{\"frame\":2,\"status\":\"ok\"}"));
            string slotAPath = System.IO.Path.Combine(atomicDir, "stream-heartbeat-a.json");
            Equal("even frames use heartbeat slot A", true, System.IO.File.Exists(slotAPath));

            using (System.IO.FileStream legacyLock = System.IO.File.Open(
                atomicPath,
                System.IO.FileMode.Open,
                System.IO.FileAccess.Read,
                System.IO.FileShare.None))
            {
                Equal("locked legacy heartbeat does not block the alternate slot", true,
                    SideScreenStreamApp.WriteHeartbeatCopiesForTest(atomicDir, 3, "{\"frame\":3,\"status\":\"ok\"}"));
            }
            string slotBPath = System.IO.Path.Combine(atomicDir, "stream-heartbeat-b.json");
            Equal("odd frames use heartbeat slot B", "{\"frame\":3,\"status\":\"ok\"}", System.IO.File.ReadAllText(slotBPath));

            var heartbeat = typeof(SideScreenStreamApp).GetMethod("QueueHeartbeat", System.Reflection.BindingFlags.Static | System.Reflection.BindingFlags.NonPublic);
            Type optionsType = heartbeat.GetParameters()[1].ParameterType;
            object streamOptions = optionsType.GetMethod("Parse").Invoke(null, new object[] { new[] { "--hybrid-refresh", "--preview-dir", atomicDir } });
            using (IDisposable output = (IDisposable)Activator.CreateInstance(heartbeat.GetParameters()[0].ParameterType, true))
                heartbeat.Invoke(null, new object[] { output, streamOptions, 4, 1, 1, 1, 1, 1000L, 0L, 0L, true, 900L, 900L, 0, "ok", "fatal", "timeout", "diff_204", true });
            Contains("terminal heartbeat carries the serial fault", "\"serial_fault\": \"endpoint-unresponsive\"", System.IO.File.ReadAllText(slotAPath));
        }
        finally
        {
            System.IO.Directory.Delete(atomicDir, true);
        }
        string described = SideScreenStreamApp.DescribeExceptionForTest(
            new System.Reflection.TargetInvocationException(
                new InvalidOperationException("inner device detail")));
        Contains("target invocation description names wrapper", "TargetInvocationException:", described);
        Contains("target invocation description unwraps inner exception", "InvalidOperationException: inner device detail", described);
    }

    private static void VerifySnapshotStatusDisplay()
    {
        Snapshot cached = new Snapshot {
            Sequence = 42, Alert = new AlertSnapshot { Level = "ok", Message = "系统正常" },
            ForegroundApp = new ForegroundAppSnapshot { Name = "synthetic.exe" },
            Health = new HealthSnapshot { RefreshIntervalSeconds = 1 },
            Cpu = new CpuSnapshot { UsagePercent = 32 }, Gpu = new GpuSnapshot { UsagePercent = 17 },
            Memory = new MemorySnapshot { RamUsagePercent = 34 }
        };
        string before = SerializeSnapshot(cached);
        string status;
        Snapshot stale = SideScreenStreamApp.SelectSnapshotAfterFetchFailureForTest(cached, new TimeoutException("synthetic"), out status);
        Equal("fallback preserves cached object", true, Object.ReferenceEquals(cached, stale));
        Equal("stale warning explains the cached readings", "采集已中断 · 显示上次数据", SideScreenRenderer.SnapshotWarning(status));
        using (Bitmap normal = SideScreenRenderer.Render(cached))
        using (Bitmap warning = SideScreenRenderer.Render(stale, status))
        {
            Equal("stale status highlights the warning row", ColorTranslator.FromHtml("#C9F4DD").ToArgb(), warning.GetPixel(8, 132).ToArgb());
            foreach (string recovered in new string[] { "fresh", "sample" })
            {
                Equal("successful status clears warning", null, SideScreenRenderer.SnapshotWarning(recovered));
                using (Bitmap restored = SideScreenRenderer.Render(cached, recovered))
                    for (int y = 129; y < 167; y++)
                        for (int x = 48; x < 432; x++)
                            Equal("successful strip matches original API", normal.GetPixel(x, y), restored.GetPixel(x, y));
            }
            for (int y = 167; y < SideScreenRenderer.Height; y += 13)
                for (int x = 0; x < SideScreenRenderer.Width; x += 13)
                    Equal("cached metrics remain visible", normal.GetPixel(x, y), warning.GetPixel(x, y));
            Snapshot collectorWarning = new Snapshot {
                Alert = new AlertSnapshot { Level = "warn", Message = "CPU/GPU部分指标为上次数据" },
                ForegroundApp = cached.ForegroundApp, Health = cached.Health
            };
            using (Bitmap alerted = SideScreenRenderer.Render(collectorWarning, "fresh"))
            using (Bitmap alertOnly = SideScreenRenderer.Render(new Snapshot { Alert = collectorWarning.Alert }))
            using (Bitmap transportFirst = SideScreenRenderer.Render(collectorWarning, "stale:TimeoutException"))
            {
                Equal("fresh transport preserves collector warning", ColorTranslator.FromHtml("#C9F4DD").ToArgb(), alerted.GetPixel(8, 132).ToArgb());
                for (int y = 129; y < 167; y++)
                    for (int x = 48; x < 432; x++)
                    {
                        Equal("collector warning stays in its own row with both render overloads", alertOnly.GetPixel(x, y), alerted.GetPixel(x, y));
                        Equal("transport interruption retains warning priority", warning.GetPixel(x, y), transportFirst.GetPixel(x, y));
                    }
            }
        }
        Snapshot empty = SideScreenStreamApp.SelectSnapshotAfterFetchFailureForTest(null, new TimeoutException("synthetic"), out status);
        Equal("empty warning is explicit", "数据暂不可用", SideScreenRenderer.SnapshotWarning(status));
        using (Bitmap unavailable = SideScreenRenderer.Render(empty, status))
            Equal("empty status highlights the warning row", ColorTranslator.FromHtml("#C9F4DD").ToArgb(), unavailable.GetPixel(8, 132).ToArgb());
        Equal("rendering never contaminates cached snapshot", before, SerializeSnapshot(cached));
    }

    private static string SerializeSnapshot(Snapshot snapshot)
    {
        using (System.IO.MemoryStream stream = new System.IO.MemoryStream())
        {
            new System.Runtime.Serialization.Json.DataContractJsonSerializer(typeof(Snapshot)).WriteObject(stream, snapshot);
            return Encoding.UTF8.GetString(stream.ToArray());
        }
    }

    private static void VerifyBoundedDifferentialSendTimeout()
    {
        object session = System.Runtime.Serialization.FormatterServices.GetUninitializedObject(
            typeof(TurzxHelperSender.DiffSession));
        System.Reflection.MethodInfo boundedSend = typeof(TurzxHelperSender.DiffSession).GetMethod(
            "RunBoundedSend",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        if (boundedSend == null)
        {
            throw new Exception("bounded differential sender test hook is missing");
        }

        object[] arguments = new object[]
        {
            new Action(delegate() { System.Threading.Thread.Sleep(200); }),
            20,
            "DIFF",
            null,
            false
        };
        System.Diagnostics.Stopwatch watch = System.Diagnostics.Stopwatch.StartNew();
        bool completed = (bool)boundedSend.Invoke(session, arguments);
        watch.Stop();
        Equal("blocked command 204 returns a timeout result", false, completed);
        Contains("command 204 timeout names its budget", "TIMEOUT after 20 ms", (string)arguments[3]);
        Equal("pre-write timeout does not implicate the serial endpoint", false,
            ((TurzxHelperSender.DiffSession)session).EndpointUnresponsive);
        if (watch.ElapsedMilliseconds >= 150)
        {
            throw new Exception("bounded command 204 did not return promptly: " + watch.ElapsedMilliseconds + "ms");
        }

        System.Reflection.FieldInfo abandoned = typeof(TurzxHelperSender.DiffSession).GetField(
            "_abandoned",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        if (abandoned == null || !(bool)abandoned.GetValue(session))
        {
            throw new Exception("timed-out command 204 session must be abandoned instead of synchronously closed or reused");
        }

        System.Reflection.MethodInfo throwIfDisposed = typeof(TurzxHelperSender.DiffSession).GetMethod(
            "ThrowIfDisposed",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        try
        {
            throwIfDisposed.Invoke(session, null);
            throw new Exception("abandoned command-204 session was incorrectly reusable");
        }
        catch (System.Reflection.TargetInvocationException ex)
        {
            if (!(ex.InnerException is ObjectDisposedException))
            {
                throw;
            }
        }
    }

    public sealed class FakeDiffWriter
    {
        public bool Finished;
        public Action<string> BeforeWrite;
        public void Command(int command, int length, byte[] header, byte flag) { BeforeWrite("command-204-header"); }
        public void Body(byte[] data, int length) { BeforeWrite("command-204-body"); Finished = true; }
    }

    private static void VerifyDiffCalculationBoundaries()
    {
        Type sessionType = typeof(TurzxHelperSender.DiffSession);
        var flags = System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic;
        foreach (string phase in new[] { "diff-calculate", "slow-header-and-body", "command-204-header", "command-204-body", "native-121", "vendor-device-error" })
        {
            var session = (TurzxHelperSender.DiffSession)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(sessionType);
            var writer = new FakeDiffWriter();
            sessionType.GetField("_serial", flags).SetValue(session, writer);
            sessionType.GetField("_sendCommand", flags).SetValue(session, typeof(FakeDiffWriter).GetMethod("Command"));
            sessionType.GetField("_sendBody", flags).SetValue(session, typeof(FakeDiffWriter).GetMethod("Body"));
            using (var release = new ManualResetEvent(false))
            {
                Thread worker = null;
                Stopwatch blockedWrite = null;
                writer.BeforeWrite = delegate(string current)
                {
                    if (phase == "slow-header-and-body")
                    {
                        Thread.Sleep(1250);
                        return;
                    }
                    if (phase == "native-121" && current == "command-204-body")
                    {
                        Thread.Sleep(1200);
                        throw new System.ComponentModel.Win32Exception(121, "driver-write-timeout");
                    }
                    if (phase == "vendor-device-error" && current == "command-204-header")
                        throw new System.IO.IOException("Device Error") { Source = "UsbMonitorL" };
                    if (current != phase) return;
                    worker = Thread.CurrentThread;
                    blockedWrite = Stopwatch.StartNew();
                    release.WaitOne(5000);
                };
                Action<string> diagnostic = delegate(string current)
                {
                    if (current == "diff-calculate" && current == phase) Thread.Sleep(1100);
                };
                sessionType.GetField("_sendPhaseDiagnostic", flags).SetValue(session, diagnostic);
                int result;
                string message;
                try
                {
                    bool succeeds = phase == "diff-calculate" || phase == "slow-header-and-body";
                    var sendWatch = Stopwatch.StartNew();
                    Equal("calculation pause and slow successful writes preserve port " + phase, succeeds,
                        session.SendDiffWithTimeout(new byte[64], new byte[64], 0, false, false, 900, out result, out message));
                    sendWatch.Stop();
                    Equal("unsafe serial sessions are abandoned " + phase, !succeeds,
                        sessionType.GetField("_abandoned", flags).GetValue(session));
                    Equal("unsafe serial sessions cannot be reopened", false, session.CanReopenAfterFailure);
                    Equal("only a blocked or failed actual write marks the endpoint unresponsive " + phase, !succeeds, session.EndpointUnresponsive);
                    Contains("actual calculation returned before serial deadline", "diffCalculationReturnObserved=True", message);
                    if (succeeds) Equal("successful send writes both header and body", true, writer.Finished);
                    else if (phase == "vendor-device-error") Contains("vendor header error survives reflection", "Source=UsbMonitorL HResult=0x80131620 Message=Device Error", message);
                    else if (phase == "native-121") Contains("actual native timeout can return after 900ms", "NativeErrorCode=121", message);
                    else
                    {
                        Contains("a stuck actual write still times out", "DIFF TIMEOUT after ", message);
                        Contains("timeout points to the blocked serial phase", "phase=" + phase + " ", message);
                        Equal("allow the 2000ms driver deadline first", true, blockedWrite.ElapsedMilliseconds >= 2000);
                    }
                    Console.WriteLine("serial injection: {0} elapsedMs={1} endpointFault={2}", phase, sendWatch.ElapsedMilliseconds, session.EndpointUnresponsive);
                }
                finally
                {
                    release.Set();
                    if (worker != null) Equal("abandoned test writer exits", true, worker.Join(3000));
                }
            }
        }
    }

    public sealed class FakeFullWriter
    {
        public string Failure, Calls = "";
        private int frames;
        public void Prime() { Visit("prime"); }
        public void Brightness(byte value) { Visit(value == 0 ? "brightness" : "restore" + value); }
        public void Full(byte[] data, int length, bool flag) { Visit("full" + (++frames)); }
        public void Close() { throw new Exception("terminal fault entered vendor Close"); }
        private void Visit(string step)
        {
            Calls += step + ",";
            if (step != Failure) return;
            if (step == "full1" || step == "full2")
            {
                var io = new Thread(RJCP.IO.Ports.Native.Windows.CommOverlappedIo.Fail) { Name = "SerialPortStream_TEST" };
                io.Start();
                if (!io.Join(2000)) throw new Exception("I/O thread did not exit");
                throw new System.IO.IOException("Device Error") { Source = step == "full2" ? "RJCP.SerialPortStream" : "VendorShim" };
            }
            throw new System.IO.IOException("Device Error",
                new System.ComponentModel.Win32Exception(step == "prime" ? 121 : 31, "driver-fault") { Source = "SyntheticDriver" }) { Source = "VendorShim" };
        }
    }

    private static void VerifyFullSenderDiagnostics()
    {
        Type sessionType = typeof(TurzxHelperSender.DiffSession);
        var flags = System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic;
        string[] failures = { "prime", "brightness", "full1", "full2", "" };
        string[] phases = { "full-prime", "full-brightness", "full-frame-1", "full-frame-2", "full-complete" };
        for (int index = 0; index < failures.Length; index++)
        {
            var session = (TurzxHelperSender.DiffSession)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(sessionType);
            var writer = new FakeFullWriter { Failure = failures[index] };
            var evidence = new SerialFailureEvidence(index == 2 ? "TEST" : "OTHER");
            sessionType.GetField("_serialFailureEvidence", flags).SetValue(session, evidence);
            foreach (string field in new[] { "_driver", "_serial" }) sessionType.GetField(field, flags).SetValue(session, writer);
            foreach (string pair in new[] { "_prime:Prime", "_setBrightness:Brightness", "_sendFull:Full", "_close:Close" })
            {
                string[] names = pair.Split(':');
                sessionType.GetField(names[0], flags).SetValue(session, typeof(FakeFullWriter).GetMethod(names[1]));
            }
            string message;
            bool ok = failures[index] == "";
            bool terminal = !ok && index != 1;
            Equal("injected full write verdict " + index, ok,
                session.SendFullWithTimeout(new byte[4], 2000, 2, 7, true, 40, out message));
            Equal("reflected 121, a dead I/O thread and RJCP Device Error mark terminal", terminal, session.EndpointUnresponsive);
            Equal("only ordinary joined failures keep the process-local reopen", index == 1, session.CanReopenAfterFailure);
            Contains("full write identifies actual step " + index, "phase=" + phases[index] + " ", message);
            if (ok)
                Equal("startup replaces stale frame before restoring brightness", "prime,brightness,full1,restore40,full2,", writer.Calls);
            else if (index < 2)
            {
                StartsWith("existing full error prefix remains recognizable", "FULL EXCEPTION - IOException: Device Error;", message);
                Contains("external exception source survives reflection", "Source=VendorShim", message);
                Contains("nested exception type is retained", "type=System.ComponentModel.Win32Exception", message);
                Contains("actual native error code is retained", "NativeErrorCode=" + (index == 0 ? 121 : 31), message);
                Contains("IOException HRESULT remains separately labelled", "HResult=0x" + new System.IO.IOException().HResult.ToString("X8"), message);
            }
            if (terminal) session.Dispose();
            evidence.Dispose();
        }
        var bounded = sessionType.GetMethod("RunBoundedSend", flags);
        for (int variant = 0; variant < 3; variant++)
        {
            Exception failure = new System.IO.IOException("ordinary-io");
            if (variant > 0)
                for (int depth = 0; depth < 12; depth++)
                    failure = new Exception(variant == 1 ? "layer" + depth : new string('x', 2000), failure) { Source = new string('s', variant == 1 ? 8 : 900) };
            Exception captured = failure;
            object[] args = { new Action(delegate() { throw captured; }), 2000, "DIFF", null, false };
            Equal("diagnostic errors preserve failed verdict", false,
                bounded.Invoke(System.Runtime.Serialization.FormatterServices.GetUninitializedObject(sessionType), args));
            string message = (string)args[3];
            if (variant == 0) Equal("ordinary IOException does not invent native code", false, message.Contains("NativeErrorCode="));
            else Contains("oversized exception information reports truncation", "[truncated", message);
            if (variant == 1) Contains("deep chain reports depth limit", "[truncated: exception depth]", message);
            int end = message.IndexOf("; boundedStartUtc=", StringComparison.Ordinal);
            Equal("exception context stays within its total limit", true, end > 0 && end <= "DIFF EXCEPTION - ".Length + 4096);
            Equal("exception output never adds a stack trace", false, message.Contains(" at TestStreamCadenceProgram"));
        }
    }

    private sealed class BlockedConsole : StringWriter
    {
        internal readonly ManualResetEventSlim Entered = new ManualResetEventSlim();
        internal readonly ManualResetEventSlim Release = new ManualResetEventSlim();
        public override void WriteLine(string line)
        {
            Entered.Set();
            Release.Wait(15000);
        }
    }

    private static void VerifyHeartbeatsWithBlockedConsole()
    {
        string folder = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "blocked-output-" + Guid.NewGuid());
        TextWriter stdout = Console.Out;
        var blocked = new BlockedConsole();
        var watch = Stopwatch.StartNew();
        try
        {
            Console.SetOut(blocked);
            Equal("offline stream exits successfully", 0, SideScreenStreamApp.Main(new[] {
                "--dry-run", "--sample", "--frames", "2", "--interval-ms", "10", "--preview-dir", folder }));
            Equal("the log worker reached the blocked writer", true, blocked.Entered.IsSet);
            Equal("heartbeats reach the last frame while stdout is blocked", true,
                File.ReadAllText(Path.Combine(folder, "stream-heartbeat.json")).Contains("\"frame\": 2"));
            Equal("the stream exits before stdout unblocks", true, watch.ElapsedMilliseconds < 10000);
        }
        finally
        {
            blocked.Release.Set();
            Console.SetOut(stdout);
            if (Directory.Exists(folder)) Directory.Delete(folder, true);
        }
        Console.WriteLine("PASS two dry-run heartbeats reached disk with stdout blocked");
    }

    private static void VerifyMetricsFetchTotalDeadline()
    {
        TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        int port = ((IPEndPoint)listener.LocalEndpoint).Port;
        Thread server = new Thread(delegate()
        {
            try
            {
                using (TcpClient client = listener.AcceptTcpClient())
                using (NetworkStream stream = client.GetStream())
                {
                    byte[] requestBuffer = new byte[4096];
                    stream.Read(requestBuffer, 0, requestBuffer.Length);
                    byte[] prefix = Encoding.ASCII.GetBytes(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 1000000\r\nConnection: close\r\n\r\n{");
                    stream.Write(prefix, 0, prefix.Length);
                    stream.Flush();
                    Thread.Sleep(2000);
                }
            }
            catch
            {
                // The client is expected to abort the deliberately stalled body.
            }
        });
        server.IsBackground = true;
        server.Start();

        Stopwatch watch = Stopwatch.StartNew();
        bool timedOut = false;
        try
        {
            SideScreenStreamApp.FetchSnapshotForTest(
                "http://127.0.0.1:" + port + "/snapshot",
                120);
        }
        catch (TimeoutException)
        {
            timedOut = true;
        }
        finally
        {
            watch.Stop();
            listener.Stop();
        }
        Equal("stalled metrics body reaches the total deadline", true, timedOut);
        if (watch.ElapsedMilliseconds >= 750)
        {
            throw new Exception("metrics fetch exceeded its total deadline: " + watch.ElapsedMilliseconds + "ms");
        }
    }

    private static void VerifyMetricsFetchDeadlineWithoutTimerCallback()
    {
        Stopwatch watch = Stopwatch.StartNew();
        bool timedOut = false;
        try
        {
            SideScreenStreamApp.RunHardDeadlineProbeForTest(2000, 120);
        }
        catch (TimeoutException)
        {
            timedOut = true;
        }
        finally
        {
            watch.Stop();
        }

        Equal("hard deadline does not depend on an async timer callback", true, timedOut);
        if (watch.ElapsedMilliseconds >= 750)
        {
            throw new Exception("independent hard deadline was not enforced: " + watch.ElapsedMilliseconds + "ms");
        }
    }

    private static void Equal(string name, object expected, object actual)
    {
        if (!object.Equals(expected, actual))
        {
            throw new Exception(name + ": expected " + expected + ", got " + actual);
        }
    }

    private static void EqualDouble(string name, double expected, double actual)
    {
        if (Math.Abs(expected - actual) > 0.0001)
        {
            throw new Exception(name + ": expected " + expected + ", got " + actual);
        }
    }

    private static void StartsWith(string name, string expectedPrefix, string actual)
    {
        if (actual == null || !actual.StartsWith(expectedPrefix, StringComparison.Ordinal))
        {
            throw new Exception(name + ": expected prefix " + expectedPrefix + ", got " + actual);
        }
    }

    private static void Contains(string name, string expectedText, string actual)
    {
        if (actual == null || actual.IndexOf(expectedText, StringComparison.Ordinal) < 0)
        {
            throw new Exception(name + ": expected text " + expectedText + ", got " + actual);
        }
    }
}

namespace RJCP.IO.Ports.Native.Windows
{
    internal static class CommOverlappedIo
    {
        internal static void Fail()
        {
            try { System.Runtime.InteropServices.Marshal.ThrowExceptionForHR(unchecked((int)0x80070079)); }
            catch (System.Runtime.InteropServices.COMException) { }
        }
    }
}
'@

try {
    Set-Content -LiteralPath $programPath -Value $program -Encoding UTF8

    $cscCommand = Get-Command csc -ErrorAction SilentlyContinue
    $cscPath = $null
    if ($null -ne $cscCommand) {
        $cscPath = $cscCommand.Source
    }
    if ([string]::IsNullOrWhiteSpace($cscPath)) {
        $frameworkCsc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
        if (Test-Path -LiteralPath $frameworkCsc) {
            $cscPath = $frameworkCsc
        }
    }
    if ([string]::IsNullOrWhiteSpace($cscPath)) {
        throw "csc.exe not found."
    }

    $sources = @(
        $programPath,
        (Join-Path $scriptDir "SnapshotModels.cs"),
        (Join-Path $scriptDir "TURZX.SideScreen.Renderer.cs"),
        (Join-Path $scriptDir "TURZX.SideScreen.TurzxHelperSender.cs"),
        (Join-Path $scriptDir "TURZX.SideScreen.Stream.cs")
    )

    & $cscPath /nologo /codepage:65001 /utf8output /target:exe /main:TestStreamCadenceProgram /out:$exePath /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Net.Http.dll /r:System.Runtime.Serialization.dll $sources
    if ($LASTEXITCODE -ne 0) {
        throw "csc failed with exit code $LASTEXITCODE"
    }

    & $exePath
    if ($LASTEXITCODE -ne 0) {
        throw "stream cadence test failed with exit code $LASTEXITCODE"
    }
}
finally {
    Remove-Item -LiteralPath $programPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $exePath -Force -ErrorAction SilentlyContinue
}

using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Runtime.Serialization.Json;
using System.Text;
using System.Threading;

namespace TURZX.SideScreen
{
    public static class SideScreenStreamApp
    {
        private const string DefaultMetricsUrl = "http://127.0.0.1:18765/snapshot";
        private const int DefaultHttpTimeoutMs = 750;
        private const int DefaultPreviewIntervalSeconds = 45;
        private const int DefaultSendTimeoutMilliseconds = 10000;
        private const int DefaultDifferentialSendTimeoutMilliseconds = 900;
        private const int DefaultMaxConsecutiveSendFailures = 1;
        private const int DefaultHybridFullResyncEveryFrames = 900;
        private const int DefaultHybridWarmupFullResyncEveryFrames = 60;
        private const int DefaultHybridWarmupFullResyncUntilFrame = 180;
        private const long DefaultMaxMetricsPayloadBytes = 4L * 1024L * 1024L;
        private static int previewWorkerActive;
        private static readonly HttpClient MetricsHttpClient = CreateMetricsHttpClient();
        private static readonly string StartedUtc = GetStartedUtc();

        private static string GetStartedUtc()
        {
            using (Process process = Process.GetCurrentProcess())
                return process.StartTime.ToUniversalTime().ToString("o");
        }

        public static int Main(string[] args)
        {
            StreamOptions options;
            try
            {
                options = StreamOptions.Parse(args);
                options.IntervalMs = ResolveRefreshIntervalMilliseconds(options.HybridRefresh, options.IntervalMs);
                if (options.ShowHelp)
                {
                    PrintUsage();
                    return 0;
                }
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine(ex.Message);
                PrintUsage();
                return 2;
            }

            using (FrameOutput output = new FrameOutput())
            using (SnapshotFeed snapshots = options.UseSample ? null : new SnapshotFeed(options))
            {
                return Run(options, output, snapshots);
            }
        }

        private static int Run(StreamOptions options, FrameOutput output, SnapshotFeed snapshots)
        {
            ApplyCriticalScheduling(output);
            int frame = 0;
            int sent = 0;
            int failed = 0;
            Stopwatch total = Stopwatch.StartNew();
            TurzxHelperSender.DiffSession diffSession = null;
            byte[] previousFrameData = null;
            long diffSequence = 0;
            long previousFrameStartTicks = -1;
            int consecutiveSendFailures = 0;
            int lastFullFrame = 0;
            long lastPreviewTicks = -1;

            output.Log("TURZX stream starting: frames=" + (options.FrameCount == 0 ? "infinite" : options.FrameCount.ToString()) +
                ", intervalMs=" + options.IntervalMs +
                ", previewIntervalSeconds=" + options.PreviewIntervalSeconds +
                ", dryRun=" + options.DryRun +
                ", diff=" + options.UseDiff +
                ", hybridRefresh=" + options.HybridRefresh +
                ", diffSendTimeoutMs=" + options.DiffSendTimeoutMs +
                ", fullResyncEveryFrames=" + options.FullResyncEveryFrames +
                ", port=" + options.Port);

            try
            {
                if (options.UseDiff && !options.DryRun)
                {
                    diffSession = new TurzxHelperSender.DiffSession(options.Root, options.Port, options.DevCode, output.Log);
                }

                while (options.FrameCount == 0 || frame < options.FrameCount)
                {
                    frame++;
                    long frameStartTicks = Stopwatch.GetTimestamp();
                    long periodMs = previousFrameStartTicks < 0
                        ? 0
                        : TicksToMilliseconds(frameStartTicks - previousFrameStartTicks, Stopwatch.Frequency);
                    previousFrameStartTicks = frameStartTicks;
                    Stopwatch frameWatch = Stopwatch.StartNew();
                    SnapshotReading reading = snapshots == null ? SampleReading(frame, options.IntervalMs) : snapshots.Current;
                    string snapshotStatus = reading.Status;
                    long fetchMs = reading.FetchMs;
                    long renderMs = 0;
                    long sendMs = 0;
                    bool sendAttempted = false;
                    Stopwatch sendWatch = null;
                    string frameStatus = "ok";
                    string frameError = null;
                    string frameTransport = "none";
                    Bitmap bitmap = null;
                    try
                    {
                        Stopwatch renderWatch = Stopwatch.StartNew();
                        bitmap = SideScreenRenderer.Render(reading.Snapshot, snapshotStatus);
                        renderWatch.Stop();
                        renderMs = renderWatch.ElapsedMilliseconds;
                        if (options.DryRun)
                        {
                            sent++;
                            consecutiveSendFailures = 0;
                        }
                        else if (options.UseDiff)
                        {
                            sendAttempted = true;
                            sendWatch = Stopwatch.StartNew();
                            DateTime sendStartedUtc = DateTime.UtcNow;
                            Stopwatch convertWatch = Stopwatch.StartNew();
                            byte[] currentFrameData = diffSession.Convert(bitmap);
                            convertWatch.Stop();
                            DateTime convertReturnedUtc = DateTime.UtcNow;
                            bool hasPreviousFrame = previousFrameData != null;
                            if (ShouldSendFullFrame(frame, hasPreviousFrame, options.FullResyncEveryFrames) ||
                                ShouldSendHybridWarmupFullFrame(frame, options.HybridRefresh, hasPreviousFrame))
                            {
                                frameTransport = "full_200";
                                if (ShouldReopenDiffSessionBeforeFull(options.HybridRefresh, hasPreviousFrame))
                                {
                                    diffSession.Dispose();
                                    diffSession = new TurzxHelperSender.DiffSession(options.Root, options.Port, options.DevCode, output.Log);
                                }
                                string fullMessage;
                                int baselineRepeats = ResolveFullBaselineRepeatCount(options.HybridRefresh, hasPreviousFrame);
                                bool primeBaseline = ShouldPrimeFullBaseline(options.HybridRefresh, hasPreviousFrame);
                                bool fullOk = diffSession.SendFullWithTimeout(
                                    currentFrameData,
                                    options.SendTimeoutMs,
                                    baselineRepeats,
                                    primeBaseline ? 100 : 0,
                                    primeBaseline,
                                    options.BaselineBrightness,
                                    out fullMessage);
                                if (!fullOk)
                                {
                                    throw new InvalidOperationException(fullMessage);
                                }
                                sendWatch.Stop();
                                sendMs = sendWatch.ElapsedMilliseconds;
                                sent++;
                                consecutiveSendFailures = 0;
                                if (ShouldResetDiffSequenceAfterFull(options.HybridRefresh, hasPreviousFrame))
                                {
                                    diffSequence = 0;
                                }
                                lastFullFrame = frame;
                                output.Log("frame " + frame + " FULL sent in " + sendMs + "ms: frameBytes=" + currentFrameData.Length + ", repeats=" + baselineRepeats);
                            }
                            else
                            {
                                frameTransport = "diff_204";
                                long sequence = diffSequence++;
                                int result;
                                string diffMessage;
                                DateTime boundedStartedUtc = DateTime.UtcNow;
                                Stopwatch boundedWatch = Stopwatch.StartNew();
                                bool diffOk = diffSession.SendDiffWithTimeout(
                                    previousFrameData,
                                    currentFrameData,
                                    sequence,
                                    false,
                                    false,
                                    options.DiffSendTimeoutMs,
                                    out result,
                                    out diffMessage);
                                boundedWatch.Stop();
                                DateTime boundedReturnedUtc = DateTime.UtcNow;
                                if (!diffOk)
                                {
                                    throw new InvalidOperationException(diffMessage);
                                }
                                sendWatch.Stop();
                                sendMs = sendWatch.ElapsedMilliseconds;
                                sent++;
                                consecutiveSendFailures = 0;
                                if (sendMs > options.DiffSendTimeoutMs)
                                {
                                    output.Log("frame " + frame + " DIFF sent in " + sendMs + "ms: seq=" + sequence + ", result=" + result +
                                        ", convertMs=" + convertWatch.ElapsedMilliseconds +
                                        ", boundedCallMs=" + boundedWatch.ElapsedMilliseconds +
                                        ", sendStartUtc=" + sendStartedUtc.ToString("o") +
                                        ", convertReturnUtc=" + convertReturnedUtc.ToString("o") +
                                        ", boundedCallStartUtc=" + boundedStartedUtc.ToString("o") +
                                        ", boundedCallReturnUtc=" + boundedReturnedUtc.ToString("o") +
                                        ", diagnostic={" + diffMessage + "}" +
                                        ", conversionDiagnostic={" + diffSession.DescribeLastConversionProgress() + "}");
                                }
                            }

                            previousFrameData = currentFrameData;
                        }
                        else
                        {
                            frameTransport = "full_200";
                            sendAttempted = true;
                            string message;
                            sendWatch = Stopwatch.StartNew();
                            bool ok = TurzxHelperSender.SendBitmap(options.Root, options.Port, bitmap, options.DevCode, options.SendTimeoutMs, out message);
                            sendWatch.Stop();
                            sendMs = sendWatch.ElapsedMilliseconds;
                            if (!ok)
                            {
                                failed++;
                                consecutiveSendFailures++;
                                frameStatus = "send_failed";
                                frameError = message;
                                output.Log("frame " + frame + " send failed after " + sendMs + "ms: " + message);
                                if (ShouldAbortAfterConsecutiveSendFailures(consecutiveSendFailures, options.MaxConsecutiveSendFailures))
                                {
                                    frameWatch.Stop();
                                    QueueHeartbeat(output, options, frame, sent, failed, consecutiveSendFailures, lastFullFrame, periodMs, fetchMs, renderMs, sendAttempted, sendMs, frameWatch.ElapsedMilliseconds, 0, snapshotStatus, "fatal", message, frameTransport);
                                    output.Error("stream fatal: consecutive send failures reached " + consecutiveSendFailures + "; exiting so watchdog can reopen " + options.Port);
                                    return 1;
                                }
                            }
                            else
                            {
                                sent++;
                                consecutiveSendFailures = 0;
                                lastFullFrame = frame;
                                output.Log("frame " + frame + " sent in " + sendMs + "ms: " + message);
                            }
                        }

                        long previewTicks = Stopwatch.GetTimestamp();
                        if (!string.IsNullOrWhiteSpace(options.PreviewDir) &&
                            ShouldWritePreview(lastPreviewTicks, previewTicks, Stopwatch.Frequency, options.PreviewIntervalSeconds))
                        {
                            // Diagnostic PNG encoding and disk I/O are never allowed on the
                            // primary COM send path. Overlapping previews are deliberately dropped.
                            string preview = Path.Combine(options.PreviewDir, "stream-last.png");
                            if (TryQueuePreview(bitmap, preview, output.Log))
                            {
                                bitmap = null; // The preview worker owns it now.
                                lastPreviewTicks = previewTicks;
                            }
                        }
                    }
                    catch (Exception ex)
                    {
                        if (sendWatch != null)
                        {
                            sendWatch.Stop();
                            sendMs = sendWatch.ElapsedMilliseconds;
                        }
                        failed++;
                        frameStatus = "exception";
                        frameError = DescribeException(ex);
                        output.Log("frame " + frame + " exception: " + frameError);
                        if (sendAttempted || IsLikelyDeviceSendFailure(ex))
                        {
                            consecutiveSendFailures++;
                            output.Log("frame " + frame + " consecutiveSendFailures=" + consecutiveSendFailures);
                            bool terminalSerialFault = options.HybridRefresh && sendAttempted &&
                                diffSession != null && diffSession.EndpointUnresponsive;
                            if (!terminalSerialFault && options.HybridRefresh && diffSession != null &&
                                diffSession.CanReopenAfterFailure && consecutiveSendFailures == 1)
                            {
                                QueueSerialFailureEvidence(output, options, diffSession, frameError);
                                diffSession.Dispose();
                                diffSession = new TurzxHelperSender.DiffSession(options.Root, options.Port, options.DevCode, output.Log);
                                previousFrameData = null;
                                diffSequence = 0;
                                output.Log("serial recovery: reopened " + options.Port + "; next frame restores full baseline");
                                continue;
                            }
                            if (terminalSerialFault || ShouldAbortAfterSendFailure(
                                options.HybridRefresh,
                                sendAttempted,
                                consecutiveSendFailures,
                                options.MaxConsecutiveSendFailures))
                            {
                                frameWatch.Stop();
                                QueueHeartbeat(output, options, frame, sent, failed, consecutiveSendFailures, lastFullFrame, periodMs, fetchMs, renderMs, sendAttempted, sendMs, frameWatch.ElapsedMilliseconds, 0, snapshotStatus, "fatal", frameError, frameTransport, terminalSerialFault);
                                QueueSerialFailureEvidence(output, options, diffSession, frameError);
                                output.Error("stream fatal: consecutive send failures reached " + consecutiveSendFailures + "; exiting so watchdog can reopen " + options.Port);
                                return 1;
                            }
                        }
                    }
                    finally
                    {
                        if (bitmap != null) bitmap.Dispose();
                    }

                    frameWatch.Stop();
                    int sleepMs = ComputeSleepMilliseconds(frameStartTicks, options.IntervalMs, Stopwatch.GetTimestamp(), Stopwatch.Frequency);
                    QueueHeartbeat(output, options, frame, sent, failed, consecutiveSendFailures, lastFullFrame, periodMs, fetchMs, renderMs, sendAttempted, sendMs, frameWatch.ElapsedMilliseconds, sleepMs, snapshotStatus, frameStatus, frameError, frameTransport);
                    output.Log("frame " + frame + " timing: periodMs=" + periodMs + ", fetchMs=" + fetchMs + ", renderMs=" + renderMs + ", sendMs=" + sendMs + ", elapsedMs=" + frameWatch.ElapsedMilliseconds + ", sleepMs=" + sleepMs + ", data=" + snapshotStatus + ", transport=" + frameTransport + ", utc=" + DateTime.UtcNow.ToString("o"));
                    if (sleepMs > 0 && (options.FrameCount == 0 || frame < options.FrameCount))
                    {
                        SleepUntil(frameStartTicks + MillisecondsToStopwatchTicks(options.IntervalMs, Stopwatch.Frequency));
                    }
                }
            }
            catch (Exception ex)
            {
                output.Error("stream fatal: " + DescribeException(ex));
                return 1;
            }
            finally
            {
                if (diffSession != null)
                {
                    diffSession.Dispose();
                }
            }

            if (options.FrameCount > 0)
            {
                SpinWait.SpinUntil(delegate { return Volatile.Read(ref previewWorkerActive) == 0; }, 750);
            }
            output.Log("TURZX stream stopped: renderedOrSent=" + sent + ", failed=" + failed + ", elapsedMs=" + total.ElapsedMilliseconds);
            return failed == 0 ? 0 : 1;
        }

        private static void QueueSerialFailureEvidence(FrameOutput output, StreamOptions options, TurzxHelperSender.DiffSession session, string failure)
        {
            if (session == null || string.IsNullOrWhiteSpace(options.PreviewDir)) return;
            output.Evidence(delegate
            {
                try { session.WriteSerialFailureEvidence(Path.Combine(options.PreviewDir, "serial-native-failure.json"), failure); }
                catch (Exception error) { output.Error("serial evidence write failed: " + error.Message); }
            });
        }

        internal static Snapshot SelectSnapshotAfterFetchFailureForTest(Snapshot lastSnapshot, Exception error, out string status)
        {
            return SelectSnapshotAfterFetchFailure(lastSnapshot, error, out status);
        }

        internal static void RunHardDeadlineProbeForTest(int operationDelayMs, int timeoutMs)
        {
            RunWithHardDeadline<object>(delegate(CancellationToken cancellationToken)
            {
                Thread.Sleep(operationDelayMs);
                return null;
            }, timeoutMs, "Test operation exceeded its hard deadline.");
        }

        internal static int ComputeSleepMillisecondsForTest(long frameStartTicks, int intervalMs, long nowTicks, long frequency)
        {
            return ComputeSleepMilliseconds(frameStartTicks, intervalMs, nowTicks, frequency);
        }

        internal static bool ShouldWritePreviewForTest(long lastPreviewTicks, long nowTicks, long frequency, int previewIntervalSeconds)
        {
            return ShouldWritePreview(lastPreviewTicks, nowTicks, frequency, previewIntervalSeconds);
        }

        internal static int DefaultPreviewIntervalSecondsForTest()
        {
            return DefaultPreviewIntervalSeconds;
        }

        internal static int DefaultHttpTimeoutMillisecondsForTest()
        {
            return DefaultHttpTimeoutMs;
        }

        internal static ProcessPriorityClass DesiredProcessPriorityForTest()
        {
            return ProcessPriorityClass.AboveNormal;
        }

        internal static ThreadPriority DesiredMainThreadPriorityForTest()
        {
            return ThreadPriority.AboveNormal;
        }

        internal static int DefaultSendTimeoutMillisecondsForTest()
        {
            return DefaultSendTimeoutMilliseconds;
        }

        internal static int DefaultDifferentialSendTimeoutMillisecondsForTest()
        {
            return DefaultDifferentialSendTimeoutMilliseconds;
        }

        internal static int DefaultMaxConsecutiveSendFailuresForTest()
        {
            return DefaultMaxConsecutiveSendFailures;
        }

        internal static int DefaultHybridFullResyncEveryFramesForTest()
        {
            return DefaultHybridFullResyncEveryFrames;
        }

        internal static int DefaultHybridWarmupFullResyncEveryFramesForTest()
        {
            return DefaultHybridWarmupFullResyncEveryFrames;
        }

        internal static int DefaultHybridWarmupFullResyncUntilFrameForTest()
        {
            return DefaultHybridWarmupFullResyncUntilFrame;
        }

        internal static bool IsSendTimeoutMillisecondsValidForTest(int timeoutMs)
        {
            return timeoutMs > 0;
        }

        internal static bool IsDifferentialSendTimeoutMillisecondsValidForTest(int timeoutMs)
        {
            return timeoutMs > 0;
        }

        internal static int ResolveRefreshIntervalMillisecondsForTest(bool hybridRefresh, int configuredIntervalMs)
        {
            return ResolveRefreshIntervalMilliseconds(hybridRefresh, configuredIntervalMs);
        }

        internal static string ResolveTransportModeForTest(bool hybridRefresh, bool useDiff)
        {
            return ResolveTransportMode(hybridRefresh, useDiff);
        }

        internal static bool TryReservePreviewWorkerForTest()
        {
            return TryReservePreviewWorker();
        }

        internal static void ReleasePreviewWorkerForTest()
        {
            ReleasePreviewWorker();
        }

        internal static bool TryQueuePreviewForTest(Bitmap bitmap, string path)
        {
            return TryQueuePreview(bitmap, path, Console.WriteLine);
        }

        internal static void WriteUtf8TextAtomicallyForTest(string path, string content)
        {
            WriteUtf8TextAtomically(path, content);
        }

        internal static bool WriteHeartbeatCopiesForTest(string previewDir, int frame, string content)
        {
            return WriteHeartbeatCopies(previewDir, frame, content);
        }

        internal static void ApplyStreamIntervalForTest(Snapshot snapshot, int intervalMs)
        {
            ApplyStreamInterval(snapshot, intervalMs);
        }

        internal static bool IsLikelyDeviceSendFailureForTest(Exception error)
        {
            return IsLikelyDeviceSendFailure(error);
        }

        internal static bool ShouldAbortAfterConsecutiveSendFailuresForTest(int consecutiveFailures, int maxConsecutiveFailures)
        {
            return ShouldAbortAfterConsecutiveSendFailures(consecutiveFailures, maxConsecutiveFailures);
        }

        internal static bool ShouldAbortAfterSendFailureForTest(
            bool hybridRefresh,
            bool sendAttempted,
            int consecutiveFailures,
            int maxConsecutiveFailures)
        {
            return ShouldAbortAfterSendFailure(
                hybridRefresh,
                sendAttempted,
                consecutiveFailures,
                maxConsecutiveFailures);
        }

        internal static bool ShouldSendFullFrameForTest(int frame, bool hasPreviousFrame, int fullResyncEveryFrames)
        {
            return ShouldSendFullFrame(frame, hasPreviousFrame, fullResyncEveryFrames);
        }

        internal static bool ShouldSendHybridWarmupFullFrameForTest(int frame, bool hybridRefresh, bool hasPreviousFrame)
        {
            return ShouldSendHybridWarmupFullFrame(frame, hybridRefresh, hasPreviousFrame);
        }

        internal static int ResolveFullBaselineRepeatCountForTest(bool hybridRefresh, bool hasPreviousFrame)
        {
            return ResolveFullBaselineRepeatCount(hybridRefresh, hasPreviousFrame);
        }

        internal static bool ShouldPrimeFullBaselineForTest(bool hybridRefresh, bool hasPreviousFrame)
        {
            return ShouldPrimeFullBaseline(hybridRefresh, hasPreviousFrame);
        }

        internal static bool ShouldReopenDiffSessionBeforeFullForTest(bool hybridRefresh, bool hasPreviousFrame)
        {
            return ShouldReopenDiffSessionBeforeFull(hybridRefresh, hasPreviousFrame);
        }

        internal static bool ShouldResetDiffSequenceAfterFullForTest(bool hybridRefresh, bool hasPreviousFrame)
        {
            return ShouldResetDiffSequenceAfterFull(hybridRefresh, hasPreviousFrame);
        }

        internal static bool IsDifferentialTransportAllowedForTest(bool useDiff, bool dryRun, bool allowUnverifiedDiff)
        {
            return IsDifferentialTransportAllowed(useDiff, dryRun, allowUnverifiedDiff);
        }

        internal static string DescribeExceptionForTest(Exception error)
        {
            return DescribeException(error);
        }

        private static void ApplyStreamInterval(Snapshot snapshot, int intervalMs)
        {
            if (snapshot == null)
            {
                return;
            }

            double seconds = Math.Max(0, intervalMs) / 1000.0;
            if (snapshot.Health == null)
            {
                snapshot.Health = new HealthSnapshot();
            }
            snapshot.Health.RefreshIntervalSeconds = seconds;

            TimeSnapshot time = snapshot.Time as TimeSnapshot;
            if (time != null)
            {
                time.UpdateIntervalSeconds = seconds;
            }
        }

        private static int ComputeSleepMilliseconds(long frameStartTicks, int intervalMs, long nowTicks, long frequency)
        {
            if (intervalMs <= 0 || frequency <= 0)
            {
                return 0;
            }

            long targetTicks = frameStartTicks + MillisecondsToStopwatchTicks(intervalMs, frequency);
            long remainingTicks = targetTicks - nowTicks;
            if (remainingTicks <= 0)
            {
                return 0;
            }

            double remainingMs = remainingTicks * 1000.0 / frequency;
            return (int)Math.Ceiling(remainingMs);
        }

        private static bool ShouldWritePreview(long lastPreviewTicks, long nowTicks, long frequency, int previewIntervalSeconds)
        {
            if (lastPreviewTicks < 0)
            {
                return true;
            }
            if (previewIntervalSeconds <= 0 || frequency <= 0)
            {
                return false;
            }

            long intervalTicks = (long)previewIntervalSeconds * frequency;
            return nowTicks - lastPreviewTicks >= intervalTicks;
        }

        private static void ApplyCriticalScheduling(FrameOutput output)
        {
            try
            {
                using (Process current = Process.GetCurrentProcess())
                {
                    if (current.PriorityClass == ProcessPriorityClass.Idle ||
                        current.PriorityClass == ProcessPriorityClass.BelowNormal ||
                        current.PriorityClass == ProcessPriorityClass.Normal)
                    {
                        current.PriorityClass = DesiredProcessPriorityForTest();
                    }
                }
            }
            catch (Exception priorityError)
            {
                output.Error("stream priority warning: " + DescribeException(priorityError));
            }

            try
            {
                if ((int)Thread.CurrentThread.Priority < (int)DesiredMainThreadPriorityForTest())
                {
                    Thread.CurrentThread.Priority = DesiredMainThreadPriorityForTest();
                }
            }
            catch (Exception priorityError)
            {
                output.Error("stream thread priority warning: " + DescribeException(priorityError));
            }
        }

        private static bool TryReservePreviewWorker()
        {
            return Interlocked.CompareExchange(ref previewWorkerActive, 1, 0) == 0;
        }

        private static void ReleasePreviewWorker()
        {
            Volatile.Write(ref previewWorkerActive, 0);
        }

        private static bool TryQueuePreview(Bitmap bitmap, string path, Action<string> log)
        {
            if (bitmap == null || !TryReservePreviewWorker())
            {
                return false;
            }

            try
            {
                Thread previewThread = new Thread(delegate()
                {
                    try
                    {
                        string directory = Path.GetDirectoryName(path);
                        if (!string.IsNullOrWhiteSpace(directory))
                        {
                            Directory.CreateDirectory(directory);
                        }
                        SavePreviewAtomically(bitmap, path);
                    }
                    catch (Exception previewError)
                    {
                        log("preview warning: " + DescribeException(previewError));
                    }
                    finally
                    {
                        bitmap.Dispose();
                        ReleasePreviewWorker();
                    }
                });
                previewThread.IsBackground = true;
                previewThread.Priority = ThreadPriority.Lowest;
                previewThread.Start();
                return true;
            }
            catch (Exception error)
            {
                ReleasePreviewWorker();
                log("preview setup warning: " + DescribeException(error));
                return false;
            }
        }

        private static void SleepUntil(long targetTicks)
        {
            while (true)
            {
                long nowTicks = Stopwatch.GetTimestamp();
                long remainingTicks = targetTicks - nowTicks;
                if (remainingTicks <= 0)
                {
                    return;
                }

                double remainingMs = remainingTicks * 1000.0 / Stopwatch.Frequency;
                if (remainingMs > 4)
                {
                    Thread.Sleep(Math.Max(1, (int)Math.Floor(remainingMs) - 2));
                }
                else
                {
                    Thread.SpinWait(100);
                }
            }
        }

        private static long MillisecondsToStopwatchTicks(int milliseconds, long frequency)
        {
            if (milliseconds <= 0 || frequency <= 0)
            {
                return 0;
            }
            return (long)Math.Ceiling(milliseconds * (double)frequency / 1000.0);
        }

        private static long TicksToMilliseconds(long ticks, long frequency)
        {
            if (ticks <= 0 || frequency <= 0)
            {
                return 0;
            }
            return (long)Math.Round(ticks * 1000.0 / frequency);
        }

        private static bool ShouldAbortAfterConsecutiveSendFailures(int consecutiveFailures, int maxConsecutiveFailures)
        {
            return maxConsecutiveFailures > 0 && consecutiveFailures >= maxConsecutiveFailures;
        }

        private static bool ShouldAbortAfterSendFailure(
            bool hybridRefresh,
            bool sendAttempted,
            int consecutiveFailures,
            int maxConsecutiveFailures)
        {
            // A bounded Hybrid send may leave an OS writer blocked after its
            // timeout. Never reuse that COM session on a later frame.
            return (hybridRefresh && sendAttempted) ||
                ShouldAbortAfterConsecutiveSendFailures(consecutiveFailures, maxConsecutiveFailures);
        }

        private static bool ShouldSendFullFrame(int frame, bool hasPreviousFrame, int fullResyncEveryFrames)
        {
            return !hasPreviousFrame || (fullResyncEveryFrames > 0 && frame > 1 && frame % fullResyncEveryFrames == 0);
        }

        private static bool ShouldSendHybridWarmupFullFrame(int frame, bool hybridRefresh, bool hasPreviousFrame)
        {
            // A restarted host stream can report healthy command-204 writes
            // while the physical panel never accepted the new session. Retry
            // a complete baseline during the first three minutes, then return
            // to uninterrupted 1 Hz deltas until the long-term boundary.
            return hybridRefresh &&
                hasPreviousFrame &&
                frame > 1 &&
                frame <= DefaultHybridWarmupFullResyncUntilFrame &&
                frame % DefaultHybridWarmupFullResyncEveryFrames == 0;
        }

        private static int ResolveFullBaselineRepeatCount(bool hybridRefresh, bool hasPreviousFrame)
        {
            // Keep the vendor-shaped duplicate baseline at process startup,
            // when panel memory may still hold an old frame. A periodic recovery
            // already reopens and primes the serial session, so one verified
            // command-200 frame is enough to re-establish the full baseline
            // without freezing the 1 Hz clock for a second full transfer.
            return hybridRefresh && !hasPreviousFrame ? 2 : 1;
        }

        private static bool ShouldPrimeFullBaseline(bool hybridRefresh, bool hasPreviousFrame)
        {
            return hybridRefresh;
        }

        private static bool ShouldReopenDiffSessionBeforeFull(bool hybridRefresh, bool hasPreviousFrame)
        {
            // A command-200 write on the existing command-204 session did not
            // recover the physical panel's silent freeze.  Rebuild ownership
            // before every periodic baseline so the device sees the complete
            // startup lifecycle again.
            return hasPreviousFrame;
        }

        private static bool ShouldResetDiffSequenceAfterFull(bool hybridRefresh, bool hasPreviousFrame)
        {
            // Startup and every periodic baseline now own a rebuilt serial
            // session, so the next command-204 sequence begins at zero.
            return !hasPreviousFrame || ShouldReopenDiffSessionBeforeFull(hybridRefresh, hasPreviousFrame);
        }

        private static int ResolveRefreshIntervalMilliseconds(bool hybridRefresh, int configuredIntervalMs)
        {
            return hybridRefresh ? 1000 : configuredIntervalMs;
        }

        private static string ResolveTransportMode(bool hybridRefresh, bool useDiff)
        {
            if (hybridRefresh)
            {
                return "hybrid_diff_204_full_200";
            }
            return useDiff ? "experimental_diff_204" : "verified_full_200";
        }

        private static bool IsDifferentialTransportAllowed(bool useDiff, bool dryRun, bool allowUnverifiedDiff)
        {
            return !useDiff || dryRun || allowUnverifiedDiff;
        }

        private static bool IsLikelyDeviceSendFailure(Exception error)
        {
            Exception current = error;
            while (current != null)
            {
                string text = (current.GetType().FullName ?? string.Empty) + " " + (current.Message ?? string.Empty);
                if (ContainsOrdinalIgnoreCase(text, "Device Error") ||
                    ContainsOrdinalIgnoreCase(text, "SendReg false") ||
                    ContainsOrdinalIgnoreCase(text, "serial") ||
                    ContainsOrdinalIgnoreCase(text, "COM7") ||
                    ContainsOrdinalIgnoreCase(text, "RJCP") ||
                    ContainsOrdinalIgnoreCase(text, "UnauthorizedAccessException") ||
                    ContainsOrdinalIgnoreCase(text, "IOException"))
                {
                    return true;
                }

                current = current.InnerException;
            }

            return false;
        }

        private static bool ContainsOrdinalIgnoreCase(string value, string search)
        {
            return value != null && value.IndexOf(search, StringComparison.OrdinalIgnoreCase) >= 0;
        }

        private static string DescribeException(Exception error)
        {
            if (error == null)
            {
                return "Unknown exception";
            }

            string result = error.GetType().Name + ": " + error.Message;
            Exception current = error.InnerException;
            while (current != null)
            {
                result += " | " + current.GetType().Name + ": " + current.Message;
                current = current.InnerException;
            }

            return result;
        }

        internal struct SendTimings
        {
            internal long FullMs, DiffMs, FullMaxMs, DiffMaxMs;
            internal string FullUtc, DiffUtc;

            internal void Record(string transport, bool attempted, string status, long ms, string utc)
            {
                if (!attempted || status != "ok") return;
                if (transport == "full_200")
                {
                    FullMs = ms;
                    FullMaxMs = Math.Max(FullMaxMs, ms);
                    FullUtc = utc;
                }
                else if (transport == "diff_204")
                {
                    DiffMs = ms;
                    DiffMaxMs = Math.Max(DiffMaxMs, ms);
                    DiffUtc = utc;
                }
            }

            internal void AppendTo(StringBuilder json)
            {
                if (FullUtc != null)
                {
                    AppendJsonProperty(json, "full_send_ms", FullMs, true);
                    AppendJsonProperty(json, "full_max_send_ms", FullMaxMs, true);
                    AppendJsonProperty(json, "full_send_utc", FullUtc, true);
                }
                if (DiffUtc != null)
                {
                    AppendJsonProperty(json, "diff_send_ms", DiffMs, true);
                    AppendJsonProperty(json, "diff_max_send_ms", DiffMaxMs, true);
                    AppendJsonProperty(json, "diff_send_utc", DiffUtc, true);
                }
            }
        }

        private static void QueueHeartbeat(
            FrameOutput output,
            StreamOptions options,
            int frame,
            int sent,
            int failed,
            int consecutiveSendFailures,
            int lastFullFrame,
            long periodMs,
            long fetchMs,
            long renderMs,
            bool sendAttempted,
            long sendMs,
            long elapsedMs,
            int sleepMs,
            string snapshotStatus,
            string frameStatus,
            string frameError,
            string frameTransport,
            bool terminalSerialFault = false)
        {
            if (options == null || string.IsNullOrWhiteSpace(options.PreviewDir))
            {
                return;
            }

            DateTime utc = DateTime.UtcNow;
            // Record before coalescing asynchronous writes. Capture this frame's values by copy.
            output.Timings.Record(frameTransport, sendAttempted, frameStatus, sendMs, utc.ToString("o"));
            SendTimings timings = output.Timings;
            output.Heartbeat(delegate
            {
                StringBuilder json = new StringBuilder();
                json.AppendLine("{");
                AppendJsonProperty(json, "utc", utc.ToString("o"), true);
                AppendJsonProperty(json, "started_utc", StartedUtc, true);
                AppendJsonProperty(json, "port", options.Port, true);
                AppendJsonProperty(json, "status", frameStatus, true);
                AppendJsonProperty(json, "snapshot_status", snapshotStatus, true);
                AppendJsonProperty(json, "error", frameError, true);
                if (terminalSerialFault) AppendJsonProperty(json, "serial_fault", "endpoint-unresponsive", true);
                AppendJsonProperty(json, "transport_mode", ResolveTransportMode(options.HybridRefresh, options.UseDiff), true);
                AppendJsonProperty(json, "frame_transport", frameTransport, true);
                AppendJsonProperty(json, "frame", frame, true);
                AppendJsonProperty(json, "sent", sent, true);
                AppendJsonProperty(json, "failed", failed, true);
                AppendJsonProperty(json, "consecutive_send_failures", consecutiveSendFailures, true);
                AppendJsonProperty(json, "last_full_frame", lastFullFrame, true);
                AppendJsonProperty(json, "full_resync_every_frames", options.FullResyncEveryFrames, true);
                AppendJsonProperty(json, "period_ms", periodMs, true);
                AppendJsonProperty(json, "fetch_ms", fetchMs, true);
                AppendJsonProperty(json, "render_ms", renderMs, true);
                AppendJsonProperty(json, "send_attempted", sendAttempted, true);
                AppendJsonProperty(json, "send_ms", sendMs, true);
                timings.AppendTo(json);
                AppendJsonProperty(json, "elapsed_ms", elapsedMs, true);
                AppendJsonProperty(json, "sleep_ms", sleepMs, false);
                json.AppendLine("}");
                WriteHeartbeatCopies(options.PreviewDir, frame, json.ToString());
            });
        }

        private static bool WriteHeartbeatCopies(string previewDir, int frame, string content)
        {
            if (string.IsNullOrWhiteSpace(previewDir))
            {
                return false;
            }

            string slotName = frame % 2 == 0 ? "stream-heartbeat-a.json" : "stream-heartbeat-b.json";
            bool wrote = TryWriteUtf8TextAtomically(Path.Combine(previewDir, slotName), content);
            if (TryWriteUtf8TextAtomically(Path.Combine(previewDir, "stream-heartbeat.json"), content))
            {
                wrote = true;
            }
            return wrote;
        }

        private static bool TryWriteUtf8TextAtomically(string path, string content)
        {
            try
            {
                WriteUtf8TextAtomically(path, content);
                return true;
            }
            catch
            {
                // Readers can lock one target without taking down the other heartbeat slot.
                return false;
            }
        }

        private static void WriteUtf8TextAtomically(string path, string content)
        {
            WriteFileAtomically(path, delegate(string tempPath)
            {
                File.WriteAllText(tempPath, content, new UTF8Encoding(false));
            });
        }

        private static void SavePreviewAtomically(Bitmap bitmap, string path)
        {
            WriteFileAtomically(path, delegate(string tempPath)
            {
                bitmap.Save(tempPath, ImageFormat.Png);
            });
        }

        private static void WriteFileAtomically(string path, Action<string> writeTemporaryFile)
        {
            string directory = Path.GetDirectoryName(path);
            if (string.IsNullOrWhiteSpace(directory))
            {
                directory = Directory.GetCurrentDirectory();
            }
            Directory.CreateDirectory(directory);

            string tempPath = Path.Combine(
                directory,
                "." + Path.GetFileName(path) + "." + Process.GetCurrentProcess().Id + "." + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                writeTemporaryFile(tempPath);
                if (File.Exists(path))
                {
                    File.Replace(tempPath, path, null);
                }
                else
                {
                    File.Move(tempPath, path);
                }
            }
            finally
            {
                if (File.Exists(tempPath))
                {
                    File.Delete(tempPath);
                }
            }
        }

        private static void AppendJsonProperty(StringBuilder json, string name, string value, bool comma)
        {
            json.Append("  \"");
            json.Append(JsonEscape(name));
            json.Append("\": ");
            if (value == null)
            {
                json.Append("null");
            }
            else
            {
                json.Append("\"");
                json.Append(JsonEscape(value));
                json.Append("\"");
            }

            if (comma)
            {
                json.Append(",");
            }

            json.AppendLine();
        }

        private static void AppendJsonProperty(StringBuilder json, string name, long value, bool comma)
        {
            json.Append("  \"");
            json.Append(JsonEscape(name));
            json.Append("\": ");
            json.Append(value);
            if (comma)
            {
                json.Append(",");
            }

            json.AppendLine();
        }

        private static void AppendJsonProperty(StringBuilder json, string name, bool value, bool comma)
        {
            json.Append("  \"");
            json.Append(JsonEscape(name));
            json.Append("\": ");
            json.Append(value ? "true" : "false");
            if (comma)
            {
                json.Append(",");
            }

            json.AppendLine();
        }

        private static string JsonEscape(string value)
        {
            if (value == null)
            {
                return string.Empty;
            }

            StringBuilder escaped = new StringBuilder(value.Length);
            foreach (char ch in value)
            {
                switch (ch)
                {
                    case '\\':
                        escaped.Append("\\\\");
                        break;
                    case '"':
                        escaped.Append("\\\"");
                        break;
                    case '\r':
                        escaped.Append("\\r");
                        break;
                    case '\n':
                        escaped.Append("\\n");
                        break;
                    case '\t':
                        escaped.Append("\\t");
                        break;
                    default:
                        if (ch < 32)
                        {
                            escaped.Append("\\u");
                            escaped.Append(((int)ch).ToString("x4"));
                        }
                        else
                        {
                            escaped.Append(ch);
                        }
                        break;
                }
            }

            return escaped.ToString();
        }

        private sealed class FrameOutput : IDisposable
        {
            internal SendTimings Timings;
            private readonly BlockingCollection<Action> logs = new BlockingCollection<Action>(128);
            private readonly TextWriter stdout = Console.Out;
            private readonly TextWriter stderr = Console.Error;
            private readonly AutoResetEvent wake = new AutoResetEvent(false);
            private readonly Thread statusThread;
            private readonly Thread logThread;
            private Action pendingHeartbeat;
            private Action pendingEvidence;
            private volatile bool finishing;

            internal FrameOutput()
            {
                statusThread = new Thread(PublishStatus) { IsBackground = true, Name = "TURZX status" };
                logThread = new Thread(PublishLogs) { IsBackground = true, Name = "TURZX logs" };
                statusThread.Start();
                logThread.Start();
            }

            internal void Heartbeat(Action write)
            {
                Interlocked.Exchange(ref pendingHeartbeat, write);
                wake.Set();
            }

            internal void Evidence(Action write)
            {
                Interlocked.Exchange(ref pendingEvidence, write);
                wake.Set();
            }

            internal void Log(string line) { TryLog(delegate { stdout.WriteLine(line); }); }
            internal void Error(string line) { TryLog(delegate { stderr.WriteLine(line); }); }

            private void TryLog(Action write)
            {
                try { logs.TryAdd(write); }
                catch (InvalidOperationException) { } // A late diagnostic can race shutdown.
            }

            private void PublishStatus()
            {
                // A blocked console pipe must never delay the watchdog's heartbeat.
                bool last;
                do
                {
                    wake.WaitOne();
                    last = finishing;
                    Action heartbeat = Interlocked.Exchange(ref pendingHeartbeat, null);
                    if (heartbeat != null) heartbeat();
                    Action evidence = Interlocked.Exchange(ref pendingEvidence, null);
                    if (evidence != null) evidence();
                } while (!last);
            }

            private void PublishLogs()
            {
                try { foreach (Action write in logs.GetConsumingEnumerable()) write(); }
                catch (IOException) { } // The launcher may have closed its output pipe.
            }

            public void Dispose()
            {
                finishing = true;
                wake.Set();
                // Finite runs and faults get a final publication attempt. Only exit can wait.
                if (statusThread.Join(1500)) wake.Dispose();
                logs.CompleteAdding();
                if (logThread.Join(500) && !statusThread.IsAlive) logs.Dispose();
            }
        }

        private sealed class SnapshotReading
        {
            internal readonly Snapshot Snapshot;
            internal readonly string Status;
            internal readonly long FetchMs;

            internal SnapshotReading(Snapshot snapshot, string status, long fetchMs)
            {
                Snapshot = snapshot;
                Status = status;
                FetchMs = fetchMs;
            }
        }

        private sealed class SnapshotFeed : IDisposable
        {
            private readonly ManualResetEvent stop = new ManualResetEvent(false);
            private readonly Thread worker;
            private SnapshotReading current;

            internal SnapshotFeed(StreamOptions options)
            {
                string unusedStatus;
                Snapshot empty = SelectSnapshotAfterFetchFailure(null, null, out unusedStatus);
                ApplyStreamInterval(empty, options.IntervalMs);
                current = new SnapshotReading(empty, "empty:Pending", 0);
                worker = new Thread(delegate() { Poll(options); }) { IsBackground = true, Name = "TURZX metrics" };
                worker.Start();
            }

            internal SnapshotReading Current { get { return Volatile.Read(ref current); } }

            private void Poll(StreamOptions options)
            {
                int pollIntervalMs = Math.Max(1000, options.IntervalMs);
                Snapshot lastSnapshot = null;
                do
                {
                    long started = Stopwatch.GetTimestamp();
                    string status = "fresh";
                    Snapshot snapshot;
                    try
                    {
                        snapshot = FetchSnapshotWithTotalDeadline(options.MetricsUrl, options.HttpTimeoutMs);
                        ApplyStreamInterval(snapshot, options.IntervalMs);
                        lastSnapshot = snapshot;
                    }
                    catch (Exception error)
                    {
                        snapshot = SelectSnapshotAfterFetchFailure(lastSnapshot, error, out status);
                        if (lastSnapshot == null) ApplyStreamInterval(snapshot, options.IntervalMs);
                    }
                    long now = Stopwatch.GetTimestamp();
                    Volatile.Write(ref current, new SnapshotReading(snapshot, status, TicksToMilliseconds(now - started, Stopwatch.Frequency)));
                    if (stop.WaitOne(ComputeSleepMilliseconds(started, pollIntervalMs, now, Stopwatch.Frequency))) return;
                } while (true);
            }

            public void Dispose()
            {
                stop.Set();
                if (worker.Join(100)) stop.Dispose();
            }
        }

        private static SnapshotReading SampleReading(int frame, int intervalMs)
        {
            Snapshot snapshot = SampleSnapshot(frame);
            ApplyStreamInterval(snapshot, intervalMs);
            return new SnapshotReading(snapshot, "sample", 0);
        }

        private static Snapshot SelectSnapshotAfterFetchFailure(Snapshot lastSnapshot, Exception error, out string status)
        {
            string errorName = error == null ? "Unknown" : error.GetType().Name;
            if (lastSnapshot != null)
            {
                status = "stale:" + errorName;
                return lastSnapshot;
            }

            status = "empty:" + errorName;
            return new Snapshot
            {
                SchemaVersion = 1,
                Sequence = 0,
                Alert = new AlertSnapshot { Level = "warn", Message = "数据暂不可用" },
                Health = new HealthSnapshot
                {
                    Status = "degraded",
                    Detail = "采集超时，等待下一次数据"
                }
            };
        }

        internal static Snapshot FetchSnapshotForTest(string metricsUrl, int timeoutMs)
        {
            return FetchSnapshotWithTotalDeadline(metricsUrl, timeoutMs);
        }

        private static HttpClient CreateMetricsHttpClient()
        {
            HttpClientHandler handler = new HttpClientHandler();
            handler.UseProxy = false;
            HttpClient client = new HttpClient(handler);
            client.Timeout = Timeout.InfiniteTimeSpan;
            client.MaxResponseContentBufferSize = DefaultMaxMetricsPayloadBytes;
            return client;
        }

        private static Snapshot FetchSnapshotWithTotalDeadline(string metricsUrl, int timeoutMs)
        {
            if (timeoutMs <= 0)
            {
                throw new ArgumentOutOfRangeException("timeoutMs", "Metrics timeout must be positive.");
            }

            return RunWithHardDeadline<Snapshot>(delegate(CancellationToken cancellationToken)
            {
                using (HttpRequestMessage request = new HttpRequestMessage(HttpMethod.Get, metricsUrl))
                {
                    try
                    {
                        using (HttpResponseMessage response = MetricsHttpClient.SendAsync(
                            request,
                            HttpCompletionOption.ResponseContentRead,
                            cancellationToken).GetAwaiter().GetResult())
                        {
                            response.EnsureSuccessStatusCode();
                            byte[] payload = response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult();
                            if (payload.LongLength > DefaultMaxMetricsPayloadBytes)
                            {
                                throw new InvalidDataException("Metrics response exceeded the payload limit.");
                            }

                            using (MemoryStream stream = new MemoryStream(payload, false))
                            {
                                DataContractJsonSerializer serializer = new DataContractJsonSerializer(typeof(Snapshot));
                                Snapshot snapshot = serializer.ReadObject(stream) as Snapshot;
                                if (snapshot == null)
                                {
                                    throw new InvalidDataException("Snapshot JSON did not deserialize.");
                                }

                                if (snapshot.SchemaVersion.HasValue && snapshot.SchemaVersion.Value != 1)
                                {
                                    throw new InvalidDataException("Unsupported schema_version: " + snapshot.SchemaVersion.Value);
                                }

                                return snapshot;
                            }
                        }
                    }
                    catch (OperationCanceledException ex)
                    {
                        throw new TimeoutException(
                            "Metrics snapshot exceeded the total deadline of " + timeoutMs + "ms.",
                            ex);
                    }
                }
            }, timeoutMs, "Metrics snapshot exceeded the independent hard deadline of " + timeoutMs + "ms.");
        }

        private static T RunWithHardDeadline<T>(Func<CancellationToken, T> operation, int timeoutMs, string timeoutMessage)
        {
            if (operation == null)
            {
                throw new ArgumentNullException("operation");
            }
            if (timeoutMs <= 0)
            {
                throw new ArgumentOutOfRangeException("timeoutMs");
            }

            DeadlineWork<T> work = new DeadlineWork<T>();
            Thread worker = new Thread(delegate()
            {
                try
                {
                    work.Result = operation(work.Cancellation.Token);
                }
                catch (Exception ex)
                {
                    work.Error = ex;
                }
                finally
                {
                    work.Completed.Set();
                }
            });
            worker.IsBackground = true;
            worker.Name = "TURZX metrics fetch";
            worker.Start();

            if (!work.Completed.Wait(timeoutMs))
            {
                // CancellationTokenSource.Cancel can execute transport callbacks inline. Run it
                // on a separate background thread so a wedged transport callback cannot
                // hold the poller past its wall-clock deadline.
                Thread cancellationWorker = new Thread(delegate()
                {
                    try
                    {
                        work.Cancellation.Cancel();
                    }
                    catch
                    {
                        // The poller has already fallen back to its cached snapshot.
                    }
                });
                cancellationWorker.IsBackground = true;
                cancellationWorker.Name = "TURZX metrics cancellation";
                cancellationWorker.Start();
                throw new TimeoutException(timeoutMessage);
            }

            Exception operationError = work.Error;
            T result = work.Result;
            work.Cancellation.Dispose();
            work.Completed.Dispose();
            if (operationError != null)
            {
                throw operationError;
            }
            return result;
        }

        private sealed class DeadlineWork<T>
        {
            internal readonly CancellationTokenSource Cancellation = new CancellationTokenSource();
            internal readonly ManualResetEventSlim Completed = new ManualResetEventSlim(false);
            internal T Result;
            internal Exception Error;
        }

        private static Snapshot SampleSnapshot(int frame)
        {
            double cpu = 24 + ((frame * 17) % 50);
            double gpu = 12 + ((frame * 13) % 44);
            return new Snapshot
            {
                SchemaVersion = 1,
                Sequence = frame,
                Time = new TimeSnapshot
                {
                    Date = DateTime.Now.ToString("yyyy-MM-dd"),
                    Weekday = ChineseWeekday(DateTime.Now),
                    Time = DateTime.Now.ToString("HH:mm:ss"),
                    UpdateIntervalSeconds = 1.0
                },
                Weather = new WeatherSnapshot
                {
                    City = "北京",
                    TemperatureCelsius = 31,
                    Condition = "晴",
                    Aqi = 38,
                    HumidityPercent = 41
                },
                Alert = new AlertSnapshot { Message = "系统正常", Level = "ok" },
                ForegroundApp = new ForegroundAppSnapshot { Name = "game.exe" },
                Cpu = new CpuSnapshot
                {
                    Model = "AMD Ryzen 9 9950X3D",
                    UsagePercent = cpu,
                    TemperatureCelsius = 63,
                    PowerWatts = 145,
                    ClockGhz = 5.56,
                    CoreVoltage = 1.27,
                    LoadHistoryPercent = new double[] { 18, 28, 31, 29, cpu, 51, 59, 47, 16, 12, 46, 76, 58 }
                },
                Gpu = new GpuSnapshot
                {
                    Model = "NVIDIA GeForce RTX 5090 D",
                    UsagePercent = gpu,
                    TemperatureCelsius = 54,
                    PowerWatts = 154,
                    CoreClockGhz = 2.84,
                    CoreVoltage = 1.00,
                    MemoryClockGhz = 16.4,
                    LoadHistoryPercent = new double[] { 10, 9, 16, 31, gpu, 4, 1, 20, 41, 36, 6, 0, 22 }
                },
                Fps = new FpsSnapshot { Current = 144, Average = 141, Low1Percent = 118, FrameTimeMs = 6.9, Status = "active", Source = "presentmon", SampleAgeSeconds = 0.2, Detail = "game.exe" },
                Memory = new MemorySnapshot { RamUsagePercent = 34, RamUsedGb = 22, RamTotalGb = 64, VramUsagePercent = 14, MotherboardTemperatureCelsius = 41, ModuleTemperaturesCelsius = new double[] { 44, 46 } },
                Network = new NetworkSnapshot { DownloadBytesPerSecond = 10240, UploadBytesPerSecond = 22528, PingMs = 18, JitterMs = 2, PacketLossPercent = 0, DpcPercent = 0.2 },
                Disks = new DiskSnapshot[]
                {
                    new DiskSnapshot { Drive = "C:", Label = "Win11", UsagePercent = 44, FreeText = "343 GB 可用" },
                    new DiskSnapshot { Drive = "D:", Label = "game", UsagePercent = 70, FreeText = "1.1 TB 可用" },
                    new DiskSnapshot { Drive = "E:", Label = "software", UsagePercent = 35, FreeText = "2 TB 可用" }
                },
                TopProcesses = new ProcessSnapshot[]
                {
                    new ProcessSnapshot { Name = "VeryLongGameName-Shipping.exe", CpuPercent = 18, GpuPercent = 62, MemoryGb = 3.1 },
                    new ProcessSnapshot { Name = "chrome.exe", CpuPercent = 6, GpuPercent = 3, MemoryGb = 3.1 },
                    new ProcessSnapshot { Name = "python.exe", Description = "metrics_agent", CpuPercent = 2, GpuPercent = 0, MemoryGb = 0.4 }
                },
                Health = new HealthSnapshot { Status = "诊断服务在线", Detail = "模块正常运转中", HardPageFaultsPerSecond = 0, RefreshIntervalSeconds = 1.0 },
                Trust = new TrustSnapshot
                {
                    Score = 96,
                    Level = "ok",
                    Summary = "可信度 96/100",
                    WorstComponent = "fps",
                    WorstLabel = "FPS",
                    MissingCount = 0,
                    FallbackCount = 0,
                    Items = new TrustItemSnapshot[]
                    {
                        new TrustItemSnapshot { Component = "cpu", Label = "CPU", Score = 100, Status = "ok", Source = "windows_api+lhm" },
                        new TrustItemSnapshot { Component = "gpu", Label = "GPU", Score = 96, Status = "ok", Source = "nvml+lhm" },
                        new TrustItemSnapshot { Component = "fps", Label = "FPS", Score = 92, Status = "ok", Source = "presentmon" }
                    }
                }
            };
        }

        private static string ChineseWeekday(DateTime value)
        {
            string[] names = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
            return names[(int)value.DayOfWeek];
        }

        private static void PrintUsage()
        {
            Console.WriteLine("TURZX.SideScreen.Stream.exe [--sample] [--dry-run] [--hybrid-refresh] [--diff --allow-unverified-diff] [--frames N] [--interval-ms 3000] [--send-timeout-ms 10000] [--diff-send-timeout-ms 900] [--baseline-brightness 255] [--preview-interval-seconds 45] [--full-resync-every-frames 900] [--max-consecutive-send-failures 1] [--metrics-url URL] [--root TURZX_ROOT] [--port COM7]");
            Console.WriteLine("frames=0 means infinite. --hybrid-refresh keeps a 1Hz command-204 cadence with command-200 baselines at startup, frames 60/120/180, and the configured long-term boundary. Launch scripts default to Hybrid; omit the flag only for the explicit 3-second full-frame compatibility fallback.");
        }

        private sealed class StreamOptions
        {
            public bool ShowHelp;
            public bool UseSample;
            public bool DryRun;
            public bool HybridRefresh;
            public bool UseDiff;
            public bool AllowUnverifiedDiff;
            public int FrameCount = 0;
            public int IntervalMs = 3000;
            public int HttpTimeoutMs = DefaultHttpTimeoutMs;
            public int SendTimeoutMs = DefaultSendTimeoutMilliseconds;
            public int DiffSendTimeoutMs = DefaultDifferentialSendTimeoutMilliseconds;
            public int MaxConsecutiveSendFailures = DefaultMaxConsecutiveSendFailures;
            public int FullResyncEveryFrames = DefaultHybridFullResyncEveryFrames;
            public int PreviewIntervalSeconds = DefaultPreviewIntervalSeconds;
            public byte BaselineBrightness = 255;
            public string MetricsUrl = DefaultMetricsUrl;
            public string Root = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", ".."));
            public string Port = "COM7";
            public string DevCode = TurzxHelperSender.DefaultDevCode;
            public string PreviewDir;

            public static StreamOptions Parse(string[] args)
            {
                StreamOptions options = new StreamOptions();
                for (int i = 0; i < args.Length; i++)
                {
                    string arg = args[i];
                    if (arg == "--help" || arg == "-h") options.ShowHelp = true;
                    else if (arg == "--sample") options.UseSample = true;
                    else if (arg == "--dry-run") options.DryRun = true;
                    else if (arg == "--hybrid-refresh") options.HybridRefresh = true;
                    else if (arg == "--diff") options.UseDiff = true;
                    else if (arg == "--allow-unverified-diff") options.AllowUnverifiedDiff = true;
                    else if (arg == "--frames") options.FrameCount = int.Parse(Next(args, ref i, arg));
                    else if (arg == "--interval-ms") options.IntervalMs = int.Parse(Next(args, ref i, arg));
                    else if (arg == "--timeout-ms") options.HttpTimeoutMs = int.Parse(Next(args, ref i, arg));
                    else if (arg == "--send-timeout-ms") options.SendTimeoutMs = int.Parse(Next(args, ref i, arg));
                    else if (arg == "--diff-send-timeout-ms") options.DiffSendTimeoutMs = int.Parse(Next(args, ref i, arg));
                    else if (arg == "--baseline-brightness") options.BaselineBrightness = byte.Parse(Next(args, ref i, arg));
                    else if (arg == "--max-consecutive-send-failures") options.MaxConsecutiveSendFailures = int.Parse(Next(args, ref i, arg));
                    else if (arg == "--full-resync-every-frames") options.FullResyncEveryFrames = int.Parse(Next(args, ref i, arg));
                    else if (arg == "--preview-interval-seconds") options.PreviewIntervalSeconds = int.Parse(Next(args, ref i, arg));
                    else if (arg == "--metrics-url") options.MetricsUrl = Next(args, ref i, arg);
                    else if (arg == "--root") options.Root = Next(args, ref i, arg);
                    else if (arg == "--port") options.Port = Next(args, ref i, arg);
                    else if (arg == "--dev-code") options.DevCode = Next(args, ref i, arg);
                    else if (arg == "--preview-dir") options.PreviewDir = Next(args, ref i, arg);
                    else throw new ArgumentException("Unknown argument: " + arg);
                }

                if (options.FrameCount < 0) throw new ArgumentOutOfRangeException("frames");
                if (options.IntervalMs < 0) throw new ArgumentOutOfRangeException("interval-ms");
                if (!IsSendTimeoutMillisecondsValidForTest(options.SendTimeoutMs)) throw new ArgumentOutOfRangeException("send-timeout-ms");
                if (!IsDifferentialSendTimeoutMillisecondsValidForTest(options.DiffSendTimeoutMs)) throw new ArgumentOutOfRangeException("diff-send-timeout-ms");
                if (options.MaxConsecutiveSendFailures <= 0) throw new ArgumentOutOfRangeException("max-consecutive-send-failures");
                if (options.FullResyncEveryFrames < 0) throw new ArgumentOutOfRangeException("full-resync-every-frames");
                if (options.PreviewIntervalSeconds < 0) throw new ArgumentOutOfRangeException("preview-interval-seconds");
                if (options.HybridRefresh)
                {
                    options.UseDiff = true;
                }
                if (!IsDifferentialTransportAllowed(options.UseDiff, options.DryRun, options.AllowUnverifiedDiff || options.HybridRefresh))
                {
                    throw new InvalidOperationException("Live differential command 204 is unverified; use the full-frame transport or explicitly pass --allow-unverified-diff for isolated experiments.");
                }
                return options;
            }

            private static string Next(string[] args, ref int index, string arg)
            {
                if (index + 1 >= args.Length) throw new ArgumentException(arg + " requires a value.");
                index++;
                return args[index];
            }
        }
    }
}

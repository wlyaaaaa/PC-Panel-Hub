using System;
using System.Diagnostics;
using System.Drawing;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;

namespace TURZX.SideScreen
{
    // Related exceptions from this serial session are evidence, not a root-cause claim.
    internal sealed class SerialFailureEvidence : IDisposable
    {
        private readonly string _threadName;
        private readonly string _sessionId = Guid.NewGuid().ToString("D");
        private readonly Entry[] _entries = new Entry[4];
        private int _next;
        private volatile bool _disposed;
        [ThreadStatic] private static bool _recording;
        [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();

        private sealed class Entry
        {
            internal readonly Thread Thread;
            internal readonly int ManagedTid, HResult;
            internal readonly uint NativeTid;
            internal readonly int? NativeError;
            internal readonly long ObservedAt = Stopwatch.GetTimestamp();
            internal readonly string Type, Message, Stack, ObservedUtc;
            internal readonly string NativeSite = "unknown";
            internal readonly int NativeIlOffset = -1;
            internal Entry(Exception exception)
            {
                Thread = System.Threading.Thread.CurrentThread;
                ManagedTid = Thread.ManagedThreadId;
                NativeTid = GetCurrentThreadId();
                HResult = exception.HResult;
                System.ComponentModel.Win32Exception win32 = exception as System.ComponentModel.Win32Exception;
                NativeError = win32 != null ? (int?)win32.NativeErrorCode :
                    (HResult & unchecked((int)0xffff0000)) == unchecked((int)0x80070000) ? (int?)(HResult & 0xffff) : null;
                Type = exception.GetType().FullName;
                Message = Limit(exception.Message, 512);
                Stack = Limit(exception.StackTrace, 4096);
                StackFrame[] frames = new StackTrace(exception, false).GetFrames();
                foreach (StackFrame frame in frames ?? new StackFrame[0])
                {
                    MethodBase method = frame.GetMethod();
                    if (method == null || method.DeclaringType == null || !method.DeclaringType.FullName.StartsWith("RJCP.", StringComparison.Ordinal)) continue;
                    NativeSite = method.DeclaringType.FullName + "." + method.Name;
                    NativeIlOffset = frame.GetILOffset();
                    break;
                }
                ObservedUtc = DateTime.UtcNow.ToString("o");
            }
        }

        internal SerialFailureEvidence(string port)
        {
            _threadName = "SerialPortStream_" + port;
            AppDomain.CurrentDomain.FirstChanceException += OnException;
        }

        private void OnException(object sender, System.Runtime.ExceptionServices.FirstChanceExceptionEventArgs args)
        {
            if (_disposed || _recording || Thread.CurrentThread.Name != _threadName) return;
            _recording = true;
            try
            {
                Entry entry = new Entry(args.Exception);
                Interlocked.Exchange(ref _entries[(Interlocked.Increment(ref _next) - 1) & 3], entry);
            }
            catch { }
            finally { _recording = false; }
        }

        internal bool HasFailedIoSince(long startedAt)
        {
            for (int i = 0; i < _entries.Length; i++)
            {
                Entry entry = Interlocked.CompareExchange(ref _entries[i], null, null);
                if (entry != null && entry.ObservedAt >= startedAt &&
                    entry.NativeSite.StartsWith("RJCP.IO.Ports.Native.Windows.CommOverlappedIo.", StringComparison.Ordinal) &&
                    (entry.NativeError == 121 || !entry.Thread.IsAlive)) return true;
            }
            return false;
        }

        internal bool WriteStopped(string path, string failure)
        {
            if (failure == null || failure.IndexOf("Device Error", StringComparison.OrdinalIgnoreCase) < 0) return false;
            var exceptions = new System.Collections.Generic.List<string>();
            for (int i = 0; i < _entries.Length; i++)
            {
                Entry entry = Interlocked.CompareExchange(ref _entries[i], null, null);
                if (entry == null) continue;
                bool threadExited = !entry.Thread.IsAlive;
                exceptions.Add("{\"type\":" + Quote(entry.Type) + ",\"hresult\":" + entry.HResult +
                    ",\"message\":" + Quote(entry.Message) + ",\"stack\":" + Quote(entry.Stack) +
                    ",\"native_site\":" + Quote(entry.NativeSite) + ",\"native_il_offset\":" + entry.NativeIlOffset +
                    ",\"native_error\":" + (entry.NativeError.HasValue ? entry.NativeError.Value.ToString(System.Globalization.CultureInfo.InvariantCulture) : "null") +
                    ",\"managed_tid\":" + entry.ManagedTid + ",\"native_tid\":" + entry.NativeTid +
                    ",\"observed_utc\":" + Quote(entry.ObservedUtc) + ",\"thread_exited\":" + (threadExited ? "true}" : "false}"));
            }
            if (exceptions.Count == 0) return false;
            string json = "{\"schema\":\"pcpanel.serial-native-failure.v1\",\"session_id\":" + Quote(_sessionId) +
                ",\"failure\":" + Quote(failure) + ",\"exceptions\":[" + string.Join(",", exceptions) +
                "],\"recorded_utc\":" + Quote(DateTime.UtcNow.ToString("o")) + ",\"process_id\":" + Process.GetCurrentProcess().Id + "}";
            string destination = System.IO.Path.GetFullPath(path);
            System.IO.Directory.CreateDirectory(System.IO.Path.GetDirectoryName(destination));
            string temporary = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                System.IO.File.WriteAllText(temporary, json, new System.Text.UTF8Encoding(false));
                if (System.IO.File.Exists(destination)) System.IO.File.Replace(temporary, destination, null);
                else System.IO.File.Move(temporary, destination);
            }
            finally { if (System.IO.File.Exists(temporary)) System.IO.File.Delete(temporary); }
            return true;
        }

        private static string Limit(string value, int length)
        {
            return value == null ? "" : value.Length <= length ? value : value.Substring(0, length);
        }

        private static string Quote(string value)
        {
            var json = new System.Text.StringBuilder("\"");
            foreach (char ch in value ?? "")
            {
                if (ch == '\\' || ch == '"') json.Append('\\').Append(ch);
                else if (ch < 32) json.Append("\\u").Append(((int)ch).ToString("x4"));
                else json.Append(ch);
            }
            return json.Append('"').ToString();
        }

        public void Dispose()
        {
            _disposed = true;
            AppDomain.CurrentDomain.FirstChanceException -= OnException;
        }
    }

    public static class TurzxHelperSender
    {
        public const int Width = 480;
        public const int Height = 1920;
        public const string DefaultDevCode = "VID_0525&PID_A4A7";

        internal static ThreadPriority DesiredSenderThreadPriorityForTest()
        {
            return ThreadPriority.Highest;
        }

        internal static byte[] BuildDifferentialPayload(byte[] previous, byte[] current, out int length)
        {
            if (previous == null) throw new ArgumentNullException("previous");
            if (current == null) throw new ArgumentNullException("current");
            if (previous.Length != current.Length || (current.Length & 3) != 0)
                throw new ArgumentException("Frames must have equal, four-byte-aligned lengths.");

            length = 0;
            byte[] payload = new byte[checked(current.Length + 9)];
            int offset = 0, written = 0;
            while (offset < current.Length)
            {
                if (PixelsEqual(previous, current, offset))
                {
                    offset += 4;
                    continue;
                }

                int start = offset;
                do { offset += 4; }
                while (offset < current.Length && !PixelsEqual(previous, current, offset));
                int count = (offset - start) / 4;
                // The vendor checks the limit only when an equal pixel ends a run.
                // At EOF it writes the low 16 count bits, even above that limit.
                bool atEnd = offset == current.Length;
                if (!atEnd && count > 65000) return null;
                bool single = count == 1 && !atEnd;
                int required = checked(written + (single ? 3 : 5) + count * 4);
                if (required > payload.Length)
                    Array.Resize(ref payload, (int)Math.Min(int.MaxValue,
                        Math.Max((long)required, payload.Length * 2L)));

                int index = start / 4;
                payload[written++] = (byte)((index >> 16) | (single ? 0x80 : 0));
                payload[written++] = (byte)(index >> 8);
                payload[written++] = (byte)index;
                if (!single)
                {
                    payload[written++] = (byte)(count >> 8);
                    payload[written++] = (byte)count;
                }
                Buffer.BlockCopy(current, start, payload, written, count * 4);
                written += count * 4;
            }
            length = written;
            return payload;
        }

        private static bool PixelsEqual(byte[] previous, byte[] current, int offset)
        {
            return previous[offset] == current[offset] && previous[offset + 1] == current[offset + 1] &&
                previous[offset + 2] == current[offset + 2] && previous[offset + 3] == current[offset + 3];
        }

        public static byte[] ConvertBitmapToFrameData(string root, Bitmap bitmap)
        {
            if (string.IsNullOrWhiteSpace(root))
            {
                throw new ArgumentException("Root is required.", "root");
            }
            ValidateBitmap(bitmap);
            return ConvertBitmap(bitmap, ResolveBitmapConverter(LoadTurzxAssembly(root)), null);
        }

        private static void ValidateBitmap(Bitmap bitmap)
        {
            if (bitmap == null)
            {
                throw new ArgumentNullException("bitmap");
            }

            if (bitmap.Width != Width || bitmap.Height != Height)
            {
                throw new InvalidOperationException("Bitmap must be 480x1920; got " + bitmap.Width + "x" + bitmap.Height);
            }
        }

        private static MethodInfo ResolveBitmapConverter(Assembly assembly)
        {
            return assembly.GetType("\u8DB5", true).GetMethods(BindingFlags.Public | BindingFlags.Static)
                .First(m =>
                {
                    ParameterInfo[] p = m.GetParameters();
                    return m.Name == "\u86F3" &&
                        p.Length == 3 &&
                        p[0].ParameterType == typeof(Bitmap) &&
                        p[1].ParameterType == typeof(int) &&
                        p[2].ParameterType == typeof(int);
                });
        }

        private static byte[] ConvertBitmap(Bitmap bitmap, MethodInfo convert, Action<string> stage)
        {
            if (stage != null) stage("vendor-convert");
            byte[] frameData = (byte[])convert.Invoke(null, new object[] { bitmap, 4, Width });
            if (stage != null) stage("complete");
            return frameData;
        }

        public static bool SendPng(string root, string comPort, string pngPath, string devCode, int timeoutMs, out string message)
        {
            if (string.IsNullOrWhiteSpace(pngPath))
            {
                throw new ArgumentException("PNG path is required.", "pngPath");
            }

            using (Bitmap bitmap = new Bitmap(pngPath))
            {
                return SendBitmap(root, comPort, bitmap, devCode, timeoutMs, out message);
            }
        }

        public static bool SendBitmap(string root, string comPort, Bitmap bitmap, string devCode, int timeoutMs, out string message)
        {
            if (string.IsNullOrWhiteSpace(root))
            {
                throw new ArgumentException("Root is required.", "root");
            }

            if (string.IsNullOrWhiteSpace(comPort))
            {
                throw new ArgumentException("COM port is required.", "comPort");
            }

            if (bitmap == null)
            {
                throw new ArgumentNullException("bitmap");
            }

            if (bitmap.Width != Width || bitmap.Height != Height)
            {
                throw new InvalidOperationException("Bitmap must be 480x1920; got " + bitmap.Width + "x" + bitmap.Height);
            }

            if (timeoutMs <= 0)
            {
                throw new ArgumentOutOfRangeException("timeoutMs");
            }

            if (string.IsNullOrWhiteSpace(devCode))
            {
                devCode = DefaultDevCode;
            }

            bool ok = false;
            string localMessage = "not started";
            Bitmap senderBitmap = (Bitmap)bitmap.Clone();
            Thread thread;
            try
            {
                thread = new Thread(delegate()
                {
                    try
                    {
                        Assembly asm = LoadTurzxAssembly(root);
                        byte[] frameData = ConvertBitmapToFrameData(root, senderBitmap);

                        Type driverType = asm.GetType("\u99DF", true);
                        object driver = Activator.CreateInstance(driverType, new object[] { devCode });
                        FieldInfo serialField = driverType.GetField("\u97D8", BindingFlags.Instance | BindingFlags.Public);
                        if (serialField == null)
                        {
                            throw new MissingFieldException(driverType.FullName, "\u97D8");
                        }

                        object serial = serialField.GetValue(driver);
                        MethodInfo open = serial.GetType().GetMethod("\u8A54", BindingFlags.Instance | BindingFlags.Public, null, new[] { typeof(string) }, null);
                        if (open == null)
                        {
                            throw new MissingMethodException(serial.GetType().FullName, "\u8A54(string)");
                        }

                        bool opened = (bool)open.Invoke(serial, new object[] { comPort });
                        if (!opened)
                        {
                            localMessage = "FAILED - TURZX serial helper could not open " + comPort;
                            return;
                        }

                        try
                        {
                            MethodInfo send = driverType.GetMethod("\u8A54", BindingFlags.Instance | BindingFlags.Public, null, new[] { typeof(byte[]), typeof(int), typeof(bool) }, null);
                            if (send == null)
                            {
                                throw new MissingMethodException(driverType.FullName, "\u8A54(byte[],int,bool)");
                            }

                            send.Invoke(driver, new object[] { frameData, frameData.Length, false });
                        }
                        finally
                        {
                            MethodInfo close = serial.GetType().GetMethod("\u8FBC", BindingFlags.Instance | BindingFlags.Public, null, Type.EmptyTypes, null);
                            if (close != null)
                            {
                                close.Invoke(serial, null);
                            }
                        }

                        ok = true;
                        localMessage = "OK frameBytes=" + frameData.Length;
                    }
                    catch (TargetInvocationException ex)
                    {
                        localMessage = "EXCEPTION - " + (ex.InnerException == null ? ex.Message : ex.InnerException.Message);
                    }
                    catch (Exception ex)
                    {
                        localMessage = "EXCEPTION - " + ex.GetType().Name + ": " + ex.Message;
                    }
                    finally
                    {
                        senderBitmap.Dispose();
                    }
                });

                thread.IsBackground = true;
                try
                {
                    thread.Priority = DesiredSenderThreadPriorityForTest();
                }
                catch
                {
                    // The bounded send timeout still protects the stream if the OS
                    // refuses a priority change.
                }
                thread.Start();
            }
            catch
            {
                senderBitmap.Dispose();
                throw;
            }
            if (!thread.Join(timeoutMs))
            {
                message = "TIMEOUT after " + timeoutMs + " ms";
                return false;
            }

            message = localMessage;
            return ok;
        }

        public sealed class DiffSession : IDisposable
        {
            private const int NativeWriteTimeoutMs = 2000;
            private const int NativeWriteCompletionMs = NativeWriteTimeoutMs + 250;
            private readonly MethodInfo _convert;
            private readonly object _driver;
            private readonly object _serial;
            private readonly MethodInfo _sendFull;
            private readonly MethodInfo _sendDiff;
            private readonly MethodInfo _sendCommand;
            private readonly MethodInfo _sendBody;
            private readonly MethodInfo _prime;
            private readonly MethodInfo _setBrightness;
            private readonly MethodInfo _close;
            private bool _disposed;
            private volatile bool _abandoned;
            private volatile SendProgress _sendProgress;
            private volatile SendProgress _conversionProgress;
            private Action<string> _sendPhaseDiagnostic = null;
            private CalculationBoundary _diffCalculationBoundary;
            private readonly SerialFailureEvidence _serialFailureEvidence;
            private bool _completedSendFailed;
            private volatile DiffWrite _diffWrite;
            internal bool EndpointUnresponsive { get; private set; }
            internal bool CanReopenAfterFailure { get { return !_abandoned && _completedSendFailed; } }

            private sealed class DiffWrite
            {
                internal readonly long StartedAt = Stopwatch.GetTimestamp();
                internal volatile bool Completed;
            }

            [StructLayout(LayoutKind.Sequential)]
            private struct CommTimeouts
            {
                public uint ReadInterval, ReadMultiplier, ReadConstant, WriteMultiplier, WriteConstant;
            }
            [DllImport("kernel32.dll", SetLastError = true)]
            private static extern bool GetCommTimeouts(Microsoft.Win32.SafeHandles.SafeFileHandle handle, out CommTimeouts value);
            [DllImport("kernel32.dll", SetLastError = true)]
            private static extern bool SetCommTimeouts(Microsoft.Win32.SafeHandles.SafeFileHandle handle, ref CommTimeouts value);

            private void ConfigureNativeWriteTimeout(Action<string> log)
            {
                const BindingFlags fields = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
                object stream = _serial.GetType().GetFields(fields)
                    .Single(f => f.FieldType.FullName == "RJCP.IO.Ports.SerialPortStream").GetValue(_serial);
                object native = stream.GetType().GetField("m_NativeSerial", fields).GetValue(stream);
                var handle = (Microsoft.Win32.SafeHandles.SafeFileHandle)native.GetType()
                    .GetField("m_ComPortHandle", fields).GetValue(native);
                CommTimeouts before, after;
                if (!GetCommTimeouts(handle, out before)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                after = before;
                // RJCP 2.4's independent 500ms driver deadline kills its I/O
                // thread on error 121. Allow a brief USB stall without doing so.
                after.WriteConstant = NativeWriteTimeoutMs;
                after.WriteMultiplier = 0;
                if (!SetCommTimeouts(handle, ref after) || !GetCommTimeouts(handle, out after))
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                if (after.WriteConstant != NativeWriteTimeoutMs || after.WriteMultiplier != 0)
                    throw new InvalidOperationException("Native serial write timeout readback failed.");
                (log ?? Console.WriteLine)("serial native write timeout: " + before.WriteConstant + " -> " + after.WriteConstant + "ms; read timeouts preserved");
            }

            private sealed class CalculationBoundary
            {
                public long EnteredTicks;
                public long ReturnedTicks;
            }

            [DllImport("kernel32.dll", EntryPoint = "GetThreadTimes", SetLastError = true)]
            private static extern bool Win32GetThreadTimes(IntPtr thread, out long created, out long exited, out long kernel, out long user);
            [DllImport("kernel32.dll")]
            private static extern IntPtr GetCurrentThread();
            [DllImport("kernel32.dll")]
            private static extern uint GetCurrentThreadId();

            private static long CurrentThreadCpuTicks()
            {
                try
                {
                    long created, exited, kernel, user;
                    return Win32GetThreadTimes(GetCurrentThread(), out created, out exited, out kernel, out user) ? kernel + user : -1;
                }
                catch { return -1; }
            }

            private static string PhaseCpuMilliseconds(SendProgress progress)
            {
                if (progress.StartedThreadId != Thread.CurrentThread.ManagedThreadId || progress.StartedCpuTicks < 0)
                    return "unavailable";
                long ended = CurrentThreadCpuTicks();
                return ended < progress.StartedCpuTicks ? "unavailable" :
                    ((ended - progress.StartedCpuTicks) / 10000.0).ToString("F3", System.Globalization.CultureInfo.InvariantCulture);
            }

            private sealed class SendProgress
            {
                public readonly string Phase;
                public readonly long StartedAt;
                public readonly long StartedCpuTicks;
                public readonly int StartedThreadId;
                public readonly uint NativeThreadId;
                public readonly DateTime StartedUtc;
                public readonly string CompletedStages;

                public SendProgress(string phase, string completedStages)
                {
                    Phase = phase;
                    StartedAt = Stopwatch.GetTimestamp();
                    StartedUtc = DateTime.UtcNow;
                    StartedThreadId = Thread.CurrentThread.ManagedThreadId;
                    NativeThreadId = GetCurrentThreadId();
                    StartedCpuTicks = CurrentThreadCpuTicks();
                    CompletedStages = completedStages;
                }
            }

            private static long PhaseElapsedMilliseconds(SendProgress progress)
            {
                return (long)((Stopwatch.GetTimestamp() - progress.StartedAt) * 1000.0 / Stopwatch.Frequency);
            }

            private void SetSendPhase(string phase)
            {
                Action<string> diagnostic = _sendPhaseDiagnostic;
                if (diagnostic != null) diagnostic(phase);
                _sendProgress = AdvanceProgress(_sendProgress, phase);
            }

            private void SetConversionPhase(string phase)
            {
                _conversionProgress = AdvanceProgress(_conversionProgress, phase);
            }

            private static SendProgress AdvanceProgress(SendProgress previous, string phase)
            {
                DateTime completedUtc = DateTime.UtcNow;
                string completed = previous == null ? "" : previous.CompletedStages +
                    previous.Phase + "=" + PhaseElapsedMilliseconds(previous) + "ms(cpuMs=" + PhaseCpuMilliseconds(previous) +
                    ",startUtc=" + previous.StartedUtc.ToString("o") + ",endUtc=" + completedUtc.ToString("o") +
                    ",nativeTid=" + previous.NativeThreadId + "),";
                // Publish phase and its monotonic start together so the timeout
                // thread can report the blocked step without touching the COM object.
                return new SendProgress(phase, completed);
            }

            private string DescribeSendProgress()
            {
                CalculationBoundary calculation = Interlocked.CompareExchange(ref _diffCalculationBoundary, null, null);
                long returned = calculation == null ? 0 : Interlocked.Read(ref calculation.ReturnedTicks);
                long entered = calculation == null ? 0 : Interlocked.Read(ref calculation.EnteredTicks);
                long read = Stopwatch.GetTimestamp();
                return DescribeProgress(_sendProgress) +
                    " diffCalculationEntered=" + (entered != 0) +
                    " diffCalculationReturnObserved=" + (returned != 0) +
                    " diffCalculationEnteredTicks=" + entered +
                    " diffCalculationReturnedTicks=" + returned +
                    " diffCalculationReadTicks=" + read;
            }

            public string DescribeLastConversionProgress()
            {
                // A complete chain records return boundaries, not a pause cause.
                // Reading it neither advances conversion nor touches send state.
                return DescribeProgress(_conversionProgress);
            }

            private static string DescribeProgress(SendProgress progress)
            {
                DateTime readUtc = DateTime.UtcNow;
                return progress == null ? "phase=unknown snapshotReadUtc=" + readUtc.ToString("o") : "phase=" + progress.Phase +
                    " phaseElapsedMs=" + PhaseElapsedMilliseconds(progress) +
                    " phaseStartUtc=" + progress.StartedUtc.ToString("o") +
                    " snapshotReadUtc=" + readUtc.ToString("o") +
                    " nativeTid=" + progress.NativeThreadId +
                    " cpuWallEndpoints=non-atomic" +
                    " completedStages=[" + progress.CompletedStages.TrimEnd(',') + "]";
            }

            private sealed class WorkerIdentity
            {
                public readonly DateTime EnteredUtc = DateTime.UtcNow;
                public readonly uint NativeThreadId = GetCurrentThreadId();
            }

            public DiffSession(string root, string comPort, string devCode, Action<string> log = null)
            {
                if (string.IsNullOrWhiteSpace(root))
                {
                    throw new ArgumentException("Root is required.", "root");
                }

                if (string.IsNullOrWhiteSpace(comPort))
                {
                    throw new ArgumentException("COM port is required.", "comPort");
                }

                if (string.IsNullOrWhiteSpace(devCode))
                {
                    devCode = DefaultDevCode;
                }

                Assembly asm = LoadTurzxAssembly(root);
                _convert = ResolveBitmapConverter(asm);
                Type driverType = asm.GetType("\u99DF", true);
                _driver = Activator.CreateInstance(driverType, new object[] { devCode });

                FieldInfo serialField = driverType.GetField("\u97D8", BindingFlags.Instance | BindingFlags.Public);
                if (serialField == null)
                {
                    throw new MissingFieldException(driverType.FullName, "\u97D8");
                }

                _serial = serialField.GetValue(_driver);
                MethodInfo open = _serial.GetType().GetMethod("\u8A54", BindingFlags.Instance | BindingFlags.Public, null, new[] { typeof(string) }, null);
                if (open == null)
                {
                    throw new MissingMethodException(_serial.GetType().FullName, "\u8A54(string)");
                }

                _serialFailureEvidence = new SerialFailureEvidence(comPort);
                _close = _serial.GetType().GetMethod("\u8FBC", BindingFlags.Instance | BindingFlags.Public, null, Type.EmptyTypes, null);
                try
                {
                    bool opened = (bool)open.Invoke(_serial, new object[] { comPort });
                    if (!opened)
                    {
                        throw new InvalidOperationException("TURZX serial helper could not open " + comPort);
                    }

                    ConfigureNativeWriteTimeout(log);

                    _sendFull = driverType.GetMethod("\u8A54", BindingFlags.Instance | BindingFlags.Public, null, new[] { typeof(byte[]), typeof(int), typeof(bool) }, null);
                    if (_sendFull == null)
                    {
                        throw new MissingMethodException(driverType.FullName, "\u8A54(byte[],int,bool)");
                    }

                    _sendDiff = driverType.GetMethod("\u88FA", BindingFlags.Instance | BindingFlags.Public, null, new[] { typeof(byte[]), typeof(byte[]), typeof(long), typeof(bool) }, null);
                    if (_sendDiff == null)
                    {
                        throw new MissingMethodException(driverType.FullName, "\u88FA(byte[],byte[],long,bool)");
                    }

                    _sendCommand = _serial.GetType().GetMethod("\u8A54", BindingFlags.Instance | BindingFlags.Public, null, new[] { typeof(int), typeof(int), typeof(byte[]), typeof(byte) }, null);
                    if (_sendCommand == null)
                    {
                        throw new MissingMethodException(_serial.GetType().FullName, "\u8A54(int,int,byte[],byte)");
                    }

                    _sendBody = _serial.GetType().GetMethod("\u8A54", BindingFlags.Instance | BindingFlags.Public, null, new[] { typeof(byte[]), typeof(int) }, null);
                    if (_sendBody == null)
                    {
                        throw new MissingMethodException(_serial.GetType().FullName, "\u8A54(byte[],int)");
                    }

                    _prime = _serial.GetType().GetMethod("\u8E62", BindingFlags.Instance | BindingFlags.Public, null, Type.EmptyTypes, null);
                    _setBrightness = driverType.GetMethod("\u931D", BindingFlags.Instance | BindingFlags.Public, null, new[] { typeof(byte) }, null);

                    _close = _serial.GetType().GetMethod("\u8FBC", BindingFlags.Instance | BindingFlags.Public, null, Type.EmptyTypes, null);
                }
                catch
                {
                    _serialFailureEvidence.Dispose();
                    if (_close != null) _close.Invoke(_serial, null);
                    throw;
                }
            }

            public bool WriteSerialFailureEvidence(string path, string failure)
            {
                return _serialFailureEvidence != null && _serialFailureEvidence.WriteStopped(path, failure);
            }

            public byte[] Convert(Bitmap bitmap)
            {
                ThrowIfDisposed();
                _conversionProgress = null;
                SetConversionPhase("validation");
                ValidateBitmap(bitmap);
                return ConvertBitmap(bitmap, _convert, SetConversionPhase);
            }

            public void SendFull(byte[] frameData)
            {
                ThrowIfDisposed();
                if (frameData == null) throw new ArgumentNullException("frameData");
                _sendFull.Invoke(_driver, new object[] { frameData, frameData.Length, false });
            }

            public bool SendFullWithTimeout(
                byte[] frameData,
                int timeoutMs,
                int repeatCount,
                int repeatDelayMs,
                bool primeBaseline,
                byte brightness,
                out string message)
            {
                ThrowIfDisposed();
                if (frameData == null) throw new ArgumentNullException("frameData");
                if (timeoutMs <= 0) throw new ArgumentOutOfRangeException("timeoutMs");
                if (repeatCount <= 0) throw new ArgumentOutOfRangeException("repeatCount");
                if (repeatDelayMs < 0) throw new ArgumentOutOfRangeException("repeatDelayMs");

                return RunBoundedSend(delegate()
                {
                    if (primeBaseline)
                    {
                        SetSendPhase("full-baseline-check");
                        if (_prime == null)
                        {
                            throw new MissingMethodException(_serial.GetType().FullName, "\u8E62()");
                        }
                        if (_setBrightness == null)
                        {
                            throw new MissingMethodException(_driver.GetType().FullName, "\u931D(byte)");
                        }

                        // A reset can leave an old frame in panel RAM. Only the
                        // startup pair needs a dark first write, never periodic sync.
                        SetSendPhase("full-prime");
                        _prime.Invoke(_serial, null);
                        SetSendPhase("full-prime-settle");
                        Thread.Sleep(10);
                        SetSendPhase("full-brightness");
                        _setBrightness.Invoke(_driver, new object[] { repeatCount > 1 ? (byte)0 : brightness });
                        SetSendPhase("full-brightness-settle");
                        Thread.Sleep(100);
                    }

                    for (int repeat = 0; repeat < repeatCount; repeat++)
                    {
                        SetSendPhase("full-frame-" + (repeat + 1));
                        _sendFull.Invoke(_driver, new object[] { frameData, frameData.Length, false });
                        if (primeBaseline && repeat == 0 && repeatCount > 1)
                        {
                            SetSendPhase("full-brightness-restore");
                            _setBrightness.Invoke(_driver, new object[] { brightness });
                        }
                        if (repeat + 1 < repeatCount && repeatDelayMs > 0)
                        {
                            SetSendPhase("full-repeat-delay");
                            Thread.Sleep(repeatDelayMs);
                        }
                    }
                    if (primeBaseline)
                    {
                        SetSendPhase("full-baseline-settle");
                        Thread.Sleep(10);
                    }
                    SetSendPhase("full-complete");
                }, timeoutMs, "FULL", out message);
            }

            public int SendDiff(byte[] previousFrameData, byte[] currentFrameData, long sequence, bool swapOrder, bool flag)
            {
                ThrowIfDisposed();
                if (previousFrameData == null) throw new ArgumentNullException("previousFrameData");
                if (currentFrameData == null) throw new ArgumentNullException("currentFrameData");
                _sendProgress = new SendProgress("diff-dispatch", "");

                if (!flag)
                {
                    return SendDiffCommand204(previousFrameData, currentFrameData, sequence, swapOrder);
                }

                object[] args = swapOrder
                    ? new object[] { currentFrameData, previousFrameData, sequence, flag }
                    : new object[] { previousFrameData, currentFrameData, sequence, flag };
                SetSendPhase("vendor-diff");
                object result = _sendDiff.Invoke(_driver, args);
                return result == null ? 0 : System.Convert.ToInt32(result);
            }

            public bool SendDiffWithTimeout(
                byte[] previousFrameData,
                byte[] currentFrameData,
                long sequence,
                bool swapOrder,
                bool flag,
                int timeoutMs,
                out int result,
                out string message)
            {
                ThrowIfDisposed();
                if (previousFrameData == null) throw new ArgumentNullException("previousFrameData");
                if (currentFrameData == null) throw new ArgumentNullException("currentFrameData");
                if (timeoutMs <= 0) throw new ArgumentOutOfRangeException("timeoutMs");

                int localResult = 0;
                // Calculation and scheduling pauses are not serial I/O. Do not
                // abandon a healthy port before any bytes have been submitted.
                byte[] payload = null;
                int bodyLength = 0;
                if (!flag)
                {
                    _diffCalculationBoundary = new CalculationBoundary();
                    payload = PrepareDifferentialPayload(previousFrameData, currentFrameData, swapOrder, out bodyLength);
                }
                bool ok = RunBoundedSend(delegate()
                {
                    localResult = !flag ? SendDiffCommand204(payload, bodyLength, sequence) : SendDiff(
                        previousFrameData,
                        currentFrameData,
                        sequence,
                        swapOrder,
                        flag);
                }, timeoutMs, "DIFF", out message, !flag);
                result = localResult;
                return ok;
            }

            private bool RunBoundedSend(Action send, int timeoutMs, string operation, out string message, bool calculationPrepared = false)
            {
                Stopwatch boundedWatch = Stopwatch.StartNew();
                long startedAt = Stopwatch.GetTimestamp();
                DateTime boundedStartUtc = DateTime.UtcNow;
                DateTime threadStartUtc;
                DateTime threadStartedUtc;
                WorkerIdentity workerIdentity = null;
                // Until the worker publishes its own samples, its phase and
                // native identity are unknown; never substitute the caller's.
                _sendProgress = null;
                _diffWrite = null;
                if (!calculationPrepared) Interlocked.Exchange(ref _diffCalculationBoundary, new CalculationBoundary());
                _completedSendFailed = false;
                Exception workerError = null;
                Thread worker = null;
                try
                {
                    worker = new Thread(delegate()
                    {
                        Interlocked.Exchange(ref workerIdentity, new WorkerIdentity());
                        _sendProgress = new SendProgress("worker-start", "");
                        try
                        {
                            send();
                        }
                        catch (Exception ex)
                        {
                            workerError = ex;
                        }
                    });
                    worker.IsBackground = true;
                    try
                    {
                        worker.Priority = DesiredSenderThreadPriorityForTest();
                    }
                    catch
                    {
                        // The timeout remains authoritative if the OS refuses
                        // the requested managed thread priority.
                    }
                    threadStartUtc = DateTime.UtcNow;
                    worker.Start();
                    threadStartedUtc = DateTime.UtcNow;
                }
                catch
                {
                    throw;
                }

                DateTime joinStartUtc = DateTime.UtcNow;
                Stopwatch joinWatch = Stopwatch.StartNew();
                bool diff = operation == "DIFF";
                long effectiveTimeoutMs;
                bool writeTimedOut;
                bool joined = JoinSend(worker, diff, timeoutMs, joinWatch, out effectiveTimeoutMs, out writeTimedOut);
                // Preserve abandonment before diagnostics can throw: a writer
                // that timed out must never have its COM object closed/reused.
                if (!joined) _abandoned = true;
                EndpointUnresponsive = writeTimedOut ||
                    (joined && workerError != null && (IsEndpointError(workerError, diff) ||
                    (_serialFailureEvidence != null && _serialFailureEvidence.HasFailedIoSince(startedAt))));
                if (EndpointUnresponsive) _abandoned = true;
                joinWatch.Stop();
                DateTime joinReturnUtc = DateTime.UtcNow;
                WorkerIdentity started = Interlocked.CompareExchange(ref workerIdentity, null, null);
                string timing = "boundedStartUtc=" + boundedStartUtc.ToString("o") +
                    " threadStartUtc=" + threadStartUtc.ToString("o") +
                    " threadStartedUtc=" + threadStartedUtc.ToString("o") +
                    " workerEnteredUtc=" + (started == null ? "unknown" : started.EnteredUtc.ToString("o")) +
                    " workerNativeTid=" + (started == null ? "unknown" : started.NativeThreadId.ToString()) +
                    " joinStartUtc=" + joinStartUtc.ToString("o") +
                    " joinReturnUtc=" + joinReturnUtc.ToString("o") +
                    " joinMs=" + joinWatch.ElapsedMilliseconds + " joined=" + joined;
                string progress = DescribeSendProgress();
                timing += " boundedMs=" + boundedWatch.ElapsedMilliseconds +
                    " boundedSampleUtc=" + DateTime.UtcNow.ToString("o");
                if (!joined)
                {
                    // Never close or reuse a serial object while its writer may
                    // still be blocked. The caller exits this process; Windows
                    // then releases the abandoned COM handle atomically.
                    message = operation + " TIMEOUT after " + effectiveTimeoutMs + " ms; " + timing + "; " + progress;
                    return false;
                }

                if (workerError != null)
                {
                    _completedSendFailed = true;
                    message = operation + " EXCEPTION - " + DescribeWorkerError(workerError) +
                        "; " + timing + "; " + progress;
                    return false;
                }

                // A successful Join may return after the nominal budget due to
                // caller scheduling. Retain the same verdict and report its
                // actual boundaries rather than treating elapsed time as cause.
                message = operation + " OK; " + timing + "; " + progress;
                return true;
            }

            private bool JoinSend(Thread worker, bool diff, int timeoutMs, Stopwatch joinWatch,
                out long effectiveTimeoutMs, out bool writeTimedOut)
            {
                effectiveTimeoutMs = timeoutMs;
                writeTimedOut = false;
                int waitMs = timeoutMs;
                while (!worker.Join(waitMs))
                {
                    DiffWrite write = diff ? _diffWrite : null;
                    if (write == null) return worker.Join(0);

                    // The header and body each get the native deadline from entry,
                    // plus time for Windows and the vendor worker to return it.
                    long elapsed = (long)((Stopwatch.GetTimestamp() - write.StartedAt) * 1000.0 / Stopwatch.Frequency);
                    long remaining = NativeWriteCompletionMs - elapsed;
                    effectiveTimeoutMs = Math.Max(effectiveTimeoutMs, joinWatch.ElapsedMilliseconds + remaining);
                    waitMs = (int)Math.Max(0, remaining);
                    if (waitMs > 0) continue;
                    if (worker.Join(0)) return true;
                    if (write != _diffWrite) continue;
                    writeTimedOut = !write.Completed;
                    return false;
                }
                return true;
            }

            private static bool IsEndpointError(Exception error, bool diff)
            {
                for (; error != null; error = error.InnerException)
                {
                    var native = error as System.ComponentModel.Win32Exception;
                    if ((native != null && native.NativeErrorCode == 121) || error.HResult == unchecked((int)0x80070079)) return true;
                    if (error is System.IO.IOException && error.Message == "Device Error" &&
                        (error.Source == "RJCP.SerialPortStream" || error.Source == "UsbMonitorL")) return true;
                    if (diff && error is TimeoutException && error.Source == "RJCP.SerialPortStream") return true;
                }
                return false;
            }

            private static string ErrorField(string value, int limit)
            {
                if (value == null) return "null";
                bool truncated = value.Length > limit;
                return value.Substring(0, Math.Min(value.Length, limit)).Replace('\r', ' ').Replace('\n', ' ') +
                    (truncated ? "[truncated]" : "");
            }

            private static string DescribeWorkerError(Exception error)
            {
                Exception detail = error is TargetInvocationException && error.InnerException != null ? error.InnerException : error;
                var text = new System.Text.StringBuilder(detail.GetType().Name + ": " + ErrorField(detail.Message, 512) + "; exceptionChain=[");
                int depth = 0;
                for (; error != null && depth < 8; error = error.InnerException, depth++)
                {
                    if (depth > 0) text.Append(" -> ");
                    text.Append("type=").Append(ErrorField(error.GetType().FullName, 256))
                        .Append(" Source=").Append(ErrorField(error.Source, 256))
                        .Append(" HResult=0x").Append(error.HResult.ToString("X8", System.Globalization.CultureInfo.InvariantCulture))
                        .Append(" Message=").Append(ErrorField(error.Message, 512));
                    var native = error as System.ComponentModel.Win32Exception;
                    if (native != null) text.Append(" NativeErrorCode=").Append(native.NativeErrorCode);
                }
                if (error != null) text.Append(" -> [truncated: exception depth]");
                text.Append(']');
                const string marker = "[truncated: exception length]";
                return text.Length <= 4096 ? text.ToString() : text.ToString(0, 4096 - marker.Length) + marker;
            }

            private int SendDiffCommand204(byte[] previousFrameData, byte[] currentFrameData, long sequence, bool swapOrder)
            {
                int length;
                byte[] payload = PrepareDifferentialPayload(previousFrameData, currentFrameData, swapOrder, out length);
                return SendDiffCommand204(payload, length, sequence);
            }

            private byte[] PrepareDifferentialPayload(byte[] previousFrameData, byte[] currentFrameData, bool swapOrder, out int bodyLength)
            {
                byte[] from = swapOrder ? currentFrameData : previousFrameData;
                byte[] to = swapOrder ? previousFrameData : currentFrameData;
                CalculationBoundary calculation = Interlocked.CompareExchange(ref _diffCalculationBoundary, null, null);
                SetSendPhase("diff-calculate");
                if (calculation != null) Interlocked.Exchange(ref calculation.EnteredTicks, Stopwatch.GetTimestamp());
                byte[] payload = BuildDifferentialPayload(from, to, out bodyLength);
                if (calculation != null) Interlocked.Exchange(ref calculation.ReturnedTicks, Stopwatch.GetTimestamp());
                SetSendPhase("diff-payload-prepare");
                if (payload == null)
                {
                    throw new InvalidOperationException("TURZX diff helper returned null payload.");
                }

                if (bodyLength == 0)
                {
                    if (payload.Length < 8)
                    {
                        Array.Resize(ref payload, 8);
                    }

                    payload[0] = 128;
                    bodyLength = 6;
                }

                if (payload.Length < bodyLength + 2)
                {
                    Array.Resize(ref payload, bodyLength + 2);
                }

                payload[bodyLength] = 0xEF;
                payload[bodyLength + 1] = 0x69;
                bodyLength += 2;
                return payload;
            }

            private int SendDiffCommand204(byte[] payload, int bodyLength, long sequence)
            {
                byte[] header = new byte[8];
                uint seq = unchecked((uint)sequence);
                header[0] = (byte)((seq >> 24) & 0xFF);
                header[1] = (byte)((seq >> 16) & 0xFF);
                header[2] = (byte)((seq >> 8) & 0xFF);
                header[3] = (byte)(seq & 0xFF);

                SetSendPhase("command-204-header");
                InvokeDiffWrite(_sendCommand, new object[] { 204, bodyLength, header, (byte)0 });
                SetSendPhase("command-204-body");
                InvokeDiffWrite(_sendBody, new object[] { payload, bodyLength });
                SetSendPhase("diff-complete");
                return bodyLength;
            }

            private void InvokeDiffWrite(MethodInfo method, object[] args)
            {
                var write = new DiffWrite();
                _diffWrite = write;
                try
                {
                    ThrowIfDisposed();
                    method.Invoke(_serial, args);
                }
                finally { write.Completed = true; }
            }

            public void Dispose()
            {
                if (_serialFailureEvidence != null) _serialFailureEvidence.Dispose();
                if (_disposed)
                {
                    return;
                }

                _disposed = true;
                if (_abandoned)
                {
                    return;
                }
                if (_close != null)
                {
                    _close.Invoke(_serial, null);
                }
            }

            private void ThrowIfDisposed()
            {
                if (_disposed || _abandoned)
                {
                    throw new ObjectDisposedException("DiffSession");
                }
            }
        }

        private static Assembly LoadTurzxAssembly(string root)
        {
            EnsureAssemblyResolve(root);
            string patched = System.IO.Path.Combine(root, "TURZX.weatherfix.metrics.exe");
            string original = System.IO.Path.Combine(root, "TURZX.exe");
            string assemblyPath = System.IO.File.Exists(patched) ? patched : original;
            return Assembly.LoadFrom(assemblyPath);
        }

        private static bool _assemblyResolveInstalled;

        private static void EnsureAssemblyResolve(string root)
        {
            if (_assemblyResolveInstalled)
            {
                return;
            }

            AppDomain.CurrentDomain.AssemblyResolve += delegate(object sender, ResolveEventArgs eventArgs)
            {
                string name = new AssemblyName(eventArgs.Name).Name;
                string dll = System.IO.Path.Combine(root, name + ".dll");
                if (System.IO.File.Exists(dll))
                {
                    return Assembly.LoadFrom(dll);
                }

                string exe = System.IO.Path.Combine(root, name + ".exe");
                return System.IO.File.Exists(exe) ? Assembly.LoadFrom(exe) : null;
            };
            _assemblyResolveInstalled = true;
        }
    }
}

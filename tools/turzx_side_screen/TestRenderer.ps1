Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$outDir = Join-Path $scriptDir "out"
$previewPath = Join-Path $outDir "tests\renderer-preview.png"

New-Item -ItemType Directory -Force -Path $outDir | Out-Null
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $previewPath) | Out-Null

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("turzx_renderer_" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
$exePath = Join-Path $tempRoot "RenderPreview.exe"
$programPath = Join-Path $tempRoot "RenderPreview.cs"

$program = @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Reflection;
using System.IO;
using System.Runtime.Serialization.Json;
using System.Text;
using TURZX.SideScreen;

internal static class RenderPreview
{
    private static int Main(string[] args)
    {
        if (args.Length != 1)
        {
            Console.Error.WriteLine("Usage: RenderPreview.exe <output.png>");
            return 2;
        }

        Snapshot snapshot = BuildSnapshot();
        VerifySlot(Path.GetDirectoryName(args[0]));
        using (Bitmap bitmap = SideScreenRenderer.Render(snapshot))
        {
            if (bitmap.Width != 480 || bitmap.Height != 1920)
            {
                Console.Error.WriteLine("Unexpected bitmap size: {0}x{1}", bitmap.Width, bitmap.Height);
                return 3;
            }

            bitmap.Save(args[0], ImageFormat.Png);
        }

        using (Bitmap agentBitmap = SideScreenRenderer.Render(BuildAgentStyleSnapshot()))
        {
            if (agentBitmap.Width != 480 || agentBitmap.Height != 1920)
            {
                Console.Error.WriteLine("Unexpected agent bitmap size: {0}x{1}", agentBitmap.Width, agentBitmap.Height);
                return 4;
            }
        }

        MethodInfo weatherDetailMethod = typeof(SideScreenRenderer).GetMethod("WeatherDetailLine", BindingFlags.NonPublic | BindingFlags.Static);
        if (weatherDetailMethod == null)
        {
            Console.Error.WriteLine("WeatherDetailLine method not found.");
            return 5;
        }

        string missingAqiLine = (string)weatherDetailMethod.Invoke(null, new object[] { new WeatherSnapshot { HumidityPercent = 41 } });
        if (missingAqiLine != "AQI -- 湿度 41%")
        {
            Console.Error.WriteLine("Unexpected missing-AQI weather line: " + missingAqiLine);
            return 6;
        }

        string presentAqiLine = (string)weatherDetailMethod.Invoke(null, new object[] { new WeatherSnapshot { Aqi = 75, HumidityPercent = 41 } });
        if (presentAqiLine != "AQI 75 湿度 41%")
        {
            Console.Error.WriteLine("Unexpected present-AQI weather line: " + presentAqiLine);
            return 7;
        }

        MethodInfo fpsStatusMethod = typeof(SideScreenRenderer).GetMethod("FpsStatus", BindingFlags.NonPublic | BindingFlags.Static);
        MethodInfo fpsTitleMethod = typeof(SideScreenRenderer).GetMethod("FpsStatusTitle", BindingFlags.NonPublic | BindingFlags.Static);
        MethodInfo fpsDetailMethod = typeof(SideScreenRenderer).GetMethod("FpsStatusDetail", BindingFlags.NonPublic | BindingFlags.Static);
        if (fpsStatusMethod == null || fpsTitleMethod == null || fpsDetailMethod == null)
        {
            Console.Error.WriteLine("FPS state helpers not found.");
            return 8;
        }

        string[] fpsStates = new string[] { "idle", "connecting", "stale", "error", "disabled", "active" };
        string[] fpsTitles = new string[] { "等待画面更新", "正在连接帧源", "帧数据已过期", "帧率采集异常", "帧率采集未启用", "帧率采集中" };
        for (int stateIndex = 0; stateIndex < fpsStates.Length; stateIndex++)
        {
            string expectedState = fpsStates[stateIndex];
            FpsSnapshot stateSnapshot = new FpsSnapshot
            {
                Status = expectedState,
                Current = expectedState == "active" ? (double?)144 : null,
                SampleAgeSeconds = expectedState == "stale" ? (double?)2.5 : null,
                Detail = expectedState == "error" ? "采集进程未就绪" : null,
                Source = "presentmon"
            };
            string actualState = (string)fpsStatusMethod.Invoke(null, new object[] { stateSnapshot });
            if (actualState != expectedState)
            {
                Console.Error.WriteLine("Unexpected FPS state: expected {0}, got {1}", expectedState, actualState);
                return 9;
            }
            string actualTitle = (string)fpsTitleMethod.Invoke(null, new object[] { expectedState });
            if (actualTitle != fpsTitles[stateIndex])
            {
                Console.Error.WriteLine("Unexpected FPS title: expected {0}, got {1}", fpsTitles[stateIndex], actualTitle);
                return 10;
            }
        }

        string idleTitle = (string)fpsTitleMethod.Invoke(null, new object[] { "idle" });
        string idleDetail = (string)fpsDetailMethod.Invoke(null, new object[] { new FpsSnapshot { Status = "idle" }, "idle" });
        if (idleTitle != "等待画面更新" || idleDetail != "TimeAudit 正在等待新帧" || idleDetail.IndexOf("RT" + "SS", StringComparison.OrdinalIgnoreCase) >= 0)
        {
            Console.Error.WriteLine("Unexpected idle FPS copy: " + idleTitle + " / " + idleDetail);
            return 11;
        }

        string explicitIdleDetail = (string)fpsDetailMethod.Invoke(null, new object[] { new FpsSnapshot { Status = "idle", Detail = "当前未检测到活跃游戏渲染" }, "idle" });
        if (explicitIdleDetail != "当前未检测到活跃游戏渲染")
        {
            Console.Error.WriteLine("FPS detail did not preserve collector health: " + explicitIdleDetail);
            return 31;
        }

        MethodInfo diskRateMethod = typeof(SideScreenRenderer).GetMethod("FormatDiskRateCompact", BindingFlags.NonPublic | BindingFlags.Static);
        if (diskRateMethod == null)
        {
            Console.Error.WriteLine("FormatDiskRateCompact method not found.");
            return 14;
        }
        string largeDiskRate = (string)diskRateMethod.Invoke(null, new object[] { (double?)(115.9 * 1024 * 1024) });
        if (largeDiskRate != "116 MB/s")
        {
            Console.Error.WriteLine("Large disk rate is not compact enough: " + largeDiskRate);
            return 15;
        }

        MethodInfo diskNameMethod = typeof(SideScreenRenderer).GetMethod("PhysicalDiskDisplayName", BindingFlags.NonPublic | BindingFlags.Static);
        MethodInfo diskVolumesMethod = typeof(SideScreenRenderer).GetMethod("PhysicalDiskVolumes", BindingFlags.NonPublic | BindingFlags.Static);
        MethodInfo diskIdentityMethod = typeof(SideScreenRenderer).GetMethod("PhysicalDiskIdentity", BindingFlags.NonPublic | BindingFlags.Static);
        if (diskNameMethod == null || diskVolumesMethod == null || diskIdentityMethod == null)
        {
            Console.Error.WriteLine("Physical disk display helpers not found.");
            return 16;
        }
        PhysicalDiskSnapshot usbDisk = new PhysicalDiskSnapshot
        {
            Model = "Lenovo thinkplus 1TB SCSI Disk Device",
            VolumeDrives = new string[] { "H:\\" },
            BusType = "USB",
            MediaType = "Unspecified",
            TemperatureCelsius = 40
        };
        string usbName = (string)diskNameMethod.Invoke(null, new object[] { usbDisk });
        string usbVolumes = (string)diskVolumesMethod.Invoke(null, new object[] { usbDisk });
        string usbIdentity = (string)diskIdentityMethod.Invoke(null, new object[] { usbDisk });
        if (usbName != "Lenovo thinkplus 1TB" || usbVolumes != "H:" || usbIdentity != "USB")
        {
            Console.Error.WriteLine("Unexpected USB disk display: " + usbName + " / " + usbVolumes + " / " + usbIdentity);
            return 17;
        }

        MethodInfo frameTimeMethod = typeof(SideScreenRenderer).GetMethod("FormatFrameTimeCompact", BindingFlags.NonPublic | BindingFlags.Static);
        if (frameTimeMethod == null)
        {
            Console.Error.WriteLine("FormatFrameTimeCompact method not found.");
            return 18;
        }
        object[,] frameTimeCases = new object[,]
        {
            { (double?)6.9, "6.9ms" },
            { (double?)342.4, "342ms" },
            { (double?)1000, "1s" },
            { (double?)1234.5, "1.2s" },
            { (double?)60000, "1m" }
        };
        for (int frameTimeIndex = 0; frameTimeIndex < frameTimeCases.GetLength(0); frameTimeIndex++)
        {
            double? frameTimeValue = (double?)frameTimeCases[frameTimeIndex, 0];
            string expectedFrameTime = (string)frameTimeCases[frameTimeIndex, 1];
            string actualFrameTime = (string)frameTimeMethod.Invoke(null, new object[] { frameTimeValue });
            if (actualFrameTime != expectedFrameTime)
            {
                Console.Error.WriteLine("Unexpected frame-time format for {0}: expected {1}, got {2}", frameTimeValue, expectedFrameTime, actualFrameTime);
                return 19;
            }
        }

        Console.WriteLine("Preview written: " + args[0]);
        return 0;
    }

    private static void SameSlot(Bitmap first, Bitmap second)
    {
        for (int y = 685; y < 851; ++y)
            for (int x = 0; x < 480; ++x)
                if (first.GetPixel(x, y) != second.GetPixel(x, y))
                    throw new Exception("Unexpected slot change at " + x + "," + y);
    }

    private static void VerifySlot(string output)
    {
        var s = BuildSnapshot();
        var fps = s.Fps;
        var json = @"{""ai_usage"":{""busy"":false,""speech"":true,""vram_gb"":3.8},
                      ""network"":{""latency_status"":""live"",""ping_ms"":20,""packet_loss_percent"":0,
                      ""jitter_ms"":1,""ping_history_ms"":[19,20,21,20,19,20,19,18,19,20,20,21,20,19,20,
                      19,18,20,21,20,19,20,20,19,20,21,20,19,20,20,21,20,20,19,20,21,20,19,19,20,21,
                      20,19,20,21,22,22,21,20,19,20,21,20,19,20,20,19,20,21,20]}}";
        Snapshot data;
        using (var stream = new MemoryStream(Encoding.UTF8.GetBytes(json)))
            data = (Snapshot)new DataContractJsonSerializer(typeof(Snapshot)).ReadObject(stream);
        using (var game = SideScreenRenderer.Render(s))
        {
            game.Save(Path.Combine(output, "slot-game.png"), ImageFormat.Png);
            s.Fps = new FpsSnapshot { Status = "waiting_frames" };
            s.AiUsage = data.AiUsage;
            s.ForegroundApp.Name = "editor.exe";
            s.Network.PingHistoryMs = data.Network.PingHistoryMs;
            s.Network.PingMs = data.Network.PingMs;
            s.Network.LatencyStatus = data.Network.LatencyStatus;
            using (var idle = SideScreenRenderer.Render(s))
            {
                idle.Save(Path.Combine(output, "slot-idle.png"), ImageFormat.Png);
                if (idle.GetPixel(32, 756).ToArgb() != Color.FromArgb(0, 166, 80).ToArgb())
                    throw new Exception("Waiting frame did not show idle cards");
                s.Fps.Status = "idle";
                using (var gated = SideScreenRenderer.Render(s)) SameSlot(idle, gated);
                s.Fps.IsForegroundGame = true;
                using (var waiting = SideScreenRenderer.Render(s))
                {
                    if (waiting.GetPixel(32, 756) == idle.GetPixel(32, 756))
                        throw new Exception("Foreground game lost the FPS slot");
                    s.Fps.Status = "waiting_frames";
                    s.Fps.Current = 144;
                    using (var stale = SideScreenRenderer.Render(s)) SameSlot(waiting, stale);
                }
            }
            s.Fps = fps;
            s.AiUsage.Busy = true;
            using (var resumed = SideScreenRenderer.Render(s)) SameSlot(game, resumed);
        }
        foreach (double rate in new double[] { 0, 144, 1200 })
        {
            s.Fps = new FpsSnapshot { Current = rate, Status = "active", FrameOrigin = "前台画面" };
            using (var frame = SideScreenRenderer.Render(s))
            {
                int averageLabel = 0;
                for (int y = 700; y < 725; ++y)
                    for (int x = 220; x < 250; ++x)
                        if (frame.GetPixel(x, y).R < 100) ++averageLabel;
                if (averageLabel < 20) throw new Exception("Missing FPS column for " + rate);
            }
        }
        s.Fps = new FpsSnapshot { Status = "waiting_frames" };
        s.Network = new NetworkSnapshot();
        s.AiUsage = null;
        using (var missing = SideScreenRenderer.Render(s))
        {
            if (missing.GetPixel(32, 756).G != 166 || missing.GetPixel(360, 800).ToArgb() != Color.White.ToArgb())
                throw new Exception("Missing data must keep idle cards and omit the history");
            s.AiUsage = new AiUsageSnapshot();
            bool changed = false;
            using (var idle = SideScreenRenderer.Render(s))
                for (int y = 740; y < 770; ++y)
                    for (int x = 55; x < 160; ++x)
                        changed |= missing.GetPixel(x, y) != idle.GetPixel(x, y);
            if (!changed) throw new Exception("Unknown usage still shows idle");
        }
        Console.WriteLine("PASS waiting/idle, first foreground frame, zero and long FPS, missing samples");
    }

    private static Snapshot BuildSnapshot()
    {
        Snapshot snapshot = new Snapshot();

        snapshot.Time = new TimeSnapshot
        {
            Date = "2026-07-05",
            Weekday = "周日",
            Time = "17:02:35",
            UpdateIntervalSeconds = 1.0
        };
        snapshot.Weather = new WeatherSnapshot
        {
            City = "北京",
            TemperatureCelsius = 31,
            Condition = "晴",
            Aqi = 38,
            HumidityPercent = 41
        };
        snapshot.Alert = new AlertSnapshot
        {
            Level = "ok",
            Message = "系统正常"
        };
        snapshot.ForegroundApp = new ForegroundAppSnapshot
        {
            Name = "game.exe",
            Title = "TURZX Hardware Overlay Preview"
        };
        snapshot.Cpu = new CpuSnapshot
        {
            Model = "AMD Ryzen 9 9950X3D",
            UsagePercent = 32,
            TemperatureCelsius = 63,
            PowerWatts = 145,
            ClockGhz = 5.56,
            CoreVoltage = 1.27,
            LoadHistoryPercent = new double[] { 18, 28, 31, 29, 34, 51, 59, 47, 16, 12, 46, 76, 58 }
        };
        snapshot.Gpu = new GpuSnapshot
        {
            Model = "NVIDIA GeForce RTX 5090 D",
            UsagePercent = 17,
            TemperatureCelsius = 54,
            PowerWatts = 154,
            CoreClockGhz = 2.84,
            CoreVoltage = 1.00,
            MemoryClockGhz = 16.4,
            VramUsedGb = 4.5,
            VramTotalGb = 32.0,
            LoadHistoryPercent = new double[] { 10, 9, 16, 31, 25, 4, 1, 20, 41, 36, 6, 0, 22 }
        };
        snapshot.Fps = new FpsSnapshot
        {
            Current = 144,
            FrameOrigin = "前台画面",
            IsForegroundGame = true,
            MaxFrameTimeMs = 12.4,
            FrameTimeHistoryMs = new double?[] {
                7,7,8,7,6,7,8,7,8,7,6,7,7,8,7,8,7,8,9,7,7,8,9,8,8,7,6,7,7,8,
                9,10,8,7,8,9,8,7,7,6,7,7,8,7,12.4,8,7,7,9,8,7,8,7,9,7,8,7,6,7,6.9 },
            Average = 141,
            Low1Percent = 118,
            FrameTimeMs = 6.9,
            Status = "active",
            Source = "presentmon",
            SampleAgeSeconds = 0.3,
            Detail = "game.exe"
        };
        snapshot.Memory = new MemorySnapshot
        {
            RamUsagePercent = 34,
            RamUsedGb = 22.0,
            RamTotalGb = 64.0,
            VramUsagePercent = 14,
            VramUsedGb = 4.5,
            VramTotalGb = 32.0,
            MotherboardTemperatureCelsius = 41,
            ModuleTemperaturesCelsius = new double[] { 44, 46 }
        };
        snapshot.Network = new NetworkSnapshot
        {
            DownloadBytesPerSecond = 10 * 1024,
            UploadBytesPerSecond = 22 * 1024,
            PingMs = 20,
            JitterMs = 1,
            PacketLossPercent = 0,
            DpcPercent = 0.2
        };
        snapshot.Disks = new DiskSnapshot[]
        {
            new DiskSnapshot { Drive = "C:", Label = "Win11", UsagePercent = 44, FreeText = "120 GB 可用" },
            new DiskSnapshot { Drive = "D:", Label = "game", UsagePercent = 70, FreeText = "320 GB 可用" },
            new DiskSnapshot { Drive = "E:", Label = "software", UsagePercent = 35, FreeText = "450 GB 可用" },
            new DiskSnapshot { Drive = "F:", Label = "RECOVER", UsagePercent = 0, FreeText = "15 GB 可用" },
            new DiskSnapshot { Drive = "G:", Label = "data", UsagePercent = 64, FreeText = "1.2 TB 可用" },
            new DiskSnapshot { Drive = "H:", Label = "1871", UsagePercent = 17, FreeText = "871 GB 可用" },
            new DiskSnapshot { Drive = "Z:", Label = "RAMDISK-EXTREMELY-LONG-VOLUME-LABEL", UsagePercent = 3, FreeText = "23 GB 可用" }
        };
        snapshot.PhysicalDisks = new PhysicalDiskSnapshot[]
        {
            new PhysicalDiskSnapshot
            {
                Model = "Predator GM7000 4TB",
                VolumeDrives = new string[] { "C:", "E:" },
                BusType = "NVMe",
                MediaType = "SSD",
                CapacityGb = 3726,
                UsedPercent = 91,
                FreeGb = 357,
                ReadBytesPerSecond = 118 * 1024 * 1024,
                WriteBytesPerSecond = 77 * 1024 * 1024,
                ActivityPercent = 40,
                TemperatureCelsius = 58,
                Status = "ok",
                Source = "windows_storage"
            },
            new PhysicalDiskSnapshot
            {
                Model = "XPG GAMMIX S50 Lite 2TB",
                VolumeDrives = new string[] { "G:" },
                BusType = "NVMe",
                MediaType = "SSD",
                CapacityGb = 1863,
                UsedPercent = 40,
                FreeGb = 1118,
                ReadBytesPerSecond = 4 * 1024 * 1024,
                WriteBytesPerSecond = 16 * 1024 * 1024,
                ActivityPercent = 11,
                TemperatureCelsius = 45
            },
            new PhysicalDiskSnapshot
            {
                Model = "Hitachi HUS724040ALE641 4TB",
                VolumeDrives = new string[] { "D:" },
                BusType = "SATA",
                MediaType = "HDD",
                CapacityGb = 3726,
                UsedPercent = 76,
                FreeGb = 889,
                ReadBytesPerSecond = 130 * 1024 * 1024,
                WriteBytesPerSecond = 0,
                ActivityPercent = 100,
                TemperatureCelsius = 45
            },
            new PhysicalDiskSnapshot
            {
                Model = "Lenovo thinkplus 1TB",
                VolumeDrives = new string[] { "H:" },
                BusType = "USB",
                MediaType = "SSD",
                CapacityGb = 932,
                UsedPercent = 34,
                FreeGb = 631,
                ReadBytesPerSecond = 0,
                WriteBytesPerSecond = 0,
                ActivityPercent = 0,
                TemperatureCelsius = 40
            }
        };
        snapshot.TopProcesses = new ProcessSnapshot[]
        {
            new ProcessSnapshot
            {
                Name = "VeryLongGameName-Shipping.exe",
                Description = "Unreal Renderer Foreground Capture With Extra Long Title",
                CpuPercent = 18,
                GpuPercent = 62,
                MemoryGb = 3.1
            },
            new ProcessSnapshot { Name = "chrome.exe", CpuPercent = 6, GpuPercent = 3, MemoryGb = 3.1 },
            new ProcessSnapshot { Name = "python.exe", Description = "metrics_agent", CpuPercent = 2, GpuPercent = 0, MemoryGb = 0.4 }
        };
        snapshot.Health = new HealthSnapshot
        {
            Status = "诊断服务在线",
            Detail = "模块正常运转中",
            HardPageFaultsPerSecond = 0,
            RefreshIntervalSeconds = 1.0
        };
        snapshot.Trust = new TrustSnapshot
        {
            Score = 96,
            Level = "ok",
            Summary = "可信度 96/100",
            WorstComponent = "fps",
            WorstLabel = "FPS",
            MissingCount = 0,
            FallbackCount = 0,
            StaleCount = 0,
            LogPath = "out/data-trust.jsonl",
            Items = new TrustItemSnapshot[]
            {
                new TrustItemSnapshot { Component = "cpu", Label = "CPU", Score = 100, Status = "ok", Source = "windows_api+lhm" },
                new TrustItemSnapshot { Component = "gpu", Label = "GPU", Score = 96, Status = "ok", Source = "nvml+lhm" },
                new TrustItemSnapshot { Component = "fps", Label = "FPS", Score = 92, Status = "ok", Source = "presentmon" }
            }
        };

        return snapshot;
    }

    private static Snapshot BuildAgentStyleSnapshot()
    {
        Snapshot snapshot = new Snapshot();
        snapshot.SchemaVersion = 1;
        snapshot.TimestampUnixMs = 1783267355000;
        snapshot.Sequence = 42;
        snapshot.Time = "2026-07-05T09:02:35Z";
        snapshot.Weather = new WeatherSnapshot
        {
            Summary = "unknown",
            TemperatureC = 29,
            Source = "fallback"
        };
        snapshot.Alert = new AlertSnapshot
        {
            Level = "ok",
            Message = null,
            Items = new string[0]
        };
        snapshot.ForegroundApp = new ForegroundAppSnapshot
        {
            Title = "Foreground window",
            ProcessId = 1234,
            ProcessName = "foreground-long-process-name.exe",
            ExePath = "C:\\Program Files\\TURZX\\foreground-long-process-name.exe",
            Source = "win32"
        };
        snapshot.Cpu = new CpuSnapshot
        {
            UsagePercent = 12.5,
            LogicalCount = 32,
            ClockMhz = 5560,
            Status = "idle",
            Source = "fallback"
        };
        snapshot.Gpu = new GpuSnapshot
        {
            Name = "NVIDIA GeForce RTX Agent Sample",
            UsagePercent = 47.2,
            TemperatureC = 61,
            CoreClockMhz = 2840,
            MemoryClockMhz = 16400,
            Status = "active",
            Source = "fallback"
        };
        snapshot.Fps = new FpsSnapshot
        {
            Current = 0,
            Average = null,
            Status = "idle",
            Source = "presentmon",
            SampleAgeSeconds = 12,
            Detail = "no game present"
        };
        snapshot.Memory = new MemorySnapshot
        {
            UsedPercent = 34.1,
            UsedGb = 22.0,
            AvailableGb = 42.0,
            TotalGb = 64.0,
            MotherboardTemperatureCelsius = null,
            ModuleTemperaturesCelsius = new double[0],
            Source = "win32"
        };
        snapshot.Disks = new DiskSnapshot[]
        {
            new DiskSnapshot { Drive = "C:\\", Label = "WindowsWithAVeryVeryLongVolumeName", UsedPercent = 50.0, FreeGb = 10.0, TotalGb = 20.0, DriveType = "fixed" }
        };
        snapshot.Network = new NetworkSnapshot
        {
            RxBytesPerSecond = 1536,
            TxBytesPerSecond = 4096,
            DpcPercent = 0.1,
            Addresses = new string[] { "127.0.0.1" },
            Source = "stdlib"
        };
        snapshot.TopProcesses = new ProcessSnapshot[]
        {
            new ProcessSnapshot { Name = "ExtremelyLongProcessNameThatMustWrapBeforeItHitsTheRightEdge.exe", Pid = 99, CpuPercent = null, GpuPercent = null, MemoryMb = 2048.0 }
        };
        snapshot.Health = new HealthSnapshot
        {
            Status = "ok",
            GeneratedAt = "2026-07-05T09:02:35Z",
            Errors = new HealthErrorSnapshot[0]
        };
        snapshot.Trust = new TrustSnapshot
        {
            Score = 72,
            Level = "warn",
            Summary = "可信度 72/100",
            WorstComponent = "weather",
            WorstLabel = "天气",
            MissingCount = 3,
            FallbackCount = 2,
            Items = new TrustItemSnapshot[]
            {
                new TrustItemSnapshot { Component = "weather", Label = "天气", Score = 45, Status = "warn", Source = "fallback" },
                new TrustItemSnapshot { Component = "fps", Label = "FPS", Score = 70, Status = "warn", Source = "fallback" }
            }
        };
        return snapshot;
    }
}
'@

try {
    Set-Content -Path $programPath -Value $program -Encoding UTF8

    $cscCommand = Get-Command csc -ErrorAction SilentlyContinue
    $cscPath = $null
    if ($null -ne $cscCommand) {
        $cscPath = $cscCommand.Source
    }
    if ([string]::IsNullOrWhiteSpace($cscPath)) {
        $frameworkCsc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
        if (Test-Path $frameworkCsc) {
            $cscPath = $frameworkCsc
        }
    }
    if ([string]::IsNullOrWhiteSpace($cscPath)) {
        throw "csc.exe not found. Install .NET Framework Developer Pack or Visual Studio Build Tools."
    }

    $sources = @(
        (Join-Path $scriptDir "SnapshotModels.cs"),
        (Join-Path $scriptDir "TURZX.SideScreen.Renderer.cs"),
        $programPath
    )

    & $cscPath /nologo /codepage:65001 /utf8output /target:exe /out:$exePath /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Runtime.Serialization.dll $sources
    if ($LASTEXITCODE -ne 0) {
        throw "csc failed with exit code $LASTEXITCODE"
    }

    & $exePath $previewPath
    if ($LASTEXITCODE -ne 0) {
        throw "RenderPreview failed with exit code $LASTEXITCODE"
    }

    $preview = Get-Item $previewPath
    if ($preview.Length -le 0) {
        throw "Preview file is empty: $previewPath"
    }

    Write-Host ("OK {0} bytes -> {1}" -f $preview.Length, $preview.FullName)
}
finally {
    if (Test-Path $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}

using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.Linq;
using System.Text.RegularExpressions;

namespace TURZX.SideScreen
{
    public static class SideScreenRenderer
    {
        public const int Width = 480;
        public const int Height = 1920;
        public static bool UseAccent = true;

        private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;
        private static readonly Color Ink = Hex("#0B2939");
        private static readonly Color Muted = Hex("#3C5864");
        private static readonly Color Jade = Hex("#106852");
        private static readonly Color Sea = Hex("#12798C");
        private static readonly Color Green = Hex("#00A650");
        private static readonly Color Border = Hex("#CCDDDF");
        private static readonly Color Divider = Hex("#C1D6D6");
        private static readonly Color Highlight = Hex("#C9F4DD");
        private static readonly Color Rule = Hex("#E1EFED");

        public static Bitmap Render(Snapshot snapshot)
        {
            return Render(snapshot, null);
        }

        public static Bitmap Render(Snapshot snapshot, string snapshotStatus)
        {
            if (snapshot != null && !String.IsNullOrEmpty(snapshot.Palette))
                UseAccent = !String.Equals(snapshot.Palette, "A", StringComparison.OrdinalIgnoreCase);
            Bitmap bitmap = new Bitmap(Width, Height, PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(bitmap))
            using (Panel panel = new Panel(g, UseAccent))
                panel.Draw(snapshot ?? new Snapshot(), snapshotStatus);
            return bitmap;
        }

        private sealed class Panel : IDisposable
        {
            private readonly Graphics g;
            private readonly FontFamily latin = new FontFamily("Segoe UI");
            private readonly FontFamily chinese = new FontFamily("Microsoft YaHei");
            private readonly StringFormat format = StringFormat.GenericTypographic;
            private readonly Color number;
            private readonly Color emphasis;

            public Panel(Graphics graphics, bool useAccent)
            {
                g = graphics;
                number = useAccent ? Green : Ink;
                emphasis = useAccent ? Green : Jade;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.PixelOffsetMode = PixelOffsetMode.Half;
                format.FormatFlags |= StringFormatFlags.NoWrap;
            }

            public void Dispose()
            {
                format.Dispose();
                chinese.Dispose();
                latin.Dispose();
            }

            public void Draw(Snapshot snapshot, string status)
            {
                g.Clear(Color.White);
                CpuSnapshot cpu = snapshot.Cpu ?? new CpuSnapshot();
                GpuSnapshot gpu = snapshot.Gpu ?? new GpuSnapshot();
                FpsSnapshot fps = snapshot.Fps ?? new FpsSnapshot();
                Header(snapshot, fps, status);
                Hardware(cpu, gpu, false);
                Hardware(cpu, gpu, true);
                Line(240, 168, 240, 684, Color.White, 3);
                NetworkSnapshot network = snapshot.Network ?? new NetworkSnapshot();
                Frames(fps, snapshot.AiUsage, network);
                Memory(snapshot.Memory ?? new MemorySnapshot(), gpu);
                Network(network);
                Disks(snapshot.PhysicalDisks, snapshot.Alert);
                Apps(snapshot.TopProcesses);
            }

            // Text coordinates are baselines. Shrink readings proportionally around their visual center. Only names and prose may be shortened.
            private void Text(string text, float x, float y, int size, Color color, float width = 0,
                              StringAlignment align = StringAlignment.Near, bool trim = false)
            {
                if (String.IsNullOrEmpty(text)) return;
                FontFamily family = Regex.IsMatch(text, @"[\u2E80-\u9FFF]") ? chinese : latin;
                const int bold = (int)FontStyle.Bold;
                float ascent = size * family.GetCellAscent(FontStyle.Bold) / (float)family.GetEmHeight(FontStyle.Bold);
                using (GraphicsPath path = new GraphicsPath())
                using (SolidBrush brush = new SolidBrush(color))
                {
                    path.AddString(text, family, bold, size, PointF.Empty, format);
                    RectangleF bounds = path.GetBounds();
                    while (trim && width > 0 && bounds.Width > width * 1.32f && text.Length > 3)
                    {
                        int keep = Math.Min(text.Length - 2, (int)(text.Length * width * 1.16f / bounds.Width));
                        text = text.Substring(0, keep).TrimEnd() + "…";
                        path.Reset();
                        path.AddString(text, family, bold, size, PointF.Empty, format);
                        bounds = path.GetBounds();
                    }
                    float scale = width > 0 && bounds.Width > width ? width / bounds.Width : 1;
                    if (align == StringAlignment.Far) x -= bounds.Right * scale;
                    else if (align == StringAlignment.Center) x -= (bounds.Left + bounds.Width / 2) * scale;
                    else if (scale < 1) x -= bounds.Left * scale;
                    float offset = (1 - scale) * (bounds.Top + bounds.Height / 2);
                    using (Matrix matrix = new Matrix(scale, 0, 0, scale, x, y - ascent + offset))
                        path.Transform(matrix);
                    g.FillPath(brush, path);
                }
            }

            private void Right(string text, float x, float y, int size, Color color, float width = 0)
            {
                Text(text, x, y, size, color, width, StringAlignment.Far);
            }

            private void Center(string text, float x, float y, int size, Color color, float width = 0)
            {
                Text(text, x, y, size, color, width, StringAlignment.Center);
            }

            private void Fill(float x, float y, float w, float h, Color color)
            {
                using (SolidBrush brush = new SolidBrush(color))
                    g.FillRectangle(brush, x, y, w, h);
            }

            private void Dot(float x, float y, float radius, Color color)
            {
                using (SolidBrush brush = new SolidBrush(color))
                    g.FillEllipse(brush, x - radius, y - radius, 2 * radius, 2 * radius);
            }

            private void Line(float x, float y, float endX, float endY, Color color, float width)
            {
                using (Pen pen = new Pen(color, width) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                    g.DrawLine(pen, x, y, endX, endY);
            }

            private void Header(Snapshot s, FpsSnapshot fps, string status)
            {
                DateTime now = DisplayNow();
                TimeSnapshot time = ResolveHeaderTime(s.Time as TimeSnapshot, now);
                string clock = time.Time;
                Digit(clock[0], 22);
                Digit(clock[1], 63);
                Dot(104, 26, 4.7f, Ink);
                Dot(104, 46, 4.7f, Ink);
                Digit(clock[3], 121);
                Digit(clock[4], 162);
                Dot(205, 31, 4, emphasis);
                Dot(205, 48, 4, emphasis);
                Digit(clock[6], 215, true);
                Digit(clock[7], 246, true);
                Text(now.ToString("yyyy年M月d日 ", Invariant) + time.Weekday, 18, 87, 19, Muted, 225);
                Weather(s.Weather ?? new WeatherSnapshot());
                Fill(18, 96, 444, 1, Border);

                var app = s.ForegroundApp ?? new ForegroundAppSnapshot();
                Text(fps.IsForegroundGame == true ? "前台游戏" : "前台程序", 19, 119, 17, Jade);
                Text(Safe(app.Name, Safe(app.ProcessName, "--")), 101, 119, 18, Ink, 251, trim: true);
                double? interval = (s.Health == null ? null : s.Health.RefreshIntervalSeconds) ?? time.UpdateIntervalSeconds;
                Dot(370, 113, 4, Green);
                Right("刷新 " + Number(interval, "0.#", " 秒"), 460, 119, 17, Muted, 78);
                Alert(s.Alert, SnapshotWarning(status));
            }

            private void Alert(AlertSnapshot alert, string transportWarning)
            {
                bool normal = transportWarning == null && alert != null && alert.Level == "ok";
                string message = transportWarning ?? Safe(alert == null ? null : alert.Message, normal ? "系统正常" : "数据暂不可用");
                Fill(0, 129, Width, 38, normal ? Hex("#E9F6EF") : Highlight);
                Fill(0, 129, 7, 38, Green);
                if (normal)
                {
                    using (Pen pen = new Pen(Jade, 2.5f)) g.DrawEllipse(pen, 21, 138, 20, 20);
                    Line(26, 148, 30, 152, Jade, 2.5f);
                    Line(30, 152, 36, 144, Jade, 2.5f);
                }
                else
                {
                    using (Pen pen = new Pen(Jade, 2.4f) { LineJoin = LineJoin.Round })
                        g.DrawPolygon(pen, new[] { new Point(21, 157), new Point(31, 139), new Point(41, 157) });
                    Line(31, 145, 31, 150, Jade, 2);
                    Dot(31, 154, 1.2f, Jade);
                }
                int? duration = transportWarning != null || alert == null ? null : alert.DurationSeconds;
                Match metric = Regex.Match(message, @"^(.+?)\s+(\d+(?:\.\d+)?\s*(?:%|°C|ms|W))$");
                if (metric.Success)
                {
                    Text(metric.Groups[1].Value, 54, 155, 19, Ink, 120);
                    Text(metric.Groups[2].Value, 181, 156, 27, Jade, 129);
                }
                else
                    Text(message, 54, 155, 19, Ink, duration.HasValue ? 256 : 406, trim: true);
                if (duration.HasValue)
                    Right("已持续 " + duration.Value + " 秒", 461, 155, 18, Ink, 144);
            }

            private void Digit(char digit, float x, bool seconds = false)
            {
                float scale = seconds ? 0.8f : 1;
                using (GraphicsPath path = new GraphicsPath())
                using (Pen pen = new Pen(seconds ? emphasis : Ink, 8.4f * scale)
                    { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
                {
                    switch (digit)
                    {
                        case '0':
                            path.AddBezier(0, 13, 0, -4.33f, 26, -4.33f, 26, 13);
                            path.AddBezier(26, 29, 26, 46.33f, 0, 46.33f, 0, 29);
                            path.CloseFigure();
                            break;
                        case '1':
                            path.AddLine(4, 8, 15, 0);
                            path.AddLine(15, 0, 15, 42);
                            break;
                        case '2':
                            path.AddBezier(0, 11, 1, 3, 5, 0, 13, 0);
                            path.AddBezier(13, 0, 27, 0, 30, 13, 22, 21);
                            path.AddLine(22, 21, 0, 42);
                            path.AddLine(0, 42, 26, 42);
                            break;
                        case '3':
                            path.AddBezier(1, 8, 4, -4, 25, -3, 25, 10);
                            path.AddBezier(25, 10, 25, 18, 19, 20, 11, 20);
                            path.AddBezier(11, 20, 21, 20, 26, 23, 26, 31);
                            path.AddBezier(26, 31, 26, 44, 4, 47, 0, 34);
                            break;
                        case '4':
                            path.AddLine(20, 42, 20, 0);
                            path.AddLine(20, 0, -1, 29);
                            path.AddLine(-1, 29, 27, 29);
                            break;
                        case '5':
                            path.AddLine(24, 0, 3, 0);
                            path.AddLine(3, 0, 1, 19);
                            path.AddBezier(1, 19, 10, 13, 26, 13, 26, 29);
                            path.AddBezier(26, 29, 26, 45, 5, 46, 0, 35);
                            break;
                        case '6':
                        case '9':
                            path.AddBezier(25, 8, 22, -4, 0, -4, 0, 14);
                            path.AddBezier(0, 29, 0, 47, 26, 47, 26, 29);
                            path.AddBezier(26, 29, 26, 11, 0, 12, 0, 29);
                            if (digit == '9')
                                using (Matrix flip = new Matrix(-1, 0, 0, -1, 26, 42)) path.Transform(flip);
                            break;
                        case '7':
                            path.AddLine(0, 0, 27, 0);
                            path.AddLine(27, 0, 9, 42);
                            break;
                        case '8':
                            path.AddBezier(13, 20, -2, 20, -3, 0, 13, 0);
                            path.AddBezier(13, 0, 29, 0, 28, 20, 13, 20);
                            path.AddBezier(13, 20, -4, 20, -4, 42, 13, 42);
                            path.AddBezier(13, 42, 30, 42, 30, 20, 13, 20);
                            break;
                    }
                    using (Matrix matrix = new Matrix(scale, 0, 0, scale, x, 57 - 42 * scale))
                        path.Transform(matrix);
                    g.DrawPath(pen, path);
                }
            }

            private void Weather(WeatherSnapshot weather)
            {
                string condition = Safe(weather.Condition, weather.Summary);
                if (condition == "unknown") condition = null;
                double? temperature = weather.TemperatureCelsius ?? weather.TemperatureC;
                string temp = temperature.HasValue ? Number(temperature, "0", "°") :
                              Safe(weather.TemperatureText, "--").Replace("°C", "°");
                if (temp.StartsWith("-", StringComparison.Ordinal) && temp != "--") temp = "−" + temp.Substring(1);
                if (String.IsNullOrWhiteSpace(condition) && temp == "--")
                    Right("天气暂无数据", 463, 53, 25, Muted, 181);
                else
                {
                    if (!String.IsNullOrWhiteSpace(condition)) WeatherIcon(condition);
                    Right(temp + " " + Safe(condition, "--"), 463, 53, 31, Ink, 132);
                }
                Right((weather.Status == "stale" ? "旧 " : "") + WeatherDetailLine(weather), 462, 87, 18, Muted, 208);
            }

            private void WeatherIcon(string condition)
            {
                bool rain = condition.Contains("雨");
                bool snow = condition.Contains("雪");
                if (condition.Contains("晴") || condition.Contains("云"))
                {
                    Dot(303, 31, 13, Hex("#FFDA84"));
                    for (int i = 0; i < 8; ++i)
                    {
                        double angle = i * Math.PI / 4;
                        float dx = (float)Math.Cos(angle), dy = (float)Math.Sin(angle);
                        Line(303 + 18 * dx, 31 + 18 * dy, 303 + 21 * dx, 31 + 21 * dy, Hex("#CA9131"), 2.5f);
                    }
                }
                if (condition == "晴") return;
                int offset = rain || snow ? -11 : 0;
                using (GraphicsPath cloud = new GraphicsPath())
                using (SolidBrush brush = new SolidBrush(Hex("#E4F5FB")))
                using (Pen pen = new Pen(Sea, 2.7f) { LineJoin = LineJoin.Round })
                {
                    cloud.AddBezier(291, 56 + offset, 278, 56 + offset, 279, 36 + offset, 292, 36 + offset);
                    cloud.AddBezier(292, 36 + offset, 297, 22 + offset, 316, 24 + offset, 319, 39 + offset);
                    cloud.AddBezier(319, 39 + offset, 328, 38 + offset, 329, 55 + offset, 321, 56 + offset);
                    cloud.CloseFigure();
                    g.FillPath(brush, cloud);
                    g.DrawPath(pen, cloud);
                }
                for (int i = 294; i <= 318; i += 12)
                    if (snow) Dot(i, 53, 2.6f, Sea);
                    else if (rain) Line(i, 51, i - 3, 57, Sea, 2.7f);
            }

            private void Hardware(CpuSnapshot cpu, GpuSnapshot gpu, bool graphics)
            {
                int x = graphics ? 240 : 0;
                Color color = graphics ? Jade : Sea;
                string[] stale = graphics ? gpu.StaleFields : cpu.StaleFields;
                string model = graphics ? Safe(gpu.Model, Safe(gpu.Name, "--")) : Safe(cpu.Model, "--");
                string detail;
                if (graphics)
                {
                    Match vendor = Regex.Match(model, @"^(NVIDIA|AMD|Intel)\s+", RegexOptions.IgnoreCase);
                    detail = vendor.Groups[1].Value;
                    model = model.Substring(vendor.Length);
                }
                else
                {
                    Match suffix = Regex.Match(model, @"\s+(\d+)-Core Processor\s*$", RegexOptions.IgnoreCase);
                    string count = cpu.PhysicalCount.HasValue ? cpu.PhysicalCount.ToString() : suffix.Groups[1].Value;
                    detail = (count.Length > 0 ? count + " 核 " : "") + Number(cpu.LogicalCount, "0", " 线程");
                    if (suffix.Success) model = model.Substring(0, suffix.Index);
                }

                Rectangle rect = new Rectangle(x, 167, 240, 518);
                using (LinearGradientBrush bg = new LinearGradientBrush(rect,
                    graphics ? Hex("#DAF5E7") : Hex("#DAF0FC"), graphics ? Hex("#F2FBF7") : Hex("#F4FAFC"),
                    LinearGradientMode.Vertical)) g.FillRectangle(bg, rect);
                Text(graphics ? "GPU" : "CPU", x + 15, 201, 30, Ink, 57);
                Right(detail, x + 224, 200, 17, color, 142);
                Text(model, x + 15, 226, 18, Ink, 209, trim: true);

                double? usage = graphics ? gpu.UsagePercent : cpu.UsagePercent;
                Dial(x + 120, usage, color, Old(stale, "usage_percent"));
                double?[] load = graphics ? gpu.UsageHistoryPercent : cpu.UsageHistoryPercent;
                double[] legacy = graphics ? gpu.LoadHistoryPercent : cpu.LoadHistoryPercent;
                if (load == null && legacy != null)
                    load = Array.ConvertAll(legacy, v => (double?)v);
                Chart(load, x + 17, 446, 205, 50, 100, color, true);

                double? temp = graphics ? gpu.TemperatureCelsius ?? gpu.TemperatureC : cpu.TemperatureCelsius;
                Text("温度" + Old(stale, "temperature_celsius"), x + 16, 488, 21, Muted, 73);
                Right(Number(temp, "0", "°C"), x + 223, 491, 44, Ink, 129);
                double?[] temperatures = graphics ? gpu.TemperatureHistoryCelsius : cpu.TemperatureHistoryCelsius;
                if (temperatures != null)
                {
                    // A 1°C change would be less than half a pixel on a fixed 0-100 scale.
                    double high = 5 * Math.Ceiling(((temperatures.Max() ?? 0) + 3) / 5);
                    double low = Math.Min(high - 20, 5 * Math.Floor(((temperatures.Min() ?? 0) - 3) / 5));
                    Chart(temperatures, x + 17, 547, 205, 41, high, color, true, low);
                }

                double? watts = graphics ? gpu.PowerWatts : cpu.PowerWatts;
                double? ghz = graphics ? gpu.CoreClockGhz ?? gpu.CoreClockMhz / 1000 : cpu.ClockGhz ?? cpu.ClockMhz / 1000;
                double? volts = graphics ? gpu.CoreVoltage : cpu.CoreVoltage;
                HardwareReading(x, 585, "功耗" + Old(stale, "power_watts"), Number(watts, "0", " W"));
                HardwareReading(x, 627, "主频" + Old(stale, graphics ? "core_clock_ghz" : "clock_ghz"), Number(ghz, "0.00", " GHz"));
                HardwareReading(x, 669, "电压" + Old(stale, "core_voltage"), Number(volts, "0.00", " V"));
                Line(x + 16, 597, x + 224, 597, Divider, 1.5f);
                Line(x + 16, 639, x + 224, 639, Divider, 1.5f);
            }

            private void HardwareReading(int x, int y, string label, string value)
            {
                Text(label, x + 16, y, 19, Muted, 75);
                Right(value, x + 222, y, 26, Ink, 127);
            }

            private static PointF Polar(float cx, float radius, double angle)
            {
                double radians = angle * Math.PI / 180;
                return new PointF(cx + radius * (float)Math.Cos(radians), 349 + radius * (float)Math.Sin(radians));
            }

            private void Dial(int cx, double? percent, Color color, string stale)
            {
                const float start = 160, sweep = 220;
                using (GraphicsPath face = new GraphicsPath())
                {
                    face.AddArc(cx - 101, 248, 202, 202, start, sweep);
                    face.AddLine(Polar(cx, 91, start + sweep), Polar(cx, 91, start));
                    face.CloseFigure();
                    g.FillPath(Brushes.White, face);
                }
                using (Pen track = new Pen(Hex("#B9D3D5"), 12))
                    g.DrawArc(track, cx - 102, 247, 204, 204, start, sweep);
                using (Pen major = new Pen(Ink, 3))
                using (Pen minor = new Pen(color, 1.6f))
                    for (int i = 0; i <= 50; ++i)
                    {
                        bool mark = i % 5 == 0;
                        float angle = start + sweep * i / 50;
                        g.DrawLine(mark ? major : minor, Polar(cx, mark ? 80 : 86, angle), Polar(cx, 91, angle));
                    }
                Center("负载" + stale, cx, 309, 19, Muted);
                if (!percent.HasValue)
                {
                    Center("--", cx, 377, 86, Muted);
                    return;
                }
                float amount = (float)Math.Max(0, Math.Min(100, percent.Value));
                float filled = sweep * amount / 100;
                if (filled > 0)
                    using (Pen arc = new Pen(Green, 12))
                        g.DrawArc(arc, cx - 102, 247, 204, 204, start, filled);
                PointF end = Polar(cx, 102, start + filled);
                Dot(end.X, end.Y, 8.85f, Color.White);
                Dot(end.X, end.Y, 6.35f, Ink);
                string value = Number(amount);
                Center(value, cx - 13, 377, 86, number, value.Length == 3 ? 118 : 88);
                Text("%", cx + (value.Length == 3 ? 51 : value.Length == 2 ? 37 : 16), 373, 28, number);
            }

            // New samples are aligned at the right edge. A missing observation breaks the line and area.
            private void Chart(double?[] samples, int x, int bottom, int width, int height, double maximum,
                               Color stroke, bool hardware = false, double minimum = 0)
            {
                if (samples == null || maximum <= minimum) return;
                int first = Math.Max(0, samples.Length - 60);
                int latest = Array.FindLastIndex(samples, sample => sample.HasValue);
                if (latest < first) return;
                var segment = new List<PointF>();
                Color top = hardware ? (stroke == Sea ? Hex("#A2DCE9") : Hex("#A2E3C8")) : Color.FromArgb(78, stroke);
                Color baseColor = hardware ? (stroke == Sea ? Hex("#E7F6FA") : Hex("#E0F8EC")) : Color.FromArgb(8, stroke);
                using (var brush = new LinearGradientBrush(new Rectangle(x, bottom - height, width, height),
                                                            top, baseColor, LinearGradientMode.Vertical))
                using (var line = new Pen(stroke, width < 100 ? 2.4f : 2.6f)
                       { LineJoin = LineJoin.Round, StartCap = LineCap.Round, EndCap = LineCap.Round })
                    for (int i = first; i <= latest; ++i)
                    {
                        if (samples[i].HasValue)
                        {
                            float fraction = (float)Math.Max(0, Math.Min(1, (samples[i].Value - minimum) / (maximum - minimum)));
                            float position = 1 - (samples.Length - 1 - i) / 59f;
                            segment.Add(new PointF(x + width * position, bottom - fraction * height));
                            if (i < latest) continue;
                        }
                        if (segment.Count == 0) continue;
                        PointF last = segment[segment.Count - 1];
                        if (segment.Count > 1)
                        {
                            PointF[] points = segment.ToArray();
                            segment.Add(new PointF(last.X, bottom));
                            segment.Add(new PointF(points[0].X, bottom));
                            g.FillPolygon(brush, segment.ToArray());
                            g.DrawLines(line, points);
                        }
                        else Dot(last.X, last.Y, 1.6f, stroke);
                        if (i == latest)
                        {
                            if (hardware) Dot(last.X, last.Y, 5.4f, Color.White);
                            Dot(last.X, last.Y, hardware ? 3.6f : width < 100 ? 3 : 3.6f, stroke);
                        }
                        segment.Clear();
                    }
            }

            private void IdleCards(AiUsageSnapshot ai, NetworkSnapshot network)
            {
                Line(235, 708, 235, 817, Rule, 1.6f);
                Text("AI 占用", 20, 726, 22, Ink);
                Text("网络延迟", 258, 726, 22, Ink);
                bool busy = ai != null && ai.Busy;
                Dot(32, 756, 10, Green);
                Text(ai == null ? "待更新" : busy ? "忙碌" : "空闲", 55, 765, 26, Ink);
                string detail = ai == null ? "暂无占用数据" : ai.Speech && !busy ? "语音识别待命" :
                    ai.CpuPercent.HasValue ? "CPU " + Number(ai.CpuPercent, "0.#", "%") :
                    busy ? "正在运行" : "暂无任务";
                if (ai != null && ai.VramGb.HasValue)
                    detail += " · 占显存 " + Number(ai.VramGb, "0.0", " GB");
                Text(detail, 20, 795, 15, Hex("#70727C"), 204);

                bool measured = network.PingMs >= 0 && network.LatencyStatus != "stale";
                string latency = measured ? Number(network.PingMs, "0.#", " ms") : "—";
                if (network.LatencyStatus == "stale") latency += " · 已过期";
                else if (network.PacketLossPercent > 0)
                    latency += " · 丢包 " + Number(network.PacketLossPercent, "0.#", "%");
                else if (measured && network.PacketLossPercent == 0 && network.JitterMs.HasValue)
                    latency += network.JitterMs <= 5 ? " · 稳定" : " · 波动";
                Text(latency, 258, 765, 25, Ink, 204);
                if (!measured || network.PingHistoryMs == null) return;
                double peak = network.PingHistoryMs.Max() ?? 0;
                Chart(network.PingHistoryMs, 255, 834, 207, 54, Math.Max(1, peak), Green, minimum: -1);
            }

            private void Frames(FpsSnapshot fps, AiUsageSnapshot ai, NetworkSnapshot network)
            {
                string status = FpsStatus(fps);
                Fill(0, 847, Width, 4, Rule);
                bool waiting = status == "waiting_frames" || status == "idle";
                if (waiting && fps.IsForegroundGame != true)
                {
                    IdleCards(ai, network);
                    return;
                }
                if (status != "active")
                {
                    string title = waiting ? "等待游戏帧" : FpsStatusTitle(status);
                    if (status == "error" && String.IsNullOrEmpty(fps.CaptureStatus)) title = "帧数据读取失败";
                    if (status == "error" && fps.CaptureStatus == "source_unavailable") title = "显卡检测源不可用";
                    Text("--", 18, 759, 91, Muted);
                    Text("FPS", 124, 758, 23, Jade);
                    Right(title, 462, 748, 29, Ink, 265);
                    Text(FpsStatusDetail(fps, status), 18, 805, 20, Muted, 444, trim: true);
                    return;
                }

                string origin = Safe(fps.FrameOrigin, "归属未知").Replace("前台画面", "前台").Replace("后台画面", "后台");
                string current = Number(fps.Current);
                if (current.Length > 3)
                {
                    Center(origin + " FPS", 110, 720, 18, Jade, 183);
                    Center(current, 110, 762, 49, emphasis, 183);
                }
                else
                {
                    Center(current, 84, 760, 91, emphasis, 133);
                    Center(origin, 179, 726, origin.Length > 2 ? 14 : 18, Muted, 54);
                    Center("FPS", 179, 758, 23, Jade);
                }
                Center("平均", 244, 720, 18, Muted);
                Center("1% 低帧", 321, 720, 18, Muted);
                Center("帧时间", 415, 720, 18, Muted);
                string average = Number(fps.Average), low = Number(fps.Low1Percent);
                int digits = Math.Max(average.Length, low.Length);
                int size = digits <= 3 ? 34 : 116 / digits;
                int baseline = 747 + (int)Math.Round(size * 0.35);
                Center(average, 244, baseline, size, Ink, 66);
                Center(low, 321, baseline, size, Ink, 66);
                string frameTime = FormatFrameTimeCompact(fps.FrameTimeMs);
                if (digits > 3)
                    Center(frameTime, 415, baseline, size, Ink, 96);
                else if (frameTime.EndsWith("ms", StringComparison.Ordinal))
                {
                    Center(frameTime.Substring(0, frameTime.Length - 2), 394, 759, 34, Ink, 62);
                    Text("ms", 429, 758, 20, Ink);
                }
                else Center(frameTime, 415, 759, 34, Ink, 96);
                Text("帧时间 · 近 60 秒", 18, 790, 17, Muted);
                Right("最高 " + Number(fps.MaxFrameTimeMs, "0.#", " ms"), 462, 790, 17, Muted, 215);
                for (int i = 1; i <= 4; ++i)
                    Fill(19 + 88 * i, 798, 1, 37, Hex("#E6EFEA"));
                Fill(19, 816, 440, 1, Hex("#E6EFEA"));
                Fill(19, 835, 440, 1, Border);
                Chart(fps.FrameTimeHistoryMs, 19, 835, 440, 35, fps.MaxFrameTimeMs ?? 0, Green);
            }

            private void Memory(MemorySnapshot memory, GpuSnapshot gpu)
            {
                double? used = memory.RamUsedGb ?? memory.UsedGb;
                double? total = memory.RamTotalGb ?? memory.TotalGb;
                double? ram = memory.RamUsagePercent ?? memory.UsedPercent ?? PercentFromValues(used, total);
                double? vram = memory.VramUsagePercent ??
                    PercentFromValues(memory.VramUsedGb ?? gpu.VramUsedGb, memory.VramTotalGb ?? gpu.VramTotalGb);
                double? clock = gpu.MemoryClockGhz ?? gpu.MemoryClockMhz / 1000;
                Text("内存 RAM" + Old(memory.StaleFields, "used_percent"), 18, 895, 21, Ink, 129);
                Text(Number(ram, "0", "%"), 154, 895, 39, emphasis, 117);
                Right(Number(used, "0.0") + " / " + Number(total, "0.0") + " GB", 462, 894, 22, Muted, 180);
                Bar(907, ram, Green);
                Text("显存 VRAM" + Old(memory.StaleFields, "vram_usage_percent"), 18, 968, 21, Ink, 129);
                Text(Number(vram, "0", "%"), 154, 968, 39, emphasis, 117);
                Right("显存频率" + Old(gpu.StaleFields, "memory_clock_ghz") + " " + Number(clock, "0.##", " GHz"),
                      462, 967, 20, Muted, 183);
                Bar(980, vram, emphasis);

                Text("主板" + Old(memory.StaleFields, "motherboard_temperature_celsius"), 18, 1036, 20, Muted, 56);
                Right(Number(memory.MotherboardTemperatureCelsius, "0", "°C"), 133, 1037, 23, Ink, 55);
                double[] dimm = memory.ModuleTemperaturesCelsius;
                string old = Old(memory.StaleFields, "module_temperatures_celsius");
                Text("DIMM A" + old, 155, 1036, 19, Muted, 82);
                Right(Number(ArrayValue(dimm, 0), "0", "°C"), 296, 1037, 23, Ink, 55);
                Text("DIMM B" + old, 319, 1036, 19, Muted, 83);
                Right(Number(ArrayValue(dimm, 1), "0", "°C"), 462, 1037, 23, Ink, 56);
                Fill(0, 1056, Width, 4, Rule);
            }

            private void Bar(int y, double? percent, Color color)
            {
                Line(24.5f, y + 6.5f, 455.5f, y + 6.5f, Hex("#DCEDE6"), 13);
                if (!(percent > 0)) return;
                float width = (float)Math.Min(100, percent.Value) * 4.44f;
                if (width <= 13)
                    Dot(18 + width / 2, y + 6.5f, width / 2, color);
                else
                    Line(24.5f, y + 6.5f, 18 + width - 6.5f, y + 6.5f, color, 13);
            }

            private void Network(NetworkSnapshot network)
            {
                Speed(0, network.DownloadBytesPerSecond ?? network.RxBytesPerSecond, Jade, true);
                Speed(240, network.UploadBytesPerSecond ?? network.TxBytesPerSecond, Sea, false);
                Line(240, 1075, 240, 1150, Divider, 1.5f);
                string old = network.LatencyStatus == "stale" ? " (旧)" : "";
                Text("延迟" + old, 18, 1181, 18, Muted);
                Text(Number(network.PingMs, "0.#", " ms"), 18, 1212, 23, Ink, 102);
                Text("抖动" + old, 130, 1181, 18, Muted);
                Text(Number(network.JitterMs, "0.#", " ms"), 130, 1212, 23, Ink, 117);
                Text("丢包" + old, 257, 1181, 18, Muted);
                Text(Number(network.PacketLossPercent, "0.#", "%"), 257, 1212, 23, Ink, 96);
                Text("DPC 占用", 361, 1181, 18, Muted);
                Text(Number(network.DpcPercent, "0.0", "%"), 361, 1212, 23, Ink, 100);
            }

            private void Speed(int x, double? rate, Color color, bool download)
            {
                int tip = download ? 1096 : 1074, other = download ? 1086 : 1084;
                Line(x + 29, 1074, x + 29, 1096, color, 3.5f);
                Line(x + 20, other, x + 29, tip, color, 3.5f);
                Line(x + 38, other, x + 29, tip, color, 3.5f);
                Text(download ? "下载" : "上传", x + 51, 1093, 21, color);
                string[] parts = Rate(rate, false).Split(' ');
                Text(parts[0], x + 15, 1148, 54, number, 131);
                if (parts.Length == 2) Right(parts[1], x + 224, 1146, 27, color);
            }

            private void Disks(PhysicalDiskSnapshot[] disks, AlertSnapshot alert)
            {
                Fill(0, 1232, Width, 40, Hex("#E3EFF3"));
                Text("物理磁盘", 18, 1259, 21, Ink);
                Right("活动率 · 近 60 秒", 462, 1259, 17, Muted);
                // A logical volume list cannot identify a multi-volume disk or preserve the physical disk filter.
                if (disks == null || disks.Length == 0)
                {
                    Center("无物理磁盘数据", 240, 1490, 23, Muted);
                    return;
                }
                for (int i = 0; i < Math.Min(4, disks.Length); ++i)
                {
                    PhysicalDiskSnapshot disk = disks[i] ?? new PhysicalDiskSnapshot();
                    bool highlight = alert != null && !String.IsNullOrEmpty(alert.DiskId) && alert.DiskId == disk.DeviceId;
                    int y = 1272 + i * 108;
                    if (highlight)
                    {
                        Fill(0, y, Width, 108, Hex("#E9F6EF"));
                        Fill(0, y, 6, 108, Green);
                    }
                    using (GraphicsPath path = new GraphicsPath())
                    using (SolidBrush brush = new SolidBrush(highlight ? Highlight : Hex("#E2EFF4")))
                    {
                        path.AddArc(18, y + 11, 8, 8, 180, 90);
                        path.AddArc(65, y + 11, 8, 8, 270, 90);
                        path.AddArc(65, y + 29, 8, 8, 0, 90);
                        path.AddArc(18, y + 29, 8, 8, 90, 90);
                        path.CloseFigure();
                        g.FillPath(brush, path);
                    }
                    Center(PhysicalDiskVolumes(disk), 45, y + 30, 19, highlight ? Jade : Ink, 52);
                    Text(PhysicalDiskDisplayName(disk), 84, y + 31, 19, Ink, 288, trim: true);
                    Right(Number(disk.TemperatureCelsius, "0", "°C") + Old(disk.StaleFields, "temperature_celsius"),
                          461, y + 31, 20, Ink, 82);
                    Text(PhysicalDiskIdentity(disk), 18, y + 58, 17, Muted, 119, trim: true);
                    Right(Capacity(disk.CapacityGb ?? disk.TotalGb), 210, y + 58, 17, Muted, 69);
                    Text("已用 " + Number(disk.UsedPercent, "0", "%"), 240, y + 58, 17, Muted, 105);
                    Right("余 " + Capacity(disk.FreeGb), 461, y + 58, 17, Muted, 109);
                    Text("读", 18, y + 90, 17, Muted);
                    Text(FormatDiskRateCompact(disk.ReadBytesPerSecond), 43, y + 90, 19, Ink, 102);
                    Text("写", 151, y + 90, 17, Muted);
                    Text(FormatDiskRateCompact(disk.WriteBytesPerSecond), 176, y + 90, 19, Ink, 97);
                    Fill(282, y + 92, 99, 1, Border);
                    Chart(disk.ActivityHistoryPercent, 282, y + 92, 99, 21, 100, highlight ? Green : Jade);
                    Text(Old(disk.StaleFields, "activity_percent"), 384, y + 92, 16, Muted);
                    Right(Number(disk.ActivityPercent, "0", "%"), 462, y + 92, 24, highlight ? Jade : Ink, 55);
                    if (i < 3) Fill(18, y + 108, 444, 1, Border);
                }
            }

            private void Apps(ProcessSnapshot[] processes)
            {
                Fill(0, 1704, Width, 5, Hex("#EFF5F7"));
                Fill(0, 1709, Width, 48, Hex("#DEF5E9"));
                Text("应用综合排行", 18, 1741, 21, Jade);
                Right("CPU", 280, 1741, 20, Sea);
                Right("GPU", 361, 1741, 20, Jade);
                Right("内存", 462, 1741, 20, Muted);
                for (int i = 0; i < 3; ++i)
                {
                    var process = (processes != null && i < processes.Length ? processes[i] : null) ?? new ProcessSnapshot();
                    int y = 1791 + i * 53;
                    ProcessName(Safe(process.Name, "--"), y);
                    Right(Number(process.CpuPercent, "0", "%"), 280, y, 23, Sea, 61);
                    Right(Number(process.GpuPercent, "0", "%"), 361, y, 23, Jade, 65);
                    double? gb = process.MemoryGb ?? process.MemoryMb / 1024;
                    Right(gb < 1 ? Number(process.MemoryMb ?? gb * 1024, "0", " MB") : Number(gb, "0.#", " GB"),
                          462, y, 22, Ink, 91);
                    if (i < 2) Line(18, y + 18, 462, y + 18, Hex("#C4DADA"), 1.4f);
                }
            }

            private void ProcessName(string name, int y)
            {
                using (var font = new Font(latin, 22, FontStyle.Bold, GraphicsUnit.Pixel))
                    if (g.MeasureString(name, font, 2000, format).Width <= 228)
                    {
                        Text(name, 18, y, 22, Ink, 192, trim: true);
                        return;
                    }
                int middle = name.Length / 2, split = middle;
                int best = Math.Min(6, middle);
                for (int i = 1; i < name.Length; ++i)
                    if ("-_ .".IndexOf(name[i - 1]) >= 0 && Math.Abs(i - middle) < best)
                    {
                        best = Math.Abs(i - middle);
                        split = i;
                    }
                Text(name.Substring(0, split), 18, y - 12, 17, Ink, 192, trim: true);
                Text(name.Substring(split), 18, y + 9, 17, Ink, 192, trim: true);
            }
        }

        private static string WeatherDetailLine(WeatherSnapshot weather)
        {
            return "AQI " + Number(weather.Aqi) + " 湿度 " + Number(weather.HumidityPercent, "0", "%");
        }

        private static string PhysicalDiskIdentity(PhysicalDiskSnapshot disk)
        {
            string media = Safe(disk.MediaType, "").Trim();
            if (media.Equals("Unspecified", StringComparison.OrdinalIgnoreCase) ||
                media.Equals("Unknown", StringComparison.OrdinalIgnoreCase))
                media = "";
            return Safe((Safe(disk.BusType, "") + " " + media).Trim(), "--");
        }

        private static string PhysicalDiskVolumes(PhysicalDiskSnapshot disk)
        {
            string[] drives = disk.VolumeDrives != null && disk.VolumeDrives.Length > 0 ? disk.VolumeDrives : disk.Volumes;
            if (drives == null || drives.Length == 0) return "--";
            return String.Join(" ", Array.ConvertAll(drives, d => Safe(d, "--").Trim().TrimEnd('\\')));
        }

        private static string Capacity(double? gb)
        {
            return gb >= 1024 ? Number(gb / 1024, "0.0", " T") : Number(gb, gb >= 100 ? "0" : "0.#", " G");
        }

        private static string Rate(double? bytes, bool compact)
        {
            if (!bytes.HasValue) return "--";
            double value = Math.Max(0, bytes.Value);
            string[] units = { " B/s", " KB/s", " MB/s", " GB/s" };
            int index = 0;
            while (value >= 1024 && index < units.Length - 1)
            {
                value /= 1024;
                ++index;
            }
            return Number(value, index < 2 || (compact && value >= 10) ? "0" : "0.#", units[index]);
        }

        private static string FormatDiskRateCompact(double? bytes)
        {
            return Rate(bytes, true);
        }

        private static string Old(string[] fields, string name)
        {
            return fields != null && Array.IndexOf(fields, name) >= 0 ? " 旧" : "";
        }

        private static string Number(double? value, string pattern = "0", string suffix = "")
        {
            if (!value.HasValue || Double.IsNaN(value.Value) || Double.IsInfinity(value.Value)) return "--";
            return value.Value.ToString(pattern, Invariant) + suffix;
        }

        internal static string SnapshotWarning(string snapshotStatus)
        {
            if (snapshotStatus != null && snapshotStatus.StartsWith("stale:", StringComparison.Ordinal))
                return "采集已中断 · 显示上次数据";
            if (snapshotStatus != null && snapshotStatus.StartsWith("empty:", StringComparison.Ordinal))
                return "数据暂不可用";
            return null;
        }

        internal static TimeSnapshot ResolveHeaderTimeForTest(TimeSnapshot time, DateTime now)
        {
            return ResolveHeaderTime(time, now);
        }

        private static TimeSnapshot ResolveHeaderTime(TimeSnapshot time, DateTime now)
        {
            return new TimeSnapshot
            {
                Date = now.ToString("yyyy-MM-dd", Invariant),
                Weekday = ChineseWeekday(now),
                Time = now.ToString("HH:mm:ss", Invariant),
                Timestamp = time == null ? null : time.Timestamp,
                UpdateIntervalSeconds = time == null ? null : time.UpdateIntervalSeconds
            };
        }

        private static string FpsStatus(FpsSnapshot fps)
        {
            string status = fps == null ? "" : Safe(fps.Status, "").Trim().ToLowerInvariant();
            if (status == "active" || status == "idle" || status == "connecting" || status == "stale" || status == "error" || status == "disabled" || status == "waiting_frames")
            {
                if (status == "active" && fps != null && !fps.Current.HasValue && !fps.Average.HasValue && !fps.Low1Percent.HasValue && !fps.FrameTimeMs.HasValue)
                {
                    return "connecting";
                }
                return status;
            }
            if (status == "warmup" || status == "starting")
            {
                return "connecting";
            }
            if (status == "failed" || status == "unavailable")
            {
                return "error";
            }
            return fps != null && (fps.Current.HasValue || fps.Average.HasValue || fps.Low1Percent.HasValue || fps.FrameTimeMs.HasValue)
                ? "active"
                : "idle";
        }

        private static string FpsStatusTitle(string status)
        {
            if (status == "waiting_frames")
            {
                return "未收到前台帧";
            }
            if (status == "active")
            {
                return "帧率采集中";
            }
            if (status == "connecting")
            {
                return "正在连接帧源";
            }
            if (status == "stale")
            {
                return "帧数据已过期";
            }
            if (status == "error")
            {
                return "帧率采集异常";
            }
            if (status == "disabled")
            {
                return "帧率采集未启用";
            }
            return "等待画面更新";
        }

        private static string FpsStatusDetail(FpsSnapshot fps, string status)
        {
            string suppliedDetail = fps == null ? null : fps.Detail;
            if (status == "connecting")
            {
                return String.IsNullOrWhiteSpace(suppliedDetail) ? "TimeAudit 正在建立采集连接" : suppliedDetail;
            }
            if (status == "stale")
            {
                if (fps != null && fps.SampleAgeSeconds.HasValue)
                {
                    return "TimeAudit 最近样本 " + Number(fps.SampleAgeSeconds, "0.#") + "s 前";
                }
                return "TimeAudit 最近样本已失效";
            }
            if (status == "error")
            {
                return String.IsNullOrWhiteSpace(suppliedDetail) ? "TimeAudit 无法读取帧数据" : suppliedDetail;
            }
            if (status == "disabled")
            {
                return "配置 TIMEAUDIT_DSN 后启用 TimeAudit 帧数据";
            }
            return String.IsNullOrWhiteSpace(suppliedDetail) ? "TimeAudit 正在等待新帧" : suppliedDetail;
        }

        private static string FormatFrameTimeCompact(double? value)
        {
            if (!value.HasValue || double.IsNaN(value.Value) || double.IsInfinity(value.Value))
            {
                return "--";
            }

            double milliseconds = Math.Max(0, value.Value);
            if (milliseconds >= 3600000)
            {
                return Number(milliseconds / 3600000, "0.#") + "h";
            }
            if (milliseconds >= 60000)
            {
                return Number(milliseconds / 60000, "0.#") + "m";
            }
            if (milliseconds >= 999.5)
            {
                return Number(milliseconds / 1000, "0.#") + "s";
            }
            if (milliseconds >= 100)
            {
                return Number(milliseconds, "0") + "ms";
            }
            return Number(milliseconds, "0.#") + "ms";
        }

        private static string PhysicalDiskDisplayName(PhysicalDiskSnapshot disk)
        {
            string model = Safe(disk == null ? null : disk.Model, "未知磁盘").Trim();
            string[] genericSuffixes = new string[]
            {
                " SCSI Disk Device",
                " ATA Device",
                " USB Device"
            };
            foreach (string suffix in genericSuffixes)
            {
                if (model.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
                {
                    return model.Substring(0, model.Length - suffix.Length).Trim();
                }
            }
            return model;
        }

        private static double? PercentFromValues(double? used, double? total)
        {
            if (!used.HasValue || !total.HasValue || total.Value <= 0)
            {
                return null;
            }
            return used.Value * 100.0 / total.Value;
        }

        private static double? ArrayValue(double[] values, int index)
        {
            return values != null && index >= 0 && index < values.Length ? (double?)values[index] : null;
        }

        private static string Safe(string value, string fallback)
        {
            return String.IsNullOrWhiteSpace(value) ? fallback : value;
        }

        private static string ChineseWeekday(DateTime date)
        {
            string[] names = new string[] { "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
            return names[(int)date.DayOfWeek];
        }

        private static DateTime DisplayNow()
        {
            try
            {
                TimeZoneInfo china = TimeZoneInfo.FindSystemTimeZoneById("China Standard Time");
                return TimeZoneInfo.ConvertTime(DateTimeOffset.UtcNow, china).DateTime;
            }
            catch (TimeZoneNotFoundException)
            {
                return DateTime.UtcNow.AddHours(8);
            }
            catch (InvalidTimeZoneException)
            {
                return DateTime.UtcNow.AddHours(8);
            }
        }

        private static Color Hex(string value)
        {
            return ColorTranslator.FromHtml(value);
        }
    }
}

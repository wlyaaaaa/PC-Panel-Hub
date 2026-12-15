using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using HS2.CrystalOverlay.Core;

namespace HS2_CrystalOverlay;

internal sealed class DirectOverlayWindow : IDisposable
{
    private readonly nint hwnd;
    private bool disposed;
    private static readonly Color Ink = Color.FromArgb(11, 60, 56);
    private static readonly Color Green = Color.FromArgb(0, 166, 80);

    internal DirectOverlayWindow()
    {
        var exStyle = (uint)(
            NativeMethods.WsExLayered |
            NativeMethods.WsExTransparent |
            NativeMethods.WsExToolWindow |
            NativeMethods.WsExNoActivate);
        hwnd = NativeMethods.CreateWindowEx(
            exStyle,
            "STATIC",
            "HS2 ambient status",
            NativeMethods.WsPopup,
            0,
            0,
            1,
            1,
            0,
            0,
            0,
            0);
        if (hwnd == 0)
        {
            throw new InvalidOperationException(
                "Could not create the ambient layered window.");
        }
    }

    internal void Render(
        IReadOnlyList<OverlayItem> items,
        PixelRect placement,
        DateTimeOffset now)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        var clock = items.FirstOrDefault(item => item.Request.Kind == OverlayKind.Glance);
        if (clock is null)
        {
            _ = NativeMethods.ShowWindow(hwnd, NativeMethods.SwHide);
            return;
        }

        var drift = (now.Minute % 5) switch
        {
            1 => new Point(2, 0),
            2 => new Point(2, 2),
            3 => new Point(0, 2),
            4 => new Point(-2, 0),
            _ => Point.Empty,
        };
        var x = placement.X + drift.X;
        var y = placement.Y + drift.Y;

        using var bitmap = new Bitmap(
            placement.Width,
            placement.Height,
            PixelFormat.Format32bppPArgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.Clear(Color.Transparent);
            var battery = items.FirstOrDefault(item =>
                item.Request.Kind == OverlayKind.PhoneBattery);
            DrawFace(graphics, clock.Request.Title, battery?.Request);
        }

        var screenDc = NativeMethods.GetDC(0);
        var memoryDc = NativeMethods.CreateCompatibleDC(screenDc);
        var hBitmap = bitmap.GetHbitmap(Color.FromArgb(0));
        var previous = NativeMethods.SelectObject(memoryDc, hBitmap);
        try
        {
            var destination = new NativeMethods.Point(x, y);
            var size = new NativeMethods.Size(
                placement.Width,
                placement.Height);
            var source = new NativeMethods.Point(0, 0);
            var blend = new NativeMethods.BlendFunction
            {
                BlendOp = NativeMethods.AcSrcOver,
                BlendFlags = 0,
                SourceConstantAlpha = 255,
                AlphaFormat = NativeMethods.AcSrcAlpha,
            };
            if (!NativeMethods.UpdateLayeredWindow(
                    hwnd,
                    screenDc,
                    ref destination,
                    ref size,
                    memoryDc,
                    ref source,
                    0,
                    ref blend,
                    NativeMethods.UlwAlpha))
            {
                throw new InvalidOperationException(
                    "Could not update the ambient layered window.");
            }
        }
        finally
        {
            _ = NativeMethods.SelectObject(memoryDc, previous);
            _ = NativeMethods.DeleteObject(hBitmap);
            _ = NativeMethods.DeleteDC(memoryDc);
            _ = NativeMethods.ReleaseDC(0, screenDc);
        }

        _ = NativeMethods.SetWindowPos(
            hwnd,
            NativeMethods.HwndTopmost,
            x,
            y,
            placement.Width,
            placement.Height,
            NativeMethods.SwpNoActivate | NativeMethods.SwpShowWindow);
        _ = NativeMethods.ShowWindow(hwnd, NativeMethods.SwShowNoActivate);
    }

    private static Pen RoundPen(Color color, float width) => new(color, width)
    {
        StartCap = LineCap.Round,
        EndCap = LineCap.Round,
        LineJoin = LineJoin.Round,
    };

    private static void DrawFace(Graphics graphics, string time, OverlayRequest? battery)
    {
        graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
        graphics.SmoothingMode = SmoothingMode.AntiAlias;
        graphics.TranslateTransform(2, 2); // Space for the rim inside the direct region.

        // The phone bridge publishes "N%" and withdraws expired readings.
        var level = battery?.Title is { } label && label.EndsWith('%') &&
            int.TryParse(label.AsSpan(..^1), NumberStyles.None, CultureInfo.InvariantCulture, out var value) &&
            value <= 100 ? value : (int?)null;
        DrawPlate(graphics, level.HasValue ? 691 : 510);

        using var hour = RoundPen(Ink, 16);
        using var minute = RoundPen(Green, 16);
        using var outline = RoundPen(Color.FromArgb(184, 6, 71, 50), 19);
        DrawDigit(graphics, time[0], hour, 51, 50);
        DrawDigit(graphics, time[1], hour, 149, 50);
        DrawDigit(graphics, time[3], minute, 280, 50, outline);
        DrawDigit(graphics, time[4], minute, 379, 50, outline);
        using var dot = new SolidBrush(Green);
        using var edge = new Pen(Color.FromArgb(22, 91, 66), 1.4f);
        foreach (var y in new[] { 82, 136 })
        {
            var bounds = new RectangleF(240.7f, y - 9.3f, 18.6f, 18.6f);
            graphics.FillEllipse(dot, bounds);
            graphics.DrawEllipse(edge, bounds);
        }

        if (level is int percent)
        {
            DrawPhoneBattery(graphics, percent, battery?.Visual?.IsCharging == true);
        }
    }

    private static void DrawPlate(Graphics graphics, int width)
    {
        using var path = new GraphicsPath();
        path.AddLine(73, 0, width - 109, 0);
        path.AddArc(width - 218, 0, 218, 218, -90, 180);
        path.AddLine(width - 109, 218, 73, 218);
        Quadratic(path, 0, 218, 0, 145);
        path.AddLine(0, 145, 0, 73);
        Quadratic(path, 0, 0, 73, 0);
        path.CloseFigure();

        var bounds = new RectangleF(-2, -2, width + 4, 222);
        using var wash = new LinearGradientBrush(bounds, Color.White, Color.White, 84)
        {
            InterpolationColors = new ColorBlend
            {
                Colors = [Color.FromArgb(71, 255, 255, 252), Color.FromArgb(101, 255, 253, 245),
                    Color.FromArgb(79, 250, 253, 245)],
                Positions = [0, .47f, 1],
            },
        };
        using var bevel = new LinearGradientBrush(bounds, Color.White, Color.White, 88)
        {
            InterpolationColors = new ColorBlend
            {
                Colors = [Color.FromArgb(41, Color.White), Color.FromArgb(70, 255, 255, 254),
                    Color.FromArgb(48, 247, 255, 233)],
                Positions = [0, .54f, 1],
            },
        };
        using var rim = new Pen(bevel, 1.8f);
        graphics.FillPath(wash, path);
        graphics.DrawPath(rim, path);
    }

    private static void DrawPhoneBattery(Graphics graphics, int percent, bool charging)
    {
        graphics.TranslateTransform(582, 109);
        using var track = RoundPen(Color.FromArgb(210, 223, 211), 11.5f);
        using var charge = RoundPen(Green, 11.5f);
        graphics.DrawArc(track, -82, -82, 164, 164, 120, 300);
        if (percent > 0)
        {
            graphics.DrawArc(charge, -82, -82, 164, 164, 120, 3 * percent);
        }

        using var tick = RoundPen(Color.FromArgb(129, 164, 154), 2.8f);
        for (var angle = 120; angle <= 420; angle += 30)
        {
            var (sin, cos) = MathF.SinCos(angle * MathF.PI / 180);
            var inner = angle % 60 == 0 ? 69 : 71;
            graphics.DrawLine(tick, 73 * cos, 73 * sin, inner * cos, inner * sin);
        }

        if (percent == 100)
        {
            // A narrower pair of zeros keeps all three digits at the same height.
            using var pen = RoundPen(Ink, 10.5f);
            graphics.DrawLines(pen, new PointF[] { new(-51, -24), new(-39, -34.5f), new(-39, 34.5f) });
            foreach (var x in new[] { -9, 33 })
            {
                using var zero = new GraphicsPath();
                zero.AddLine(x - 13, 19, x - 13, -19);
                Quadratic(zero, x - 13, -34.5f, x, -34.5f);
                Quadratic(zero, x + 13, -34.5f, x + 13, -19);
                zero.AddLine(x + 13, -19, x + 13, 19);
                Quadratic(zero, x + 13, 34.5f, x, 34.5f);
                Quadratic(zero, x - 13, 34.5f, x - 13, 19);
                zero.CloseFigure();
                graphics.DrawPath(pen, zero);
            }
        }
        else
        {
            using var pen = RoundPen(Ink, 19);
            var digits = percent.ToString(CultureInfo.InvariantCulture);
            var left = digits.Length == 1 ? -20.3f : -49.3f;
            for (var i = 0; i < digits.Length; i++)
            {
                DrawDigit(graphics, digits[i], pen, left + i * 58, -36.22f, scale: .58f);
            }
        }

        if (charging)
        {
            Point[] bolt = [new(6, 51), new(-13, 75), new(-2, 75), new(-6, 94), new(14, 67), new(2, 67)];
            using var fill = new SolidBrush(Green);
            using var border = RoundPen(Green, 3);
            graphics.FillPolygon(fill, bolt);
            graphics.DrawPolygon(border, bolt);
        }
    }

    // Convert a quadratic segment from the artwork to the equivalent cubic.
    private static void Quadratic(GraphicsPath path, float cx, float cy, float x, float y)
    {
        var start = path.GetLastPoint();
        path.AddBezier(start.X, start.Y, (start.X + 2 * cx) / 3, (start.Y + 2 * cy) / 3,
            (x + 2 * cx) / 3, (y + 2 * cy) / 3, x, y);
    }

    // The clock and dial share the same 70 x 118 monoline figures.
    private static void DrawDigit(
        Graphics graphics, char digit, Pen ink, float x, float y, Pen? outline = null, float scale = 1)
    {
        using var path = new GraphicsPath();
        switch (digit)
        {
            case '0':
                path.AddBezier(0, 39, 0, 14, 13, 0, 35, 0);
                path.AddBezier(35, 0, 57, 0, 70, 14, 70, 39);
                path.AddBezier(70, 79, 70, 104, 57, 118, 35, 118);
                path.AddBezier(35, 118, 13, 118, 0, 104, 0, 79);
                path.CloseFigure();
                break;
            case '1':
                path.AddLine(11, 19, 37, 1);
                Quadratic(path, 40, -1, 40, 3);
                path.AddLine(40, 3, 40, 118);
                break;
            case '2':
                path.AddBezier(1, 29, 4, 11, 17, 0, 36, 0);
                path.AddBezier(36, 0, 56, 0, 69, 12, 69, 30);
                path.AddBezier(69, 30, 69, 43, 61, 54, 49, 66);
                path.AddLine(49, 66, 2, 113);
                Quadratic(path, -2, 118, 4, 118);
                path.AddLine(4, 118, 70, 118);
                break;
            case '3':
                path.AddLine(2, 0, 64, 0);
                Quadratic(path, 69, 0, 66, 4);
                path.AddLine(66, 4, 31, 47);
                path.AddBezier(31, 47, 56, 44, 70, 59, 70, 81);
                path.AddBezier(70, 81, 70, 102, 54, 118, 34, 118);
                Quadratic(path, 9, 118, 0, 96);
                break;
            case '4':
                path.AddLine(46, 0, 0, 76);
                Quadratic(path, -3, 81, 1, 81);
                path.AddLine(1, 81, 74, 81);
                path.StartFigure();
                path.AddLine(56, 39, 56, 118);
                break;
            case '5':
                path.AddLine(66, 0, 9, 0);
                path.AddLine(9, 0, 4, 54);
                path.AddBezier(4, 54, 30, 38, 70, 45, 70, 81);
                path.AddBezier(70, 81, 70, 102, 55, 118, 34, 118);
                Quadratic(path, 11, 118, 0, 97);
                break;
            case '6':
            case '9':
                path.AddBezier(60, 6, 54, 2, 47, 0, 39, 0);
                path.AddBezier(39, 0, 13, 0, 0, 20, 0, 55);
                path.AddBezier(0, 81, 0, 104, 14, 118, 35, 118);
                path.AddBezier(35, 118, 55, 118, 70, 102, 70, 82);
                path.AddBezier(70, 82, 70, 62, 56, 47, 36, 47);
                path.AddBezier(36, 47, 14, 47, 0, 62, 0, 82);
                if (digit == '9')
                {
                    using var flip = new Matrix(-1, 0, 0, -1, 70, 118);
                    path.Transform(flip);
                }
                break;
            case '7':
                path.AddLine(0, 0, 67, 0);
                Quadratic(path, 72, 0, 70, 5);
                path.AddLine(70, 5, 18, 118);
                break;
            case '8':
                path.AddBezier(35, 55, 15, 55, 4, 43, 4, 28);
                path.AddBezier(4, 28, 4, 11, 17, 0, 35, 0);
                path.AddBezier(35, 0, 53, 0, 66, 11, 66, 28);
                path.AddBezier(66, 28, 66, 43, 55, 55, 35, 55);
                path.CloseFigure();
                path.AddBezier(35, 55, 56, 55, 70, 68, 70, 86);
                path.AddBezier(70, 86, 70, 105, 55, 118, 35, 118);
                path.AddBezier(35, 118, 15, 118, 0, 105, 0, 86);
                path.AddBezier(0, 86, 0, 68, 14, 55, 35, 55);
                path.CloseFigure();
                break;
        }

        var state = graphics.Save();
        graphics.TranslateTransform(x, y);
        graphics.ScaleTransform(scale, scale);
        if (outline is not null)
        {
            graphics.DrawPath(outline, path);
        }
        graphics.DrawPath(ink, path);
        graphics.Restore(state);
    }

    public void Dispose()
    {
        if (disposed)
        {
            return;
        }

        disposed = true;
        _ = NativeMethods.DestroyWindow(hwnd);
    }
}

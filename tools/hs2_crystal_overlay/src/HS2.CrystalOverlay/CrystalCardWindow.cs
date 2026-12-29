using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using HS2.CrystalOverlay.Core;

namespace HS2_CrystalOverlay;

internal sealed class CrystalCardWindow : IDisposable
{
    private readonly nint hwnd;
    private Image? cachedArtwork;
    private string? cachedArtworkPath;
    private bool disposed;

    internal CrystalCardWindow(string caption = "HS2 crystal card")
    {
        var exStyle = (uint)(
            NativeMethods.WsExLayered |
            NativeMethods.WsExTransparent |
            NativeMethods.WsExToolWindow |
            NativeMethods.WsExNoActivate);
        hwnd = NativeMethods.CreateWindowEx(
            exStyle,
            "STATIC",
            caption,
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
                "Could not create the crystal card window.");
        }
    }

    internal bool HasScrollingText { get; private set; }

    internal static OverlayDeckPlan Plan(
        DisplayGeometry display,
        IReadOnlyList<OverlayCardLayoutRequest> requests,
        IReadOnlyList<OverlayItem> cards)
    {
        if (cards.Count == 0)
        {
            return CompositionPlanner.Plan(display, requests);
        }

        using var surface = new Bitmap(1, 1);
        using var graphics = Graphics.FromImage(surface);
        ConfigureGraphics(graphics);
        return CompositionPlanner.Plan(display, requests,
            (card, limit) => Measure(graphics, cards[card.SortOrder].Request, limit));
    }

    internal void RenderExact(
        OverlayItem item,
        PixelRect target,
        DateTimeOffset now,
        DateTimeOffset? notificationScrollStartedAt = null)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        using var bitmap = new Bitmap(target.Width, target.Height, PixelFormat.Format32bppPArgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            var elapsed = (now - (notificationScrollStartedAt ?? item.PublishedAt)).TotalSeconds;
            Paint(graphics, item.Request, target.Width, target.Height, elapsed);
        }

        LayeredWindowPresenter.Present(hwnd, bitmap, target, "crystal card window");
    }

    internal void MoveTo(PixelRect target)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        _ = NativeMethods.SetWindowPos(
            hwnd,
            NativeMethods.HwndTopmost,
            target.X,
            target.Y,
            target.Width,
            target.Height,
            NativeMethods.SwpNoActivate | NativeMethods.SwpShowWindow);
    }

    internal void Hide()
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        _ = NativeMethods.ShowWindow(hwnd, NativeMethods.SwHide);
    }

    private static void ConfigureGraphics(Graphics graphics)
    {
        graphics.CompositingMode = CompositingMode.SourceOver;
        graphics.CompositingQuality = CompositingQuality.HighQuality;
        graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
        graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
        graphics.SmoothingMode = SmoothingMode.AntiAlias;
        graphics.TextRenderingHint =
            System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
    }

    private static readonly Color Ink = Color.FromArgb(11, 52, 50);
    private static readonly Color Green = Color.FromArgb(0, 166, 80);
    private const int RightPadding = 40;
    private const int BodyLineHeight = 70;
    private const int ShortcutWidth = 250;

    private sealed record CardText(
        string Title, string Body, int Left = 168, int TitleSize = 63, int BodySize = 56,
        bool Bold = false, string? Timestamp = null, string? GameStart = null);

    private static CardText TextFor(OverlayRequest request)
    {
        var visual = request.Visual;
        var title = request.Title.ReplaceLineEndings(" ").Trim();
        var body = request.Body?.Trim() ?? "";
        switch (request.Kind)
        {
            case OverlayKind.MediaActive:
            case OverlayKind.MediaTrackChange:
                var expanded = request.Kind == OverlayKind.MediaTrackChange;
                var artist = string.Join(expanded ? "\n" : " · ",
                    new[] { visual?.TranslatedTitle, visual?.Subtitle }
                        .Where(text => !string.IsNullOrWhiteSpace(text))
                        .Distinct());
                return new(title, artist, expanded ? 203 : 168, expanded ? 66 : 63,
                    expanded ? 52 : 56);
            case OverlayKind.GameActive:
            case OverlayKind.GameSummary:
                return new(title, body, 203, 61, 44, Bold: true, GameStart: visual?.Meta);
            case OverlayKind.AiPending:
                return new(title.Length > 0 ? title : "等你选择", body, 154, 48, 42);
            case OverlayKind.DeviceOrNetwork:
                return new(title, body, BodySize: 48);
            default:
                var app = visual?.Subtitle?.Trim();
                if (title.Length == 0) title = string.IsNullOrEmpty(app) ? "手机通知" : app;
                // Longer app names do not fit the square source badge.
                if (app is { Length: > 4 } && !IsWeChat(app) &&
                    !title.Contains(app, StringComparison.OrdinalIgnoreCase))
                {
                    title = $"{title} · {app}";
                }
                return new(title, body, Timestamp: visual?.Meta);
        }
    }

    private static bool IsWeChat(string? app) =>
        app is "微信" or "com.tencent.mm" || string.Equals(app, "WeChat", StringComparison.OrdinalIgnoreCase);

    private static Font UiFont(float size, bool bold = false) =>
        new("Microsoft YaHei", size, bold ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Pixel);

    private static int WidthOf(Graphics graphics, string? text, Font font)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        using var format = StringFormat.GenericTypographic;
        return (int)Math.Ceiling(graphics.MeasureString(text, font, PointF.Empty, format).Width);
    }

    private static (int Width, int Height) Measure(Graphics graphics, OverlayRequest request, int limit)
    {
        if (request.Kind == OverlayKind.AiPending) return (limit, 266);
        if (request.Kind == OverlayKind.PhoneVerificationCode)
        {
            var code = request.Visual?.VerificationCode ?? request.Title;
            using var digits = CodeFont(code);
            return (WidthOf(graphics, code, digits) + 105, 178);
        }

        var text = TextFor(request);
        using var title = UiFont(text.TitleSize, true);
        using var body = UiFont(text.BodySize, text.Bold);
        using var time = UiFont(42, true);
        using var meta = UiFont(34, true);
        var titleWidth = WidthOf(graphics, text.Title, title);
        if (!string.IsNullOrEmpty(text.Timestamp))
        {
            titleWidth += WidthOf(graphics, text.Timestamp, time) + 42;
        }
        var bodyWidth = WidthOf(graphics, text.Body, body);
        var available = limit - text.Left - RightPadding;
        var height = request.Kind switch
        {
            OverlayKind.GameActive or OverlayKind.GameSummary => 192,
            OverlayKind.MediaTrackChange => 228,
            _ when text.Body.Length == 0 => 152,
            _ => 196,
        };
        if (!string.IsNullOrEmpty(text.GameStart))
        {
            var startWidth = WidthOf(graphics, text.GameStart, meta);
            bodyWidth = bodyWidth + 30 + startWidth;
            if (bodyWidth > available)
            {
                height = 244;
            }
        }
        else if (request.Kind != OverlayKind.GameSummary &&
            (bodyWidth > available || text.Body.Contains('\n') || text.Body.Contains('\r')))
        {
            height = 266;
        }

        var width = text.Left + Math.Max(titleWidth, bodyWidth) + RightPadding;
        return (Math.Clamp(width, 320, limit), height);
    }

    private static Font CodeFont(string code) =>
        UiFont(code.Length switch { <= 4 => 120, 5 => 114, 6 => 108, 7 => 100, _ => 92 }, true);

    private void Paint(Graphics graphics, OverlayRequest request, int width, int height, double elapsed)
    {
        ConfigureGraphics(graphics);
        graphics.Clear(Color.Transparent);
        HasScrollingText = false;
        DrawGlass(graphics, width, height);
        if (request.Kind == OverlayKind.PhoneVerificationCode)
        {
            var code = request.Visual?.VerificationCode ?? request.Title;
            using var font = CodeFont(code);
            using var digits = new SolidBrush(Ink);
            DrawCentered(graphics, code, font, digits, new RectangleF(0, 0, width, height));
            return;
        }

        var text = TextFor(request);
        DrawIcon(graphics, request, text, height);
        using var title = UiFont(text.TitleSize, true);
        using var body = UiFont(text.BodySize, text.Bold);
        using var inkTitle = new SolidBrush(Color.FromArgb(10, 57, 56));
        using var ink = new SolidBrush(Ink);
        var available = width - text.Left - RightPadding;
        var titleWidth = available;
        var question = request.Kind == OverlayKind.AiPending;
        var game = request.Kind is OverlayKind.GameActive or OverlayKind.GameSummary;
        var lines = game ? [] : Wrap(graphics, text.Body, body, available);
        var visible = Math.Min(NotificationBodyLayout.DefaultVisibleLines, lines.Count);
        var hint = request.QuestionNumber == 1;
        var baseline = question ? (visible == 1 && !hint ? height / 2f - 35 : 59 + (height - 218) * .45f) : game
            ? 84 + (height - 192) * .12f
            : visible == 0 ? height / 2f + 22
            : 82 + (height - (visible > 1 ? 266 : 196)) * .38f;
        var progress = MarqueeMotion.NotificationProgress(elapsed);

        if (request.QuestionNumber is { } number)
        {
            DrawQuestionShortcut(graphics, number, width - RightPadding, baseline, height - (visible == 1 ? 47 : 19));
            titleWidth -= ShortcutWidth + 18;
        }
        else if (!string.IsNullOrEmpty(text.Timestamp))
        {
            using var time = UiFont(42, true);
            var timeWidth = WidthOf(graphics, text.Timestamp, time);
            DrawAt(graphics, text.Timestamp, time, ink, width - RightPadding - timeWidth, baseline - 1);
            titleWidth -= timeWidth + 32;
        }
        var natural = question ? WidthOf(graphics, text.Title, title) : 0;
        using var fitted = natural > titleWidth ? UiFont(Math.Max(30, title.Size * titleWidth / natural), true) : null;
        DrawLine(graphics, text.Title, fitted ?? title, inkTitle, text.Left, baseline, titleWidth, progress);
        if (game)
        {
            DrawGameDetails(graphics, text, body, ink, available, height, progress);
        }
        else if (visible > 0)
        {
            var layout = question
                ? NotificationBodyLayout.Create(height, 0, baseline, visible == 1 ? 26 : 13, hint ? 49 : 12, 58, visible)
                : NotificationBodyLayout.Create(height, 0, baseline, 17, 7, BodyLineHeight, visible);
            var contentHeight = layout.LineHeight * lines.Count;
            HasScrollingText |= layout.ShouldScroll(contentHeight);
            var motion = SmoothHeldProgress(MarqueeMotion.SpeedUpHeldProgress(progress));
            var offset = layout.OffsetForProgress(motion, contentHeight);
            var state = graphics.Save();
            graphics.SetClip(new RectangleF(text.Left - 3, (float)layout.BodyTop,
                available + 6, (float)layout.ViewportHeight));
            var first = (int)(offset / layout.LineHeight);
            for (var i = first; i < Math.Min(first + visible + 1, lines.Count); i++)
            {
                var center = layout.BodyTop + (i + .5) * layout.LineHeight - offset;
                DrawAt(graphics, lines[i], body, ink, text.Left, (float)center + body.Size * (question ? .34f : .41f));
            }
            graphics.Restore(state);
        }
    }

    private static void DrawQuestionShortcut(Graphics graphics, int number, int right, float baseline, int hintBaseline)
    {
        var bounds = new RectangleF(right - ShortcutWidth, baseline - 42, ShortcutWidth, 48);
        using var pill = RoundedRectangle(bounds, 24);
        using var mint = new SolidBrush(Color.FromArgb(166, 215, 255, 232));
        using var edge = new Pen(Green, 2);
        using var label = UiFont(26, true);
        using var forest = new SolidBrush(Color.FromArgb(0, 85, 48));
        graphics.FillPath(mint, pill);
        graphics.DrawPath(edge, pill);
        DrawCentered(graphics, $"{number} · Ctrl+Win+F{number}", label, forest, bounds);
        if (number != 1) return;
        const string hint = "Shift+Win+F3 直达最新题";
        using var small = UiFont(27);
        using var gray = new SolidBrush(Color.FromArgb(45, 58, 58));
        DrawAt(graphics, hint, small, gray, right - WidthOf(graphics, hint, small), hintBaseline);
    }

    private void DrawGameDetails(Graphics graphics, CardText text, Font body, Brush ink,
        int available, int height, double progress)
    {
        using var meta = UiFont(34, true);
        var startWidth = WidthOf(graphics, text.GameStart, meta);
        var separate = startWidth > 0 && WidthOf(graphics, text.Body, body) + 30 + startWidth > available;
        DrawLine(graphics, text.Body, body, ink, text.Left, separate ? height / 2f + 29 : 155,
            available, progress);
        if (!string.IsNullOrEmpty(text.GameStart))
        {
            var left = separate ? text.Left : text.Left + available - startWidth;
            DrawLine(graphics, text.GameStart, meta, ink, left, separate ? height - 29 : 155,
                available, progress);
        }
    }

    private static List<string> Wrap(Graphics graphics, string body, Font font, int width)
    {
        var lines = new List<string>();
        if (body.Length == 0) return lines;
        using var format = StringFormat.GenericTypographic;
        var line = new SizeF(width, font.GetHeight(graphics) + 1);
        foreach (var paragraph in body.ReplaceLineEndings("\n").Split('\n'))
        {
            var remaining = paragraph.AsSpan();
            do
            {
                graphics.MeasureString(remaining, font, line, format, out var fit, out _);
                if (fit <= 0) fit = remaining.Length;
                if (fit < remaining.Length)
                {
                    var pause = remaining[..fit].LastIndexOfAny("，。！？；、");
                    if (pause >= fit * .7f) fit = pause + 1;
                }
                lines.Add(remaining[..fit].TrimEnd().ToString());
                remaining = remaining[fit..].TrimStart();
            } while (!remaining.IsEmpty);
        }
        return lines;
    }

    private void DrawLine(Graphics graphics, string text, Font font, Brush brush,
        float x, float baseline, int available, double progress)
    {
        var overflow = WidthOf(graphics, text, font) - available;
        if (overflow <= 0)
        {
            DrawAt(graphics, text, font, brush, x, baseline);
            return;
        }

        HasScrollingText = true;
        var state = graphics.Save();
        graphics.SetClip(new RectangleF(x - 2, baseline - font.Size, available + 4, font.Size * 1.3f));
        var offset = (float)MarqueeMotion.OffsetForLine(overflow, progress);
        DrawAt(graphics, text, font, brush, x - offset, baseline);
        graphics.Restore(state);
    }

    private static void DrawAt(Graphics graphics, string text, Font font, Brush brush, float x, float baseline)
    {
        using var family = font.FontFamily;
        using var format = StringFormat.GenericTypographic;
        var ascent = font.Size * family.GetCellAscent(font.Style) / family.GetEmHeight(font.Style);
        graphics.DrawString(text, font, brush, x, baseline - ascent, format);
    }

    private static void DrawCentered(Graphics graphics, string text, Font font, Brush brush, RectangleF bounds)
    {
        using var format = new StringFormat(StringFormat.GenericTypographic);
        format.Alignment = StringAlignment.Center;
        format.LineAlignment = StringAlignment.Center;
        graphics.DrawString(text, font, brush, bounds, format);
    }

    private static void DrawGlass(Graphics graphics, int width, int height)
    {
        var bounds = new RectangleF(1.3f, 1.3f, width - 2.6f, height - 2.6f);
        using var path = RoundedRectangle(bounds, 41);
        using var glass = new LinearGradientBrush(bounds, Color.White, Color.White, 26, true)
        {
            InterpolationColors = new ColorBlend
            {
                Colors = [Color.FromArgb(145, 255, 255, 248), Color.FromArgb(175, 255, 254, 245),
                    Color.FromArgb(153, 250, 255, 249)],
                Positions = [0, .64f, 1],
            },
        };
        graphics.FillPath(glass, path);
        using var rim = new LinearGradientBrush(bounds,
            Color.FromArgb(31, 255, 255, 255), Color.FromArgb(60, 255, 255, 250), 84);
        using var edge = new Pen(rim, 2.6f);
        graphics.DrawPath(edge, path);
    }

    private void DrawIcon(Graphics graphics, OverlayRequest request, CardText text, int height)
    {
        if (request.Kind is OverlayKind.GameActive or OverlayKind.GameSummary or
            OverlayKind.MediaActive or OverlayKind.MediaTrackChange)
        {
            var size = text.Left == 203 ? 150 : 124;
            var bounds = new RectangleF(size == 150 ? 21 : 24, (height - size) / 2f, size, size);
            if (TryDrawArtwork(graphics, request.Visual?.ArtworkPath, bounds)) return;
        }

        var state = graphics.Save();
        graphics.TranslateTransform((text.Left - 104) / 2f, (height - 104) / 2f);
        using var green = new SolidBrush(Green);
        if (request.Kind == OverlayKind.AiPending)
        {
            graphics.FillEllipse(green, 2, 2, 100, 100);
            using var stroke = new Pen(Color.White, 9) { StartCap = LineCap.Round, EndCap = LineCap.Round };
            graphics.DrawBezier(stroke, 33, 38, 33, 13, 83, 18, 69, 46);
            graphics.DrawLines(stroke, new Point[] { new(69, 46), new(52, 58), new(52, 64) });
            graphics.FillEllipse(Brushes.White, 47, 77, 10, 10);
        }
        else
        {
            var bounds = new RectangleF(0, 0, 104, 104);
            using var tile = RoundedRectangle(bounds, 25);
            using var wash = new LinearGradientBrush(bounds, Color.FromArgb(19, 185, 102),
                Green, LinearGradientMode.Vertical);
            graphics.FillPath(wash, tile);
            using var edge = new Pen(Color.FromArgb(50, Color.White), 2);
            graphics.DrawPath(edge, tile);
            DrawBadge(graphics, request, green, bounds);
        }
        graphics.Restore(state);
    }

    private static void DrawBadge(Graphics graphics, OverlayRequest request, Brush green, RectangleF bounds)
    {
        var glyph = request.Kind switch
        {
            OverlayKind.MediaActive or OverlayKind.MediaTrackChange => "\uE8D6",
            OverlayKind.GameActive or OverlayKind.GameSummary => "\uE7FC",
            OverlayKind.DeviceOrNetwork => request.EventId == "audio-device" ? "\uE767" : "\uE701",
            OverlayKind.PhoneCall => "\uE717",
            OverlayKind.PhoneTransfer => "\uE895",
            OverlayKind.PhoneConnection => "\uE8EA",
            _ => null,
        };
        if (glyph is not null)
        {
            using var symbols = new Font("Segoe MDL2 Assets", 61, GraphicsUnit.Pixel);
            DrawCentered(graphics, glyph, symbols, Brushes.White, bounds);
            return;
        }

        var app = request.Visual?.Subtitle?.Trim();
        if (IsWeChat(app))
        {
            graphics.FillEllipse(Brushes.White, 12, 15, 62, 50);
            graphics.FillPolygon(Brushes.White, new Point[] { new(19, 69), new(23, 54), new(36, 59) });
            using var border = new Pen(Green, 3.5f);
            graphics.FillEllipse(Brushes.White, 42, 43, 50, 42);
            graphics.DrawEllipse(border, 40.5f, 41.5f, 53, 45);
            graphics.FillPolygon(Brushes.White, new Point[] { new(86, 88), new(83, 74), new(72, 79) });
            foreach (var (x, y) in new[] { (33, 34), (54, 34), (59, 60), (75, 60) })
            {
                graphics.FillEllipse(green, x - 3, y - 3, 6, 6);
            }
        }
        else if (!string.IsNullOrEmpty(app) && app.Length <= 4 &&
            app != request.Title && app is not ("手机" or "邮件" or "邮箱" or "短信"))
        {
            using var font = UiFont(app.Length switch { 1 => 60, 2 => 39, _ => 34 }, true);
            var label = app.Length > 2 ? app.Insert(2, "\n") : app;
            DrawCentered(graphics, label, font, Brushes.White, bounds);
        }
        else
        {
            using var envelope = RoundedRectangle(new RectangleF(16, 26, 72, 52), 9);
            graphics.FillPath(Brushes.White, envelope);
            using var pen = new Pen(Green, 3.7f) { LineJoin = LineJoin.Round };
            graphics.DrawLines(pen, new Point[] { new(15, 31), new(52, 58), new(89, 31) });
            graphics.DrawLine(pen, 16, 74, 43, 52);
            graphics.DrawLine(pen, 88, 74, 61, 52);
        }
    }

    private bool TryDrawArtwork(
        Graphics graphics,
        string? path,
        RectangleF destination)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            return false;
        }

        var state = graphics.Save();
        try
        {
            if (!string.Equals(
                    path,
                    cachedArtworkPath,
                    StringComparison.OrdinalIgnoreCase))
            {
                using var source = Image.FromFile(path);
                var replacement = new Bitmap(source);
                cachedArtwork?.Dispose();
                cachedArtwork = replacement;
                cachedArtworkPath = path;
            }

            using var clip = RoundedRectangle(destination, 24);
            graphics.SetClip(clip);
            var image = cachedArtwork!;
            var size = Math.Min(image.Width, image.Height);
            var crop = new RectangleF((image.Width - size) / 2f, (image.Height - size) / 2f, size, size);
            graphics.DrawImage(image, destination, crop, GraphicsUnit.Pixel);
            graphics.ResetClip();
            using var edge = new Pen(
                Color.FromArgb(114, 229, 255, 255),
                1.2f);
            graphics.DrawPath(edge, clip);
            return true;
        }
        catch
        {
            cachedArtwork?.Dispose();
            cachedArtwork = null;
            cachedArtworkPath = null;
            return false;
        }
        finally
        {
            graphics.Restore(state);
        }
    }

    private static float SmoothHeldProgress(double value)
    {
        var progress = Math.Clamp(value, 0, 1);
        if (progress <= 0.16)
        {
            return 0;
        }

        if (progress >= 0.84)
        {
            return 1;
        }

        var normalized = (float)((progress - 0.16) / 0.68);
        return normalized * normalized * (3 - 2 * normalized);
    }

    private static GraphicsPath RoundedRectangle(
        RectangleF bounds,
        float radius)
    {
        var diameter = radius * 2;
        var path = new GraphicsPath();
        path.AddArc(bounds.Left, bounds.Top, diameter, diameter, 180, 90);
        path.AddArc(
            bounds.Right - diameter,
            bounds.Top,
            diameter,
            diameter,
            270,
            90);
        path.AddArc(
            bounds.Right - diameter,
            bounds.Bottom - diameter,
            diameter,
            diameter,
            0,
            90);
        path.AddArc(
            bounds.Left,
            bounds.Bottom - diameter,
            diameter,
            diameter,
            90,
            90);
        path.CloseFigure();
        return path;
    }

    public void Dispose()
    {
        if (disposed)
        {
            return;
        }

        disposed = true;
        cachedArtwork?.Dispose();
        cachedArtwork = null;
        cachedArtworkPath = null;
        _ = NativeMethods.DestroyWindow(hwnd);
    }
}

internal static class LayeredWindowPresenter
{
    internal static void Present(nint hwnd, Bitmap bitmap, PixelRect target, string windowName)
    {
        nint RequireHandle(nint handle, string operation) =>
            handle == 0 || handle == -1
                ? throw new InvalidOperationException($"{operation} failed for the {windowName}.")
                : handle;

        nint screenDc = 0, memoryDc = 0, hBitmap = 0, previous = 0;
        try
        {
            screenDc = RequireHandle(NativeMethods.GetDC(0), nameof(NativeMethods.GetDC));
            memoryDc = RequireHandle(
                NativeMethods.CreateCompatibleDC(screenDc), nameof(NativeMethods.CreateCompatibleDC));
            hBitmap = RequireHandle(bitmap.GetHbitmap(Color.FromArgb(0)), nameof(Bitmap.GetHbitmap));
            previous = RequireHandle(
                NativeMethods.SelectObject(memoryDc, hBitmap), nameof(NativeMethods.SelectObject));

            var destination = new NativeMethods.Point(target.X, target.Y);
            var size = new NativeMethods.Size(target.Width, target.Height);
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
                throw new InvalidOperationException($"Could not update the {windowName}.");
            }
        }
        finally
        {
            if (previous != 0)
            {
                _ = NativeMethods.SelectObject(memoryDc, previous);
            }
            if (hBitmap != 0)
            {
                _ = NativeMethods.DeleteObject(hBitmap);
            }
            if (memoryDc != 0)
            {
                _ = NativeMethods.DeleteDC(memoryDc);
            }
            if (screenDc != 0)
            {
                _ = NativeMethods.ReleaseDC(0, screenDc);
            }
        }

        _ = NativeMethods.SetWindowPos(
            hwnd,
            NativeMethods.HwndTopmost,
            target.X,
            target.Y,
            target.Width,
            target.Height,
            NativeMethods.SwpNoActivate | NativeMethods.SwpShowWindow);
        _ = NativeMethods.ShowWindow(hwnd, NativeMethods.SwShowNoActivate);
    }
}

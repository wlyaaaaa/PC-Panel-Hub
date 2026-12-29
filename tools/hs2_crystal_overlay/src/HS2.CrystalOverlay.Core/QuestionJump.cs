using System.Net;
using System.Net.Sockets;
using System.Text.Json;

namespace HS2.CrystalOverlay.Core;

public enum HotkeyModifier : uint { None = 0, Ctrl = 2, Shift = 4 }

public static class QuestionJump
{
    public static IReadOnlyList<(HotkeyModifier Modifier, int Key, int? Number)> Hotkeys { get; } =
        [(HotkeyModifier.Shift, 3, null), (HotkeyModifier.Ctrl, 1, 1),
         (HotkeyModifier.Ctrl, 2, 2), (HotkeyModifier.Ctrl, 3, 3)];

    public static async Task<Uri?> ResolveAsync(AiPendingQuestion question)
    {
        var page = question.PagePath;
        if (string.IsNullOrWhiteSpace(question.QuestionId) || string.IsNullOrWhiteSpace(page) ||
            !Path.IsPathFullyQualified(page) || Path.GetPathRoot(page) is not { Length: <= 3 } root ||
            !page.EndsWith(".html", StringComparison.OrdinalIgnoreCase) ||
            !Uri.TryCreate(page, UriKind.Absolute, out var file) || !file.IsFile || file.IsUnc ||
            new DriveInfo(root).DriveType == DriveType.Network || !File.Exists(page)) return null;

        var anchor = "#q-" + Uri.EscapeDataString(question.QuestionId);
        try
        {
            var path = Path.Combine(Path.ChangeExtension(page, "files"), "preview.json");
            using var preview = JsonDocument.Parse(File.ReadAllText(path));
            if (preview.RootElement.ValueKind == JsonValueKind.Object &&
                preview.RootElement.TryGetProperty("url", out var value) && value.ValueKind == JsonValueKind.String &&
                value.GetString() is { } url && url.StartsWith("http://127.0.0.1:", StringComparison.Ordinal) &&
                Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Host == "127.0.0.1" &&
                uri.UserInfo.Length == 0 && uri.Port > 0)
            {
                using var timeout = new CancellationTokenSource(400);
                using var client = new TcpClient();
                await client.ConnectAsync(IPAddress.Loopback, uri.Port, timeout.Token);
                return new Uri(uri.GetLeftPart(UriPartial.Query) + anchor);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException
            or SocketException or OperationCanceledException) { }
        return new Uri(file.AbsoluteUri + anchor);
    }
}

using System.Globalization;
using System.Text.RegularExpressions;

namespace HS2.CrystalOverlay.Core;

public sealed record SteamRunningGame(
    uint AppId,
    DateTimeOffset StartedAt,
    int ProcessId = 0);

public sealed record SteamGameMetadata(
    uint AppId,
    string Name,
    string? InstallDirectory);

public static partial class SteamGameProcessLogParser
{
    private static readonly string[] TimestampFormats =
    [
        "yyyy-MM-dd HH:mm:ss",
    ];

    public static IReadOnlyList<SteamRunningGame> Parse(
        string text,
        TimeZoneInfo sourceTimeZone,
        Func<int, DateTimeOffset?>? processStart = null,
        IReadOnlyList<SteamRunningGame>? previousGames = null)
    {
        ArgumentNullException.ThrowIfNull(sourceTimeZone);
        var running = new Dictionary<uint, (int Pid, DateTime Wall, DateTimeOffset? At)>();
        DateTimeOffset? previousTimestamp = null;
        using var reader = new StringReader(text);
        while (reader.ReadLine() is { } line)
        {
            DateTimeOffset? lineTimestamp = null;
            DateTime wall = default;
            var timestamp = Timestamp().Match(line);
            if (timestamp.Success &&
                TryTimestamp(
                    timestamp.Groups["time"].Value,
                    sourceTimeZone,
                    previousTimestamp,
                    out wall, out var parsedTimestamp))
            {
                lineTimestamp = parsedTimestamp;
                previousTimestamp = parsedTimestamp;
            }

            if (ClientStarted().IsMatch(line))
            {
                running.Clear();
                continue;
            }

            var added = Added().Match(line);
            if (added.Success &&
                wall != default &&
                int.TryParse(added.Groups["pid"].Value, out var pid) &&
                uint.TryParse(
                    added.Groups["app"].Value,
                    NumberStyles.None,
                    CultureInfo.InvariantCulture,
                    out var addedAppId))
            {
                running.TryAdd(addedAppId, (pid, wall, lineTimestamp));
                continue;
            }

            var removed = Removed().Match(line);
            if (removed.Success &&
                uint.TryParse(
                    removed.Groups["app"].Value,
                    NumberStyles.None,
                    CultureInfo.InvariantCulture,
                    out var removedAppId))
            {
                running.Remove(removedAppId);
            }
        }

        var games = new List<SteamRunningGame>();
        foreach (var (app, (pid, wallTime, fallback)) in running)
        {
            // A zone change cannot move a session already observed, even if its
            // first process was a launcher which has since exited.
            var prior = previousGames?.FirstOrDefault(game =>
                game.AppId == app && game.ProcessId == pid && game.StartedAt.DateTime == wallTime);
            if (prior is not null)
            {
                games.Add(prior);
                continue;
            }

            var start = fallback;
            if (processStart?.Invoke(pid) is { } created)
            {
                // Steam writes a zone-less clock, sometimes in the previous zone.
                // Match the process birth to a real offset, preserving Steam's
                // seconds and distinguishing both occurrences of a repeated hour.
                var offset = TimeSpan.FromMinutes(
                    Math.Round((wallTime - created.UtcDateTime).TotalMinutes / 15) * 15);
                if (offset.Duration() <= TimeSpan.FromHours(14))
                {
                    var candidate = new DateTimeOffset(wallTime, offset);
                    if ((candidate - created).Duration() <= TimeSpan.FromMinutes(2))
                        start = candidate;
                }
            }
            if (start is { } at)
                games.Add(new SteamRunningGame(app, at, pid));
        }
        return games
            .OrderByDescending(game => game.StartedAt)
            .ThenBy(game => game.AppId)
            .ToArray();
    }

    private static bool TryTimestamp(
        string value,
        TimeZoneInfo sourceTimeZone,
        DateTimeOffset? previousTimestamp,
        out DateTime wall,
        out DateTimeOffset result)
    {
        result = default;
        if (!DateTime.TryParseExact(
                value,
                TimestampFormats,
                CultureInfo.InvariantCulture,
                DateTimeStyles.None,
                out wall))
        {
            return false;
        }

        var parsed = DateTime.SpecifyKind(wall, DateTimeKind.Unspecified);
        if (sourceTimeZone.IsInvalidTime(parsed))
        {
            return false;
        }

        if (sourceTimeZone.IsAmbiguousTime(parsed))
        {
            var candidates = sourceTimeZone
                .GetAmbiguousTimeOffsets(parsed)
                .Select(offset => new DateTimeOffset(parsed, offset))
                .OrderBy(candidate => candidate.UtcTicks)
                .ToArray();
            if (previousTimestamp is not null)
            {
                foreach (var candidate in candidates)
                {
                    if (candidate.UtcTicks >= previousTimestamp.Value.UtcTicks)
                    {
                        result = candidate;
                        return true;
                    }
                }
            }

            result = candidates[0];
            return true;
        }

        result = new DateTimeOffset(
            parsed,
            sourceTimeZone.GetUtcOffset(parsed));
        return true;
    }

    [GeneratedRegex(
        @"^\[(?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\]",
        RegexOptions.CultureInvariant)]
    private static partial Regex Timestamp();

    [GeneratedRegex(
        @"^\[(?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] Client version:",
        RegexOptions.CultureInvariant)]
    private static partial Regex ClientStarted();

    [GeneratedRegex(
        @"^\[(?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] AppID (?<app>\d+) adding PID (?<pid>\d+)",
        RegexOptions.CultureInvariant)]
    private static partial Regex Added();

    [GeneratedRegex(
        @"^\[(?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] Remove (?<app>\d+) from running list",
        RegexOptions.CultureInvariant)]
    private static partial Regex Removed();
}

public static class SteamGameDisplay
{
    public static string FormatStartMeta(DateTimeOffset startedAt) =>
        $"启动于 {GlanceClock.FormatChinaTime(startedAt)} · UTC+8";
}

public static partial class SteamManifestParser
{
    public static SteamGameMetadata? Parse(string text)
    {
        var fields = new Dictionary<string, string>(
            StringComparer.OrdinalIgnoreCase);
        foreach (Match match in Field().Matches(text))
        {
            fields[match.Groups["key"].Value] =
                Unescape(match.Groups["value"].Value);
        }

        if (!fields.TryGetValue("appid", out var appText) ||
            !uint.TryParse(
                appText,
                NumberStyles.None,
                CultureInfo.InvariantCulture,
                out var appId) ||
            !fields.TryGetValue("name", out var name) ||
            string.IsNullOrWhiteSpace(name))
        {
            return null;
        }

        fields.TryGetValue("installdir", out var installDirectory);
        return new SteamGameMetadata(
            appId,
            name.Trim(),
            string.IsNullOrWhiteSpace(installDirectory)
                ? null
                : installDirectory.Trim());
    }

    private static string Unescape(string value) =>
        value.Replace(
                @"\\",
                @"\",
                StringComparison.Ordinal)
            .Replace(
                "\\\"",
                "\"",
                StringComparison.Ordinal);

    [GeneratedRegex(
        @"(?m)^\s*""(?<key>appid|name|installdir)""\s*""(?<value>(?:\\.|[^""])*)""\s*$",
        RegexOptions.CultureInvariant | RegexOptions.IgnoreCase)]
    private static partial Regex Field();
}

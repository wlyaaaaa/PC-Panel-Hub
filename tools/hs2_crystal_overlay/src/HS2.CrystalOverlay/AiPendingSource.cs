using System.Buffers;
using System.Text.Json;
using HS2.CrystalOverlay.Core;

namespace HS2_CrystalOverlay;

internal sealed class AiPendingSource(string settingsPath, Action<string> log, Func<DateTimeOffset>? utcNow = null)
{
    private sealed record Entry(string Id, string Title, string Detail, DateTimeOffset At,
        DateTimeOffset From = default, DateTimeOffset? Until = null, string? Page = null, string? Key = null);
    private sealed record Batch(DateTime Stamp, DateTime RelatedStamp, DateTime PageStamp, Entry[] Entries,
        string? Page, DateTime BindingStamp);

    private Dictionary<string, Batch> batches = [];
    private HashSet<string> failures = [];
    private JsonElement config;
    private FileInfo[] bindings = [];
    private HashSet<string>? previous;

    internal IReadOnlyList<AiPendingQuestion> Read()
    {
        var lastFailures = failures;
        failures = [];
        Dictionary<string, Batch> next = [];
        config = TryRead("settings", () =>
        {
            using var settings = Open(settingsPath);
            return settings.RootElement.Clone();
        }, config);
        if (config.ValueKind == JsonValueKind.Undefined) return [];
        string state = Text(config, "stateDirectory"), directory = Text(config, "reportsDirectory");
        var roots = Path.Combine(state, "ai-root-turns.json");
        var chats = Path.Combine(state, "cockpit-notify.json");
        var registry = Text(config, "registry");
        List<Entry> all = [];
        all.AddRange(Collect("chat", chats, old =>
        {
            var rootStamp = Stamp(roots);
            return rootStamp == default ? null : Load(old, chats, rootStamp, () => Chats(chats, roots));
        }));
        var choices = Collect("registry", registry, old => Load(old, registry, default, () => Choices(registry)));
        // Registry answers are authoritative even if a page supplying question text is locked.
        Dictionary<string, string> details = [];
        foreach (var group in choices.Where(q => q.Page != null && q.Detail.Length == 0).GroupBy(q => q.Page!))
        {
            var texts = Collect("report", group.Key, old => Load(old, group.Key, next[registry].Stamp, () =>
            {
                var html = ReadHtml(group.Key);
                return group.Select(q => q with { Detail = Field(html, q.Key!, "ask") });
            }));
            foreach (var text in texts) details[text.Id] = text.Detail;
        }
        foreach (var q in choices)
            all.Add(q.Detail.Length > 0 ? q : q with { Detail = details.GetValueOrDefault(q.Id, "") });

        bindings = TryRead("directory", () =>
        {
            try { return directory.Length == 0 ? [] : new DirectoryInfo(directory).GetFiles("live-*.path"); }
            catch (DirectoryNotFoundException) { return []; }
        }, bindings);
        foreach (var binding in bindings)
            all.AddRange(Collect("live", binding.FullName, old =>
            {
                var stamp = binding.LastWriteTimeUtc;
                var page = old?.BindingStamp == stamp ? old.Page! : File.ReadAllText(binding.FullName).Trim();
                if (page.Length == 0 || !Path.HasExtension(page)) throw new FormatException();
                var folder = Path.ChangeExtension(page, "files");
                var file = Path.Combine(folder, "live.json");
                var answers = Path.Combine(folder, "answers.json");
                var receipt = Stamp(answers);
                return Load(old, file, receipt, () => LivePage(file, page, receipt == default ? null : answers),
                    page, stamp);
            }));
        batches = next;
        var now = utcNow?.Invoke() ?? DateTimeOffset.UtcNow;
        var current = all.Where(q => q.From <= now && (q.Until == null || q.Until > now))
            .Where(q => q.Detail.Length > 0).OrderByDescending(q => q.At).DistinctBy(q => q.Id)
            .Select(q => new AiPendingQuestion(q.Id, q.Title, q.Detail, previous?.Contains(q.Id) == false,
                q.Page, q.Key)).ToArray();
        previous = current.Select(q => q.Id).ToHashSet();
        return current;

        Entry[] Collect(string kind, string key, Func<Batch?, Batch?> read)
        {
            var old = batches.GetValueOrDefault(key);
            var batch = TryRead(kind, () => read(old), old);
            if (batch == null) return [];
            next[key] = batch;
            return batch.Entries;
        }

        T TryRead<T>(string kind, Func<T> read, T fallback)
        {
            try { return read(); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException
                or FormatException or ArgumentException or InvalidOperationException or NotSupportedException)
            {
                var message = $"Pending {kind}: {ex.GetType().Name}";
                if (failures.Add(message) && !lastFailures.Contains(message)) log(message);
                return fallback;
            }
        }
    }

    internal static async Task<Uri?> ResolvePendingAsync(AiPendingQuestion question, string settingsPath)
    {
        // Preview resolution can wait for a socket. Check the original identity
        // afterwards, bypassing both timestamp reuse and last-good batches.
        var target = await QuestionJump.ResolveAsync(question);
        if (target == null || question.PagePath is not { } page) return null;
        using var settings = Open(settingsPath);
        IEnumerable<Entry> entries;
        if (question.Id.StartsWith("live:", StringComparison.Ordinal))
        {
            var directory = Text(settings.RootElement, "reportsDirectory");
            if (!Directory.EnumerateFiles(directory, "live-*.path").Any(binding =>
            {
                try { return File.ReadAllText(binding).Trim() == page; }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return false; }
            })) return null;
            var folder = Path.ChangeExtension(page, "files");
            var answers = Path.Combine(folder, "answers.json");
            entries = LivePage(Path.Combine(folder, "live.json"), page, Stamp(answers) == default ? null : answers);
        }
        else
        {
            entries = Choices(Text(settings.RootElement, "registry"));
        }
        var now = DateTimeOffset.UtcNow;
        return entries.Any(entry => entry.Id == question.Id && entry.Key == question.QuestionId &&
            entry.Page == page && entry.From <= now && (entry.Until == null || entry.Until > now))
            ? target : null;
    }

    private static DateTime Stamp(string file)
    {
        // Unlike File.Exists, a timestamp query distinguishes access failures from missing files.
        var stamp = file.Length == 0 ? default : File.GetLastWriteTimeUtc(file);
        return stamp == DateTime.FromFileTimeUtc(0) ? default : stamp;
    }

    private static Batch? Load(Batch? old, string file, DateTime related, Func<IEnumerable<Entry>> read,
        string? page = null, DateTime binding = default)
    {
        var stamp = Stamp(file);
        var html = page == null ? default : Stamp(page);
        if (stamp == default || page != null && html == default) return null;
        if (old != null && old.Stamp == stamp && old.RelatedStamp == related && old.PageStamp == html &&
            old.BindingStamp == binding && old.Page == page) return old;
        return new(stamp, related, html, read().ToArray(), page, binding);
    }

    // Only the current, unarchived root turn can confirm a notification is still a question.
    private static IEnumerable<Entry> Chats(string file, string roots)
    {
        using var snapshot = Open(roots);
        using var waits = Waits(file, out var replies);
        using var partial = replies;
        foreach (var row in ArrayOf(snapshot.RootElement, "rows"))
        {
            string session = Text(row, "id"), turn = Text(row, "turn_id");
            var wait = Get(waits.RootElement, session);
            var at = Time(wait, "finished_at");
            bool tool = Text(wait, "wait_kind") == "tool";
            if (Text(wait, "action") != "wait" || Text(row, "source") != "manual" ||
                Text(row, "status") is "failed" or "stopped" or "quota_exhausted" or "login_failed" ||
                session.StartsWith("antigravity:") && !Set(wait, "owner_lifecycle") ||
                at == null || Time(row, "_turn_started") > at ||
                Time(row, "observed_at") is not { } observed) continue;
            var askedTurn = Text(wait, "turn_id");
            bool same = turn.Length > 0 && turn == askedTurn;
            if (!same && Time(row, "last_activity_at") > at || tool && Text(row, "status") == "done") continue;
            var id = Text(wait, "question_id");
            // Keep blank slots for reply indexing. Only legacy waits use blank
            // lines as separators, since one question can span several paragraphs.
            string[] questions = !tool ? [Text(wait, "question")] :
                Get(wait, "question_blocks") is { ValueKind: JsonValueKind.Array } blocks
                    ? blocks.EnumerateArray().Select(block => block.ToString()).ToArray()
                    : Text(wait, "full_text").ReplaceLineEndings("\n").Split("\n\n");
            var answered = Get(Get(partial.RootElement, session), id);
            if (int.TryParse(Text(wait, "question_count"), out var count) && count != questions.Length)
                questions = [Text(wait, "full_text")];
            for (int i = 0; i < questions.Length; i++)
                if (!string.IsNullOrWhiteSpace(questions[i]) &&
                    (Time(answered, i.ToString()) is not { } reply || reply < at))
                    yield return new($"chat:{session}:{askedTurn}:{id}:{i}", Text(wait, "chat_title", "title"), questions[i].Trim(),
                        at.Value, Until: observed.AddMinutes(20));
        }
    }

    // The notifier rewrites its delivery history every few seconds. Read just the two
    // current question maps near the end, expanding the window as their size changes.
    private static JsonDocument Waits(string path, out JsonDocument replies)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        for (int window = 256 * 1024; ; window *= 2)
        {
            int size = (int)Math.Min(stream.Length, window);
            var buffer = ArrayPool<byte>.Shared.Rent(size);
            try
            {
                stream.Seek(-size, SeekOrigin.End);
                stream.ReadExactly(buffer.AsSpan(0, size));
                int open = buffer.AsSpan(0, size).LastIndexOf("\"open_ai_waits\""u8);
                int partial = buffer.AsSpan(0, size).LastIndexOf("\"ai_partial_replies\""u8);
                if (size < stream.Length && (open < 0 || partial < 0)) continue;
                if (open < 0 || partial < 0)
                {
                    // Only a complete document can confirm a map is absent.
                    var document = new Utf8JsonReader(buffer.AsSpan(0, size));
                    while (document.Read()) { }
                }
                replies = Map(partial);
                try { return Map(open); }
                catch { replies.Dispose(); throw; }
                JsonDocument Map(int start)
                {
                    if (start < 0) return JsonDocument.Parse("{}");
                    var tail = buffer.AsSpan(start, size - start);
                    int colon = tail.IndexOf((byte)':');
                    if (colon < 0) throw new JsonException();
                    var reader = new Utf8JsonReader(tail[(colon + 1)..]);
                    return JsonDocument.ParseValue(ref reader);
                }
            }
            finally { ArrayPool<byte>.Shared.Return(buffer); }
        }
    }

    private static IEnumerable<Entry> Choices(string path)
    {
        // The registry also contains years of closed items. Reuse the parser's buffers
        // for each item instead of building a second copy of the entire history.
        List<Entry> active = [];
        using var stream = ReadFile(path);
        var bytes = new byte[stream.Length];
        stream.ReadExactly(bytes);
        var reader = new Utf8JsonReader(bytes);
        while (reader.Read() && !(reader.TokenType == JsonTokenType.PropertyName &&
            reader.CurrentDepth == 1 && reader.ValueTextEquals("items"u8))) { }
        if (!reader.Read() || reader.TokenType != JsonTokenType.StartArray) throw new JsonException();
        while (reader.Read() && reader.TokenType == JsonTokenType.StartObject)
        {
            using var document = JsonDocument.ParseValue(ref reader);
            var item = document.RootElement;
            if (Text(item, "status") is not ("pending" or "failed") || Text(item, "who") != "user" ||
                Text(item, "owner_kind") != "choose" || Set(item, "closed") || Set(item, "verifying") ||
                Set(item, "handed_to_ai") || Text(item, "id").StartsWith("ai-wait-")) continue;
            var at = Time(item, "first_registered_at") ?? default;
            var from = new[] { "visible_after", "deferred_until", "snoozed_until" }.Max(k => Time(item, k)) ?? default;
            var title = Text(item, "report_title", "conversation_title", "project");
            Entry Question(string key, string text) =>
                new($"choice:{Text(item, "id")}:{key}", title, text, at, from, Time(item, "expires_at"));
            var list = ArrayOf(item, "questions").ToDictionary(q => Text(q, "id"), q => Text(q, "text"));
            if (Text(item, "source") == "report-page")
            {
                var states = Get(Get(item, "report"), "questions");
                if (states.ValueKind != JsonValueKind.Object) continue;
                var stems = Get(Get(item, "delivery_origin"), "question_text_by_id");
                // PC-only and multi-select reports can register just the question IDs.
                var page = Text(item, "report_path");
                foreach (var q in states.EnumerateObject())
                {
                    if (Set(q.Value, "answered_at") || Set(q.Value, "handled_at")) continue;
                    var text = list.GetValueOrDefault(q.Name) ?? Text(stems, q.Name);
                    var entry = Question(q.Name, text);
                    active.Add(page.Length > 0 && !page.StartsWith(@"\\")
                        ? entry with { Page = page, Key = q.Name } : entry);
                }
            }
            else if (list.Count == 0) active.Add(Question("", Text(item, "plain_title", "title")));
            else foreach (var q in list) active.Add(Question(q.Key, q.Value));
        }
        while (reader.Read()) { } // Don't commit a truncated registry after the last item.
        return active;
    }

    private static IEnumerable<Entry> LivePage(string path, string page, string? answers)
    {
        using var live = Open(path);
        var data = live.RootElement;
        var meta = Get(data, "live_metadata");
        if (Text(meta, "project_status") != "active") yield break;
        using var receipt = answers == null ? null : Open(answers);
        string report = Text(data, "report_id");
        var submitted = receipt != null && Text(receipt.RootElement, "report_id") == report
            ? Get(receipt.RootElement, "submitted") : default;
        string? html = null;
        foreach (var block in ArrayOf(data, "blocks").Where(b => Text(b, "type") == "questions"))
        foreach (var question in ArrayOf(block, "items"))
        {
            if (Set(question, "settled")) continue;
            var key = Text(question, "id");
            var answer = Get(submitted, key);
            var revision = Field(html ??= ReadHtml(page), key, "answer-revision");
            if (revision.Length == 0 || AnswerApplies(meta, question, answer, revision)) continue;
            yield return new($"live:{report}:{key}:{revision}", Text(data, "title"), Text(question, "ask", "title"),
                Time(question, "added_at") ?? Time(meta, "updated_at") ?? default, Page: page, Key: key);
        }
    }

    // Match the live page: edits only reopen a submitted answer when the owner
    // must choose again or one of their selected values is no longer available.
    private static bool AnswerApplies(JsonElement meta, JsonElement question, JsonElement answer, string revision)
    {
        if (!Set(answer, "id")) return false;
        var source = Text(answer, "revision");
        if (source == revision || Set(answer, "reviewed")) return true;
        var previous = Get(Get(Get(meta, "question_versions"), Text(question, "id")), source);
        var reselect = Text(question, "reselect");
        if (reselect.Length > 0 && reselect != Text(previous, "reselect")) return false;
        var values = ArrayOf(question, "options").Select(o => Text(o, "value"))
            .Concat(ArrayOf(question, "pills").Select(p => p.ToString()));
        return ArrayOf(answer, "values").All(v => values.Contains(v.ToString()));
    }

    private static string ReadHtml(string page)
    {
        var html = File.ReadAllText(page);
        var end = html.LastIndexOf('>');
        if (end < 0 || html.LastIndexOf('<') > end ||
            html.Contains("<html", StringComparison.OrdinalIgnoreCase)
            && !html.Contains("</html>", StringComparison.OrdinalIgnoreCase)) throw new FormatException();
        return html;
    }

    private static string Field(string html, string key, string field)
    {
        int offset = html.LastIndexOf($"data-q=\"{key}\"", StringComparison.Ordinal);
        if (offset < 0) return "";
        var end = html.IndexOf('>', offset);
        if (end < 0) throw new FormatException();
        var tag = html.AsSpan(offset, end - offset);
        var prefix = $" data-{field}=\"";
        int index = tag.IndexOf(prefix);
        if (index < 0 || tag.Contains('<')) throw new FormatException();
        var value = tag[(index + prefix.Length)..];
        var quote = value.IndexOf('"');
        if (quote < 0) throw new FormatException();
        return System.Net.WebUtility.HtmlDecode(value[..quote].ToString());
    }

    private static FileStream ReadFile(string path) =>
        new(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
    private static JsonDocument Open(string path)
    {
        using var file = ReadFile(path);
        return JsonDocument.Parse(file);
    }
    private static JsonElement Get(JsonElement row, string key) =>
        row.ValueKind == JsonValueKind.Object && row.TryGetProperty(key, out var value) ? value : default;
    private static IEnumerable<JsonElement> ArrayOf(JsonElement row, string key) =>
        Get(row, key) is { ValueKind: JsonValueKind.Array } array ? array.EnumerateArray() : [];
    private static string Text(JsonElement row, params ReadOnlySpan<string> keys)
    {
        foreach (var key in keys)
            if (Get(row, key).ToString().Trim() is { Length: > 0 } text) return text;
        return "";
    }
    private static bool Set(JsonElement row, string key) =>
        Get(row, key).ValueKind is not (JsonValueKind.Null or JsonValueKind.Undefined or JsonValueKind.False);
    private static DateTimeOffset? Time(JsonElement row, string key) =>
        DateTimeOffset.TryParse(Text(row, key), out var time) ? time : null;
}

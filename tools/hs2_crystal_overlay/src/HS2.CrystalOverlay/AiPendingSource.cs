using System.Buffers;
using System.Text.Json;
using HS2.CrystalOverlay.Core;

namespace HS2_CrystalOverlay;

internal sealed class AiPendingSource
{
    private sealed record Entry(string Id, string Title, string Detail, DateTimeOffset At,
        DateTimeOffset From = default, DateTimeOffset? Until = null);
    private sealed record Batch(DateTime Stamp, DateTime RelatedStamp, DateTime PageStamp, Entry[] Entries);

    private readonly Dictionary<string, Batch> batches = [];
    private readonly Dictionary<string, (DateTime Stamp, string Path)> bindings = [];
    private HashSet<string>? previous;

    internal IReadOnlyList<AiPendingQuestion> Read()
    {
        using var settings = Open(Path.Combine(AppContext.BaseDirectory, "..", "ai-pending.json"));
        var config = settings.RootElement;
        string state = Text(config, "stateDirectory"), directory = Text(config, "reportsDirectory");
        var roots = Path.Combine(state, "ai-root-turns.json");
        List<Entry> all = [];
        Collect(Path.Combine(state, "cockpit-notify.json"), roots, path => Chats(path, roots));
        Collect(Text(config, "registry"), null, Choices);
        if (Directory.Exists(directory))
        {
            foreach (var binding in new DirectoryInfo(directory).EnumerateFiles("live-*.path"))
            {
                if (!bindings.TryGetValue(binding.Name, out var page) || page.Stamp != binding.LastWriteTimeUtc)
                    bindings[binding.Name] = page = (binding.LastWriteTimeUtc, File.ReadAllText(binding.FullName).Trim());
                var folder = Path.ChangeExtension(page.Path, "files");
                var answers = Path.Combine(folder, "answers.json");
                Collect(Path.Combine(folder, "live.json"), answers, path => LivePage(path, page.Path, answers),
                    File.GetLastWriteTimeUtc(page.Path));
            }
        }

        var now = DateTimeOffset.UtcNow;
        var current = all.Where(q => q.From <= now && (q.Until == null || q.Until > now))
            .Where(q => q.Detail.Length > 0).OrderByDescending(q => q.At).DistinctBy(q => q.Id)
            .Select(q => new AiPendingQuestion(q.Id, q.Title, q.Detail, previous?.Contains(q.Id) == false)).ToArray();
        previous = current.Select(q => q.Id).ToHashSet();
        return current;

        void Collect(string file, string? related, Func<string, IEnumerable<Entry>> read, DateTime page = default)
        {
            if (!File.Exists(file)) return;
            var stamp = File.GetLastWriteTimeUtc(file);
            var other = related == null ? default : File.GetLastWriteTimeUtc(related);
            if (!batches.TryGetValue(file, out var batch) || batch.Stamp != stamp ||
                batch.RelatedStamp != other || batch.PageStamp != page)
                batches[file] = batch = new(stamp, other, page, read(file).ToArray());
            all.AddRange(batch.Entries);
        }
    }

    // Only the current, unarchived root turn can confirm a notification is still a question.
    private static IEnumerable<Entry> Chats(string file, string roots)
    {
        if (!File.Exists(roots)) yield break;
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
                replies = Map(partial);
                return Map(open);
                JsonDocument Map(int start)
                {
                    if (start < 0) return JsonDocument.Parse("{}");
                    var tail = buffer.AsSpan(start, size - start);
                    var reader = new Utf8JsonReader(tail[(tail.IndexOf((byte)':') + 1)..]);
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
                string? html = null;
                foreach (var q in states.EnumerateObject())
                {
                    if (Set(q.Value, "answered_at") || Set(q.Value, "handled_at")) continue;
                    var text = list.GetValueOrDefault(q.Name) ?? Text(stems, q.Name);
                    if (text.Length == 0 && !page.StartsWith(@"\\") && File.Exists(page))
                        text = Field(html ??= File.ReadAllText(page), q.Name, "ask");
                    active.Add(Question(q.Name, text));
                }
            }
            else if (list.Count == 0) active.Add(Question("", Text(item, "plain_title", "title")));
            else foreach (var q in list) active.Add(Question(q.Key, q.Value));
        }
        return active;
    }

    private static IEnumerable<Entry> LivePage(string path, string page, string answers)
    {
        using var live = Open(path);
        var data = live.RootElement;
        var meta = Get(data, "live_metadata");
        if (Text(meta, "project_status") != "active" || !File.Exists(page)) yield break;
        using var receipt = File.Exists(answers) ? Open(answers) : null;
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
            var revision = Field(html ??= File.ReadAllText(page), key, "answer-revision");
            if (revision.Length == 0 || AnswerApplies(meta, question, answer, revision)) continue;
            yield return new($"live:{report}:{key}:{revision}", Text(data, "title"), Text(question, "ask", "title"),
                Time(question, "added_at") ?? Time(meta, "updated_at") ?? default);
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

    private static string Field(string html, string key, string field)
    {
        int offset = html.LastIndexOf($"data-q=\"{key}\"", StringComparison.Ordinal);
        if (offset < 0) return "";
        var tag = html.AsSpan(offset, html.IndexOf('>', offset) - offset);
        var prefix = $" data-{field}=\"";
        int index = tag.IndexOf(prefix);
        if (index < 0) return "";
        var value = tag[(index + prefix.Length)..];
        return System.Net.WebUtility.HtmlDecode(value[..value.IndexOf('"')].ToString());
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

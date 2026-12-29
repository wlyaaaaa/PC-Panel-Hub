using System.Text.Json;
using HS2_CrystalOverlay;

namespace HS2.CrystalOverlay.Tests;

public sealed class AiPendingSourceTests : IDisposable
{
    private readonly DirectoryInfo folder = Directory.CreateTempSubdirectory("hs2-");
    private readonly List<string> log = [];
    private readonly AiPendingSource source;
    private DateTime stamp = DateTime.UtcNow.AddDays(-1);
    private DateTimeOffset now = DateTimeOffset.UtcNow;

    public AiPendingSourceTests()
    {
        Write("settings.json", JsonSerializer.Serialize(new
        {
            stateDirectory = folder.FullName, registry = FilePath("registry.json"), reportsDirectory = folder.FullName
        }));
        source = new(FilePath("settings.json"), log.Add, () => now);
    }

    public void Dispose() => folder.Delete(true);
    private string FilePath(string name) => Path.Combine(folder.FullName, name);

    private void Write(string name, string content, DateTime? time = null)
    {
        var path = FilePath(name);
        File.WriteAllText(path, content);
        stamp = stamp.AddSeconds(1);
        File.SetLastWriteTimeUtc(path, time ?? stamp);
    }

    private void Page(string name, params string[] questions)
    {
        Directory.CreateDirectory(FilePath(name + ".files"));
        Write($"live-{name}.path", FilePath(name + ".html"));
        Write($"{name}.files/live.json", JsonSerializer.Serialize(new
        {
            report_id = name, title = "private title", live_metadata = new { project_status = "active" },
            blocks = new[] { new { type = "questions", items = questions.Select(id => new { id, ask = "private " + id }) } }
        }));
        Write(name + ".html", "<html>" + string.Concat(questions.Select(id =>
            $"<div data-q=\"{id}\" data-answer-revision=\"1\"></div>")) + "</html>");
        Write($"{name}.files/answers.json", JsonSerializer.Serialize(new { report_id = name, submitted = new { } }));
    }

    [Theory]
    [InlineData("live-a.path", true)]
    [InlineData("a.files/answers.json", true)]
    [InlineData("a.html", true)]
    [InlineData("a.files/live.json", false)]
    [InlineData("a.html", false)]
    public void BrokenPageKeepsBaselineWhileOtherPageOpensAndCloses(string broken, bool locked)
    {
        Page("a", "old");
        Page("b");
        Assert.False(Assert.Single(source.Read()).IsNew);
        Page("a", "old", "later");
        Page("b", "other");
        var good = File.ReadAllText(FilePath(broken));
        if (!locked) Write(broken, good[..(good.LastIndexOf("later", StringComparison.Ordinal) + 5)]);
        var failedTime = File.GetLastWriteTimeUtc(FilePath(broken));
        using (locked ? File.Open(FilePath(broken), FileMode.Open, FileAccess.Read, FileShare.None) : null)
        {
            var active = source.Read();
            Assert.Equal(2, active.Count);
            Assert.Contains(active, q => q.Detail == "private old" && !q.IsNew);
            Assert.Contains(active, q => q.Detail == "private other" && q.IsNew);
            Write("b.files/answers.json", """{"report_id":"b","submitted":{"other":{"id":"other","revision":"1"}}}""");
            Assert.Equal("private old", Assert.Single(source.Read()).Detail);
            Assert.Matches(@"^Pending live: (IO|JsonReader|Json|Format)Exception$", Assert.Single(log));
        }
        // Repair without advancing the failed timestamp. A failed attempt must never be cached.
        if (!locked) Write(broken, good, failedTime);
        Assert.Equal("private later", Assert.Single(source.Read(), q => q.IsNew).Detail);
        Assert.All(source.Read(), q => Assert.False(q.IsNew));
        File.Delete(FilePath("live-a.path"));
        Assert.Empty(source.Read());
    }

    [Fact]
    public void UnreadableRegistryAndChatExpireOrDisappearIndependently()
    {
        var roots = "ai-root-turns.json";
        var waits = "cockpit-notify.json";
        Write(roots, JsonSerializer.Serialize(new { rows = new[] {
            new { id = "session", source = "manual", observed_at = now, turn_id = "turn" } } }));
        Write(waits, JsonSerializer.Serialize(new
        {
            open_ai_waits = new { session = new { action = "wait", turn_id = "turn", finished_at = now, question = "chat" } },
            ai_partial_replies = new { }
        }));
        Write("registry.json", """{"items":[{"id":"one","who":"user","owner_kind":"choose","status":"pending","title":"first"}]}""");
        Assert.Equal(2, source.Read().Count);
        Write(waits, "{");
        Write("registry.json", """{"items":[{"id":"two","who":"user","owner_kind":"choose","status":"pending","title":"second"}]}""");
        Assert.Contains(source.Read(), q => q.IsNew && q.Detail == "second");
        Write("registry.json", """{"items":[]""");
        Assert.Equal(2, source.Read().Count);
        now = now.AddMinutes(20);
        Assert.Equal("second", Assert.Single(source.Read()).Detail);
        File.Delete(FilePath("registry.json"));
        Assert.Empty(source.Read());
    }

    [Fact]
    public void RemovedPageAndClosedReportAreClearedEvenAfterReadFailures()
    {
        Page("a", "first");
        Page("b", "second");
        Assert.Equal(2, source.Read().Count);
        Write("a.files/live.json", "{");
        Write("b.files/answers.json", "{");
        Assert.Equal(2, source.Read().Count);
        File.Delete(FilePath("a.html"));
        Write("b.files/live.json", """{"live_metadata":{"project_status":"closed"}}""");
        Assert.Empty(source.Read());
    }

    [Fact]
    public void MissingTextInRegistryUsesIndependentPageSnapshots()
    {
        void Register(params string[] names) => Write("registry.json", JsonSerializer.Serialize(new
        {
            items = names.Select(id => new
            {
                id, source = "report-page", status = "pending", who = "user", owner_kind = "choose",
                report_path = FilePath(id + ".html"), report = new { questions = new { q = new { } } }
            })
        }));
        Register("one", "two");
        Write("one.html", """<div data-q="q" data-ask="original">""");
        Assert.Equal("original", Assert.Single(source.Read()).Detail);
        Write("one.html", """<div data-q="q" data-ask="incomplete>""");
        Write("two.html", """<div data-q="q" data-ask="new">""");
        var questions = source.Read();
        Assert.Contains(questions, q => q.Detail == "original" && !q.IsNew);
        Assert.Contains(questions, q => q.Detail == "new" && q.IsNew);
        Register("one");
        Assert.Equal("original", Assert.Single(source.Read()).Detail);
        Register();
        Assert.Empty(source.Read());
    }
}

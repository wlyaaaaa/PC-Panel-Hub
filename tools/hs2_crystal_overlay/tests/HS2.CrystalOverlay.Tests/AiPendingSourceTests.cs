using System.Text.Json;
using HS2.CrystalOverlay.Core;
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
        var original = Assert.Single(source.Read());
        Assert.Equal("original", original.Detail);
        Assert.Equal((FilePath("one.html"), "q"), (original.PagePath, original.QuestionId));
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

    [Fact]
    public async Task BothLiveAndRegistryQuestionsKeepPageAndKeyWithoutReloadingSuppliedText()
    {
        Page("live", "question-1");
        Write("registry.json", JsonSerializer.Serialize(new
        {
            items = new[] { new {
                id = "entry", source = "report-page", status = "pending", who = "user", owner_kind = "choose",
                report_path = FilePath("regular.html"), report = new { questions = new { second = new { } } },
                questions = new[] { new { id = "second", text = "supplied" } }
            } }
        }));
        var questions = source.Read();
        Assert.Contains(questions, q => q.PagePath == FilePath("live.html") && q.QuestionId == "question-1");
        Assert.Contains(questions, q => q.PagePath == FilePath("regular.html") && q.QuestionId == "second"
            && q.Detail == "supplied");
        Assert.Empty(log);
        Write("regular.html", "<html></html>");
        var regular = Assert.Single(questions, q => q.QuestionId == "second");
        Assert.NotNull(await AiPendingSource.ResolvePendingAsync(regular, FilePath("settings.json")));
        Write("registry.json", """{"items":[]}""");
        Assert.Null(await AiPendingSource.ResolvePendingAsync(regular, FilePath("settings.json")));
    }

    [Fact]
    public async Task JumpRechecksOriginalEvenBeforeNextTickWithoutRetargetingItsNumber()
    {
        Page("a", "first", "second");
        var scheduler = new OverlayScheduler();
        scheduler.UpdateQuestions(source.Read(), true, now);
        scheduler.GetFrame(now);
        var first = Assert.IsType<AiPendingQuestion>(scheduler.QuestionForHotkey(1));
        var file = "a.files/answers.json";
        Write(file, """{"report_id":"a","submitted":{"first":{"id":"reply","revision":"1"}}}""", File.GetLastWriteTimeUtc(FilePath(file)));
        Assert.Null(await AiPendingSource.ResolvePendingAsync(first, FilePath("settings.json")));
        scheduler.RemoveQuestion(first);
        Assert.Single(scheduler.GetFrame(now).VisibleCards);
        Assert.Equal("#q-second", (await AiPendingSource.ResolvePendingAsync(scheduler.QuestionForHotkey(1)!, FilePath("settings.json")))?.Fragment);
    }

    [Fact]
    public async Task PreviewMustBeReachableAndLocalAndKeepsQueryWithOneEncodedAnchor()
    {
        Page("a", "q");
        var question = Assert.Single(source.Read()) with { QuestionId = "第 2#题" };
        var anchor = "#q-" + Uri.EscapeDataString(question.QuestionId);
        var fallback = new Uri(FilePath("a.html")).AbsoluteUri + anchor;
        async Task<string?> Target() => (await QuestionJump.ResolveAsync(question))?.AbsoluteUri;
        Assert.Equal(fallback, await Target());
        Write("a.files/preview.json", "{");
        Assert.Equal(fallback, await Target());
        using var listener = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
        listener.Start();
        var port = ((System.Net.IPEndPoint)listener.LocalEndpoint).Port;
        foreach (var bad in new[] { "https://127.0.0.1", "http://localhost", "http://127.0.0.1:80@elsewhere.invalid",
                     "http://127.0.0.1:80@127.0.0.1", "http://elsewhere.invalid" })
        {
            Write("a.files/preview.json", JsonSerializer.Serialize(new { url = $"{bad}:{port}/a.html" }));
            Assert.Equal(fallback, await Target());
        }
        var local = $"http://127.0.0.1:{port}/a.html?mode=1";
        Write("a.files/preview.json", JsonSerializer.Serialize(new { url = local + "#old" }));
        Assert.Equal(local + anchor, await Target());
        listener.Stop();
        Assert.Equal(fallback, await Target());
        File.Delete(FilePath("a.html"));
        Assert.Null(await Target());
    }

    [Fact]
    public async Task OnlyExistingLocalHtmlCanBeOpenedAndChatIsInert()
    {
        var chat = new AiPendingQuestion("chat", "chat", "text", true);
        Assert.Null(await QuestionJump.ResolveAsync(chat));
        Write("name #1.html", "test");
        Write("name.html.exe", "test");
        var page = FilePath("name #1.html");
        Assert.Null(await QuestionJump.ResolveAsync(chat with { PagePath = page }));
        var q = chat with { PagePath = page, QuestionId = "one" };
        var uri = await QuestionJump.ResolveAsync(q);
        Assert.NotNull(uri);
        Assert.True(uri.IsFile);
        Assert.Equal(page, uri.LocalPath);
        Assert.Equal("#q-one", uri.Fragment);
        foreach (var bad in new[] { FilePath("name.html.exe"), "name.html", "https://example.org/x.html",
                    @"\\remote\folder\name.html", page + "\0.html", "file:///C:/item.html" })
            Assert.Null(await QuestionJump.ResolveAsync(q with { PagePath = bad }));
    }
}

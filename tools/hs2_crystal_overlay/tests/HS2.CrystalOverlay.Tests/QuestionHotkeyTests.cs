using HS2.CrystalOverlay.Core;

namespace HS2.CrystalOverlay.Tests;

public sealed class QuestionHotkeyTests : IDisposable
{
    private readonly OverlayScheduler scheduler = new();
    private readonly DateTimeOffset now = DateTimeOffset.UtcNow;
    private readonly DirectoryInfo folder = Directory.CreateTempSubdirectory("hs2-jump-");
    private readonly AiPendingQuestion[] questions;
    public QuestionHotkeyTests()
    {
        var page = Path.Combine(folder.FullName, "report.html");
        File.WriteAllText(page, "<html></html>");
        questions = Enumerable.Range(1, 6)
            .Select(i => new AiPendingQuestion($"item-{i}", "title", "detail", false, page, $"key-{i}")).ToArray();
    }
    public void Dispose() => folder.Delete(true);

    private AiPendingQuestion? Press(HotkeyModifier modifier, int key) =>
        scheduler.QuestionForHotkey(Assert.Single(QuestionJump.Hotkeys, k => k.Modifier == modifier && k.Key == key).Number);

    [Fact]
    public void ChatsAndBrokenLinksRemainVisibleWithoutStealingNumbersOrRoutingToHiddenCards()
    {
        var chat = new AiPendingQuestion("chat", "chat", "detail", true);
        var missing = questions[0] with { PagePath = Path.Combine(folder.FullName, "missing.html") };
        scheduler.UpdateQuestions([chat, missing, questions[1], questions[2]], true, now);
        Assert.Equal(new int?[] { null, null, 1, 2 }, scheduler.GetFrame(now).VisibleCards.Select(c => c.Request.QuestionNumber));
        Assert.Equal(questions[1], Press(HotkeyModifier.Shift, 3));
        Assert.Equal(questions[2], Press(HotkeyModifier.Ctrl, 2));
        Assert.Null(Press(HotkeyModifier.Ctrl, 3));
        Assert.Null(Assert.Single(scheduler.GetFrame(now, 1, 0).VisibleCards).Request.QuestionNumber);
        Assert.Null(Press(HotkeyModifier.Ctrl, 1));
        scheduler.UpdateQuestions([chat], true, now);
        Assert.Null(Press(HotkeyModifier.Shift, 3));
    }

    [Fact]
    public void CtrlTracksVisibleNumbersAcrossAutomaticAndManualPagesWhileShiftAlwaysUsesLatest()
    {
        Assert.Equal(4, QuestionJump.Hotkeys.Count);
        Assert.Null(Press(HotkeyModifier.Shift, 3));
        scheduler.UpdateQuestions(questions, true, now);
        void CheckPage(int first, DateTimeOffset at)
        {
            var cards = scheduler.GetFrame(at).VisibleCards;
            Assert.Equal(6, cards.Count);
            Assert.Equal(new int?[] { 1, 2, 3, null, null, null }, cards.Select(c => c.Request.QuestionNumber));
            for (int i = 0; i < 3; i++)
            {
                var routed = Press(HotkeyModifier.Ctrl, i + 1);
                Assert.NotNull(routed);
                Assert.Equal(questions[first + i], routed);
                Assert.Equal("ai:" + routed.Id, cards[i].Request.EventId);
            }
            Assert.Equal(questions[0], Press(HotkeyModifier.Shift, 3));
        }
        CheckPage(0, now);
        CheckPage(3, now.AddSeconds(5));
        scheduler.UpdateQuestions(questions, true, now.AddSeconds(6));
        CheckPage(0, now.AddSeconds(6));
    }

    [Fact]
    public void HiddenCardsUseThePendingQueueAndAnsweredQuestionsAreRemoved()
    {
        scheduler.UpdateQuestions(questions, false, now);
        Assert.Empty(scheduler.GetFrame(now).VisibleCards);
        Assert.Equal(questions[2], Press(HotkeyModifier.Ctrl, 3));
        var single = questions[0] with { IsNew = true };
        scheduler.UpdateQuestions([single], false, now);
        Assert.Equal(1, Assert.Single(scheduler.GetFrame(now).VisibleCards).Request.QuestionNumber);
        Assert.Null(Press(HotkeyModifier.Ctrl, 2));
        var later = now.AddSeconds(16);
        Assert.Empty(scheduler.GetFrame(later).VisibleCards);
        Assert.Equal(single, Press(HotkeyModifier.Shift, 3));
        Assert.Equal(single, Press(HotkeyModifier.Ctrl, 1));
        scheduler.UpdateQuestions([], false, later);
        Assert.Null(Press(HotkeyModifier.Shift, 3));
        Assert.Null(Press(HotkeyModifier.Ctrl, 1));
    }
}

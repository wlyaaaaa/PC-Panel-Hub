namespace HS2.CrystalOverlay.Core;

public sealed class OverlayScheduler
{
    private static readonly TimeSpan GenericDeduplicationWindow =
        TimeSpan.FromSeconds(10);
    private static readonly TimeSpan PhoneDeduplicationWindow =
        TimeSpan.FromMinutes(3);
    private static readonly TimeSpan MaximumQueuedNotificationAge =
        TimeSpan.FromMinutes(3);
    private static readonly TimeSpan MaximumQueuedDeferredCardAge =
        TimeSpan.FromMinutes(3);
    private static readonly TimeSpan MinimumDismissalSuppressionWindow =
        TimeSpan.FromSeconds(10);

    private readonly Dictionary<string, OverlayItem> items =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, VisibleTimerState> visibleTimers =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, DeduplicationState> recentDedupKeys =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly List<PhoneDeduplicationState> recentPhoneNotifications = [];
    private readonly List<DismissalSuppressionState> dismissalSuppressions = [];
    public static readonly TimeSpan ReviewDuration = TimeSpan.FromSeconds(15);
    private static readonly TimeSpan QuestionPageDuration = TimeSpan.FromSeconds(5);
    private static readonly TimeSpan HistoryDuration = TimeSpan.FromMinutes(5);
    private readonly List<OverlayItem> history = [];
    private readonly Dictionary<string, OverlayItem> review = [];
    private DateTimeOffset reviewUntil;
    private readonly List<OverlayItem> questions = [];
    private DateTimeOffset nextQuestionPage;
    private int questionOffset;
    private int visibleQuestionCount;
    private readonly Dictionary<string, AiPendingQuestion> jumpable = [];
    private readonly List<string> numberedQuestions = [];
    private long nextPublishSequence;

    public bool Publish(OverlayRequest request, DateTimeOffset now)
    {
        UpdateVisibleTimers(now);
        RemoveExpired(now);

        if (!request.IsActive)
        {
            ForgetNotification(request.EventId);
            RemoveItem(request.EventId);
            return true;
        }

        if (request.ValidUntil <= now) return false;

        var policy = OverlayPolicies.For(request.Kind, request.Source);
        if (!IsDismissible(request.Kind, policy))
        {
            dismissalSuppressions.RemoveAll(previous =>
                string.Equals(
                    previous.Request.EventId,
                    request.EventId,
                    StringComparison.Ordinal));
        }

        if (IsDismissalSuppressed(request, policy))
        {
            return false;
        }

        if (IsDuplicate(request, policy, now))
        {
            return false;
        }

        var usesVisibleTimer = UsesVisibleTimer(policy);
        var existingItem = items.GetValueOrDefault(request.EventId);
        var existingTimer = visibleTimers.GetValueOrDefault(request.EventId);
        var preservesVisibleTimer =
            usesVisibleTimer &&
            existingItem is not null &&
            UsesVisibleTimer(existingItem.Policy) &&
            existingTimer is not null &&
            IsSameVisibleOccurrence(existingItem.Request, request);
        var preservesOrderingIdentity =
            existingItem is not null &&
            existingItem.Request.Kind == request.Kind &&
            existingItem.Request.Source == request.Source &&
            (!usesVisibleTimer || preservesVisibleTimer);
        var publishSequence = preservesOrderingIdentity
            ? existingItem!.PublishSequence
            : ++nextPublishSequence;

        items[request.EventId] = new OverlayItem(
            request,
            policy,
            preservesOrderingIdentity
                ? existingItem!.PublishedAt
                : now,
            request.ValidUntil,
            publishSequence);

        if (usesVisibleTimer)
        {
            if (preservesVisibleTimer)
            {
                if (existingTimer!.Remaining is { } remaining &&
                    policy.Duration is { } duration &&
                    remaining > duration)
                {
                    existingTimer.Remaining = duration;
                }
            }
            else
            {
                visibleTimers[request.EventId] =
                    new VisibleTimerState(policy.Duration, now);
            }
        }
        else
        {
            visibleTimers.Remove(request.EventId);
        }

        RecordDeduplication(request, policy, now);
        if (request.Kind == OverlayKind.PhoneNotification)
        {
            var posted = request.PostedAt ?? items[request.EventId].PublishedAt;
            var entry = items[request.EventId] with { PublishedAt = posted };
            history.RemoveAll(item => item.Request.EventId == request.EventId);
            history.Add(entry);
            if (review.Count > 0) RefreshReview();
        }

        if (IsQueuedNotification(policy))
        {
            RetainLatestNotifications();
        }

        return true;
    }

    // Project the original events into the frame. Republish would reset the
    // 60-second visible timer, evict live cards and run deduplication again.
    public void ReviewNotifications(DateTimeOffset now)
    {
        RemoveExpired(now);
        RefreshReview();
        reviewUntil = now + ReviewDuration;
    }

    private void RefreshReview()
    {
        review.Clear();
        foreach (var item in history.OrderByDescending(item => item.PublishedAt)
                     .ThenByDescending(item => item.PublishSequence)
                     .Take(VisibleCardSelector.MaximumRetainedPhoneNotifications))
        {
            review.Add(item.Request.EventId, WithTime(item));
        }
    }

    private static OverlayItem WithTime(OverlayItem item) => item with
    {
        Request = item.Request with
        {
            Visual = (item.Request.Visual ?? new OverlayVisualData()) with
            {
                Meta = GlanceClock.FormatChinaTime(item.PublishedAt),
            },
        },
    };

    private void ForgetNotification(string eventId)
    {
        history.RemoveAll(item => item.Request.EventId == eventId);
        review.Remove(eventId);
    }

    public void UpdateQuestions(
        IReadOnlyList<AiPendingQuestion> current, bool requested, DateTimeOffset now)
    {
        jumpable.Clear();
        UpdateVisibleTimers(now);
        RemoveExpired(now);
        if (requested && current.Count > 0) review.Clear();
        var previous = questions.ToDictionary(item => item.Request.EventId);
        var firstPage = previous.Count == 0;
        questions.Clear();
        foreach (var question in current)
        {
            var id = "ai:" + question.Id;
            if (CanJump(question)) jumpable.Add(id, question);
            previous.Remove(id, out var old);
            // Automatic reminders earn only time on screen. Manual lookup
            // closes after 15 seconds even when several pages are pending.
            if (question.IsNew) visibleTimers[id] = new VisibleTimerState(ReviewDuration, now);
            var manualUntil = requested ? now + ReviewDuration : old?.ExpiresAt;
            if (!(manualUntil > now) && !visibleTimers.ContainsKey(id)) continue;

            var request = OverlayRequest.Active(id, OverlayKind.AiPending,
                OverlaySource.System, question.Title, question.Detail);
            questions.Add(new OverlayItem(request, OverlayPolicies.For(request.Kind), now, manualUntil));
        }
        foreach (var answered in previous.Keys) visibleTimers.Remove(answered);

        if (current.Any(item => item.IsNew) || firstPage)
        {
            questionOffset = 0;
            nextQuestionPage = now + QuestionPageDuration;
        }
        else if (requested)
        {
            AdvanceQuestions(now);
        }
    }

    // Match QuestionJump's local-file boundary once per refresh, never per paint.
    private static bool CanJump(AiPendingQuestion question)
    {
        var page = question.PagePath;
        return !string.IsNullOrWhiteSpace(question.QuestionId) && !string.IsNullOrWhiteSpace(page)
            && Path.IsPathFullyQualified(page) && Path.GetPathRoot(page) is { Length: <= 3 } root
            && page.EndsWith(".html", StringComparison.OrdinalIgnoreCase)
            && Uri.TryCreate(page, UriKind.Absolute, out var uri) && uri.IsFile && !uri.IsUnc
            && new DriveInfo(root).DriveType != DriveType.Network && File.Exists(page);
    }

    public AiPendingQuestion? QuestionForHotkey(int? number)
    {
        if (number is null) return jumpable.Values.FirstOrDefault();
        if (number is < 1 or > 3) return null;
        if (visibleQuestionCount == 0) return jumpable.Values.ElementAtOrDefault(number.Value - 1);
        var id = numberedQuestions.ElementAtOrDefault(number.Value - 1);
        return id == null ? null : jumpable.GetValueOrDefault(id);
    }

    public bool IsPending(AiPendingQuestion question) =>
        jumpable.TryGetValue("ai:" + question.Id, out var current) &&
        current.QuestionId == question.QuestionId && current.PagePath == question.PagePath;

    public void RemoveQuestion(AiPendingQuestion question)
    {
        var id = "ai:" + question.Id;
        if (!IsPending(question)) return;
        jumpable.Remove(id);
        visibleTimers.Remove(id);
        questions.RemoveAll(item => item.Request.EventId == id);
    }

    private void AdvanceQuestions(DateTimeOffset now)
    {
        int step = Math.Min(3, visibleQuestionCount);
        if (step > 0 && step < questions.Count)
            questionOffset = (questionOffset + step) % questions.Count;
        nextQuestionPage = now + QuestionPageDuration;
    }

    public int ClearDismissible(DateTimeOffset now)
    {
        UpdateVisibleTimers(now);
        RemoveExpired(now);

        history.RemoveAll(item => review.ContainsKey(item.Request.EventId));
        review.Clear();
        foreach (var question in questions) visibleTimers.Remove(question.Request.EventId);
        questions.Clear();
        var dismissible = items.Values
            .Where(item => IsDismissible(item.Request.Kind, item.Policy))
            .ToArray();
        foreach (var item in dismissible)
        {
            ForgetNotification(item.Request.EventId);
            dismissalSuppressions.Add(new(
                item.Request,
                DismissalSuppressionExpiry(item, now)));
            RemoveItem(item.Request.EventId);
        }

        return dismissible.Length;
    }

    public OverlayItem? GetPrimaryCard(DateTimeOffset now)
    {
        UpdateVisibleTimers(now);
        RemoveExpired(now);
        return OrderedItems()
            .FirstOrDefault(item =>
                item.Policy.VisualTier is
                    OverlayVisualTier.Crystal or
                    OverlayVisualTier.Emphasis);
    }

    public OverlayFrame GetFrame(
        DateTimeOffset now,
        int maxVisibleNotifications =
            VisibleCardSelector.MaximumRetainedPhoneNotifications) =>
        GetFrame(
            now,
            VisibleCardSelector.MaximumVisibleCards,
            maxVisibleNotifications);

    public OverlayFrame GetFrame(
        DateTimeOffset now,
        int maxVisibleCards,
        int maxVisibleNotifications)
    {
        ArgumentOutOfRangeException.ThrowIfNegative(maxVisibleCards);
        ArgumentOutOfRangeException.ThrowIfNegative(
            maxVisibleNotifications);
        UpdateVisibleTimers(now);
        RemoveExpired(now);

        if (questions.Count > 0 && now >= nextQuestionPage) AdvanceQuestions(now);
        var ordered = OrderedItems();
        var direct = ordered
            .Where(item => item.Policy.VisualTier == OverlayVisualTier.Direct)
            .ToArray();
        var cardCandidates = ordered
            .Where(item => item.Policy.VisualTier != OverlayVisualTier.Direct)
            .ToArray();
        var selected = VisibleCardSelector.Select(
            cardCandidates,
            maxVisibleCards,
            maxVisibleNotifications,
            reviewingNotifications: review.Count > 0);
        numberedQuestions.Clear();
        visibleQuestionCount = 0;
        SetVisibleTimerSelection(
            selected.Select(item => item.Request.EventId),
            now);
        var visibleCards = selected.Select(item =>
        {
            var card = ProjectVisibleExpiry(item, now);
            if (item.Request.Kind != OverlayKind.AiPending) return card;
            visibleQuestionCount++;
            if (numberedQuestions.Count == 3 || !jumpable.ContainsKey(item.Request.EventId)) return card;
            numberedQuestions.Add(item.Request.EventId);
            return card with { Request = item.Request with { QuestionNumber = numberedQuestions.Count } };
        }).ToArray();
        var cards = visibleCards
            .Where(item => !IsStackedNotification(item.Policy))
            .ToArray();
        var notifications = visibleCards
            .Where(item => IsStackedNotification(item.Policy))
            .ToArray();

        return new OverlayFrame(
            direct,
            cards,
            notifications,
            visibleCards);
    }

    private OverlayItem[] OrderedItems() => items.Values
        .Where(item => !review.ContainsKey(item.Request.EventId))
        .Select(item => review.Count > 0 && item.Request.Kind == OverlayKind.PhoneNotification &&
            item.Request.PostedAt is { } posted ? item with { PublishedAt = posted } : item)
        .Concat(review.Values)
        .Concat(questions.Skip(questionOffset))
        .Concat(questions.Take(questionOffset))
        .OrderByDescending(item => item.Policy.Priority)
        .ThenByDescending(item => item.PublishedAt)
        .ThenByDescending(item => item.PublishSequence)
        .ToArray();

    private void RetainLatestNotifications()
    {
        foreach (var eventId in items.Values
                     .Where(item => IsQueuedNotification(item.Policy))
                     .OrderByDescending(item => item.PublishedAt)
                     .ThenByDescending(item => item.PublishSequence)
                     .Skip(
                         VisibleCardSelector.
                             MaximumRetainedPhoneNotifications)
                     .Select(item => item.Request.EventId)
                     .ToArray())
        {
            RemoveItem(eventId);
        }
    }

    private void UpdateVisibleTimers(DateTimeOffset now)
    {
        foreach (var state in visibleTimers.Values)
        {
            if (state.IsVisible &&
                state.Remaining is { } remaining &&
                now > state.LastUpdated)
            {
                state.Remaining = remaining - (now - state.LastUpdated);
            }

            state.LastUpdated = now;
        }
    }

    private void SetVisibleTimerSelection(
        IEnumerable<string> selectedEventIds,
        DateTimeOffset now)
    {
        var selected = selectedEventIds.ToHashSet(StringComparer.Ordinal);
        foreach (var pair in visibleTimers)
        {
            pair.Value.IsVisible = selected.Contains(pair.Key);
            pair.Value.LastUpdated = now;
        }
    }

    private OverlayItem ProjectVisibleExpiry(
        OverlayItem item,
        DateTimeOffset now)
    {
        if (!visibleTimers.TryGetValue(
                item.Request.EventId,
                out var state))
        {
            return item;
        }

        return item with
        {
            ExpiresAt = state.Remaining is null
                ? null
                : now + state.Remaining.Value,
        };
    }

    private void RemoveExpired(DateTimeOffset now)
    {
        if (now >= reviewUntil) review.Clear();
        history.RemoveAll(item =>
        {
            if (now - item.PublishedAt < HistoryDuration) return false;
            review.Remove(item.Request.EventId);
            return true;
        });
        foreach (var eventId in items
                     .Where(pair =>
                         pair.Value.Request.ValidUntil <= now ||
                         (UsesVisibleTimer(pair.Value.Policy) &&
                          !IsStackedNotification(pair.Value.Policy) &&
                          now - pair.Value.PublishedAt >=
                              MaximumQueuedDeferredCardAge))
                     .Select(pair => pair.Key)
                     .ToArray())
        {
            RemoveItem(eventId);
        }

        foreach (var eventId in visibleTimers
                     .Where(pair =>
                         pair.Value.Remaining is { } remaining &&
                         remaining <= TimeSpan.Zero)
                     .Select(pair => pair.Key)
                     .ToArray())
        {
            RemoveItem(eventId);
        }

        questions.RemoveAll(item =>
            !(item.ExpiresAt > now) && !visibleTimers.ContainsKey(item.Request.EventId));
        if (questionOffset >= questions.Count) questionOffset = 0;

        foreach (var eventId in items
                     .Where(pair =>
                         IsQueuedNotification(pair.Value.Policy) &&
                         now - pair.Value.PublishedAt >=
                         MaximumQueuedNotificationAge)
                     .Select(pair => pair.Key)
                     .ToArray())
        {
            RemoveItem(eventId);
        }

        foreach (var key in recentDedupKeys
                     .Where(pair =>
                         now - pair.Value.ObservedAt >=
                         PhoneDeduplicationWindow)
                     .Select(pair => pair.Key)
                     .ToArray())
        {
            recentDedupKeys.Remove(key);
        }

        recentPhoneNotifications.RemoveAll(state =>
            now - state.ObservedAt >= PhoneDeduplicationWindow);
        dismissalSuppressions.RemoveAll(state =>
            state.ExpiresAt <= now);
    }

    private void RemoveItem(string eventId)
    {
        items.Remove(eventId);
        visibleTimers.Remove(eventId);
    }

    private bool IsDuplicate(
        OverlayRequest request,
        OverlayPresentationPolicy policy,
        DateTimeOffset now)
    {
        if (IsQueuedNotification(policy))
        {
            return recentPhoneNotifications.Any(previous =>
            {
                if (string.Equals(
                        previous.Request.EventId,
                        request.EventId,
                        StringComparison.Ordinal))
                {
                    return false;
                }

                return now - previous.ObservedAt <
                           PhoneDeduplicationWindow &&
                       PhoneNotificationClassifier.
                           AreApproximatelyEquivalent(
                               previous.Request.Title,
                               previous.Request.Body,
                               request.Title,
                               request.Body);
            });
        }

        var normalizedDedupKey = NormalizeDedupKey(request.DedupKey);
        return normalizedDedupKey is not null &&
               recentDedupKeys.TryGetValue(
                   normalizedDedupKey,
                   out var previous) &&
               !string.Equals(
                   previous.EventId,
                   request.EventId,
                   StringComparison.Ordinal) &&
               now - previous.ObservedAt < GenericDeduplicationWindow;
    }

    private void RecordDeduplication(
        OverlayRequest request,
        OverlayPresentationPolicy policy,
        DateTimeOffset now)
    {
        if (IsQueuedNotification(policy))
        {
            recentPhoneNotifications.RemoveAll(previous =>
                string.Equals(
                    previous.Request.EventId,
                    request.EventId,
                    StringComparison.Ordinal));
            recentPhoneNotifications.Add(new(request, now));
            return;
        }

        var normalizedDedupKey = NormalizeDedupKey(request.DedupKey);
        if (normalizedDedupKey is not null)
        {
            recentDedupKeys[normalizedDedupKey] = new(
                now,
                request.Source,
                request.EventId);
        }
    }

    private bool IsDismissalSuppressed(
        OverlayRequest request,
        OverlayPresentationPolicy policy)
    {
        foreach (var suppression in dismissalSuppressions)
        {
            var previous = suppression.Request;
            if (previous.Kind != request.Kind)
            {
                continue;
            }

            if (IsStackedNotification(policy))
            {
                var compatibleSources =
                    previous.Source == request.Source ||
                    IsPhoneRelaySource(previous.Source) &&
                    IsPhoneRelaySource(request.Source);
                if (compatibleSources &&
                    PhoneNotificationClassifier.
                        AreApproximatelyEquivalent(
                            previous.Title,
                            previous.Body,
                            request.Title,
                            request.Body))
                {
                    return true;
                }

                continue;
            }

            var compatibleVerificationSources =
                request.Kind == OverlayKind.PhoneVerificationCode &&
                IsPhoneRelaySource(previous.Source) &&
                IsPhoneRelaySource(request.Source);
            if ((previous.Source == request.Source ||
                 compatibleVerificationSources) &&
                string.Equals(
                    SuppressionFingerprint(previous),
                    SuppressionFingerprint(request),
                    StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        return false;
    }

    private static DateTimeOffset DismissalSuppressionExpiry(
        OverlayItem item,
        DateTimeOffset now)
    {
        if (IsStackedNotification(item.Policy))
        {
            return now + PhoneDeduplicationWindow;
        }

        var duration = item.Policy.Duration ??
                       MinimumDismissalSuppressionWindow;
        return now + (duration > MinimumDismissalSuppressionWindow
            ? duration
            : MinimumDismissalSuppressionWindow);
    }

    private static string SuppressionFingerprint(OverlayRequest request) =>
        NormalizeDedupKey(request.DedupKey) ??
        PhoneNotificationClassifier.DedupKey(
            request.Title,
            request.Body);

    private static bool IsDismissible(OverlayKind kind, OverlayPresentationPolicy policy) =>
        IsQueuedNotification(policy) || kind is
            OverlayKind.MediaTrackChange or
            OverlayKind.GameSummary or
            OverlayKind.DeviceOrNetwork or
            OverlayKind.PhoneVerificationCode;

    private static bool UsesVisibleTimer(OverlayPresentationPolicy policy) =>
        policy.Lifetime == OverlayLifetime.Timed;

    private static bool IsSameVisibleOccurrence(
        OverlayRequest previous,
        OverlayRequest current)
    {
        if (current.Kind is
            OverlayKind.PhoneConnection or
            OverlayKind.PhoneNotification or
            OverlayKind.PhoneDynamic)
        {
            return true;
        }

        return string.Equals(
            SuppressionFingerprint(previous),
            SuppressionFingerprint(current),
            StringComparison.OrdinalIgnoreCase);
    }

    private static bool IsStackedNotification(
        OverlayPresentationPolicy policy) =>
        policy.VisualTier == OverlayVisualTier.StackedNotification;

    // Bridge status shares the stack but lives until reconnect, outside the timed queue.
    private static bool IsQueuedNotification(OverlayPresentationPolicy policy) =>
        IsStackedNotification(policy) && UsesVisibleTimer(policy);

    private static bool IsPhoneRelaySource(OverlaySource source) =>
        source == OverlaySource.PhoneBridge;

    private static string? NormalizeDedupKey(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            return null;
        }

        return string.Join(
            ' ',
            value.Trim().Split(
                (char[]?)null,
                StringSplitOptions.RemoveEmptyEntries));
    }

    private sealed class VisibleTimerState(
        TimeSpan? remaining,
        DateTimeOffset lastUpdated)
    {
        internal TimeSpan? Remaining { get; set; } = remaining;

        internal DateTimeOffset LastUpdated { get; set; } = lastUpdated;

        internal bool IsVisible { get; set; }
    }

    private sealed record DeduplicationState(
        DateTimeOffset ObservedAt,
        OverlaySource Source,
        string EventId);

    private sealed record PhoneDeduplicationState(
        OverlayRequest Request,
        DateTimeOffset ObservedAt);

    private sealed record DismissalSuppressionState(
        OverlayRequest Request,
        DateTimeOffset ExpiresAt);
}

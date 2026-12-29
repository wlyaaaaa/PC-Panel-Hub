namespace HS2.CrystalOverlay.Core;

public enum OverlayKind
{
    Glance,
    MediaActive,
    MediaTrackChange,
    GameActive,
    GameSummary,
    DeviceOrNetwork,
    PhoneBattery,
    PhoneConnection,
    PhoneNotification,
    PhoneDynamic,
    PhoneVerificationCode,
    PhoneCall,
    PhoneTransfer,
    AiPending,
}

public enum OverlaySource
{
    System,
    NetEase,
    Steam,
    PhoneBridge,
}

public enum OverlayVisualTier
{
    Direct,
    StackedNotification,
    Crystal,
    Emphasis,
}

public enum OverlayLifetime
{
    Timed,
    WhileActive,
}

public sealed record AiPendingQuestion(string Id, string Title, string Detail, bool IsNew,
    string? PagePath = null, string? QuestionId = null);

public sealed record TypographyScale(
    double TitlePx,
    double BodyPx,
    double MetaPx,
    int MaxBodyLines);

public sealed record OverlayPresentationPolicy(
    OverlayVisualTier VisualTier,
    OverlayLifetime Lifetime,
    TimeSpan? Duration,
    int Priority,
    TypographyScale Typography);

public sealed record OverlayVisualData(
    string? Eyebrow = null,
    string? Subtitle = null,
    string? Meta = null,
    string? ArtworkPath = null,
    string? AccentHex = null,
    bool? IsCharging = null,
    string? TranslatedTitle = null,
    string? VerificationCode = null);

public sealed record OverlayRequest(
    string EventId,
    OverlayKind Kind,
    OverlaySource Source,
    string Title,
    string? Body,
    string? DedupKey,
    bool IsActive,
    OverlayVisualData? Visual = null)
{
    public DateTimeOffset? PostedAt { get; init; }
    public DateTimeOffset? ValidUntil { get; init; }
    public int? QuestionNumber { get; init; }

    public static OverlayRequest Active(
        string eventId,
        OverlayKind kind,
        OverlaySource source,
        string title,
        string? body = null,
        string? dedupKey = null,
        OverlayVisualData? visual = null) =>
        new(eventId, kind, source, title, body, dedupKey, true, visual);

    public static OverlayRequest Timed(
        string eventId,
        OverlayKind kind,
        OverlaySource source,
        string title,
        string? body = null,
        string? dedupKey = null,
        OverlayVisualData? visual = null) =>
        new(eventId, kind, source, title, body, dedupKey, true, visual);

    public static OverlayRequest End(
        string eventId,
        OverlayKind kind,
        OverlaySource source) =>
        new(eventId, kind, source, string.Empty, null, null, false);
}

public sealed record OverlayItem(
    OverlayRequest Request,
    OverlayPresentationPolicy Policy,
    DateTimeOffset PublishedAt,
    DateTimeOffset? ExpiresAt,
    long PublishSequence = 0);

public sealed record OverlayFrame(
    IReadOnlyList<OverlayItem> DirectItems,
    IReadOnlyList<OverlayItem> Cards,
    IReadOnlyList<OverlayItem> NotificationCards,
    IReadOnlyList<OverlayItem> VisibleCards)
{
    public OverlayFrame(
        IReadOnlyList<OverlayItem> directItems,
        IReadOnlyList<OverlayItem> cards,
        IReadOnlyList<OverlayItem> notificationCards)
        : this(
            directItems,
            cards,
            notificationCards,
            cards.Concat(notificationCards).ToArray())
    {
    }

    public OverlayItem? PrimaryCard => Cards.FirstOrDefault();
}

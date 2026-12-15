namespace HS2.CrystalOverlay.Core;

public static class OverlayPolicies
{
    private static readonly TypographyScale Ambient =
        new(48, 0, 30, 0);
    private static readonly TypographyScale Normal =
        new(60, 44, 34, 2);
    private static readonly TypographyScale Phone =
        new(64, 48, 36, 2);
    private static readonly TypographyScale PhoneMessage =
        new(64, 48, 36, 0);
    private static readonly TypographyScale VerificationCode =
        new(112, 0, 28, 0);
    private static readonly TypographyScale Critical =
        new(76, 48, 36, 2);

    private static readonly IReadOnlyDictionary<OverlayKind, OverlayPresentationPolicy>
        Policies = new Dictionary<OverlayKind, OverlayPresentationPolicy>
        {
            [OverlayKind.Glance] = Active(
                OverlayVisualTier.Direct, 300, Normal),
            [OverlayKind.MediaActive] = Active(
                OverlayVisualTier.Crystal, 200, Normal),
            [OverlayKind.MediaTrackChange] = Timed(
                OverlayVisualTier.Crystal, 8, 610, Normal),
            [OverlayKind.GameActive] = Active(
                OverlayVisualTier.Crystal, 180, Normal),
            [OverlayKind.GameSummary] = Timed(
                OverlayVisualTier.Crystal, 60, 600, Normal),
            [OverlayKind.DeviceOrNetwork] = Timed(
                OverlayVisualTier.Crystal, 12, 650, Normal),
            [OverlayKind.PhoneBattery] = Active(
                OverlayVisualTier.Direct, 50, Ambient),
            [OverlayKind.PhoneConnection] = Timed(
                OverlayVisualTier.StackedNotification, 5, 750, Phone),
            [OverlayKind.PhoneNotification] = Timed(
                OverlayVisualTier.StackedNotification,
                60,
                800,
                PhoneMessage),
            [OverlayKind.PhoneDynamic] = Timed(
                OverlayVisualTier.StackedNotification, 60, 850, Phone),
            [OverlayKind.PhoneVerificationCode] = Timed(
                OverlayVisualTier.Crystal,
                15,
                930,
                VerificationCode),
            [OverlayKind.PhoneCall] = Active(
                OverlayVisualTier.Emphasis, 950, Critical),
            [OverlayKind.AiPending] = Active(
                OverlayVisualTier.Crystal, 875, Normal),
            [OverlayKind.PhoneTransfer] = Active(
                OverlayVisualTier.Emphasis, 900, Critical),
        };

    public static OverlayPresentationPolicy For(
        OverlayKind kind, OverlaySource source = OverlaySource.System) =>
        kind == OverlayKind.PhoneConnection && source == OverlaySource.PhoneBridge
            ? Active(OverlayVisualTier.StackedNotification, 750, Phone)
            : Policies.TryGetValue(kind, out var policy)
            ? policy
            : throw new ArgumentOutOfRangeException(nameof(kind), kind, null);

    private static OverlayPresentationPolicy Timed(
        OverlayVisualTier tier,
        int seconds,
        int priority,
        TypographyScale typography) =>
        new(
            tier,
            OverlayLifetime.Timed,
            TimeSpan.FromSeconds(seconds),
            priority,
            typography);

    private static OverlayPresentationPolicy Active(
        OverlayVisualTier tier,
        int priority,
        TypographyScale typography) =>
        new(tier, OverlayLifetime.WhileActive, null, priority, typography);
}

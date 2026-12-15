namespace HS2.CrystalOverlay.Core;

public enum OverlayCardKind
{
    Notification,
    Media,
    Activity,
    Transient,
    Verification,
    Alert,
    Generic,
}

public enum OverlayCardWidthPreference
{
    Auto,
    Wide,
    Compact,
}

public enum OverlayCardPlacementPreference
{
    Auto,
    BottomLeft,
    BottomStack,
}

public enum OverlayDeckRegion
{
    Front,
    Side,
}

public sealed record OverlayCardLayoutRequest(
    string EventId,
    OverlayCardKind Kind,
    int SortOrder,
    OverlayCardWidthPreference WidthPreference =
        OverlayCardWidthPreference.Auto,
    OverlayCardPlacementPreference PlacementPreference =
        OverlayCardPlacementPreference.Auto,
    int StackOrder = 0);

public sealed record OverlayCardLayoutPlacement(
    string EventId,
    PixelRect Bounds,
    OverlayDeckRegion Region,
    int Row);

public sealed record OverlayDeckPlan(
    PixelRect DirectRegion,
    int FoldX,
    IReadOnlyList<OverlayCardLayoutPlacement> Cards);

public static class CompositionPlanner
{
    public const int MaxCards = 6;

    private const int MaxRows = 3;

    public static OverlayDeckPlan Plan(
        DisplayGeometry display,
        IEnumerable<OverlayCardLayoutRequest> requests,
        Func<OverlayCardLayoutRequest, int, (int Width, int Height)>? measure = null)
    {
        ArgumentNullException.ThrowIfNull(display);
        ArgumentNullException.ThrowIfNull(requests);
        if (display.Width <= 0 || display.Height <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(display));
        }

        var all = requests.ToArray();
        if (all.Any(card => string.IsNullOrWhiteSpace(card?.EventId)) ||
            all.DistinctBy(card => card.EventId).Count() != all.Length)
        {
            throw new ArgumentException("Expected unique, non-empty event IDs.", nameof(requests));
        }

        var cards = all.OrderBy(card => card.SortOrder)
            .ThenBy(card => card.EventId, StringComparer.Ordinal)
            .Take(MaxCards)
            .OrderBy(card => card.PlacementPreference == OverlayCardPlacementPreference.BottomStack
                ? card.StackOrder
                : MaxRows)
            .ThenByDescending(card => card.Kind == OverlayCardKind.Verification)
            .ThenByDescending(card => card.PlacementPreference == OverlayCardPlacementPreference.BottomLeft)
            .ThenBy(card => card.WidthPreference == OverlayCardWidthPreference.Compact)
            .ToArray();
        var stack = cards.Where(card =>
            card.PlacementPreference == OverlayCardPlacementPreference.BottomStack).ToArray();
        if (stack.Length > MaxRows ||
            !stack.Select(card => card.StackOrder).SequenceEqual(Enumerable.Range(0, stack.Length)))
        {
            throw new ArgumentException("Expected up to three consecutive notification rows.", nameof(requests));
        }

        int X(int value) => (int)Math.Round(value * display.Width / 2288d);
        int Y(int value) => (int)Math.Round(value * display.Height / 1048d);
        var direct = new PixelRect(display.X + X(59), display.Y + Y(46), X(695), Y(222));
        var foldX = display.X + X(1493);
        var rowCount = Math.Min(MaxRows, cards.Length);
        var heights = new int[rowCount];
        var placements = new List<OverlayCardLayoutPlacement>(cards.Length);

        // Keep the river between the two columns clear. A code stays on the
        // readable front even if all three notification rows are occupied.
        var front = cards.Take(rowCount).ToArray();
        var side = new OverlayCardLayoutRequest?[rowCount];
        foreach (var card in cards.Skip(rowCount))
        {
            if (card.Kind == OverlayCardKind.Verification)
            {
                side[^1] = front[^1];
                front[^1] = card;
            }
            else
            {
                side[Array.IndexOf(side, null)] = card;
            }
        }

        for (var row = 0; row < rowCount; row++)
        {
            Add(front[row], row, OverlayDeckRegion.Front, X(61), X(936));
            if (side[row] is { } paired)
            {
                Add(paired, row, OverlayDeckRegion.Side, X(1552), X(675));
            }
        }

        // Short cards keep their natural size. Only the tallest rows give up
        // padding when several two-line messages arrive at the same time.
        var gap = Y(24);
        var bottom = display.Y + display.Height - Y(60);
        var budget = bottom - direct.Bottom - Y(14) - gap * (rowCount - 1);
        while (heights.Sum() > budget && heights.Length > 0)
        {
            heights[Array.IndexOf(heights, heights.Max())]--;
        }

        var result = new List<OverlayCardLayoutPlacement>(cards.Length);
        for (var row = 0; row < rowCount; row++)
        {
            foreach (var placement in placements.Where(card => card.Row == row))
            {
                var height = Math.Min(heights[row], placement.Bounds.Height);
                result.Add(placement with
                {
                    Bounds = placement.Bounds with { Y = bottom - height, Height = height },
                });
            }
            bottom -= heights[row] + gap;
        }

        return new OverlayDeckPlan(direct, foldX, result);

        void Add(OverlayCardLayoutRequest card, int row, OverlayDeckRegion region, int left, int limit)
        {
            var (width, height) = measure?.Invoke(card, limit) ?? (limit, Y(196));
            heights[row] = Math.Max(heights[row], height);
            var bounds = new PixelRect(display.X + left, 0, Math.Min(width, limit), height);
            placements.Add(new OverlayCardLayoutPlacement(card.EventId, bounds, region, row));
        }
    }
}

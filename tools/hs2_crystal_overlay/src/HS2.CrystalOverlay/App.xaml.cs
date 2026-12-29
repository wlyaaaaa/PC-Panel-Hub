using HS2.CrystalOverlay.Core;
using Microsoft.UI.Xaml;
using Windows.Storage;

namespace HS2_CrystalOverlay;

public partial class App : Application
{
    private const int TargetDisplayAttempts = 30;
    private static readonly TimeSpan TargetDisplayRetryInterval =
        TimeSpan.FromSeconds(2);

    private MainWindow? window;
    private OverlayController? controller;
    private MediaSessionSource? media;
    private GlanceSourceCoordinator? glance;
    private SteamGameSourceCoordinator? steamGames;
    private AudioDeviceSourceCoordinator? audioDevices;
    private NetworkSourceCoordinator? deviceNetwork;
    private PhoneNotificationSourceCoordinator? phoneNotifications;
    private GlobalHotkeyCoordinator? hotkeys;
    private readonly AiPendingSource pending = new(
        Path.Combine(AppContext.BaseDirectory, "..", "ai-pending.json"), RuntimeLog.Write);
    private DispatcherTimer? pendingTimer;
    private bool readingQuestions;
    private DateTimeOffset questionsRequestedUntil;
    private bool readFailed;
    private bool runtimeDisposed;

    public App()
    {
        InitializeComponent();
        RequestedTheme = ApplicationTheme.Dark;
        UnhandledException += (_, args) =>
        {
            RuntimeLog.Write($"Unhandled: {args.Exception}");
        };
    }

    protected override async void OnLaunched(
        LaunchActivatedEventArgs args)
    {
        var target = await WaitForTargetDisplayAsync();
        if (target is null)
        {
            RuntimeLog.Write(
                "Target display did not appear within 60 seconds; " +
                "refusing to place overlay on the primary display.");
            Exit();
            return;
        }

        RuntimeLog.Write(
            $"Target {target.DeviceName} {target.Width}x{target.Height} at {target.X},{target.Y}.");
        var placement = OverlayLayoutPlanner.Plan(target);
        window = new MainWindow();
        window.Closed += (_, _) => DisposeRuntime();
        // This hidden dispatcher host never needs focus. Only the layered cards are shown.
        window.Configure(placement);
        controller = new OverlayController(
            window,
            new CrystalCardWindow(),
            new DirectOverlayWindow(),
            placement);

        glance = new GlanceSourceCoordinator(controller);
        hotkeys = new GlobalHotkeyCoordinator(
            window.DispatcherQueue,
            () =>
            {
                questionsRequestedUntil = default;
                controller.ClearDismissible();
            },
            glance.Toggle,
            () =>
            {
                questionsRequestedUntil = DateTimeOffset.UtcNow + OverlayScheduler.ReviewDuration;
                RefreshQuestions();
            },
            () =>
            {
                questionsRequestedUntil = default;
                controller.ReviewNotifications();
            },
            controller.JumpToQuestion);
        pendingTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        pendingTimer.Tick += (_, _) => RefreshQuestions();
        pendingTimer.Start();
        RefreshQuestions();
        media = new MediaSessionSource(controller);
        steamGames = new SteamGameSourceCoordinator(controller);
        audioDevices = new AudioDeviceSourceCoordinator(controller);
        deviceNetwork = new NetworkSourceCoordinator(controller);
        phoneNotifications = new PhoneNotificationSourceCoordinator(controller);
    }

    private async void RefreshQuestions()
    {
        if (readingQuestions || runtimeDisposed) return;
        readingQuestions = true;
        IReadOnlyList<AiPendingQuestion> questions;
        try
        {
            questions = await Task.Run(pending.Read);
            readFailed = false;
        }
        catch (Exception exception)
        {
            if (!readFailed) RuntimeLog.Write($"Pending questions unavailable: {exception.GetType().Name}");
            readFailed = true;
            // A failed read confirms no answers. Keep the current timers and retry on the next tick.
            return;
        }
        finally { readingQuestions = false; }

        if (!runtimeDisposed) controller?.UpdateQuestions(questions, questionsRequestedUntil > DateTimeOffset.UtcNow);
        questionsRequestedUntil = default;
    }

    private void DisposeRuntime()
    {
        if (runtimeDisposed)
        {
            return;
        }

        runtimeDisposed = true;
        pendingTimer?.Stop();
        hotkeys?.Dispose();
        phoneNotifications?.Dispose();
        deviceNetwork?.Dispose();
        audioDevices?.Dispose();
        steamGames?.Dispose();
        media?.Dispose();
        glance?.Dispose();
        controller?.Dispose();
    }

    private static async Task<DisplayGeometry?>
        WaitForTargetDisplayAsync()
    {
        for (var attempt = 1;
             attempt <= TargetDisplayAttempts;
             attempt++)
        {
            try
            {
                var target = DisplayTargetSelector.Select(
                    DisplayDiscovery.Enumerate(),
                    @"\\.\DISPLAY20",
                    2288,
                    1048);
                if (target is not null)
                {
                    return target;
                }
            }
            catch (Exception exception)
            {
                RuntimeLog.Write(
                    "Target display probe failed: " +
                    exception.GetType().Name);
            }

            if (attempt == 1)
            {
                RuntimeLog.Write(
                    "Target display is not ready; waiting up to 60 seconds.");
            }

            if (attempt < TargetDisplayAttempts)
            {
                await Task.Delay(TargetDisplayRetryInterval);
            }
        }

        return null;
    }
}

internal static class RuntimeLog
{
    private static readonly object Sync = new();

    internal static void Write(string message)
    {
        try
        {
            var folder = ApplicationData.Current.LocalFolder.Path;
            Directory.CreateDirectory(folder);
            var path = Path.Combine(folder, "overlay.log");
            lock (Sync)
            {
                File.AppendAllText(
                    path,
                    $"{DateTimeOffset.Now:O} {message}{Environment.NewLine}");
            }
        }
        catch (Exception exception)
        {
            try
            {
                var folder = Path.Combine(
                    Path.GetTempPath(),
                    "HS2.CrystalOverlay");
                Directory.CreateDirectory(folder);
                File.AppendAllText(
                    Path.Combine(folder, "overlay.log"),
                    $"{DateTimeOffset.Now:O} " +
                    $"Primary log unavailable: {exception.GetType().Name}; " +
                    $"{message}{Environment.NewLine}");
            }
            catch
            {
                // Diagnostics must never stop the overlay.
            }
        }
    }
}

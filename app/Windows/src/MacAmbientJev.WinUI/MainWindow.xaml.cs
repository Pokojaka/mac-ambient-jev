using System.Linq;
using System.Runtime.InteropServices;
using MacAmbientJev.EngineClient;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Input;

namespace MacAmbientJev.WinUI;

public sealed partial class MainWindow : Window
{
    private AppWindow? _appWindow; private EngineProcessClient? _client; private ShellStore? _store;
    private ShellUiContext? _context; private LiveViewModel? _live; private TranscriptScrollAdapter? _scroll;
    private SessionsViewModel? _sessions; private SavedSessionsWindow? _savedSessionsWindow;
    private SettingsViewModel? _settings; private DiagnosticsViewModel? _diagnostics; private SettingsDialog? _settingsDialog;
    /// The shell waits longer than the engine's own shutdown pause (30 s) before offering a forced exit.
    private static readonly TimeSpan EngineCloseWait = TimeSpan.FromSeconds(60);
    private readonly ShellLog _log;
    private readonly ShutdownRelaunch _shutdown;
    private bool _allowFinalClose;
    private bool CloseStarted => _shutdown.IsClosing;
    private bool _deviceLostDialogInFlight, _focusDeviceSelector;
    private DeviceLostNotice? _flashedDeviceLostNotice; private ContentDialog? _deviceLostDialog;
    private ShellNotice? _windowFailure;
    private Flyout? _rowDetailsFlyout;

    public MainWindow(ShellLog log, ShutdownRelaunch shutdown)
    {
        _log = log ?? throw new ArgumentNullException(nameof(log));
        _shutdown = shutdown ?? throw new ArgumentNullException(nameof(shutdown));
        Application.Current.Resources.Add("VisibilityConverter", new VisibilityConverter());
        InitializeComponent();
        _log.WriteFailed += OnLogWriteFailed;
        if (_log.StartupFailure is { } startupFailure) ShowFailure(WindowFailureStage.Other, startupFailure);
        else if (_log.Failure is { } logFailure) ShowFailure(WindowFailureStage.Other, logFailure);
        AppIcon.Apply(AppWindow);
        Root.Loaded += OnRootLoaded;
        try
        {
            ImportButton.CommandParameter = new WindowsPathPicker(this);
            var handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
            _appWindow = AppWindow.GetFromWindowId(Microsoft.UI.Win32Interop.GetWindowIdFromWindow(handle));
            _appWindow.Closing += OnAppWindowClosing;
            _client = EngineProcessClient.Start(new EngineLogObserver(_log));
            _store = new ShellStore(_client);
            _context = new ShellUiContext(_store, new DispatcherQueueUiDispatcher(
                DispatcherQueue.GetForCurrentThread() ?? throw new InvalidOperationException("The UI dispatcher is unavailable.")), TimeProvider.System);
            _settings = new SettingsViewModel(_context); _diagnostics = new DiagnosticsViewModel(_context);
            _live = new LiveViewModel(_context); Root.DataContext = _live; RefreshNotices();
            _sessions = new SessionsViewModel(_context, new ExplorerFolderRevealer());
            _scroll = new TranscriptScrollAdapter(TranscriptList, _live, ReportFailureAsync);
            _context.Refreshed += OnContextRefreshed;
        }
        catch (Exception exception) { Toolbar.IsEnabled = false; ShowFailure(WindowFailureStage.EngineStartup, exception); }
    }

    internal bool ActivateFromRedirect()
    {
        if (_shutdown.TryDeferRedirect())
        {
            _log.Info("redirected activation requested relaunch after shutdown");
            return false;
        }
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter)
            presenter.Restore();
        AppWindow.Show();
        Activate();
        // Windows may refuse the foreground change; the window is still shown and activated.
        if (!SetForegroundWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)))
            _log.Warn("既存のウィンドウを前面に表示できませんでした。");
        return true;
    }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(nint window);

    private void OnLogWriteFailed(Exception exception)
    {
        try
        {
            if (!DispatcherQueue.TryEnqueue(() => ShowFailure(WindowFailureStage.Other, exception))) return;
        }
        catch (Exception) { /* The log has stopped; only the unavailable display is being dropped. */ }
    }

    // Flashes the taskbar button until the window comes to the foreground; FlashWindowEx returns the prior state, not success.
    private void FlashTaskbarUntilForeground()
    {
        var info = new FlashWindowInfo
        {
            Size = (uint)Marshal.SizeOf<FlashWindowInfo>(), Window = WinRT.Interop.WindowNative.GetWindowHandle(this),
            Flags = FlashAll | FlashUntilForeground, Count = 0, Timeout = 0
        };
        FlashWindowEx(ref info);
    }

    private const uint FlashAll = 0x3, FlashUntilForeground = 0xC;

    [StructLayout(LayoutKind.Sequential)]
    private struct FlashWindowInfo { public uint Size; public nint Window; public uint Flags; public uint Count; public uint Timeout; }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool FlashWindowEx(ref FlashWindowInfo info);

    private async Task ShowDeviceLostNoticeAsync()
    {
        if (CloseStarted || !Root.IsLoaded || _store is not { } store) return;
        var notice = store.State.DeviceLostNotice;
        if (notice is null) return;
        if (!ReferenceEquals(_flashedDeviceLostNotice, notice))
        {
            FlashTaskbarUntilForeground();
            _flashedDeviceLostNotice = notice;
        }
        if (_settingsDialog is not null || _deviceLostDialogInFlight) return;
        _deviceLostDialogInFlight = true; RefreshSettingsButton();
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = Root.XamlRoot, Title = "録音デバイスが切断されました",
                Content = notice.Message + "\n\nここまでの録音は保存されています。",
                PrimaryButtonText = "デバイスを選んで新しく録音", CloseButtonText = "閉じる", DefaultButton = ContentDialogButton.Close
            };
            _deviceLostDialog = dialog; if (await dialog.ShowAsync() == ContentDialogResult.Primary && !CloseStarted)
            {
                var live = _live ?? throw new InvalidOperationException("録音画面を利用できません。");
                await store.ReloadDevicesAsync(live.SelectedSource ?? throw new InvalidOperationException("録音元が選択されていません。"));
                if (!CloseStarted)
                {
                    _focusDeviceSelector = true; (_context ?? throw new InvalidOperationException("設定コンテキストを利用できません。")).RequestRefresh();
                }
            }
        }
        catch (Exception exception) { ShowFailure(WindowFailureStage.Other, exception, _client?.Failure); }
        finally
        {
            if (!CloseStarted)
            {
                try { await store.DismissDeviceLostNoticeAsync(notice); }
                catch (Exception exception) { ShowFailure(WindowFailureStage.Other, exception, _client?.Failure); }
            }
            _deviceLostDialog = null; _deviceLostDialogInFlight = false; RefreshSettingsButton();
            try { if (!CloseStarted) (_context ?? throw new InvalidOperationException("設定コンテキストを利用できません。")).RequestRefresh(); }
            catch (Exception exception) { ShowFailure(WindowFailureStage.Other, exception, _client?.Failure); }
        }
    }

    private async void OnRootLoaded(object sender, RoutedEventArgs args)
    {
        Root.Loaded -= OnRootLoaded;
        if (CloseStarted) return;
        try
        {
            if (_store is not { } store || _live is not { } live) return;
            await store.Initialization;
            if (CloseStarted) return;
            SavedSessionsButton.IsEnabled = !CloseStarted && _store?.State.Phase == ShellPhase.Running;
            RefreshSettingsButton();
            if (live.RefreshDevices.CanExecute(null)) live.RefreshDevices.Execute(null);
            await ShowDeviceLostNoticeAsync();
        }
        catch (Exception exception) { await ReportFailureAsync(exception); }
    }
    private void OnTranscriptContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue)
        {
            AutomationProperties.SetName(args.ItemContainer, string.Empty);
            return;
        }

        var row = args.Item as ShellTranscriptRowViewModel ??
            throw new InvalidOperationException("A transcript container has an unexpected item type.");
        AutomationProperties.SetName(args.ItemContainer, row.AccessibleName);
    }

    private async void OnRowDetailsFlyoutOpened(object sender, object args)
    {
        Flyout? flyout = null;
        var closed = false;
        try
        {
            flyout = sender as Flyout ?? throw new InvalidOperationException("The row details flyout is unavailable.");
            if (CloseStarted) { flyout.Hide(); return; }
            var button = flyout.Target as Button ?? throw new InvalidOperationException("The row details flyout target is not a button.");
            var grid = flyout.Content as Grid ?? throw new InvalidOperationException("The row details flyout content is not a grid.");
            if (grid.Children.Count != 2 || grid.Children[0] is not ProgressRing ring || grid.Children[1] is not TextBlock caption)
                throw new InvalidOperationException("The row details flyout content has unexpected children.");
            var row = button.DataContext as ShellTranscriptRowViewModel ?? throw new InvalidOperationException("The timestamp button has an unexpected row.");
            _rowDetailsFlyout = flyout;
            ring.IsActive = true;
            void OnClosed(object? closedFlyout, object closedArgs)
            {
                closed = true; flyout.Closed -= OnClosed;
                if (ReferenceEquals(_rowDetailsFlyout, flyout)) _rowDetailsFlyout = null;
                ring.IsActive = false; caption.Text = string.Empty; caption.Visibility = Visibility.Collapsed; ring.Visibility = Visibility.Visible;
            }
            flyout.Closed += OnClosed;
            var details = await (_live ?? throw new InvalidOperationException("The live view model is unavailable.")).ReadRowDetailsAsync(row.RowID);
            if (CloseStarted || closed || !ReferenceEquals(_rowDetailsFlyout, flyout) || !flyout.IsOpen) return;
            if (!ReferenceEquals(button.DataContext, row)) { flyout.Hide(); return; }
            switch (details)
            {
                case RowDetailsRead.Read read:
                    caption.Text = read.ClauseStateText; ring.IsActive = false; ring.Visibility = Visibility.Collapsed; caption.Visibility = Visibility.Visible; break;
                case RowDetailsRead.Failed:
                case RowDetailsRead.Superseded:
                    flyout.Hide(); break;
                default: throw new InvalidOperationException("The row details request returned an unexpected outcome.");
            }
        }
        catch (OperationCanceledException) when (CloseStarted || closed) { }
        catch (ObjectDisposedException) when (CloseStarted || closed) { }
        catch (Exception exception)
        {
            if (!closed && flyout is { IsOpen: true }) flyout.Hide();
            await ReportFailureAsync(exception);
        }
    }

    private async void OnRowTimestampDataContextChanged(FrameworkElement sender, DataContextChangedEventArgs args)
    {
        try
        {
            var button = sender as Button ?? throw new InvalidOperationException("The timestamp data context changed on a non-button element.");
            if (_rowDetailsFlyout is { } flyout && ReferenceEquals(flyout.Target, button)) flyout.Hide();
        }
        catch (Exception exception) { await ReportFailureAsync(exception); }
    }

    private void RefreshNotices()
    {
        var notices = new List<ShellNotice>();
        if (_windowFailure is { } windowFailure) notices.Add(windowFailure);
        if (_live is { } live) notices.AddRange(live.Notices);
        if (NoticeList.ItemsSource is IEnumerable<ShellNotice> current && current.SequenceEqual(notices)) return;
        NoticeList.ItemsSource = notices;
    }

    private async void OnContextRefreshed(object? sender, EventArgs args)
    {
        RefreshNotices();
        _scroll?.Refresh();
        SavedSessionsButton.IsEnabled = !CloseStarted && _store?.State.Phase == ShellPhase.Running;
        RefreshSettingsButton();
        if (!CloseStarted && _focusDeviceSelector && DeviceSelector.IsEnabled && _context is { } context &&
            !context.State.IsPending(EngineCommandName.DevicesList))
        {
            _focusDeviceSelector = false;
            if (!DeviceSelector.Focus(FocusState.Programmatic)) _log.Warn("録音デバイスの選択欄にフォーカスできません。");
        }
        try { await ShowDeviceLostNoticeAsync(); }
        catch (Exception exception) { ShowFailure(WindowFailureStage.Other, exception, _client?.Failure); }
    }

    private void RestoreSettingsFocus()
    {
        if (CloseStarted || !SettingsButton.IsEnabled) return;
        if (SettingsButton.IsInOverflow && !Toolbar.IsOpen)
        {
            Toolbar.IsOpen = true;
            if (!DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, RestoreSettingsFocus))
                _log.Warn($"{SettingsButton.Label}へのフォーカス移動を予約できません。");
            return;
        }
        if (!SettingsButton.Focus(FocusState.Programmatic)) _log.Warn($"{SettingsButton.Label}にフォーカスできません。");
    }

    private async void OnSavedSessionsClick(object sender, RoutedEventArgs args)
    {
        if (CloseStarted) return;
        try
        {
            if (_savedSessionsWindow is { } existingWindow)
            {
                if (existingWindow.AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } minimized) minimized.Restore();
                existingWindow.Activate();
                return;
            }
            var sessions = _sessions ?? throw new InvalidOperationException("The saved sessions view model is unavailable.");
            var window = new SavedSessionsWindow(this, sessions);
            _savedSessionsWindow = window;
            window.Closed += OnSavedSessionsClosed;
            window.Activate();
            await (_store ?? throw new InvalidOperationException("The shell store is unavailable.")).SetSessionsVisibleAsync(true);
        }
        catch (Exception exception) { await ReportFailureAsync(exception); }
    }

    private async void OnSettingsClick(object sender, RoutedEventArgs args)
    {
        if (SettingsToOpen is not { } settings) return;
        try
        {
            var context = _context ?? throw new InvalidOperationException("The settings context is unavailable.");
            var diagnostics = _diagnostics ?? throw new InvalidOperationException("The diagnostics view model is unavailable.");
            var dialog = new SettingsDialog(context, settings, diagnostics, new WindowsPathPicker(this), _log.Directory, _log.Path, new ExplorerFolderRevealer()) { XamlRoot = Root.XamlRoot };
            _settingsDialog = dialog; RefreshSettingsButton(); await dialog.ShowAsync();
        }
        catch (Exception exception) { await ReportFailureAsync(exception); }
        finally
        {
            if (_settingsDialog is { } dialog) { dialog.Dispose(); _settingsDialog = null; }
            RefreshSettingsButton();
            RestoreSettingsFocus();
            try { await ShowDeviceLostNoticeAsync(); }
            catch (Exception exception) { ShowFailure(WindowFailureStage.Other, exception, _client?.Failure); }
        }
    }

    private SettingsViewModel? SettingsToOpen => !CloseStarted && _settingsDialog is null && !_deviceLostDialogInFlight &&
        _settings is { CanOpenSettings: true } settings ? settings : null;

    private void RefreshSettingsButton() => SettingsButton.IsEnabled = SettingsToOpen is not null;

    private async void OnSavedSessionsClosed(object sender, WindowEventArgs args)
    {
        var window = sender as Window ?? throw new InvalidOperationException("The closed saved sessions window is unavailable.");
        window.Closed -= OnSavedSessionsClosed;
        _savedSessionsWindow = null;
        try { await (_store ?? throw new InvalidOperationException("The shell store is unavailable.")).SetSessionsVisibleAsync(false); }
        catch (ObjectDisposedException) when (_store?.State.Phase == ShellPhase.Disposed) { }
        catch (Exception exception) { await ReportFailureAsync(exception); }
    }

    private async Task ReportFailureAsync(Exception exception)
    {
        ShowFailure(WindowFailureStage.Other, exception, _client?.Failure);
        if (_store is not { } store) return;
        try { await store.ReportPresentationFailureAsync(exception); }
        catch (ObjectDisposedException) when (store.State.Phase == ShellPhase.Disposed) { }
    }

    private void ShowFailure(WindowFailureStage stage, Exception exception, EngineClientFailure? snapshot = null)
    {
        if (exception is EngineClientFailedException failed) snapshot = failed.Failure;
        _log.Error("window failure: " + exception + (snapshot is null ? "" : $"\n{snapshot.Message}\nexit code: {snapshot.ExitCode?.ToString() ?? "unknown"}"));
        _windowFailure = ShellWindowFailure.Create(stage, exception, snapshot, _log.Failure is not null);
        RefreshNotices();
    }

    private async void OnAppWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (_allowFinalClose) return;
        args.Cancel = true;
        if (CloseStarted) return;
        _shutdown.BeginClose(); Root.IsHitTestVisible = false;
        _log.Info("shutdown started");
        Toolbar.IsEnabled = false; SavedSessionsButton.IsEnabled = false; ReturnToLatestButton.IsEnabled = false;
        ReadFromStartButton.IsEnabled = false; PreviousPageButton.IsEnabled = false; NextPageButton.IsEnabled = false;
        ClosingStatus.Visibility = Visibility.Visible;
        try { await ShutDownAsync(); }
        catch (Exception exception)
        {
            ShowFailure(WindowFailureStage.EngineShutdown, exception, _client?.Failure);
            RestoreWindowAfterCloseFailure();
        }
    }

    private async Task ShutDownAsync()
    {
        bool cleanupSucceeded = true;
        void ReportCleanupFailure(Exception exception)
        {
            cleanupSucceeded = false;
            ShowFailure(WindowFailureStage.EngineShutdown, exception, _client?.Failure);
        }
        if (_rowDetailsFlyout is { } rowDetailsFlyout)
        { try { rowDetailsFlyout.Hide(); } catch (Exception exception) { ReportCleanupFailure(exception); } }
        if (_deviceLostDialog is { } deviceLostDialog) { try { deviceLostDialog.Hide(); } catch (Exception exception) { ReportCleanupFailure(exception); } }
        if (_settingsDialog is { } settingsDialog)
        { try { settingsDialog.Hide(); } catch (Exception exception) { ReportCleanupFailure(exception); } finally { settingsDialog.Dispose(); _settingsDialog = null; } }
        if (_savedSessionsWindow is { } savedSessionsWindow)
        { try { savedSessionsWindow.Close(); } catch (Exception exception) { ReportCleanupFailure(exception); } }
        if (_scroll is not null)
        { try { _scroll.Dispose(); } catch (Exception exception) { ReportCleanupFailure(exception); } _scroll = null; }
        if (_context is { } context)
        {
            context.Refreshed -= OnContextRefreshed;
            try { context.Dispose(); } catch (Exception exception) { ReportCleanupFailure(exception); }
            _context = null;
        }
        if (_store is { } store)
        { try { await store.DisposeAsync(); } catch (Exception exception) { ReportCleanupFailure(exception); } }
        if (_client is not { } client) { FinalClose(cleanupSucceeded); return; }
        Task closeTask;
        try { closeTask = client.CloseAsync(); }
        catch (Exception exception)
        {
            ShowFailure(WindowFailureStage.EngineShutdown, exception, client.Failure);
            await ResolveCloseFailureAsync(client, Task.FromException(exception), false); return;
        }
        await ResolveCloseFailureAsync(client, closeTask, cleanupSucceeded);
    }

    private async Task ResolveCloseFailureAsync(EngineProcessClient client, Task closeTask, bool cleanupSucceeded)
    {
        while (true)
        {
            if (client.ProcessExitCode is int exitCode)
            {
                _log.Info($"window closed after engine had already exited (exit code {exitCode})");
                _ = closeTask.ContinueWith(task => _log.Error("engine close failed after exit: " + task.Exception), TaskContinuationOptions.OnlyOnFaulted);
                FinalClose(cleanupSucceeded && closeTask.IsCompletedSuccessfully);
                return;
            }

            try { await closeTask.WaitAsync(EngineCloseWait); FinalClose(cleanupSucceeded); return; }
            catch (Exception) when (client.ProcessExitCode is int)
            {
                continue;
            }
            catch (Exception exception)
            {
                ShowFailure(WindowFailureStage.EngineShutdown, exception, client.Failure);
                var dialog = new ContentDialog
                {
                    Title = "終了処理中",
                    Content = "終了処理に時間がかかっています。処理中の録音データが失われる可能性があります。",
                    PrimaryButtonText = "待ち続ける", SecondaryButtonText = "強制終了",
                    DefaultButton = ContentDialogButton.Primary, XamlRoot = Root.XamlRoot
                };
                Root.IsHitTestVisible = true;
                ContentDialogResult choice;
                try { choice = await dialog.ShowAsync(); }
                finally { Root.IsHitTestVisible = false; }
                if (choice == ContentDialogResult.Secondary)
                {
                    try { client.ForceKill(); await client.Completion; }
                    catch (Exception forceKillFailure)
                    {
                        ShowFailure(WindowFailureStage.EngineShutdown, forceKillFailure, client.Failure);
                        continue;
                    }
                    FinalClose(false); return;
                }
                if (closeTask.IsCompleted)
                {
                    try { await client.Completion.WaitAsync(EngineCloseWait); FinalClose(cleanupSucceeded && closeTask.IsCompletedSuccessfully); return; }
                    catch (Exception waitFailure) { ShowFailure(WindowFailureStage.EngineShutdown, waitFailure, client.Failure); }
                }
            }
        }
    }

    private void RestoreWindowAfterCloseFailure()
    {
        _shutdown.CancelClose();
        Root.IsHitTestVisible = true;
        ClosingStatus.Visibility = Visibility.Collapsed;
    }

    private void FinalClose(bool completedNormally)
    {
        _log.Info("shutdown finished");
        _allowFinalClose = true;
        if (_appWindow is not null) _appWindow.Closing -= OnAppWindowClosing;
        Close();
        _shutdown.CompleteClose(completedNormally);
    }
}

public sealed class ShellPresentationConverter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, string language)
    {
        if (targetType == typeof(InfoBarSeverity))
        {
            if (parameter is not null) throw new ArgumentException("InfoBar severity conversion does not accept a parameter.", nameof(parameter));
            return value switch
            {
                ShellNoticeSeverity.Warning => InfoBarSeverity.Warning,
                ShellNoticeSeverity.Error => InfoBarSeverity.Error,
                _ => throw new ArgumentException("Value must be a ShellNoticeSeverity.", nameof(value))
            };
        }
        if (targetType == typeof(Visibility))
        {
            var category = parameter switch
            {
                "Critical" => "Critical",
                "Caution" => "Caution",
                "Busy" => "Busy",
                _ => throw new ArgumentException("Visibility conversion requires Critical, Caution, or Busy.", nameof(parameter))
            };
            if (value is not ShellStatusTone tone) throw new ArgumentException("Value must be a ShellStatusTone.", nameof(value));
            var visible = tone switch
            {
                ShellStatusTone.Neutral => false,
                ShellStatusTone.Recording or ShellStatusTone.Error => category == "Critical",
                ShellStatusTone.Warning => category == "Caution",
                ShellStatusTone.Busy => category == "Busy",
                _ => throw new ArgumentException("Value must be a valid ShellStatusTone.", nameof(value))
            };
            return visible ? Visibility.Visible : Visibility.Collapsed;
        }
        throw new ArgumentException("Target type must be InfoBarSeverity or Visibility.", nameof(targetType));
    }

    public object ConvertBack(object? value, Type targetType, object? parameter, string language) => throw new NotSupportedException();
}

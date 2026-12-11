using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using MacAmbientJev.Presentation;
using MacAmbientJev.Protocol;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Data;

namespace MacAmbientJev.WinUI;

public sealed partial class SavedSessionsWindow : Window
{
    private readonly SessionsViewModel _sessions;

    public SavedSessionsWindow(Window owner, SessionsViewModel sessions)
    {
        ArgumentNullException.ThrowIfNull(owner);
        ArgumentNullException.ThrowIfNull(sessions);
        InitializeComponent();
        AppIcon.Apply(AppWindow);
        var picker = new WindowsPathPicker(this);
        ExportButton.CommandParameter = picker;
        ChangeExportDestinationButton.CommandParameter = picker;
        _sessions = sessions;
        Root.DataContext = sessions;
        ReloadButton.CommandParameter = ShellPageMove.Reload;
        PreviousButton.CommandParameter = ShellPageMove.Previous;
        NextButton.CommandParameter = ShellPageMove.Next;

        if (RuntimeInformation.ProcessArchitecture is not (Architecture.X64 or Architecture.Arm64))
            throw new PlatformNotSupportedException("Saved sessions windows require x64 or ARM64.");

        var ownerHandle = WinRT.Interop.WindowNative.GetWindowHandle(owner);
        var windowHandle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        if (ownerHandle == 0 || windowHandle == 0)
            throw new InvalidOperationException("The saved sessions window or its owner has no HWND.");

        Marshal.SetLastPInvokeError(0);
        var previousOwner = SetWindowLongPtrW(windowHandle, -8, ownerHandle);
        var lastError = Marshal.GetLastPInvokeError();
        if (previousOwner == 0 && lastError != 0) throw new Win32Exception(lastError);

        var appWindow = AppWindow.GetFromWindowId(Microsoft.UI.Win32Interop.GetWindowIdFromWindow(windowHandle))
            ?? throw new InvalidOperationException("The saved sessions window has no AppWindow.");
        if (appWindow.Presenter is not OverlappedPresenter presenter)
            throw new InvalidOperationException("The saved sessions window requires an OverlappedPresenter.");
        presenter.IsResizable = true;
        var dpi = GetDpiForWindow(windowHandle);
        if (dpi == 0) throw new Win32Exception(Marshal.GetLastWin32Error());
        var workArea = DisplayArea.GetFromWindowId(appWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        appWindow.Resize(new Windows.Graphics.SizeInt32(Math.Min(1000 * (int)dpi / 96, workArea.Width), Math.Min(650 * (int)dpi / 96, workArea.Height)));
    }

    private void OnSessionSelectionChanged(object sender, SelectionChangedEventArgs args)
    {
        if (SessionList.SelectedItem is not EngineSessionSummary summary) return;
        if (summary.FolderID == _sessions.SelectedFolderID) return;
        if (_sessions.Select.CanExecute(summary)) _sessions.Select.Execute(summary);
    }

    private void OnSessionContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue) { args.ItemContainer.ClearValue(AutomationProperties.NameProperty); return; }
        if (args.Item is not EngineSessionSummary session) throw new InvalidOperationException("The saved sessions list contains an unexpected item.");
        AutomationProperties.SetName(args.ItemContainer, $"{session.DisplayName}、{session.StatusText}");
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint GetDpiForWindow(nint hWnd);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    private static extern nint SetWindowLongPtrW(nint hWnd, int nIndex, nint dwNewLong);
}

public sealed class NonEmptyMessageConverter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, string language)
    {
        if (targetType != typeof(bool)) throw new ArgumentException("Boolean is the only supported target type.", nameof(targetType));
        if (parameter is not null) throw new ArgumentException("Parameter must be null.", nameof(parameter));
        return value switch
        {
            null => false,
            string { Length: 0 } => false,
            string => true,
            _ => throw new ArgumentException("Value must be a string or null.", nameof(value))
        };
    }

    public object ConvertBack(object? value, Type targetType, object? parameter, string language) => throw new NotSupportedException();
}

internal sealed class ExplorerFolderRevealer : IFolderRevealer
{
    public async Task RevealAsync(string path)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        if (!Path.IsPathFullyQualified(path)) throw new ArgumentException("フォルダーのパスは絶対パスである必要があります。", nameof(path));
        if (!Directory.Exists(path)) throw new DirectoryNotFoundException("フォルダーが見つかりません: " + path);
        if (!await Windows.System.Launcher.LaunchFolderPathAsync(path))
            throw new InvalidOperationException("フォルダーをエクスプローラーで開けませんでした: " + path);
    }
}

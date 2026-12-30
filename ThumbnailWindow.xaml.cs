using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext;

public partial class ThumbnailWindow : Window
{
    private const int ItemsPerPage = 12;
    private readonly string[] _displayNames;
    private readonly Func<int, CancellationToken, Task<BitmapSource>> _loadImageAsync;
    private readonly ObservableCollection<ThumbnailItem> _visibleItems = new();
    private readonly SemaphoreSlim _loadSlots = new(2, 2);
    private CancellationTokenSource? _pageLoadCts;
    private int _pageIndex;

    public int? SelectedIndex { get; private set; }

    public ThumbnailWindow(
        IReadOnlyList<string> displayNames,
        int selectedIndex,
        Func<int, CancellationToken, Task<BitmapSource>> loadImageAsync)
    {
        ArgumentNullException.ThrowIfNull(displayNames);
        ArgumentNullException.ThrowIfNull(loadImageAsync);
        if (displayNames.Count == 0)
            throw new ArgumentException("サムネイル対象がありません。", nameof(displayNames));

        InitializeComponent();

        _displayNames = displayNames.ToArray();
        _loadImageAsync = loadImageAsync;
        _pageIndex = Math.Clamp(selectedIndex / ItemsPerPage, 0, GetLastPageIndex());
        ThumbnailItemsControl.ItemsSource = _visibleItems;
        Loaded += async (_, _) => await LoadPageAsync();
    }

    private int GetLastPageIndex() =>
        Math.Max(0, (_displayNames.Length - 1) / ItemsPerPage);

    private async Task LoadPageAsync()
    {
        _pageLoadCts?.Cancel();
        var request = new CancellationTokenSource();
        _pageLoadCts = request;

        int start = _pageIndex * ItemsPerPage;
        int end = Math.Min(start + ItemsPerPage, _displayNames.Length);
        _visibleItems.Clear();
        for (int index = start; index < end; index++)
            _visibleItems.Add(new ThumbnailItem(index, _displayNames[index]));

        PageRangeText.Text = $"{start + 1}～{end} / {_displayNames.Length}枚";
        PreviousButton.IsEnabled = _pageIndex > 0;
        NextButton.IsEnabled = _pageIndex < GetLastPageIndex();

        try
        {
            await Task.WhenAll(_visibleItems.Select(item =>
                LoadThumbnailAsync(item, request.Token)));
        }
        finally
        {
            if (ReferenceEquals(_pageLoadCts, request))
                _pageLoadCts = null;
            request.Dispose();
        }
    }

    private async Task LoadThumbnailAsync(
        ThumbnailItem item,
        CancellationToken cancellationToken)
    {
        try
        {
            await _loadSlots.WaitAsync(cancellationToken);
            try
            {
                BitmapSource source = await _loadImageAsync(item.Index, cancellationToken);
                cancellationToken.ThrowIfCancellationRequested();
                item.Thumbnail = ThumbnailImageProcessor.CreateThumbnail(source, 180, 140);
                item.StatusText = string.Empty;
            }
            finally
            {
                _loadSlots.Release();
            }
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            // 一覧ページの切替・ウィンドウ終了時は古い要求を破棄する。
        }
        catch
        {
            // 破損画像や個別の読み込み失敗で、他のサムネイル表示を止めない。
            item.StatusText = "読み込み失敗";
        }
    }

    private async void PreviousButton_Click(object sender, RoutedEventArgs e)
    {
        if (_pageIndex <= 0) return;
        _pageIndex--;
        await LoadPageAsync();
    }

    private async void NextButton_Click(object sender, RoutedEventArgs e)
    {
        if (_pageIndex >= GetLastPageIndex()) return;
        _pageIndex++;
        await LoadPageAsync();
    }

    private void ThumbnailButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: ThumbnailItem item }) return;
        SelectedIndex = item.Index;
        DialogResult = true;
    }

    private void CloseButton_Click(object sender, RoutedEventArgs e) =>
        DialogResult = false;

    protected override void OnClosed(EventArgs e)
    {
        _pageLoadCts?.Cancel();
        base.OnClosed(e);
    }
}

public sealed class ThumbnailItem : INotifyPropertyChanged
{
    private BitmapSource? _thumbnail;
    private string _statusText = "読み込み中...";

    public int Index { get; }
    public string DisplayName { get; }
    public string AutomationId => $"ThumbnailItem_{Index:D4}";
    public string AutomationStatusText => Thumbnail is not null ? "読み込み完了" : StatusText;
    public string Caption => $"{Index + 1:0000}  {DisplayName}";

    public BitmapSource? Thumbnail
    {
        get => _thumbnail;
        set
        {
            if (ReferenceEquals(_thumbnail, value)) return;
            _thumbnail = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(AutomationStatusText));
        }
    }

    public string StatusText
    {
        get => _statusText;
        set
        {
            if (_statusText == value) return;
            _statusText = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(AutomationStatusText));
        }
    }

    public ThumbnailItem(int index, string displayName)
    {
        Index = index;
        DisplayName = displayName ?? string.Empty;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}

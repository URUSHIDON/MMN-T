using Microsoft.Win32;
using System;
using System.Collections.ObjectModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;

namespace MangaMeeyaNext;

public partial class PluginManagerWindow : Window
{
    private readonly PluginCatalogService _catalog = new();
    private readonly PluginCatalogSettings _settings;
    private readonly Func<IReadOnlyList<SusiePluginEntry>, Task>? _reloadRuntime;
    private readonly ObservableCollection<SusiePluginEntry> _visiblePlugins = new();

    public PluginManagerWindow() : this(PluginCatalogSettings.Load(), null) { }

    public PluginManagerWindow(
        PluginCatalogSettings settings,
        Func<IReadOnlyList<SusiePluginEntry>, Task>? reloadRuntime)
    {
        InitializeComponent();
        _settings = settings ?? throw new ArgumentNullException(nameof(settings));
        _reloadRuntime = reloadRuntime;
        PluginGrid.ItemsSource = _visiblePlugins;
        RefreshCatalog();
    }

    private SusiePluginEntry? SelectedPlugin => PluginGrid.SelectedItem as SusiePluginEntry;

    private void RefreshCatalog()
    {
        _catalog.Refresh(_settings);
        PluginCatalogService.NormalizeSinglePluginPriority(_settings);
        _settings.Save();
        ApplyFilter();
    }

    private void ApplyFilter()
    {
        string filter = (FilterCombo.SelectedItem as ComboBoxItem)?.Content?.ToString() ?? "すべて";
        var items = _settings.Plugins.Where(p => filter switch
        {
            "ファイルあり" => p.IsPresenceKnown && p.IsPresent,
            "ファイルなし" => p.IsPresenceKnown && !p.IsPresent,
            "フォルダー未確認" => !p.IsPresenceKnown,
            "有効" => p.IsPresenceKnown && p.IsPresent && p.IsEnabled && !p.IsAutoDisabled && string.IsNullOrWhiteSpace(p.LastError),
            "無効" => p.IsPresenceKnown && p.IsPresent && (!p.IsEnabled || p.IsAutoDisabled),
            "エラー" => p.IsPresenceKnown && p.IsPresent && !string.IsNullOrWhiteSpace(p.LastError),
            _ => true
        }).ToArray();
        _visiblePlugins.Clear();
        foreach (var item in items) _visiblePlugins.Add(item);

        UpdatePriorityButtons();

        int missingCount = _settings.Plugins.Count(p => p.IsPresenceKnown && !p.IsPresent);
        RemoveMissingButton.Content = $"ファイルなしを一括整理 ({missingCount})";
        RemoveMissingButton.IsEnabled = missingCount > 0;
    }

    private void RegisterDirectory_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFolderDialog { Title = "Susieプラグインのフォルダを選択" };
        if (dialog.ShowDialog(this) != true) return;
        try
        {
            PluginCatalogService.RegisterDirectory(_settings, dialog.FolderName);
            RefreshCatalog();
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, UserFacingErrorMessage.GetSummary(ex, "プラグインフォルダーの登録"), "フォルダ登録エラー",
                MessageBoxButton.OK, MessageBoxImage.Error);
        }
    }

    private async void Reload_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            RefreshCatalog();
            if (_reloadRuntime != null)
                await _reloadRuntime(_settings.Plugins);
            ApplyFilter();
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, UserFacingErrorMessage.GetSummary(ex, "Susieプラグインの再読み込み"), "プラグイン再読み込みエラー",
                MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private void RemoveMissing_Click(object sender, RoutedEventArgs e)
    {
        // ボタンを押した時点でもう一度走査し、追加・復元されたファイルを反映する。
        _catalog.Refresh(_settings);
        _settings.Save();
        ApplyFilter();

        int count = _settings.Plugins.Count(p => p.IsPresenceKnown && !p.IsPresent);
        if (count == 0) return;

        string message =
            $"ファイルが存在しないことを確認できたプラグイン登録情報を {count} 件削除します。\n\n" +
            "削除するのは plugins.json 内の登録情報だけです。\n" +
            "プラグインファイル、登録フォルダー、その他のファイルは削除・移動・変更しません。\n\n" +
            "この操作を実行しますか？";
        if (MessageBox.Show(this, message, "ファイルなし項目の一括整理",
            MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return;

        int removed = PluginCatalogService.RemoveMissingPlugins(_settings);
        if (removed == 0) return;
        _settings.Save();
        ApplyFilter();
        MessageBox.Show(this, $"{removed} 件の登録情報を整理しました。プラグインファイルには変更を加えていません。",
            "一括整理完了", MessageBoxButton.OK, MessageBoxImage.Information);
    }

    private void Unregister_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedPlugin is not { } plugin) return;
        if (MessageBox.Show(this, $"「{plugin.FileName}」の登録を解除します。ファイル自体は削除されません。",
            "登録解除の確認", MessageBoxButton.YesNo, MessageBoxImage.Question) != MessageBoxResult.Yes) return;
        PluginCatalogService.UnregisterPlugin(_settings, plugin);
        RefreshCatalog();
    }

    private void ToggleEnabled_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedPlugin is not { } plugin) return;
        if (plugin.IsAutoDisabled)
        {
            // 自動無効化されたプラグインは、明示的な操作で再有効化する。
            plugin.IsAutoDisabled = false;
            plugin.IsEnabled = true;
            // 「無効」フィルタ中でも、解除した項目を一覧に残してリロード操作へ進める。
            FilterCombo.SelectedIndex = 0;
        }
        else
        {
            plugin.IsEnabled = !plugin.IsEnabled;
        }
        _settings.Save();
        ApplyFilter();
    }

    private void PluginGrid_SelectionChanged(object sender, SelectionChangedEventArgs e) =>
        UpdatePriorityButtons();

    private void UpdatePriorityButtons()
    {
        // 単独登録では優先順位を変更する相手がいないため、誤解を招く操作を無効化する。
        // 複数件の境界操作は、MovePluginPriorityによる欠番修復を残すため従来どおり許可する。
        bool canMove = SelectedPlugin is not null && _settings.Plugins.Count > 1;
        MoveUpButton.IsEnabled = canMove;
        MoveDownButton.IsEnabled = canMove;
    }

    private void MoveUp_Click(object sender, RoutedEventArgs e) => MovePriority(-1);
    private void MoveDown_Click(object sender, RoutedEventArgs e) => MovePriority(1);

    private void MovePriority(int delta)
    {
        if (SelectedPlugin is not { } plugin) return;
        if (!PluginCatalogService.MovePluginPriority(_settings, plugin, delta)) return;

        _settings.Save();
        ApplyFilter();
        PluginGrid.SelectedItem = _visiblePlugins.FirstOrDefault(p => p.Path == plugin.Path);
        UpdatePriorityButtons();
    }
    private void Details_Click(object sender, RoutedEventArgs e) => ShowDetails();
    private void PluginGrid_MouseDoubleClick(object sender, MouseButtonEventArgs e) => ShowDetails();

    private void ShowDetails()
    {
        if (SelectedPlugin is not { } p) return;
        var details = new Window
        {
            Title = "プラグイン詳細 - " + p.FileName, Owner = this,
            Width = 640, Height = 330, WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Content = new TextBox
            {
                IsReadOnly = true, TextWrapping = TextWrapping.Wrap,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Margin = new Thickness(12),
                Text = $"ファイル名: {p.FileName}\nプラグイン名: {p.PluginName}\n標準拡張子: {p.DefaultExtension}\n形式名: {p.PluginFormatName}\nパス: {p.Path}\n形式: {p.Extension}\nアーキテクチャ: {p.ArchitectureLabel}\n状態: {p.StatusLabel}\n有効: {p.IsEnabled}\n一時無効化: {p.IsAutoDisabled}\n優先順位: {p.Priority}\n検出元: {p.SourceDirectory}\nエラー: {p.LastError}\n\n注: 有効/無効や優先順位の変更は「リロード」後に実行中のローダーへ反映されます。"
            }
        };
        details.ShowDialog();
    }

    private void FilterCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (IsInitialized) ApplyFilter();
    }

    private void Close_Click(object sender, RoutedEventArgs e) => Close();
}

using Microsoft.Win32;
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media.Imaging;
using System.Windows.Media;
using System.Threading;
using System.Threading.Tasks;

namespace MangaMeeyaNext
{
    public partial class MainWindow : Window
    {
        // 漫画の見開き表示では、横幅が縦幅を超える画像を単ページとして扱う。
        private readonly ImageLandscapeCache _landscapeImageCache = new();
        private readonly Dictionary<int, int> _previousDisplayStartCache = new();

        private readonly AppSettings _settings;
        private readonly SusieLoaderMode _activeSusieLoaderMode;
        private readonly ImageCacheService _imageCache;
        private readonly PluginCatalogSettings _pluginCatalogSettings;
        private readonly PluginCatalogService _pluginCatalog;
        private readonly SusieImageLoaderService _susieLoader;
        private bool _closeCleanupStarted;
        private bool _closingAfterCleanup;
        private bool _closeFinalizationQueued;
        private Task _susieInitializationTask = Task.CompletedTask;
        private CancellationTokenSource? _displayLoadCts;
        private CancellationTokenSource? _prefetchCts;
        private int _displayRequestId;
        private int _lastNavigationDirection = 1;
        private string[] _displayedImagePaths = Array.Empty<string>();
        private KeyConfigSettings _keyConfig;
        private GestureSettings _gestureSettings;
        private bool _gestureInProgress;
        private bool _gestureMoved;
        private MouseButton _gestureButton;
        private Point _gestureStartPoint;
        private readonly List<Point> _gesturePoints = new();
        private readonly GesturePathLengthTracker _gesturePathLength = new();
        private readonly PointCollection _gestureTrailPoints = new();
        private int _lastGesturePreviewPointCount;
        private ImageScaleMode _zoomMode = ImageScaleMode.FitWindow;
        private double _customZoom = 1.0;
        private List<string> _imageFiles = new();
        private ArchiveImageCollection? _activeArchive;
        private readonly Dictionary<string, ArchiveImageSource> _archiveImageSources =
            new(StringComparer.OrdinalIgnoreCase);
        private int _sourceOpenRequestId;
        private readonly ArchiveOpenTaskTracker _archiveOpenTasks = new();
        private readonly ArchiveRetirementTaskTracker _archiveRetirementTasks = new();
        private CancellationTokenSource? _archiveOpenCts;
        private CancellationTokenSource? _folderEnumerationCts;
        private CancellationTokenSource? _pageSeekCts;
        private CancellationTokenSource? _lastPageNavigationCts;
        private CancellationTokenSource? _pageNormalizationCts;

        private sealed record ArchiveImageSource(
            ArchiveImageCollection Collection,
            ArchiveImageEntry Entry);
        private int _currentIndex = -1;
        private bool _isFullScreen;
        private readonly WindowStateHistory _windowStateHistory = new();
        private Rect _windowedBounds;
        private WindowState _windowedState;
        private WindowStyle _windowedStyle;
        private ResizeMode _windowedResizeMode;
        private bool _windowedTopmost;
        private bool _spreadMode;
        private bool _rightToLeft = true;
        private bool _coverAlone = true;
        // 1枚ずらしで表紙を含む組にした場合だけ、現在の移動列の起点を変える。
        private bool _pairCover;
        private bool SoloCover => _coverAlone && !_pairCover;
        private bool AtSoloCover => _spreadMode && SoloCover && _currentIndex == 0 &&
            _imageFiles.Count > 1 && !IsLandscapeImage(0);

        public MainWindow()
        {
            InitializeComponent();
            StateChanged += MainWindow_StateChanged;
            GestureTrail.Points = _gestureTrailPoints;
            // 保存済み設定を読み込む
            _settings = AppSettings.Load();
            _keyConfig = KeyConfigSettings.Load();
            _gestureSettings = GestureSettings.Load();
            _settings.Normalize();
            RestoreWindowPlacement();
            _activeSusieLoaderMode = _settings.SusieLoaderMode;
            _imageCache = new ImageCacheService(CacheBudgetCalculator.ResolveBytes(_settings));
            _pluginCatalogSettings = PluginCatalogSettings.Load();
            _pluginCatalog = new PluginCatalogService();
            _pluginCatalog.Refresh(_pluginCatalogSettings);
            try
            {
                _pluginCatalogSettings.Save();
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    this,
                    UserFacingErrorMessage.GetSummary(ex, "プラグイン設定の保存"),
                    "プラグイン設定保存エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
            _susieLoader = new SusieImageLoaderService(
                ResolveSusieBridgePath, _pluginCatalogSettings.Plugins);
            _susieLoader.PluginAutoDisabled += OnSusiePluginAutoDisabled;
            Loaded += Window_Loaded;
            _spreadMode = _settings.SpreadMode;
            _rightToLeft = _settings.RightToLeft;
            _coverAlone = _settings.CoverAlone;
            LandscapeAloneMenuItem.IsChecked = _settings.LandscapeAlone;

            // 表示状態を復元
            MenuBarVisibilityMenuItem.IsChecked = _settings.MenuBarVisible;
            ToolBarVisibilityMenuItem.IsChecked = _settings.ToolBarVisible;
            SinglePageMenuItem.IsChecked = !_spreadMode;
            SpreadPageMenuItem.IsChecked = _spreadMode;
            RightToLeftMenuItem.IsChecked = _rightToLeft;
            LeftToRightMenuItem.IsChecked = !_rightToLeft;
            CoverAloneMenuItem.IsChecked = _coverAlone;
            UpdateSusieLoaderModeMenuItems();

            UpdateMenuBarVisibility();
            UpdateToolBarVisibility();
            RefreshToolBar();
            UpdatePageStatus();

            if (!string.IsNullOrWhiteSpace(AppSettings.LastLoadWarning))
            {
                MessageBox.Show(
                    this,
                    AppSettings.LastLoadWarning + "\n\n破損した元ファイルは、可能な範囲で .corrupt として保管しています。",
                    "設定ファイルの読み込み",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
        }

        private void RestoreWindowPlacement()
        {
            if (_settings.WindowLeft is not double left ||
                _settings.WindowTop is not double top ||
                _settings.WindowWidth is not double width ||
                _settings.WindowHeight is not double height)
                return;

            var virtualBounds = new Rect(
                SystemParameters.VirtualScreenLeft,
                SystemParameters.VirtualScreenTop,
                SystemParameters.VirtualScreenWidth,
                SystemParameters.VirtualScreenHeight);
            if (!WindowPlacementNormalizer.TryNormalize(
                    left, top, width, height, _settings.WindowMaximized,
                    virtualBounds, out WindowPlacement placement))
                return;

            WindowStartupLocation = WindowStartupLocation.Manual;
            Left = placement.Left;
            Top = placement.Top;
            Width = placement.Width;
            Height = placement.Height;
            WindowState = placement.IsMaximized ? WindowState.Maximized : WindowState.Normal;
            _windowStateHistory.SetLastNonMinimizedState(WindowState);
        }

        private void MainWindow_StateChanged(object? sender, EventArgs e)
        {
            if (_isFullScreen) return;
            _windowStateHistory.Observe(WindowState);
        }

        private void CaptureWindowPlacement()
        {
            Rect bounds;
            bool maximized;
            if (_isFullScreen)
            {
                bounds = _windowedBounds;
                maximized = _windowedState == WindowState.Maximized;
            }
            else
            {
                maximized = _windowStateHistory.ShouldPersistAsMaximized(WindowState);
                bounds = WindowState == WindowState.Normal
                    ? new Rect(Left, Top,
                        ActualWidth > 0 ? ActualWidth : Width,
                        ActualHeight > 0 ? ActualHeight : Height)
                    : RestoreBounds;
            }

            var virtualBounds = new Rect(
                SystemParameters.VirtualScreenLeft,
                SystemParameters.VirtualScreenTop,
                SystemParameters.VirtualScreenWidth,
                SystemParameters.VirtualScreenHeight);
            if (!WindowPlacementNormalizer.TryNormalize(
                    bounds.Left, bounds.Top, bounds.Width, bounds.Height,
                    maximized, virtualBounds, out WindowPlacement placement))
                return;

            _settings.WindowLeft = placement.Left;
            _settings.WindowTop = placement.Top;
            _settings.WindowWidth = placement.Width;
            _settings.WindowHeight = placement.Height;
            _settings.WindowMaximized = placement.IsMaximized;
        }

        private void Window_DragOver(object sender, DragEventArgs e)
        {
            e.Effects = HasSupportedDropItems(e.Data)
                ? DragDropEffects.Copy
                : DragDropEffects.None;
            e.Handled = true;
        }

        private async void Window_Drop(object sender, DragEventArgs e)
        {
            if (!e.Data.GetDataPresent(DataFormats.FileDrop) ||
                e.Data.GetData(DataFormats.FileDrop) is not string[] paths)
                return;

            if (!await EnsureSusiePluginsInitializedAsync()) return;

            string? skippedPath = null;
            foreach (string path in paths)
            {
                if (Directory.Exists(path))
                {
                    LoadImagesFromFolder(path, null);
                    return;
                }

                if (!File.Exists(path)) continue;
                if (ArchiveImageCollection.IsSupportedArchive(path))
                {
                    StartArchiveOpen(path);
                    return;
                }

                if (IsSkippedImageFile(path))
                {
                    skippedPath ??= path;
                    continue;
                }

                if (IsSupportedImageFile(path))
                {
                    LoadImagesFromFolder(Path.GetDirectoryName(path)!, path);
                    return;
                }
            }

            if (skippedPath is not null)
                ShowFileLoadMessage(skippedPath,
                    ImageExtensionPolicy.GetSkippedMessage(skippedPath),
                    $"拡張子 {Path.GetExtension(skippedPath)} は「読み込みをスキップする拡張子」に設定されています。画像デコーダーやSusieプラグインへ渡していません。");
        }

        private bool HasSupportedDropItems(IDataObject data)
        {
            if (!data.GetDataPresent(DataFormats.FileDrop) ||
                data.GetData(DataFormats.FileDrop) is not string[] paths)
                return false;

            return paths.Any(path =>
                Directory.Exists(path) ||
                (File.Exists(path) &&
                 (ArchiveImageCollection.IsSupportedArchive(path) ||
                  IsSkippedImageFile(path) ||
                  IsSupportedImageFile(path) ||
                  _activeSusieLoaderMode != SusieLoaderMode.StandardOnly)));
        }

        private void UpdateSusieLoaderModeMenuItems()
        {
            SusieStandardOnlyMenuItem.IsChecked = _settings.SusieLoaderMode == SusieLoaderMode.StandardOnly;
            SusieStandardFirstMenuItem.IsChecked = _settings.SusieLoaderMode == SusieLoaderMode.StandardFirst;
            SusieFirstMenuItem.IsChecked = _settings.SusieLoaderMode == SusieLoaderMode.SusieFirst;
            SusieOnlyMenuItem.IsChecked = _settings.SusieLoaderMode == SusieLoaderMode.SusieOnly;
        }

        private void SetSusieLoaderMode(SusieLoaderMode mode)
        {
            if (_settings.SusieLoaderMode == mode)
            {
                UpdateSusieLoaderModeMenuItems();
                return;
            }

            SusieLoaderMode previousMode = _settings.SusieLoaderMode;
            _settings.SusieLoaderMode = mode;
            try
            {
                _settings.Save();
                UpdateSusieLoaderModeMenuItems();
                MessageBox.Show(
                    this,
                    "Susie読み込み方式を保存しました。変更は次回起動時から反映されます。",
                    "Susie読み込み方式",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
            }
            catch (Exception ex)
            {
                _settings.SusieLoaderMode = previousMode;
                UpdateSusieLoaderModeMenuItems();
                MessageBox.Show(
                    this,
                    $"Susie読み込み方式を保存できませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "Susie読み込み方式の保存")}",
                    "設定保存エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
        }

        private void SusieStandardOnlyMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetSusieLoaderMode(SusieLoaderMode.StandardOnly);

        private void SusieStandardFirstMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetSusieLoaderMode(SusieLoaderMode.StandardFirst);

        private void SusieFirstMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetSusieLoaderMode(SusieLoaderMode.SusieFirst);

        private void SusieOnlyMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetSusieLoaderMode(SusieLoaderMode.SusieOnly);

        private void PerformanceSettingsMenuItem_Click(object sender, RoutedEventArgs e)
        {
            var window = new PerformanceSettingsWindow(_settings) { Owner = this };
            if (window.ShowDialog() != true || window.ResultSettings is not { } result)
                return;

            var previous = new PerformanceSettingsValues(
                _settings.UseFixedCacheLimit,
                _settings.CacheMemoryPercent,
                _settings.CacheLimitMegabytes,
                _settings.PrefetchForwardPages,
                _settings.PrefetchBackwardPages,
                _settings.DoublePrefetchInSpreadMode,
                _settings.DecodeTemporaryDirectory,
                _settings.FixedMoveSmallPages,
                _settings.FixedMoveMediumPages,
                _settings.FixedMoveLargePages,
                _settings.PageJumpPages,
                _settings.FixedImagePages,
                _settings.RatioDivisions);

            _settings.UseFixedCacheLimit = result.UseFixedCacheLimit;
            _settings.CacheMemoryPercent = result.CacheMemoryPercent;
            _settings.CacheLimitMegabytes = result.CacheLimitMegabytes;
            _settings.PrefetchForwardPages = result.PrefetchForwardPages;
            _settings.PrefetchBackwardPages = result.PrefetchBackwardPages;
            _settings.DoublePrefetchInSpreadMode = result.DoublePrefetchInSpreadMode;
            _settings.DecodeTemporaryDirectory = result.DecodeTemporaryDirectory;
            _settings.FixedMoveSmallPages = result.FixedMoveSmallPages;
            _settings.FixedMoveMediumPages = result.FixedMoveMediumPages;
            _settings.FixedMoveLargePages = result.FixedMoveLargePages;
            _settings.PageJumpPages = result.PageJumpPages;
            _settings.FixedImagePages = result.FixedImagePages;
            _settings.RatioDivisions = result.RatioDivisions;
            _settings.Normalize();

            try
            {
                _settings.Save();
                _imageCache.SetBudget(CacheBudgetCalculator.ResolveBytes(_settings));
                if (_currentIndex >= 0)
                    SchedulePrefetch();
            }
            catch (Exception ex)
            {
                _settings.UseFixedCacheLimit = previous.UseFixedCacheLimit;
                _settings.CacheMemoryPercent = previous.CacheMemoryPercent;
                _settings.CacheLimitMegabytes = previous.CacheLimitMegabytes;
                _settings.PrefetchForwardPages = previous.PrefetchForwardPages;
                _settings.PrefetchBackwardPages = previous.PrefetchBackwardPages;
                _settings.DoublePrefetchInSpreadMode = previous.DoublePrefetchInSpreadMode;
                _settings.DecodeTemporaryDirectory = previous.DecodeTemporaryDirectory;
                _settings.FixedMoveSmallPages = previous.FixedMoveSmallPages;
                _settings.FixedMoveMediumPages = previous.FixedMoveMediumPages;
                _settings.FixedMoveLargePages = previous.FixedMoveLargePages;
                _settings.PageJumpPages = previous.PageJumpPages;
                _settings.FixedImagePages = previous.FixedImagePages;
                _settings.RatioDivisions = previous.RatioDivisions;
                MessageBox.Show(
                    this,
                    $"ページ移動・先読み・キャッシュ設定を保存できませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "ページ移動・先読み・キャッシュ設定の保存")}",
                    "設定保存エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
        }

        private void ImageLoadSettingsMenuItem_Click(object sender, RoutedEventArgs e)
        {
            var window = new ImageLoadSettingsWindow(_settings) { Owner = this };
            if (window.ShowDialog() != true)
                return;

            List<string>? result = window.ResultExtensions;
            if (result is null)
                return;

            List<string> previous = _settings.SkipImageExtensions;
            _settings.SkipImageExtensions = result;
            try
            {
                _settings.Normalize();
                _settings.Save();
                CacheStatusText.Text = $"読み込みスキップ拡張子: {_settings.SkipImageExtensions.Count}件";
            }
            catch (Exception ex)
            {
                _settings.SkipImageExtensions = previous;
                MessageBox.Show(
                    this,
                    $"画像読み込み設定を保存できませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "画像読み込み設定の保存")}",
                    "設定保存エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
        }

        private void PluginManagerMenuItem_Click(object sender, RoutedEventArgs e)
        {
            SyncRuntimePluginState();
            var window = new PluginManagerWindow(
                _pluginCatalogSettings, ReloadSusiePluginsAsync) { Owner = this };
            window.ShowDialog();
            SyncRuntimePluginState();
        }

        private static string ResolveSusieBridgePath(SusiePluginArchitecture architecture)
        {
            string folder = architecture switch
            {
                SusiePluginArchitecture.X86 => "x86",
                SusiePluginArchitecture.X64 => "x64",
                _ => throw new NotSupportedException($"未対応のSusieプラグインbit数です: {architecture}")
            };
            return Path.Combine(AppContext.BaseDirectory, "SusieBridge", folder, "SusieBridge.exe");
        }

        private async void Window_Loaded(object sender, RoutedEventArgs e)
        {
            ShowAutoDisabledPluginNotice();
            if (_activeSusieLoaderMode == SusieLoaderMode.StandardOnly) return;
            _susieInitializationTask = InitializeSusiePluginsAsync();
            await _susieInitializationTask;
        }

        private void ShowAutoDisabledPluginNotice()
        {
            SusiePluginEntry[] disabled = _pluginCatalogSettings.Plugins
                .Where(plugin => plugin.IsAutoDisabled && plugin.IsPresent)
                .ToArray();
            if (disabled.Length == 0) return;

            string names = string.Join(Environment.NewLine, disabled.Select(plugin => $"・{plugin.FileName}"));
            MessageBox.Show(this,
                "前回の実行中に連続したブリッジ障害が発生したため、次のSusieプラグインを一時無効化しています。" +
                Environment.NewLine + Environment.NewLine + names + Environment.NewLine + Environment.NewLine +
                "確認後、プラグイン管理画面で「有効 / 無効」を押して再有効化し、「リロード」を実行してください。",
                "Susieプラグインの一時無効化", MessageBoxButton.OK, MessageBoxImage.Warning);
        }

        private void OnSusiePluginAutoDisabled(SusiePluginEntry plugin)
        {
            if (Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished) return;
            Dispatcher.BeginInvoke(new Action(() =>
            {
                SyncRuntimePluginState();
                try
                {
                    _pluginCatalogSettings.Save();
                    CacheStatusText.Text = $"Susieプラグインを一時無効化しました: {plugin.FileName}";
                }
                catch (Exception ex)
                {
                    CacheStatusText.Text = $"Susieプラグインの一時無効化状態を保存できませんでした: {UserFacingErrorMessage.GetSummary(ex, "Susieプラグイン状態の保存")}";
                }
            }));
        }

        private async Task InitializeSusiePluginsAsync()
        {
            try
            {
                await _susieLoader.InitializeAsync();
                SyncRuntimePluginState();
                _pluginCatalogSettings.Save();
            }
            catch (Exception ex)
            {
                CacheStatusText.Text = $"Susieプラグイン初期化エラー: {UserFacingErrorMessage.GetSummary(ex, "Susieプラグインの初期化")}";
            }
        }

        private async Task<bool> EnsureSusiePluginsInitializedAsync()
        {
            if (_activeSusieLoaderMode != SusieLoaderMode.StandardOnly)
                await _susieInitializationTask;

            // 初期化待ちの間に終了要求が来た場合、UIイベントの後続処理を開始しない。
            return !_closeCleanupStarted;
        }

        private async Task ReloadSusiePluginsAsync(IReadOnlyList<SusiePluginEntry> plugins)
        {
            await _susieLoader.ReloadAsync(plugins);
            SyncRuntimePluginState();
            _pluginCatalogSettings.Save();
        }

        private void SyncRuntimePluginState()
        {
            foreach (SusiePluginEntry runtime in _susieLoader.Plugins)
            {
                SusiePluginEntry? saved = _pluginCatalogSettings.Plugins.FirstOrDefault(
                    item => string.Equals(item.Path, runtime.Path, StringComparison.OrdinalIgnoreCase));
                if (saved == null) continue;
                saved.LastError = runtime.LastError;
                saved.DefaultExtension = runtime.DefaultExtension;
                saved.PluginName = runtime.PluginName;
                saved.PluginFormatName = runtime.PluginFormatName;
                saved.IsAutoDisabled = runtime.IsAutoDisabled;
            }
        }

        private async void OpenFileMenuItem_Click(object sender, RoutedEventArgs e)
        {
            if (!await EnsureSusiePluginsInitializedAsync()) return;
            var dialog = new OpenFileDialog
            {
                Title = "画像ファイル・書庫を開く",
                Filter = "対応画像・書庫・Susieプラグイン画像|*.jpg;*.jpeg;*.png;*.bmp;*.gif;*.tif;*.tiff;*.webp;*.zip;*.rar;*.*|すべてのファイル|*.*",
                CheckFileExists = true,
                Multiselect = false
            };

            if (dialog.ShowDialog(this) != true) return;

            string path = dialog.FileName;
            if (ArchiveImageCollection.IsSupportedArchive(path))
                StartArchiveOpen(path);
            else if (IsSkippedImageFile(path))
                ShowFileLoadMessage(path,
                    ImageExtensionPolicy.GetSkippedMessage(path),
                    $"拡張子 {Path.GetExtension(path)} は「読み込みをスキップする拡張子」に設定されています。画像デコーダーやSusieプラグインへ渡していません。");
            else if (IsSupportedImageFile(path))
                LoadImagesFromFolder(Path.GetDirectoryName(path)!, path);
            else
            {
                string extension = Path.GetExtension(path);
                ShowFileLoadMessage(path,
                    "このファイルは画像として認識できません。",
                    $"拡張子 {extension} は既知の画像形式ではなく、有効なSusie画像IFプラグインも対応を宣言していません。拡張子が未知の形式は、実行ファイルや文書を誤って画像処理へ渡さないよう自動では候補に含めません。");
            }
        }

        private async void OpenFolderMenuItem_Click(object sender, RoutedEventArgs e)
        {
            if (!await EnsureSusiePluginsInitializedAsync()) return;
            var dialog = new OpenFolderDialog
            {
                Title = "画像フォルダを開く",
                Multiselect = false
            };

            if (dialog.ShowDialog(this) == true)
            {
                LoadImagesFromFolder(dialog.FolderName, null);
            }
        }

        private void StartArchiveOpen(string archivePath)
        {
            if (_closeCleanupStarted) return;
            _archiveOpenTasks.Track(LoadImagesFromArchiveAsync(archivePath));
        }

        private async Task LoadImagesFromArchiveAsync(string archivePath)
        {
            _folderEnumerationCts?.Cancel();
            _archiveOpenCts?.Cancel();
            var requestCts = new CancellationTokenSource();
            _archiveOpenCts = requestCts;
            CancelPendingPageSeek();
            int requestId = ++_sourceOpenRequestId;
            Func<string, bool> candidatePredicate = CreateImageCandidatePredicate();
            Mouse.OverrideCursor = Cursors.Wait;
            ArchiveImageCollection? opened = null;
            try
            {
                // 書庫を開く処理とエントリの自然順ソートはUIスレッド外で実行する。
                opened = await Task.Run(
                    () => ArchiveImageCollection.Open(
                        archivePath, isSupportedImage: candidatePredicate),
                    requestCts.Token);
                requestCts.Token.ThrowIfCancellationRequested();
                if (requestId != _sourceOpenRequestId)
                {
                    opened.Dispose();
                    opened = null;
                    return;
                }

                ArchiveImageCollection archiveForSort = opened
                    ?? throw new InvalidOperationException("書庫が開かれていません。");
                ArchiveImageEntry[] entries = await Task.Run(
                    () => ArchiveImageEntrySorter.Sort(
                        archiveForSort.Images, NaturalFileNameComparer.Instance, requestCts.Token),
                    requestCts.Token);

                requestCts.Token.ThrowIfCancellationRequested();
                if (requestId != _sourceOpenRequestId)
                {
                    opened.Dispose();
                    opened = null;
                    return;
                }

                if (entries.Length == 0)
                {
                    opened.Dispose();
                    opened = null;
                    ShowFileLoadMessage(
                        archivePath,
                        "この書庫に表示できる画像候補がありません。",
                        "既知の画像拡張子、または有効なSusie画像IFプラグインが対応を宣言した拡張子が対象です。「読み込みをスキップする拡張子」に登録された項目は候補から除外されます。");
                    return;
                }

                CancelPrefetch();
                RetireActiveArchive();
                _activeArchive = opened;
                opened = null;
                _archiveImageSources.Clear();
                string archiveId = Guid.NewGuid().ToString("N");
                _imageFiles = new List<string>(entries.Length);
                foreach (ArchiveImageEntry entry in entries)
                {
                    string key = $"archive://{archiveId}/{entry.Index}";
                    _imageFiles.Add(key);
                    _archiveImageSources.Add(key, new ArchiveImageSource(_activeArchive, entry));
                }

                _landscapeImageCache.Clear();
                _previousDisplayStartCache.Clear();
                _pageNavigation.Cancel();
                _currentIndex = 0;
                _lastNavigationDirection = 1;
                MemoryLifecycleDiagnostics.Record(
                    "書庫読み込み完了",
                    _imageCache,
                    _archiveImageSources.Count,
                    _archiveRetirementTasks.PendingCount,
                    _landscapeImageCache.PendingReadCount);
                ShowCurrentImage();
            }
            catch (OperationCanceledException) when (requestCts.IsCancellationRequested)
            {
                opened?.Dispose();
                opened = null;
                // 新しいソース要求または終了処理によるキャンセルは通知しない。
            }
            catch (Exception ex)
            {
                opened?.Dispose();
                opened = null;
                if (requestId == _sourceOpenRequestId)
                {
                    // 書庫を開けない場合も画像読み込みエラーと同じ画面内に概要と詳細を表示する。
                    ShowFileLoadMessage(
                        archivePath,
                        UserFacingErrorMessage.GetSummary(ex, "書庫の読み込み"),
                        ex.ToString());
                }
            }
            finally
            {
                if (ReferenceEquals(_archiveOpenCts, requestCts))
                    _archiveOpenCts = null;
                requestCts.Dispose();

                if (requestId == _sourceOpenRequestId)
                    Mouse.OverrideCursor = null;
            }
        }

        private void RetireActiveArchive()
        {
            ArchiveImageCollection? previous = _activeArchive;
            if (previous == null) return;

            int retiredArchiveEntryCount = _archiveImageSources.Count;
            // キャッシュ待機のスナップショット取得より先に新規読み取りを止める。
            previous.StopAcceptingReads();
            MemoryLifecycleDiagnostics.Record(
                "書庫退役開始・読み取り受付停止",
                _imageCache,
                retiredArchiveEntryCount,
                _archiveRetirementTasks.PendingCount,
                _landscapeImageCache.PendingReadCount);
            _displayRequestId++;
            _displayLoadCts?.Cancel();
            CancelPrefetch();
            _activeArchive = null;
            string[] previousArchiveKeys = _archiveImageSources.Keys.ToArray();
            _archiveImageSources.Clear();

            // 旧書庫に属する画像デコードとヘッダー判定の両方が完了してから破棄する。
            // ヘッダー判定は待機側だけでなく、実際の同期I/Oとストリーム解放まで待つ。
            Task landscapeReads = _landscapeImageCache.ClearAndWaitForPendingReadsAsync();
            Task retirementTask = Task.Run(async () =>
            {
                await ArchiveDisposalCoordinator.DisposeAfterPendingLoadsAsync(
                    async () =>
                    {
                        await _imageCache.WaitForPendingLoadsAsync(previousArchiveKeys)
                            .ConfigureAwait(false);
                        await landscapeReads.ConfigureAwait(false);
                        MemoryLifecycleDiagnostics.Record(
                            "旧書庫読み込み完了",
                            _imageCache,
                            retiredArchiveEntryCount,
                            _archiveRetirementTasks.PendingCount,
                            _landscapeImageCache.PendingReadCount);
                        // 旧書庫の読み込みが全て終わってから、その書庫のデコード画像だけを解放する。
                        // 新書庫・通常ファイルのキャッシュは維持し、旧書庫キーのピン留めも解除する。
                        _imageCache.RemoveCachedKeys(previousArchiveKeys);
                        MemoryLifecycleDiagnostics.Record(
                            "旧書庫キャッシュ除去",
                            _imageCache,
                            retiredArchiveEntryCount,
                            _archiveRetirementTasks.PendingCount,
                            _landscapeImageCache.PendingReadCount);
                    },
                    () =>
                    {
                        try
                        {
                            previous.Dispose();
                            MemoryLifecycleDiagnostics.Record(
                                "書庫破棄完了",
                                _imageCache,
                                retiredArchiveEntryCount,
                                _archiveRetirementTasks.PendingCount,
                                _landscapeImageCache.PendingReadCount);
                        }
                        catch
                        {
                            MemoryLifecycleDiagnostics.Record(
                                "書庫破棄失敗",
                                _imageCache,
                                retiredArchiveEntryCount,
                                _archiveRetirementTasks.PendingCount,
                                _landscapeImageCache.PendingReadCount);
                            throw;
                        }
                    }).ConfigureAwait(false);
            });
            _archiveRetirementTasks.Track(retirementTask);
        }

        private Task<BitmapSource> GetImageAsync(
            string sourceKey,
            CancellationToken cancellationToken)
        {
            string displayName = GetImageDisplayName(sourceKey);
            string decodeTemporaryDirectory = _settings.DecodeTemporaryDirectory;
            if (IsSkippedImageFile(displayName))
                throw new NotSupportedException(ImageExtensionPolicy.GetSkippedMessage(displayName));

            if (_archiveImageSources.TryGetValue(sourceKey, out ArchiveImageSource? source))
            {
                return _imageCache.GetDecodedAsync(
                    sourceKey,
                    token => _susieLoader.LoadImageAsync(
                        standardToken =>
                        {
                            using Stream imageStream = source.Collection.OpenImageDecodeStream(
                                source.Entry, standardToken);
                            return Task.FromResult(
                                ImageCacheService.DecodeStream(
                                    imageStream, standardToken, decodeTemporaryDirectory));
                        },
                        async susieToken =>
                        {
                            using MemoryStream imageStream = await source.Collection
                                .OpenImageAsync(source.Entry, susieToken).ConfigureAwait(false);
                            if (!imageStream.TryGetBuffer(out ArraySegment<byte> segment) ||
                                segment.Array is null)
                                throw new InvalidDataException("書庫画像データをメモリ入力として参照できません。");

                            return new ReadOnlyMemory<byte>(
                                segment.Array, segment.Offset, checked((int)imageStream.Length));
                        },
                        Path.GetExtension(source.Entry.EntryPath),
                        _activeSusieLoaderMode,
                        token),
                    cancellationToken);
            }

            string fullPath = Path.GetFullPath(sourceKey);
            return _imageCache.GetDecodedAsync(
                fullPath,
                token => _susieLoader.LoadImageAsync(
                    fullPath,
                    standardToken => ImageCacheService.DecodeFileAsync(fullPath, standardToken),
                    _activeSusieLoaderMode,
                    token),
                cancellationToken);
        }

        private string GetImageDisplayName(string sourceKey)
        {
            return _archiveImageSources.TryGetValue(sourceKey, out ArchiveImageSource? source)
                ? source.Entry.EntryPath
                : Path.GetFileName(sourceKey);
        }

        private async void ThumbnailMenuItem_Click(object sender, RoutedEventArgs e) =>
            await ShowThumbnailsAsync();

        private async Task ShowThumbnailsAsync()
        {
            if (_imageFiles.Count == 0) return;

            if (!await EnsureSusiePluginsInitializedAsync()) return;
            string[] sourceKeys = _imageFiles.ToArray();
            string[] displayNames = sourceKeys.Select(GetImageDisplayName).ToArray();
            var dialog = new ThumbnailWindow(
                displayNames,
                _currentIndex,
                (index, token) => GetImageAsync(sourceKeys[index], token))
            {
                Owner = this
            };

            if (dialog.ShowDialog() == true &&
                dialog.SelectedIndex is int selectedIndex &&
                selectedIndex >= 0 && selectedIndex < _imageFiles.Count)
            {
                CancelPendingPageSeek();
                int navigationRequest = _navigationRequestId;
                int sourceRequest = _sourceOpenRequestId;
                var requestCts = new CancellationTokenSource();
                _pageNormalizationCts = requestCts;
                try
                {
                    int target = await NormalizeDisplayStartIndexAsync(
                        selectedIndex, requestCts.Token);
                    if (requestCts.IsCancellationRequested ||
                        navigationRequest != _navigationRequestId ||
                        sourceRequest != _sourceOpenRequestId ||
                        _closeCleanupStarted)
                        return;
                    _currentIndex = target;
                    ShowCurrentImage();
                }
                catch (OperationCanceledException) when (
                    requestCts.IsCancellationRequested ||
                    navigationRequest != _navigationRequestId ||
                    sourceRequest != _sourceOpenRequestId ||
                    _closeCleanupStarted)
                {
                    // 後続のページ操作・ソース切替で古くなったサムネイル選択を破棄する。
                }
                catch (Exception ex)
                {
                    ShowPageNavigationError(ex);
                }
                finally
                {
                    if (ReferenceEquals(_pageNormalizationCts, requestCts))
                        _pageNormalizationCts = null;
                    requestCts.Dispose();
                }
            }
        }

        private bool IsSkippedImageFile(string path) =>
            ImageExtensionPolicy.IsSkipped(path, _settings.SkipImageExtensions);

        private bool IsSupportedImageFile(string path) =>
            ImageExtensionPolicy.IsImageCandidate(
                path,
                _settings.SkipImageExtensions,
                extension => _activeSusieLoaderMode != SusieLoaderMode.StandardOnly &&
                    _susieLoader.SupportsExtension(extension));

        private Func<string, bool> CreateImageCandidatePredicate()
        {
            string[] skippedExtensions = _settings.SkipImageExtensions.ToArray();
            return path => ImageExtensionPolicy.IsImageCandidate(
                path,
                skippedExtensions,
                extension => _activeSusieLoaderMode != SusieLoaderMode.StandardOnly &&
                    _susieLoader.SupportsExtension(extension));
        }

        private void ShowFileLoadMessage(string path, string summary, string detail)
        {
            if (_closeCleanupStarted) return;

            ++_sourceOpenRequestId;
            _archiveOpenCts?.Cancel();
            _folderEnumerationCts?.Cancel();
            CancelPendingPageSeek();
            _displayRequestId++;
            _displayLoadCts?.Cancel();
            CancelPrefetch();
            RetireActiveArchive();

            _imageFiles.Clear();
            _currentIndex = -1;
            _displayedImagePaths = Array.Empty<string>();
            _imageCache.SetPinnedKeys(Array.Empty<string>());
            _landscapeImageCache.Clear();
            _previousDisplayStartCache.Clear();
            CurrentImage.Source = LeftPageImage.Source = RightPageImage.Source = null;
            CurrentImage.Visibility = LeftPageImage.Visibility = RightPageImage.Visibility = Visibility.Collapsed;
            LeftPageImage.Visibility = RightPageImage.Visibility = Visibility.Collapsed;
            LeftPageErrorPanel.Visibility = RightPageErrorPanel.Visibility = Visibility.Collapsed;
            SpreadImagePanel.Visibility = Visibility.Collapsed;

            ImagePlaceholder.Text = summary;
            ImageErrorDetailText.Text = detail;
            ImageErrorDetailsToggle.Visibility = string.IsNullOrWhiteSpace(detail)
                ? Visibility.Collapsed : Visibility.Visible;
            ImageErrorCopyButton.Visibility = string.IsNullOrWhiteSpace(detail)
                ? Visibility.Collapsed : Visibility.Visible;
            UpdateErrorDetailVisibility();
            ImagePlaceholderPanel.Visibility = Visibility.Visible;
            FileStatusText.Text = Path.GetFileName(path);
            CacheStatusText.Text = "先読み: 待機中";
            Mouse.OverrideCursor = null;
            UpdatePageStatus();
            RefreshToolBar();
        }

        internal async void LoadImagesFromFolder(string folderPath, string? selectedFile)
        {
            if (_closeCleanupStarted) return;

            // 新しいフォルダー要求を即時に採番し、旧列挙をキャンセルする。
            int requestId = ++_sourceOpenRequestId;
            _archiveOpenCts?.Cancel();
            _folderEnumerationCts?.Cancel();
            CancelPendingPageSeek();
            var requestCts = new CancellationTokenSource();
            _folderEnumerationCts = requestCts;
            Func<string, bool> candidatePredicate = CreateImageCandidatePredicate();
            Mouse.OverrideCursor = Cursors.Wait;

            try
            {
                List<string> files = await FolderImageEnumerator.EnumerateAsync(
                    folderPath,
                    candidatePredicate,
                    NaturalFileNameComparer.Instance,
                    requestCts.Token);

                if (requestCts.IsCancellationRequested ||
                    requestId != _sourceOpenRequestId ||
                    _closeCleanupStarted)
                    return;

                if (files.Count == 0)
                {
                    RetireActiveArchive();
                    _displayRequestId++;
                    _displayLoadCts?.Cancel();
                    CancelPrefetch();
                    _displayedImagePaths = Array.Empty<string>();
                    _imageCache.SetPinnedKeys(Array.Empty<string>());
                    _imageFiles.Clear();
                    _currentIndex = -1;
                    CurrentImage.Source = null;
                    LeftPageImage.Source = null;
                    RightPageImage.Source = null;
                    CurrentImage.Visibility = Visibility.Collapsed;
                    LeftPageImage.Visibility = Visibility.Collapsed;
                    RightPageImage.Visibility = Visibility.Collapsed;
                    SpreadImagePanel.Visibility = Visibility.Collapsed;
                    ImagePlaceholder.Text = "このフォルダに対応画像ファイルがありません";
                    ImageErrorDetailsToggle.Visibility = Visibility.Collapsed;
                    ImageErrorCopyButton.Visibility = Visibility.Collapsed;
                    ImageErrorDetailText.Visibility = Visibility.Collapsed;
                    ImagePlaceholderPanel.Visibility = Visibility.Visible;
                    UpdatePageStatus();
                    return;
                }

                CancelPrefetch();
                RetireActiveArchive();
                _imageFiles = files;
                _landscapeImageCache.Clear();
                _previousDisplayStartCache.Clear();
                _pageNavigation.Cancel();
                _currentIndex = selectedFile == null
                    ? 0
                    : _imageFiles.FindIndex(file =>
                        string.Equals(file, selectedFile, StringComparison.OrdinalIgnoreCase));

                if (_currentIndex < 0)
                    _currentIndex = 0;

                ShowCurrentImage();
            }
            catch (OperationCanceledException) when (requestCts.IsCancellationRequested)
            {
                // より新しいフォルダー/書庫要求、または終了処理で古い列挙を破棄する。
            }
            catch (Exception ex)
            {
                if (requestId == _sourceOpenRequestId && !_closeCleanupStarted)
                {
                    MessageBox.Show(
                        this,
                        $"フォルダを読み込めませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "フォルダーの読み込み")}",
                        "読み込みエラー",
                        MessageBoxButton.OK,
                        MessageBoxImage.Warning);
                }
            }
            finally
            {
                if (ReferenceEquals(_folderEnumerationCts, requestCts))
                    _folderEnumerationCts = null;
                requestCts.Dispose();

                if (requestId == _sourceOpenRequestId)
                    Mouse.OverrideCursor = null;
            }
        }

        private async void ShowCurrentImage(VerticalPageScroll? scrollTurn = null, bool pairCover = false)
        {
            if (_currentIndex < 0 || _currentIndex >= _imageFiles.Count) return;
            if (_pairCover != pairCover)
            {
                _pairCover = pairCover;
                _previousDisplayStartCache.Clear();
            }

            int requestId = ++_displayRequestId;
            var requestCts = new CancellationTokenSource();
            CancellationTokenSource? previousRequest = _displayLoadCts;
            _displayLoadCts = requestCts;
            previousRequest?.Cancel();

            string[] displayPaths = new[] { _imageFiles[_currentIndex] };
            try
            {
                // 現在ページと前後ページの寸法判定をバックグラウンドで完了させる。
                await EnsureLandscapeImagesAsync(
                    Math.Max(0, _currentIndex - 1),
                    Math.Min(_imageFiles.Count - 1, _currentIndex + 1),
                    requestCts.Token);

                if (requestCts.IsCancellationRequested || requestId != _displayRequestId)
                    return;

                int displayEnd = GetDisplayEndIndex(_currentIndex, _pairCover);
                displayPaths = _imageFiles
                    .Skip(_currentIndex)
                    .Take(displayEnd - _currentIndex + 1)
                    .ToArray();
                // 新しい画像の読み込みが完了するまでは、画面に残っている旧画像も保護する。
                _imageCache.SetPinnedPaths(_displayedImagePaths.Concat(displayPaths));

                UpdatePageStatus();
                FileStatusText.Text = displayPaths.Length == 1
                    ? GetImageDisplayName(displayPaths[0])
                    : $"{GetImageDisplayName(displayPaths[0])} / {GetImageDisplayName(displayPaths[^1])}";
                CacheStatusText.Text = "先読み: 表示画像を読み込み中…";

                bool landscapeImage = _spreadMode && IsLandscapeImage(_currentIndex);
                bool singlePage = DisplayLayoutPlanner.IsSinglePageDisplay(
                    _imageFiles.Count, _currentIndex, _spreadMode, SoloCover, IsLandscapeImage);

                BitmapSource? first;
                BitmapSource? second = null;
                Exception? firstError = null;
                Exception? secondError = null;

                if (singlePage)
                {
                    // 単ページは従来どおり、失敗したページ全体をエラー表示する。
                    Task<BitmapSource> displayLoad =
                        PrefetchPromotionCoordinator.StartDisplayAndCancelPrefetch(
                            () => GetImageAsync(displayPaths[0], requestCts.Token),
                            CancelPrefetch);
                    first = await displayLoad;
                }
                else
                {
                    // 見開きの左右は独立して読み込み、一方の失敗で正常側を失わない。
                    Task<SpreadImageLoadResult<BitmapSource>> spreadLoad =
                        PrefetchPromotionCoordinator.StartDisplayAndCancelPrefetch(
                            () => SpreadImageLoadCoordinator.LoadAsync(
                                GetImageAsync,
                                displayPaths[0],
                                displayPaths.Length > 1 ? displayPaths[1] : null,
                                requestCts.Token),
                            CancelPrefetch);
                    SpreadImageLoadResult<BitmapSource> result = await spreadLoad;
                    first = result.FirstImage;
                    firstError = result.FirstError;
                    second = result.SecondImage;
                    secondError = result.SecondError;
                }

                if (requestCts.IsCancellationRequested || requestId != _displayRequestId)
                    return;

                if (singlePage)
                {
                    ImageErrorDetailsToggle.Visibility = Visibility.Collapsed;
                    LeftPageErrorDetailsToggle.Visibility = RightPageErrorDetailsToggle.Visibility = Visibility.Collapsed;
                    UpdateErrorDetailVisibility();
                    DisplayImageSourcePresenter.ShowSinglePage(
                        CurrentImage, LeftPageImage, RightPageImage, first);
                    CurrentImage.Visibility = Visibility.Visible;
                    LeftPageImage.Visibility = RightPageImage.Visibility = Visibility.Collapsed;
                    LeftPageErrorPanel.Visibility = RightPageErrorPanel.Visibility = Visibility.Collapsed;
                    SpreadImagePanel.Visibility = Visibility.Collapsed;
                    FileStatusText.Text = GetImageDisplayName(displayPaths[0]);
                    if (landscapeImage)
                        FileStatusText.Text += "（横長画像・単ページ表示）";
                }
                else
                {
                    // 右綴じでは単独の表紙を左、末尾の余りを右に置く。左綴じは逆。
                    bool firstOnRight = _rightToLeft != AtSoloCover;
                    CurrentImage.Visibility = Visibility.Collapsed;
                    DisplayImageSourcePresenter.ShowSpread(
                        CurrentImage, LeftPageImage, RightPageImage,
                        firstOnRight ? second : first,
                        firstOnRight ? first : second);
                    // 失敗・空白側に前のページのサイズが残らないよう、いったん自動サイズへ戻す。
                    if (LeftPageImage.Source is null)
                    {
                        LeftPageImage.Width = double.NaN;
                        LeftPageImage.Height = double.NaN;
                    }
                    if (RightPageImage.Source is null)
                    {
                        RightPageImage.Width = double.NaN;
                        RightPageImage.Height = double.NaN;
                    }

                    Exception? leftError = firstOnRight ? secondError : firstError;
                    Exception? rightError = firstOnRight ? firstError : secondError;
                    LeftPageErrorText.Text = leftError is null
                        ? "" : ImageLoadErrorMessage.GetSummary(leftError);
                    RightPageErrorText.Text = rightError is null
                        ? "" : ImageLoadErrorMessage.GetSummary(rightError);
                    LeftPageErrorDetailText.Text = leftError?.ToString() ?? "";
                    RightPageErrorDetailText.Text = rightError?.ToString() ?? "";
                    LeftPageErrorDetailsToggle.Visibility = leftError is null
                        ? Visibility.Collapsed : Visibility.Visible;
                    RightPageErrorDetailsToggle.Visibility = rightError is null
                        ? Visibility.Collapsed : Visibility.Visible;
                    LeftPageErrorCopyButton.Visibility = leftError is null ? Visibility.Collapsed : Visibility.Visible;
                    RightPageErrorCopyButton.Visibility = rightError is null ? Visibility.Collapsed : Visibility.Visible;
                    LeftPageErrorPanel.Visibility = leftError is null
                        ? Visibility.Collapsed : Visibility.Visible;
                    RightPageErrorPanel.Visibility = rightError is null
                        ? Visibility.Collapsed : Visibility.Visible;
                    UpdateErrorDetailVisibility();

                    LeftPageImage.Visibility = Visibility.Visible;
                    RightPageImage.Visibility = Visibility.Visible;
                    SpreadImagePanel.Visibility = Visibility.Visible;

                    string firstStatus = GetImageDisplayName(displayPaths[0]) +
                        (firstError is null ? "" : "（読み込み失敗）");
                    string secondStatus = displayPaths.Length > 1
                        ? GetImageDisplayName(displayPaths[1]) +
                          (secondError is null ? "" : "（読み込み失敗）")
                        : "";
                    FileStatusText.Text = secondStatus.Length == 0
                        ? firstStatus : $"{firstStatus} / {secondStatus}";
                }

                ImagePlaceholderPanel.Visibility = Visibility.Collapsed;
                _displayedImagePaths = displayPaths;
                _imageCache.SetPinnedPaths(_displayedImagePaths);
                UpdateImageScale(scrollTurn);
                SchedulePrefetch();
            }
            catch (OperationCanceledException) when (
                requestCts.IsCancellationRequested || requestId != _displayRequestId)
            {
                // 連続ページ送りやフォルダ切替で古い要求を安全に破棄する。
            }
            catch (Exception ex)
            {
                if (requestId != _displayRequestId) return;
                CurrentImage.Source = LeftPageImage.Source = RightPageImage.Source = null;
                CurrentImage.Visibility = LeftPageImage.Visibility = RightPageImage.Visibility = Visibility.Collapsed;
                LeftPageErrorPanel.Visibility = RightPageErrorPanel.Visibility = Visibility.Collapsed;
                SpreadImagePanel.Visibility = Visibility.Collapsed;
                _displayedImagePaths = Array.Empty<string>();
                _imageCache.SetPinnedPaths(Array.Empty<string>());
                ImagePlaceholder.Text =
                    $"画像を読み込めません\n{GetImageDisplayName(displayPaths[0])}\n{ImageLoadErrorMessage.GetSummary(ex)}";
                ImageErrorDetailText.Text = ex.ToString();
                ImageErrorDetailsToggle.Visibility = Visibility.Visible;
                ImageErrorCopyButton.Visibility = Visibility.Visible;
                UpdateErrorDetailVisibility();
                ImagePlaceholderPanel.Visibility = Visibility.Visible;
                FileStatusText.Text = GetImageDisplayName(displayPaths[0]);
                CacheStatusText.Text = "先読み: 読み込みエラー";
            }
            finally
            {
                if (ReferenceEquals(_displayLoadCts, requestCts))
                    _displayLoadCts = null;
                requestCts.Dispose();
            }

            if (requestId == _displayRequestId)
            {
                UpdatePageStatus();
                RefreshToolBar();
            }
        }

        private void ShowPageNavigationError(Exception exception)
        {
            string summary = UserFacingErrorMessage.GetSummary(exception, "ページ移動");
            MessageBox.Show(
                this,
                $"ページ位置を判定できませんでした。\n\n{summary}",
                "ページ移動エラー",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
        }

        private void CancelPrefetch()
        {
            CancellationTokenSource? previous = _prefetchCts;
            _prefetchCts = null;
            previous?.Cancel();
        }

        private void SchedulePrefetch()
        {
            CancelPrefetch();
            var cts = new CancellationTokenSource();
            _prefetchCts = cts;

            int multiplier = _spreadMode && _settings.DoublePrefetchInSpreadMode ? 2 : 1;
            int forwardCount = _settings.PrefetchForwardPages * multiplier;
            int backwardCount = _settings.PrefetchBackwardPages * multiplier;
            int displayEnd = GetDisplayEndIndex(_currentIndex, _pairCover);

            var forward = _imageFiles.Skip(displayEnd + 1).Take(forwardCount);
            var backward = _imageFiles
                .Skip(Math.Max(0, _currentIndex - backwardCount))
                .Take(Math.Min(backwardCount, _currentIndex))
                .Reverse();

            IEnumerable<string> prioritized = _lastNavigationDirection >= 0
                ? forward.Concat(backward)
                : backward.Concat(forward);
            string[] paths = prioritized.ToArray();

            if (paths.Length == 0)
            {
                if (ReferenceEquals(_prefetchCts, cts))
                    _prefetchCts = null;
                cts.Dispose();
                CacheStatusText.Text =
                    $"先読み: {_imageCache.CachedCount}枚 / {FormatCacheBytes(_imageCache.CurrentBytes)}";
                return;
            }

            CacheStatusText.Text = $"先読み: 0 / {paths.Length}";
            _ = PrefetchImagesAsync(paths, cts);
        }

        private async Task PrefetchImagesAsync(string[] paths, CancellationTokenSource cts)
        {
            int completed = 0;
            try
            {
                foreach (string path in paths)
                {
                    cts.Token.ThrowIfCancellationRequested();
                    try
                    {
                        await GetImageAsync(path, cts.Token);
                    }
                    catch (OperationCanceledException) when (cts.IsCancellationRequested)
                    {
                        throw;
                    }
                    catch
                    {
                        // 個別の破損・アクセス拒否は飛ばし、後続画像の先読みを続ける。
                    }
                    completed++;
                }
            }
            catch (OperationCanceledException) when (cts.IsCancellationRequested)
            {
                // 表示位置が変わった場合は古い先読みキューを中断する。
            }
            finally
            {
                if (ReferenceEquals(_prefetchCts, cts))
                {
                    _prefetchCts = null;
                    CacheStatusText.Text =
                        $"先読み: {completed}/{paths.Length} / キャッシュ {_imageCache.CachedCount}枚・{FormatCacheBytes(_imageCache.CurrentBytes)}";
                }
                cts.Dispose();
            }
        }

        private static string FormatCacheBytes(long bytes) =>
            bytes >= 1024L * 1024 * 1024
                ? $"{bytes / (1024.0 * 1024 * 1024):F1}GB"
                : $"{bytes / (1024.0 * 1024):F0}MB";

        /// <summary>
        /// 画像のヘッダー情報から横幅が縦幅を超える画像かを判定する。
        /// 横長画像は見開きモードでも単ページ表示する。
        /// 判定結果は現在の画像ソース単位でキャッシュし、ページ移動時の再解析を避ける。
        /// </summary>
        private bool IsLandscapeImage(int index)
        {
            if (index < 0 || index >= _imageFiles.Count)
                return false;

            // レイアウト計算はキャッシュ済み情報だけを参照し、UIスレッドでI/Oを行わない。
            return _settings.LandscapeAlone && _landscapeImageCache.TryGet(_imageFiles[index], out bool isLandscape) &&
                isLandscape;
        }

        private Task<bool> ReadLandscapeImageAsync(
            string path,
            ArchiveImageSource? archiveSource,
            CancellationToken cancellationToken)
        {
            string extensionSource = archiveSource?.Entry.EntryPath ?? path;
            if (IsSkippedImageFile(extensionSource))
                throw new NotSupportedException(ImageExtensionPolicy.GetSkippedMessage(extensionSource));

            return _landscapeImageCache.GetAsync(
                path,
                token =>
                {
                    token.ThrowIfCancellationRequested();
                    return archiveSource is not null
                        ? archiveSource.Collection.OpenImageStream(archiveSource.Entry, token)
                        : new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                },
                cancellationToken);
        }

        private async Task EnsureLandscapeImagesAsync(
            int firstIndex,
            int lastIndex,
            CancellationToken cancellationToken = default)
        {
            if (!_spreadMode || !_settings.LandscapeAlone || _imageFiles.Count == 0)
                return;

            int first = Math.Clamp(firstIndex, 0, _imageFiles.Count - 1);
            int last = Math.Clamp(lastIndex, first, _imageFiles.Count - 1);

            // UIスレッドでソース情報をスナップショット化してから、バックグラウンドI/Oへ渡す。
            var requests = Enumerable.Range(first, last - first + 1)
                .Select(index =>
                {
                    string path = _imageFiles[index];
                    _archiveImageSources.TryGetValue(path, out ArchiveImageSource? source);
                    return (Path: path, Source: source);
                })
                .ToArray();

            await Parallel.ForEachAsync(
                requests,
                new ParallelOptions
                {
                    CancellationToken = cancellationToken,
                    MaxDegreeOfParallelism = 2
                },
                async (request, token) =>
                {
                    await ReadLandscapeImageAsync(
                        request.Path, request.Source, token).ConfigureAwait(false);
                });
        }

        private async Task<int> NormalizeDisplayStartIndexAsync(
            int pageIndex,
            CancellationToken cancellationToken = default)
        {
            if (_imageFiles.Count == 0)
                return -1;

            int sourceRequest = _sourceOpenRequestId;
            int target = Math.Clamp(pageIndex, 0, _imageFiles.Count - 1);
            if (!_spreadMode)
            {
                if (target > 0)
                    _previousDisplayStartCache[target] = target - 1;
                return target;
            }

            await EnsureLandscapeImagesAsync(
                0, Math.Min(_imageFiles.Count - 1, target + 1), cancellationToken);
            if (sourceRequest != _sourceOpenRequestId || _closeCleanupStarted)
                return -1;

            // 先頭から正規化する過程で、通過した表示単位の前後関係も保存する。
            int index = 0;
            while (index < _imageFiles.Count)
            {
                int end = GetDisplayEndIndex(index);
                int next = Math.Max(index + 1, end + 1);
                if (next < _imageFiles.Count)
                    _previousDisplayStartCache[next] = index;
                if (target < next)
                    return index;
                index = next;
            }

            return Math.Max(0, index - 1);
        }

        /// <summary>
        /// 現在位置から始まる表示単位の最終インデックスを返す。
        /// 横長画像は単独表示にし、その直前の縦長ページは通常どおり見開きにする。
        /// </summary>
        private int GetDisplayEndIndex(int startIndex, bool pairCover = false) =>
            DisplayLayoutPlanner.GetDisplayEndIndex(
                _imageFiles.Count, startIndex, _spreadMode, _coverAlone && !pairCover, IsLandscapeImage);

        private int FindPreviousDisplayStartIndex(int currentIndex)
        {
            if (_previousDisplayStartCache.TryGetValue(currentIndex, out int previous))
                return previous;

            return DisplayLayoutPlanner.FindPreviousStartIndex(
                _imageFiles.Count, currentIndex, _spreadMode, SoloCover, IsLandscapeImage);
        }

        private int FindLastDisplayStartIndex()
        {
            if (_imageFiles.Count == 0)
                return -1;
            if (!_spreadMode)
                return _imageFiles.Count - 1;

            int last = 0;
            int index = 0;
            while (index < _imageFiles.Count)
            {
                last = index;
                int end = GetDisplayEndIndex(index);
                int next = Math.Max(index + 1, end + 1);
                if (next < _imageFiles.Count)
                    _previousDisplayStartCache[next] = index;
                index = next;
            }
            return last;
        }

        private void FitWindowMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetZoomMode(ImageScaleMode.FitWindow);

        private void FitWidthMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetZoomMode(ImageScaleMode.FitWidth);

        private void FitHeightMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetZoomMode(ImageScaleMode.FitHeight);

        private void OriginalSizeMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetZoomMode(ImageScaleMode.OriginalSize);

        private void FitImageToWindowSizeMenuItem_Click(object sender, RoutedEventArgs e) =>
            FitImageToWindowSize();

        private async void FitImageToWindowSize()
        {
            if (_isFullScreen)
            {
                SetZoomMode(ImageScaleMode.OriginalSize);
                return;
            }

            double imageWidth;
            double imageHeight;
            if (_spreadMode && SpreadImagePanel.Visibility == Visibility.Visible &&
                (LeftPageImage.Source is BitmapSource || RightPageImage.Source is BitmapSource))
            {
                BitmapSource? left = LeftPageImage.Source as BitmapSource;
                BitmapSource? right = RightPageImage.Source as BitmapSource;
                double referenceWidth = left?.Width ?? right?.Width ?? 0;
                if (referenceWidth <= 0) return;
                imageWidth = (left?.Width ?? referenceWidth) + (right?.Width ?? referenceWidth);
                imageHeight = Math.Max(left?.Height ?? 0, right?.Height ?? 0);
            }
            else if (CurrentImage.Source is BitmapSource bitmap)
            {
                imageWidth = bitmap.Width;
                imageHeight = bitmap.Height;
            }
            else
            {
                return;
            }

            // 最大化中は復元矩形へ戻してから、通常ウィンドウの表示領域寸法を測る。
            if (WindowState != WindowState.Normal)
            {
                WindowState = WindowState.Normal;
                await Dispatcher.InvokeAsync(() => { }, System.Windows.Threading.DispatcherPriority.Loaded);
            }

            if (ActualWidth <= 0 || ActualHeight <= 0 ||
                ImageViewport.ActualWidth <= 0 || ImageViewport.ActualHeight <= 0)
                return;

            var currentBounds = new Rect(Left, Top, ActualWidth, ActualHeight);
            var availableBounds = new Rect(
                SystemParameters.VirtualScreenLeft,
                SystemParameters.VirtualScreenTop,
                SystemParameters.VirtualScreenWidth,
                SystemParameters.VirtualScreenHeight);
            if (!WindowImageSizingCalculator.TryCalculate(
                    currentBounds,
                    ImageViewport.ActualWidth,
                    ImageViewport.ActualHeight,
                    imageWidth,
                    imageHeight,
                    availableBounds,
                    out WindowImageSizingPlan plan))
                return;

            _zoomMode = plan.ScaleMode;
            Left = plan.Placement.Left;
            Top = plan.Placement.Top;
            Width = plan.Placement.Width;
            Height = plan.Placement.Height;
            UpdateImageScale();
        }

        private void SetZoomMode(ImageScaleMode mode)
        {
            _zoomMode = mode;
            UpdateImageScale();
        }

        private void ImageViewport_SizeChanged(object sender, SizeChangedEventArgs e)
        {
            UpdateImageScale();
        }

        private void UpdateImageScale(VerticalPageScroll? scrollTurn = null)
        {
            double vw = ImageViewport.ActualWidth, vh = ImageViewport.ActualHeight;
            if (vw <= 0 || vh <= 0) { ZoomStatusText.Text = "倍率: --"; return; }
            if (_spreadMode && SpreadImagePanel.Visibility == Visibility.Visible &&
                (LeftPageImage.Source is BitmapSource || RightPageImage.Source is BitmapSource))
            {
                var l = LeftPageImage.Source as BitmapSource;
                var r = RightPageImage.Source as BitmapSource;
                // 片側が未読込（エラーまたは最終ページの空白）の場合も、反対側と同じ幅の枠として見開き全体を計算する。
                double referenceWidth = l?.Width ?? r?.Width ?? 0;
                double referenceHeight = Math.Max(l?.Height ?? 0, r?.Height ?? 0);
                double leftWidth = l?.Width ?? referenceWidth;
                double rightWidth = r?.Width ?? referenceWidth;
                double w = leftWidth + rightWidth;
                double h = Math.Max(l?.Height ?? referenceHeight, r?.Height ?? referenceHeight);
                if (w <= 0 || h <= 0) return;
                if (!ImageScaleCalculator.TryCalculate(
                    vw, vh, w, h, _zoomMode, _customZoom, out double z))
                    return;
                // 左右どちらかが空白でも、残ったページを見開き時と同じページ幅で配置する。
                double pageHeight = referenceHeight * z;
                LeftPageImage.Width = leftWidth * z;
                RightPageImage.Width = rightWidth * z;
                LeftPageImage.Height = l != null ? l.Height*z : pageHeight;
                RightPageImage.Height = r != null ? r.Height*z : pageHeight;
                // 実際の2枠の合計幅を使い、空白・エラー側への折り返しは作らない。
                bool readAcross = l != null && r != null &&
                    VerticalScrollHost.IsAssigned(_keyConfig, _gestureSettings, turnsOnly: true);
                PageScrollHost.SetPage(pageHeight, vh,
                    readAcross || VerticalScrollHost.IsAssigned(_keyConfig, _gestureSettings), scrollTurn,
                    readAcross ? w * z : 0, vw, _rightToLeft);
                ZoomStatusText.Text = $"倍率: {z:P0}";
                return;
            }
            if (CurrentImage.Source is not BitmapSource bmp || bmp.Width <= 0 || bmp.Height <= 0) { ZoomStatusText.Text = "倍率: --"; return; }
            if (!ImageScaleCalculator.TryCalculate(
                vw, vh, bmp.Width, bmp.Height, _zoomMode, _customZoom, out double scale))
                return;
            CurrentImage.Width = bmp.Width*scale; CurrentImage.Height = bmp.Height*scale;
            PageScrollHost.SetPage(CurrentImage.Height, vh, VerticalScrollHost.IsAssigned(_keyConfig, _gestureSettings), scrollTurn);
            ZoomStatusText.Text = $"倍率: {scale:P0}";
        }

        private readonly PageNavigationCoordinator _pageNavigation = new();

        private VerticalPageScroll? _pendingScrollTurn;

        private void ScrollPage(string command, int? wheelTimestamp)
        {
            if (_closeCleanupStarted || _displayLoadCts != null || _pageNavigation.PendingDelta != 0 ||
                _imageFiles.Count == 0 || _currentIndex < 0 ||
                (CurrentImage.Visibility != Visibility.Visible && SpreadImagePanel.Visibility != Visibility.Visible))
                return;

            var result = PageScrollHost.Execute(command, wheelTimestamp);
            if (result is VerticalPageScroll.Result.NextPage or VerticalPageScroll.Result.PreviousPage)
                MovePage(result == VerticalPageScroll.Result.NextPage ? 1 : -1, PageScrollHost.Session);
        }

        private async void MovePage(int offset, VerticalPageScroll? scrollTurn = null)
        {
            if (_imageFiles.Count == 0 || offset == 0 || _closeCleanupStarted) return;

            // ページ指定・最終ページ要求を無効化する。ページ送り同士の直列化と反転は調停器に任せる。
            CancelPendingPageSeek(cancelPageNavigation: false);
            _pendingScrollTurn?.CancelTurn();
            _pendingScrollTurn = scrollTurn;
            await _pageNavigation.EnqueueAsync(
                offset,
                ProcessPageNavigationStepAsync,
                ShowPageNavigationError,
                () => !_closeCleanupStarted && _imageFiles.Count > 0);
            // At a book boundary or on cancellation no display request took ownership.
            if (scrollTurn != null && ReferenceEquals(_pendingScrollTurn, scrollTurn))
            {
                _pendingScrollTurn = null;
                scrollTurn.CancelTurn();
            }
        }

        private async Task<PageNavigationStepResult> ProcessPageNavigationStepAsync(
            int direction,
            CancellationToken cancellationToken)
        {
            int currentIndex = _currentIndex;
            int sourceRequest = _sourceOpenRequestId;
            if (direction < 0 && currentIndex <= 0)
                return PageNavigationStepResult.Stop;

            if (_spreadMode && direction > 0)
            {
                await EnsureLandscapeImagesAsync(
                    currentIndex,
                    Math.Min(_imageFiles.Count - 1, currentIndex + 1),
                    cancellationToken);
            }
            else if (_spreadMode && direction < 0 &&
                !_previousDisplayStartCache.ContainsKey(currentIndex))
            {
                // 直接ページ指定などで履歴がない場合だけ、過去の寸法情報を非同期で準備する。
                await EnsureLandscapeImagesAsync(
                    0, currentIndex - 1, cancellationToken);
            }

            if (sourceRequest != _sourceOpenRequestId)
                return PageNavigationStepResult.Retry;

            int pendingDelta = _pageNavigation.PendingDelta;
            if (pendingDelta == 0)
                return PageNavigationStepResult.Stop;
            if (Math.Sign(pendingDelta) != direction || currentIndex != _currentIndex)
                return PageNavigationStepResult.Retry;

            int next = direction > 0
                ? DisplayLayoutPlanner.FindNextStartIndex(
                    _imageFiles.Count, currentIndex, _spreadMode, SoloCover, IsLandscapeImage)
                : FindPreviousDisplayStartIndex(currentIndex);
            if (next < 0 || next >= _imageFiles.Count)
                return PageNavigationStepResult.Stop;

            if (direction > 0)
                _previousDisplayStartCache[next] = currentIndex;
            else
                _previousDisplayStartCache[currentIndex] = next;

            _lastNavigationDirection = direction;
            _currentIndex = next;
            var turn = _pendingScrollTurn;
            _pendingScrollTurn = null;
            ShowCurrentImage(turn, _pairCover);
            return PageNavigationStepResult.Moved;
        }

        private void ImageMoveMenuItem_Click(object sender, RoutedEventArgs e)
        {
            if (sender is MenuItem { Tag: string command }) ExecuteCommand(command);
        }

        private void MoveToImageIndex(int target, string? command)
        {
            if (_closeCleanupStarted) return;
            CancelPendingPageSeek();
            _pendingScrollTurn?.CancelTurn();
            _pendingScrollTurn = null;
            bool pair = _pairCover;
            if (_spreadMode && _coverAlone && target == 0 && _imageFiles.Count > 1)
            {
                if (command is "ShiftImageForward" or "ShiftImageBackward" or "RatioImageForward")
                    pair = !IsLandscapeImage(0) && !IsLandscapeImage(1) &&
                        (_currentIndex > 0 || _pairCover || command != "ShiftImageBackward");
                else if (_currentIndex > 0)
                    pair = false;
            }
            if (target == _currentIndex && pair == _pairCover) return;

            // 1枚ずらした表示や末尾単独を、先頭からの見開き境界に丸めない。
            _lastNavigationDirection = target < _currentIndex ? -1 : 1;
            _currentIndex = target;
            ShowCurrentImage(pairCover: pair);
        }

        private void FixedMoveSmallBackwardMenuItem_Click(object sender, RoutedEventArgs e) => ExecuteCommand("FixedMoveSmallBackward");
        private void FixedMoveSmallForwardMenuItem_Click(object sender, RoutedEventArgs e) => ExecuteCommand("FixedMoveSmallForward");
        private void FixedMoveMediumBackwardMenuItem_Click(object sender, RoutedEventArgs e) => ExecuteCommand("FixedMoveMediumBackward");
        private void FixedMoveMediumForwardMenuItem_Click(object sender, RoutedEventArgs e) => ExecuteCommand("FixedMoveMediumForward");
        private void FixedMoveLargeBackwardMenuItem_Click(object sender, RoutedEventArgs e) => ExecuteCommand("FixedMoveLargeBackward");
        private void FixedMoveLargeForwardMenuItem_Click(object sender, RoutedEventArgs e) => ExecuteCommand("FixedMoveLargeForward");
        private void PreviousPageMenuItem_Click(object sender, RoutedEventArgs e) =>
            MovePage(-1);

        private void NextPageMenuItem_Click(object sender, RoutedEventArgs e) =>
            MovePage(1);

        private void FirstPageMenuItem_Click(object sender, RoutedEventArgs e)
        {
            if (_imageFiles.Count > 0)
            {
                CancelPendingPageSeek();
                _currentIndex = 0;
                ShowCurrentImage();
            }
        }

        private async void LastPageMenuItem_Click(object sender, RoutedEventArgs e)
        {
            if (_imageFiles.Count == 0) return;
            CancelPendingPageSeek();
            int sourceRequest = _sourceOpenRequestId;
            int navigationRequest = _navigationRequestId;
            _pageNavigation.Cancel();
            var requestCts = new CancellationTokenSource();
            _lastPageNavigationCts = requestCts;
            try
            {
                await EnsureLandscapeImagesAsync(
                    0, _imageFiles.Count - 1, requestCts.Token);
                if (navigationRequest != _navigationRequestId ||
                    sourceRequest != _sourceOpenRequestId || _closeCleanupStarted)
                    return;
                _currentIndex = FindLastDisplayStartIndex();
                ShowCurrentImage();
            }
            catch (OperationCanceledException) when (
                requestCts.IsCancellationRequested ||
                navigationRequest != _navigationRequestId ||
                sourceRequest != _sourceOpenRequestId ||
                _closeCleanupStarted)
            {
                // 新しいナビゲーションまたはソース切替で不要になった全ページ判定を停止する。
            }
            catch (Exception ex)
            {
                ShowPageNavigationError(ex);
            }
            finally
            {
                if (ReferenceEquals(_lastPageNavigationCts, requestCts))
                    _lastPageNavigationCts = null;
                requestCts.Dispose();
            }
        }

        private void UpdatePageStatus()
        {
            ThumbnailMenuItem.IsEnabled = _imageFiles.Count > 0;
            if (_currentIndex >= 0 && _imageFiles.Count > 0)
            {
                int end = GetDisplayEndIndex(_currentIndex, _pairCover);
                PageStatusText.Text = end == _currentIndex
                    ? $"ページ: {_currentIndex+1} / {_imageFiles.Count}"
                    : $"ページ: {_currentIndex+1}-{end+1} / {_imageFiles.Count}";
            }
            else { PageStatusText.Text = "ページ: -- / --"; FileStatusText.Text = "ファイル: --"; }
            if (PageSeekSlider != null)
            {
                PageSeekSlider.ValueChanged -= PageSeekSlider_ValueChanged;
                PageSeekSlider.Minimum = 1;
                PageSeekSlider.Maximum = Math.Max(1, _imageFiles.Count);
                PageSeekSlider.Value = _currentIndex >= 0 ? _currentIndex + 1 : 1;
                PageSeekSlider.IsEnabled = _imageFiles.Count > 0;
                PageSeekSlider.ValueChanged += PageSeekSlider_ValueChanged;
            }
            RefreshToolBar();
        }

        private int _pageSeekRequestId;
        private int _navigationRequestId;

        private void CancelPendingPageSeek(bool cancelPageNavigation = true)
        {
            _pageSeekRequestId++;
            _navigationRequestId++;
            _pageSeekCts?.Cancel();
            _lastPageNavigationCts?.Cancel();
            _pageNormalizationCts?.Cancel();
            if (cancelPageNavigation)
                _pageNavigation.Cancel();
        }

        private async void PageSeekSlider_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
        {
            if (_imageFiles.Count == 0) return;
            int requestId = ++_pageSeekRequestId;
            int navigationRequest = ++_navigationRequestId;
            int sourceRequest = _sourceOpenRequestId;
            _pageNavigation.Cancel();
            _pageSeekCts?.Cancel();
            _lastPageNavigationCts?.Cancel();
            _pageNormalizationCts?.Cancel();
            var requestCts = new CancellationTokenSource();
            _pageSeekCts = requestCts;
            try
            {
                int target = Math.Clamp((int)Math.Round(e.NewValue) - 1, 0, _imageFiles.Count - 1);
                target = await NormalizeDisplayStartIndexAsync(target, requestCts.Token);
                if (requestCts.IsCancellationRequested ||
                    requestId != _pageSeekRequestId ||
                    navigationRequest != _navigationRequestId ||
                    sourceRequest != _sourceOpenRequestId ||
                    _closeCleanupStarted)
                    return;

                if (target != _currentIndex || _pairCover)
                {
                    _pageNavigation.Cancel();
                    _currentIndex = target;
                    ShowCurrentImage();
                }
            }
            catch (OperationCanceledException) when (
                requestCts.IsCancellationRequested ||
                requestId != _pageSeekRequestId ||
                navigationRequest != _navigationRequestId ||
                sourceRequest != _sourceOpenRequestId ||
                _closeCleanupStarted)
            {
                // スライダーの再操作・ソース世代切替で古くなった判定要求は正常に破棄する。
            }
            catch (Exception ex)
            {
                ShowPageNavigationError(ex);
                UpdatePageStatus();
            }
            finally
            {
                if (ReferenceEquals(_pageSeekCts, requestCts))
                    _pageSeekCts = null;
                requestCts.Dispose();
            }
        }

        private void GoToPageMenuItem_Click(object sender, RoutedEventArgs e) => GoToPage();

        private async void GoToPage()
        {
            if (_imageFiles.Count == 0) return;
            var dialog = new GoToPageWindow(_currentIndex + 1, _imageFiles.Count) { Owner = this };
            if (dialog.ShowDialog() == true)
            {
                CancelPendingPageSeek();
                int navigationRequest = _navigationRequestId;
                int sourceRequest = _sourceOpenRequestId;
                _pageNavigation.Cancel();
                var requestCts = new CancellationTokenSource();
                _pageNormalizationCts = requestCts;
                try
                {
                    int target = await NormalizeDisplayStartIndexAsync(
                        dialog.SelectedPage - 1, requestCts.Token);
                    if (requestCts.IsCancellationRequested ||
                        navigationRequest != _navigationRequestId ||
                        sourceRequest != _sourceOpenRequestId ||
                        _closeCleanupStarted)
                        return;
                    _pageNavigation.Cancel();
                    _currentIndex = target;
                    ShowCurrentImage();
                }
                catch (OperationCanceledException) when (
                    requestCts.IsCancellationRequested ||
                    navigationRequest != _navigationRequestId ||
                    sourceRequest != _sourceOpenRequestId ||
                    _closeCleanupStarted)
                {
                    // 後続のページ操作・ソース切替で古くなったページ指定を破棄する。
                }
                catch (Exception ex)
                {
                    ShowPageNavigationError(ex);
                }
                finally
                {
                    if (ReferenceEquals(_pageNormalizationCts, requestCts))
                        _pageNormalizationCts = null;
                    requestCts.Dispose();
                }
            }
        }

        private void ZoomBy(double factor)
        {
            if (factor <= 0) return;
            double current = GetCurrentScale();
            if (double.IsNaN(current) || current <= 0) current = 1;
            double next = Math.Clamp(current * factor, 0.05, 8.0);
            _zoomMode = ImageScaleMode.Custom;
            _customZoom = next;
            UpdateImageScale();
        }

        private double GetCurrentScale()
        {
            if (CurrentImage.Source is BitmapSource bmp && bmp.Width > 0)
                return CurrentImage.Width > 0 ? CurrentImage.Width / bmp.Width : 1;
            if (SpreadImagePanel.Visibility == Visibility.Visible)
            {
                var source = LeftPageImage.Source as BitmapSource ?? RightPageImage.Source as BitmapSource;
                if (source != null && source.Width > 0)
                    return LeftPageImage.Width / source.Width;
            }
            return 1;
        }

        private void ZoomInMenuItem_Click(object sender, RoutedEventArgs e) => ZoomBy(1.1);
        private void ZoomOutMenuItem_Click(object sender, RoutedEventArgs e) => ZoomBy(1.0 / 1.1);

        private void ImageViewport_MouseWheel(object sender, MouseWheelEventArgs e)
        {
            bool control = (Keyboard.Modifiers & ModifierKeys.Control) != 0;
            string command = control
                ? (e.Delta > 0 ? _keyConfig.CtrlWheelUpAction : _keyConfig.CtrlWheelDownAction)
                : (e.Delta > 0 ? _keyConfig.WheelUpAction : _keyConfig.WheelDownAction);

            if (ExecutePointerCommand(command, e.Timestamp))
                e.Handled = true;
        }

        private void ImageViewport_PreviewMouseDown(object sender, MouseButtonEventArgs e)
        {
            if (IsErrorInteractionSource(e.OriginalSource))
                return;

            if (e.ChangedButton == MouseButton.Left)
            {
                ExecuteMouseButtonAction(_keyConfig.LeftButtonAction, e);
                return;
            }

            MouseButton configuredTrigger = _gestureSettings.TriggerButton == "Middle"
                ? MouseButton.Middle : MouseButton.Right;
            if (_gestureSettings.Enabled && e.ChangedButton == configuredTrigger)
            {
                _gestureInProgress = true;
                _gestureMoved = false;
                _gestureButton = configuredTrigger;
                _lastGesturePreviewPointCount = 0;
                _gestureStartPoint = e.GetPosition(ImageViewport);
                _gesturePoints.Clear();
                _gesturePathLength.Reset();
                _gestureTrailPoints.Clear();
                _gesturePoints.Add(_gestureStartPoint);
                _gesturePathLength.Add(_gestureStartPoint);
                if (_gestureSettings.ShowTrail)
                    _gestureTrailPoints.Add(_gestureStartPoint);
                ImageViewport.CaptureMouse();
                UpdateGestureOverlay();
                e.Handled = true;
            }
            else if (e.ChangedButton == MouseButton.Right)
            {
                ExecuteMouseButtonAction(_keyConfig.RightButtonAction, e);
            }
            else if (e.ChangedButton == MouseButton.Middle)
            {
                ExecuteMouseButtonAction(_keyConfig.MiddleButtonAction, e);
            }
            else if (e.ChangedButton == MouseButton.XButton1)
            {
                ExecuteMouseButtonAction(_keyConfig.XButton1Action, e);
            }
            else if (e.ChangedButton == MouseButton.XButton2)
            {
                ExecuteMouseButtonAction(_keyConfig.XButton2Action, e);
            }
        }

        private void ImageViewport_PreviewMouseMove(object sender, MouseEventArgs e)
        {
            if (!_gestureInProgress) return;
            Point point = e.GetPosition(ImageViewport);
            if (_gesturePoints.Count == 0 || (point - _gesturePoints[^1]).Length >= 2.5)
            {
                _gesturePoints.Add(point);
                _gesturePathLength.Add(point);
                if (_gestureSettings.ShowTrail)
                    _gestureTrailPoints.Add(point);
            }

            if (_gesturePathLength.Length >= _gestureSettings.MinimumDistance)
                _gestureMoved = true;

            UpdateGestureOverlay();
            e.Handled = true;
        }

        private void ImageViewport_PreviewMouseUp(object sender, MouseButtonEventArgs e)
        {
            if (!_gestureInProgress || e.ChangedButton != _gestureButton) return;

            Point point = e.GetPosition(ImageViewport);
            if (_gesturePoints.Count == 0 || (point - _gesturePoints[^1]).Length >= 1)
            {
                _gesturePoints.Add(point);
                _gesturePathLength.Add(point);
                if (_gestureSettings.ShowTrail)
                    _gestureTrailPoints.Add(point);
            }

            bool recognized = _gestureMoved &&
                _gesturePathLength.Length >= _gestureSettings.MinimumDistance;
            string gesture = recognized
                ? GesturePathRecognizer.Recognize(_gesturePoints, _gestureSettings)
                : string.Empty;

            _gestureInProgress = false;
            _lastGesturePreviewPointCount = 0;
            if (ImageViewport.IsMouseCaptured) ImageViewport.ReleaseMouseCapture();
            GestureOverlay.Visibility = Visibility.Collapsed;
            _gestureTrailPoints.Clear();

            if (!string.IsNullOrEmpty(gesture))
            {
                string? command = _gestureSettings.Bindings
                    .FirstOrDefault(x => string.Equals(x.Gesture, gesture, StringComparison.OrdinalIgnoreCase))
                    ?.CommandId;
                if (!string.IsNullOrWhiteSpace(command))
                    ExecutePointerCommand(command);
                // 未割り当ての方向列は操作せず、安全に無視する。
            }
            else
            {
                string clickCommand = _gestureButton == MouseButton.Middle
                    ? _keyConfig.MiddleButtonAction : _keyConfig.RightButtonAction;
                ExecutePointerCommand(clickCommand);
            }
            e.Handled = true;
        }

        private void Window_Deactivated(object? sender, EventArgs e) =>
            CancelGestureCapture();

        private void ImageViewport_LostMouseCapture(object sender, MouseEventArgs e) =>
            CancelGestureCapture();

        private void CancelGestureCapture()
        {
            if (!_gestureInProgress) return;

            _gestureInProgress = false;
            _gestureMoved = false;
            _gesturePoints.Clear();
            _gesturePathLength.Reset();
            _lastGesturePreviewPointCount = 0;
            GestureOverlay.Visibility = Visibility.Collapsed;
            _gestureTrailPoints.Clear();
            GestureDirectionText.Text = string.Empty;
            GestureDirectionPanel.Visibility = Visibility.Collapsed;

            if (ImageViewport.IsMouseCaptured)
                ImageViewport.ReleaseMouseCapture();
        }

        private void ExecuteMouseButtonAction(string? command, MouseButtonEventArgs e)
        {
            if (ExecutePointerCommand(command))
                e.Handled = true;
        }

        private bool ExecutePointerCommand(string? command, int? wheelTimestamp = null)
        {
            if (!PointerCommandAvailability.CanDispatch(command, _imageFiles.Count))
                return false;

            ExecuteCommand(command, wheelTimestamp);
            return true;
        }

        private void UpdateGestureOverlay()
        {
            if (!_gestureInProgress) return;
            GestureOverlay.Visibility = Visibility.Visible;
            GestureTrail.Visibility = _gestureSettings.ShowTrail
                ? Visibility.Visible
                : Visibility.Collapsed;

            if (_gestureSettings.ShowRecognizedDirections)
            {
                // 軌跡線はPointCollectionへ差分追加し、方向列の再計算は4点ごとにまとめる。
                if (GesturePreviewThrottle.ShouldRefresh(
                    _lastGesturePreviewPointCount, _gesturePoints.Count))
                {
                    string recognized = GesturePathRecognizer.Recognize(_gesturePoints, _gestureSettings);
                    GestureDirectionText.Text = string.IsNullOrEmpty(recognized)
                        ? "方向を認識中…"
                        : GestureSettings.FormatGesture(recognized);
                    _lastGesturePreviewPointCount = _gesturePoints.Count;
                }
                GestureDirectionPanel.Visibility = Visibility.Visible;
            }
            else
            {
                GestureDirectionText.Text = string.Empty;
                GestureDirectionPanel.Visibility = Visibility.Collapsed;
            }
        }

        internal void ExecuteCommand(string? command, int? wheelTimestamp = null)
        {
            if (command != null && VerticalScrollHost.IsScrollCommand(command))
            {
                ScrollPage(command, wheelTimestamp);
                return;
            }
            if (ImagePageMove.Target(command, _currentIndex, _imageFiles.Count, _spreadMode, _settings,
                AtSoloCover && !IsLandscapeImage(1)) is int imageTarget)
            {
                MoveToImageIndex(imageTarget, command);
                return;
            }
            switch (command)
            {
                case "OpenFile": OpenFileMenuItem_Click(this, new RoutedEventArgs()); break;
                case "OpenFolder": OpenFolderMenuItem_Click(this, new RoutedEventArgs()); break;
                case "PreviousPage": MovePage(-1); break;
                case "NextPage": MovePage(1); break;
                case "FirstPage": FirstPageMenuItem_Click(this, new RoutedEventArgs()); break;
                case "LastPage": LastPageMenuItem_Click(this, new RoutedEventArgs()); break;
                case "FixedMoveSmallBackward": MovePage(-_settings.FixedMoveSmallPages); break;
                case "FixedMoveSmallForward": MovePage(_settings.FixedMoveSmallPages); break;
                case "FixedMoveMediumBackward": MovePage(-_settings.FixedMoveMediumPages); break;
                case "FixedMoveMediumForward": MovePage(_settings.FixedMoveMediumPages); break;
                case "FixedMoveLargeBackward": MovePage(-_settings.FixedMoveLargePages); break;
                case "FixedMoveLargeForward": MovePage(_settings.FixedMoveLargePages); break;
                case "GoToPage": GoToPage(); break;
                case "ShowThumbnails": ThumbnailMenuItem_Click(this, new RoutedEventArgs()); break;
                case "ZoomIn": ZoomBy(1.1); break;
                case "ZoomOut": ZoomBy(1.0 / 1.1); break;
                case "FitWindow": SetZoomMode(ImageScaleMode.FitWindow); break;
                case "FitWidth": SetZoomMode(ImageScaleMode.FitWidth); break;
                case "FitHeight": SetZoomMode(ImageScaleMode.FitHeight); break;
                case "OriginalSize": SetZoomMode(ImageScaleMode.OriginalSize); break;
                case "FitImageToWindow": FitImageToWindowSize(); break;
                case "ToggleMenuBar":
                    MenuBarVisibilityMenuItem.IsChecked = !MenuBarVisibilityMenuItem.IsChecked;
                    UpdateMenuBarVisibility();
                    break;
                case "ToggleToolBar":
                    ToolBarVisibilityMenuItem.IsChecked = !ToolBarVisibilityMenuItem.IsChecked;
                    UpdateToolBarVisibility();
                    break;
                case "ToggleFullScreen": ToggleFullScreen(); break;
                case "MinimizeWindow":
                case "MaximizeWindow":
                {
                    if (WindowStateCommandPolicy.TryGetTargetState(
                            command, _isFullScreen, out WindowState targetState))
                        WindowState = targetState;
                    break;
                }
                case "ToggleSpreadMode": _spreadMode = !_spreadMode; ApplyPageSettings(); break;
                case "ToggleReadingDirection": _rightToLeft = !_rightToLeft; ApplyPageSettings(); break;
                case "ToggleCoverAlone": _coverAlone = !_coverAlone; ApplyPageSettings(); break;
            }
        }

        private static bool TryParseGesture(string text, out KeyGesture? gesture)
        {
            gesture = null;
            return KeyConfigSettings.TryParseGesture(text, out gesture);
        }

        private async void ApplyPageSettings()
        {
            CancelPendingPageSeek();
            int navigationRequest = _navigationRequestId;
            SinglePageMenuItem.IsChecked = !_spreadMode;
            SpreadPageMenuItem.IsChecked = _spreadMode;
            RightToLeftMenuItem.IsChecked = _rightToLeft;
            LeftToRightMenuItem.IsChecked = !_rightToLeft;
            CoverAloneMenuItem.IsChecked = _coverAlone;
            _settings.SpreadMode = _spreadMode; _settings.RightToLeft = _rightToLeft; _settings.CoverAlone = _coverAlone;
            if (_currentIndex >= 0)
            {
                int sourceRequest = _sourceOpenRequestId;
                _pageNavigation.Cancel();
                _previousDisplayStartCache.Clear();
                var requestCts = new CancellationTokenSource();
                _pageNormalizationCts = requestCts;
                try
                {
                    int target = await NormalizeDisplayStartIndexAsync(
                        _currentIndex, requestCts.Token);
                    if (requestCts.IsCancellationRequested ||
                        navigationRequest != _navigationRequestId ||
                        sourceRequest != _sourceOpenRequestId || _closeCleanupStarted)
                        return;

                    _pageNavigation.Cancel();
                    _currentIndex = target;
                    ShowCurrentImage();
                }
                catch (OperationCanceledException) when (
                    requestCts.IsCancellationRequested ||
                    navigationRequest != _navigationRequestId ||
                    sourceRequest != _sourceOpenRequestId ||
                    _closeCleanupStarted)
                {
                    // 後続のページ操作・ソース切替で古くなった表示設定の再配置を破棄する。
                }
                catch (Exception ex)
                {
                    ShowPageNavigationError(ex);
                }
                finally
                {
                    if (ReferenceEquals(_pageNormalizationCts, requestCts))
                        _pageNormalizationCts = null;
                    requestCts.Dispose();
                }
            }
        }
        private void SinglePageMenuItem_Click(object sender, RoutedEventArgs e) { _spreadMode = false; ApplyPageSettings(); }
        private void SpreadPageMenuItem_Click(object sender, RoutedEventArgs e) { _spreadMode = true; ApplyPageSettings(); }
        private void RightToLeftMenuItem_Click(object sender, RoutedEventArgs e) { _rightToLeft = true; ApplyPageSettings(); }
        private void LeftToRightMenuItem_Click(object sender, RoutedEventArgs e) { _rightToLeft = false; ApplyPageSettings(); }
        private void LandscapeAloneMenuItem_Click(object sender, RoutedEventArgs e)
        {
            _settings.LandscapeAlone = LandscapeAloneMenuItem.IsChecked;
            ApplyPageSettings();
        }

        private void CoverAloneMenuItem_Click(object sender, RoutedEventArgs e) { _coverAlone = CoverAloneMenuItem.IsChecked; ApplyPageSettings(); }

        private void ToolbarButton_Click(object sender, RoutedEventArgs e)
        {
            if (sender is not Button button || button.Tag is not string commandId)
            {
                return;
            }

            ExecuteCommand(commandId);
        }

        private void FullScreenMenuItem_Click(object sender, RoutedEventArgs e)
        {
            SetFullScreen(FullScreenMenuItem.IsChecked);
        }

        private void ToggleFullScreen()
        {
            SetFullScreen(!_isFullScreen);
        }

        private void SetFullScreen(bool enabled)
        {
            if (_isFullScreen == enabled)
            {
                FullScreenMenuItem.IsChecked = enabled;
                return;
            }

            if (enabled)
            {
                // 復帰時に元のウィンドウ位置・サイズ・状態を戻せるよう保存する。
                _windowedBounds = WindowState == WindowState.Maximized
                    ? RestoreBounds
                    : new Rect(Left, Top, ActualWidth, ActualHeight);
                _windowedState = WindowState;
                _windowedStyle = WindowStyle;
                _windowedResizeMode = ResizeMode;
                _windowedTopmost = Topmost;

                // タスクバーを含めてプライマリディスプレイ全体を使用する。
                WindowState = WindowState.Normal;
                WindowStyle = WindowStyle.None;
                ResizeMode = ResizeMode.NoResize;
                Topmost = true;
                Left = 0;
                Top = 0;
                Width = SystemParameters.PrimaryScreenWidth;
                Height = SystemParameters.PrimaryScreenHeight;
            }
            else
            {
                // 先に通常ウィンドウの枠・リサイズ設定へ戻してから保存位置を復元する。
                WindowState = WindowState.Normal;
                WindowStyle = _windowedStyle;
                ResizeMode = _windowedResizeMode;
                Topmost = _windowedTopmost;
                Left = _windowedBounds.Left;
                Top = _windowedBounds.Top;
                Width = _windowedBounds.Width;
                Height = _windowedBounds.Height;
                WindowState = _windowedState;
            }

            _isFullScreen = enabled;
            FullScreenMenuItem.IsChecked = enabled;
            _windowStateHistory.SetLastNonMinimizedState(_windowedState);
            UpdateImageScale();
        }

        private void MenuBarVisibilityMenuItem_Click(object sender, RoutedEventArgs e)
        {
            UpdateMenuBarVisibility();
        }

        private void ToolBarVisibilityMenuItem_Click(object sender, RoutedEventArgs e)
        {
            UpdateToolBarVisibility();
        }

        private void CustomizeToolBarMenuItem_Click(object sender, RoutedEventArgs e)
        {
            var dialog = new ToolbarCustomizationWindow(_settings.Toolbar)
            {
                Owner = this
            };

            if (dialog.ShowDialog() == true && dialog.ResultSettings != null)
            {
                _settings.Toolbar = dialog.ResultSettings;
                RefreshToolBar();
            }
        }

        private void GestureConfigMenuItem_Click(object sender, RoutedEventArgs e)
        {
            var dialog = new GestureConfigWindow(_gestureSettings) { Owner = this };
            if (dialog.ShowDialog() == true && dialog.ResultSettings != null)
            {
                _gestureSettings = dialog.ResultSettings;
                UpdateImageScale();
            }
        }

        private void KeyConfigMenuItem_Click(object sender, RoutedEventArgs e)
        {
            var dialog = new KeyConfigWindow(_keyConfig) { Owner = this };
            if (dialog.ShowDialog() == true && dialog.ResultSettings != null)
            {
                _keyConfig = dialog.ResultSettings;
                UpdateImageScale();
            }
        }

        private void UpdateMenuBarVisibility()
        {
            MainMenu.Visibility = MenuBarVisibilityMenuItem.IsChecked
                ? Visibility.Visible
                : Visibility.Collapsed;
        }

        private void UpdateToolBarVisibility()
        {
            MainToolBarContainer.Visibility = ToolBarVisibilityMenuItem.IsChecked
                ? Visibility.Visible
                : Visibility.Collapsed;
        }

        private void RefreshToolBar()
        {
            MainToolBar.Items.Clear();

            foreach (var setting in _settings.Toolbar.Buttons
                         .Where(button => button.IsVisible)
                         .OrderBy(button => button.Order))
            {
                var definition = ToolbarCommandCatalog.Find(setting.CommandId);
                if (definition == null)
                {
                    continue;
                }

                bool isPageNavigation =
                    setting.CommandId is "PreviousPage" or "NextPage";
                bool isZoomCommand =
                    setting.CommandId is "ZoomIn" or "ZoomOut" or "FitWidth" or "FitHeight" or "FitWindow" or "OriginalSize" or "FitImageToWindow";
                bool isFirstOrLastPage =
                    setting.CommandId is "FirstPage" or "LastPage";
                bool isGoToPageCommand = setting.CommandId == "GoToPage";
                bool isThumbnailCommand = setting.CommandId == "ShowThumbnails";
                bool isViewCommand = setting.CommandId is "ToggleMenuBar" or "ToggleToolBar" or
                    "ToggleFullScreen" or "ToggleSpreadMode" or "ToggleReadingDirection" or "ToggleCoverAlone";
                bool isImageCommand = isPageNavigation || isFirstOrLastPage ||
                    isGoToPageCommand || isThumbnailCommand;

                var button = new Button
                {
                    Tag = setting.CommandId,
                    ToolTip = definition.DisplayName,
                    IsEnabled = ToolbarCommandAvailability.IsEnabled(
                        setting.CommandId, _currentIndex, _imageFiles.Count),
                    Padding = new Thickness(6, 2, 6, 2),
                    Margin = new Thickness(1, 0, 1, 0),
                    MinWidth = 28
                };
                button.Click += ToolbarButton_Click;

                switch (_settings.Toolbar.DisplayMode)
                {
                    case ToolbarDisplayMode.TextOnly:
                        button.Content = definition.DisplayName;
                        break;

                    case ToolbarDisplayMode.IconAndText:
                        var content = new StackPanel
                        {
                            Orientation = Orientation.Horizontal,
                            VerticalAlignment = VerticalAlignment.Center
                        };
                        content.Children.Add(new TextBlock
                        {
                            Text = definition.Icon,
                            Margin = new Thickness(0, 0, 5, 0),
                            FontFamily = new System.Windows.Media.FontFamily("Segoe UI Symbol")
                        });
                        content.Children.Add(new TextBlock
                        {
                            Text = definition.DisplayName,
                            VerticalAlignment = VerticalAlignment.Center
                        });
                        button.Content = content;
                        break;

                    default:
                        button.Content = definition.Icon;
                        button.FontFamily = new System.Windows.Media.FontFamily("Segoe UI Symbol");
                        break;
                }

                MainToolBar.Items.Add(button);
            }
        }

        private void ExitMenuItem_Click(object sender, RoutedEventArgs e) =>
            Close();

        // 固定のウィンドウ操作キーを処理した後、ユーザー設定のキー割り当てを適用する。
        private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
        {
            Key pressedKey = e.Key == Key.System ? e.SystemKey : e.Key;
            ModifierKeys modifiers = Keyboard.Modifiers;

            if (modifiers == ModifierKeys.None && pressedKey == Key.F11)
            {
                ToggleFullScreen();
                e.Handled = true;
                return;
            }

            if (_isFullScreen && modifiers == ModifierKeys.None && pressedKey == Key.Escape)
            {
                SetFullScreen(false);
                e.Handled = true;
                return;
            }

            if (modifiers == (ModifierKeys.Control | ModifierKeys.Shift))
            {
                if (pressedKey == Key.M)
                {
                    MenuBarVisibilityMenuItem.IsChecked = !MenuBarVisibilityMenuItem.IsChecked;
                    UpdateMenuBarVisibility();
                    e.Handled = true;
                    return;
                }
                if (pressedKey == Key.T)
                {
                    ToolBarVisibilityMenuItem.IsChecked = !ToolBarVisibilityMenuItem.IsChecked;
                    UpdateToolBarVisibility();
                    e.Handled = true;
                    return;
                }
            }

            foreach (var binding in _keyConfig.KeyboardBindings)
            {
                if (string.IsNullOrWhiteSpace(binding.Gestures)) continue;
                foreach (string gestureText in binding.Gestures.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                {
                    if (TryParseGesture(gestureText, out KeyGesture? gesture) &&
                        gesture!.Key == pressedKey && gesture.Modifiers == modifiers)
                    {
                        ExecuteCommand(binding.CommandId);
                        e.Handled = true;
                        return;
                    }
                }
            }
        }

        private void ErrorDetailsCopy_Click(object sender, RoutedEventArgs e)
        {
            if (sender is not Button { Tag: string details } || string.IsNullOrWhiteSpace(details))
                return;
            try { Clipboard.SetText(details); }
            catch (Exception ex)
            {
                MessageBox.Show(this, $"エラー詳細をクリップボードへコピーできませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "エラー詳細のコピー")}",
                    "コピーエラー", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }

        private bool IsErrorInteractionSource(object? originalSource)
        {
            return ErrorInteractionInputGuard.IsWithinErrorUi(
                       originalSource as DependencyObject,
                       LeftPageErrorPanel,
                       RightPageErrorPanel) ||
                   (ImageErrorDetailsToggle.Visibility == Visibility.Visible &&
                    ErrorInteractionInputGuard.IsWithinErrorUi(
                        originalSource as DependencyObject,
                        ImagePlaceholderPanel));
        }

        private void ErrorDetailsToggle_Click(object sender, RoutedEventArgs e)
        {
            _settings.ErrorDetailsExpanded = !_settings.ErrorDetailsExpanded;
            UpdateErrorDetailVisibility();
            try
            {
                _settings.Save();
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    this,
                    $"エラー詳細の表示設定を保存できませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "エラー詳細表示設定の保存")}",
                    "設定保存エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
        }

        private void UpdateErrorDetailVisibility()
        {
            bool expanded = _settings.ErrorDetailsExpanded;
            Visibility detailVisibility = expanded ? Visibility.Visible : Visibility.Collapsed;
            ImageErrorDetailText.Visibility = detailVisibility;
            LeftPageErrorDetailText.Visibility = detailVisibility;
            RightPageErrorDetailText.Visibility = detailVisibility;
            ImageErrorCopyButton.Visibility = ImageErrorDetailsToggle.Visibility;
            LeftPageErrorCopyButton.Visibility = LeftPageErrorDetailsToggle.Visibility;
            RightPageErrorCopyButton.Visibility = RightPageErrorDetailsToggle.Visibility;
            string toggleText = expanded ? "詳細を隠す" : "詳細を表示";
            ImageErrorDetailsToggle.Content = toggleText;
            LeftPageErrorDetailsToggle.Content = toggleText;
            RightPageErrorDetailsToggle.Content = toggleText;
        }

        // Closingイベントでは終了要求を受け付け、非同期処理はイベント終了後のTaskとして実行する。
        private void Window_Closing(object? sender, System.ComponentModel.CancelEventArgs e)
        {
            if (_closingAfterCleanup)
            {
                ShutdownTimingDiagnostics.Record("終了後Closing許可");
                return;
            }

            e.Cancel = true;
            if (_closeCleanupStarted)
            {
                ShutdownTimingDiagnostics.Record("終了要求重複");
                return;
            }

            _closeCleanupStarted = true;
            ShutdownTimingDiagnostics.Record("Closingイベント終了要求受信");
            _ = CompleteShutdownAsync();
        }

        private async Task CompleteShutdownAsync()
        {
            var shutdownTimer = System.Diagnostics.Stopwatch.StartNew();
            var shutdownStage = System.Diagnostics.Stopwatch.StartNew();
            ShutdownTimingDiagnostics.Record("終了処理開始");

            _settings.MenuBarVisible = MenuBarVisibilityMenuItem.IsChecked;
            _settings.ToolBarVisible = ToolBarVisibilityMenuItem.IsChecked;
            _settings.SpreadMode = _spreadMode;
            _settings.RightToLeft = _rightToLeft;
            _settings.CoverAlone = _coverAlone;
            _sourceOpenRequestId++;
            _archiveOpenCts?.Cancel();
            _folderEnumerationCts?.Cancel();
            CancelPendingPageSeek();
            _displayLoadCts?.Cancel();
            CancelPrefetch();
            // オープン中の書庫は要求IDを無効化したうえで完了を待ち、未採用のArchiveを確実に破棄させる。
            await _archiveOpenTasks.WaitForPendingAsync();
            // 以前の書庫の非同期退役を全て回収してから共有キャッシュを停止する。
            await _archiveRetirementTasks.StopAndWaitForPendingAsync();
            ArchiveImageCollection? archiveToDispose = _activeArchive;
            archiveToDispose?.StopAcceptingReads();
            _activeArchive = null;
            _archiveImageSources.Clear();
            _imageCache.SetPinnedPaths(Array.Empty<string>());
            Task landscapeReads = _landscapeImageCache.ClearAndWaitForPendingReadsAsync();
            _imageCache.Dispose();
            try
            {
                await ArchiveDisposalCoordinator.DisposeAfterPendingLoadsAsync(
                    async () =>
                    {
                        await _imageCache.WaitForPendingLoadsAsync().ConfigureAwait(false);
                        await landscapeReads.ConfigureAwait(false);
                    },
                    () => archiveToDispose?.Dispose());
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    $"書庫を終了できませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "書庫の終了処理")}",
                    "終了処理エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
            finally
            {
                ShutdownTimingDiagnostics.RecordElapsed("画像キャッシュ・書庫停止", shutdownStage);
            }

            shutdownStage.Restart();
            try
            {
                try
                {
                    await _susieLoader.DisposeAsync();
                }
                finally
                {
                    ShutdownTimingDiagnostics.RecordElapsed("Susieローダー破棄", shutdownStage);
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    $"Susieブリッジを終了できませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "Susieローダーの終了処理")}",
                    "終了処理エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }

            shutdownStage.Restart();
            try
            {
                SyncRuntimePluginState();
                _pluginCatalogSettings.Save();
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    $"Susieプラグイン設定を保存できませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "Susieプラグイン設定の保存")}",
                    "プラグイン設定保存エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }

            shutdownStage.Restart();
            try
            {
                try
                {
                    CaptureWindowPlacement();
                    _settings.Save();
                    _keyConfig.Save();
                    _gestureSettings.Save();
                }
                finally
                {
                    ShutdownTimingDiagnostics.RecordElapsed("設定保存", shutdownStage);
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    $"設定を保存できませんでした。\n\n{UserFacingErrorMessage.GetSummary(ex, "設定の保存")}",
                    "設定保存エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }

            ShutdownTimingDiagnostics.RecordElapsed("終了処理合計", shutdownTimer);
            _closingAfterCleanup = true;

            if (_closeFinalizationQueued) return;
            _closeFinalizationQueued = true;
            ShutdownTimingDiagnostics.Record("Close呼び出し予約");
            Dispatcher.BeginInvoke(
                System.Windows.Threading.DispatcherPriority.ApplicationIdle,
                new Action(() =>
                {
                    if (Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished)
                    {
                        ShutdownTimingDiagnostics.Record("Dispatcher終了中のためClose省略");
                        return;
                    }

                    ShutdownTimingDiagnostics.Record("Close呼び出し実行");
                    Close();
                }));
        }

        private void Window_Closed(object? sender, EventArgs e)
        {
            ShutdownTimingDiagnostics.Record("ウィンドウClosedイベント");
        }

        internal sealed class NaturalFileNameComparer : IComparer<string>
        {
            public static NaturalFileNameComparer Instance { get; } = new();

            public int Compare(string? x, string? y)
            {
                if (ReferenceEquals(x, y)) return 0;
                if (x == null) return -1;
                if (y == null) return 1;

                int i = 0;
                int j = 0;

                while (i < x.Length && j < y.Length)
                {
                    if (char.IsDigit(x[i]) && char.IsDigit(y[j]))
                    {
                        int startX = i;
                        int startY = j;

                        while (i < x.Length && x[i] == '0') i++;
                        while (j < y.Length && y[j] == '0') j++;

                        int digitsX = i;
                        int digitsY = j;
                        while (i < x.Length && char.IsDigit(x[i])) i++;
                        while (j < y.Length && char.IsDigit(y[j])) j++;

                        int lengthX = i - digitsX;
                        int lengthY = j - digitsY;
                        if (lengthX != lengthY) return lengthX.CompareTo(lengthY);

                        int numberCompare = string.Compare(
                            x, digitsX, y, digitsY, lengthX, StringComparison.Ordinal);
                        if (numberCompare != 0) return numberCompare;

                        int totalX = i - startX;
                        int totalY = j - startY;
                        if (totalX != totalY) return totalX.CompareTo(totalY);
                    }
                    else
                    {
                        int charCompare = char.ToUpperInvariant(x[i])
                            .CompareTo(char.ToUpperInvariant(y[j]));
                        if (charCompare != 0) return charCompare;
                        i++;
                        j++;
                    }
                }

                return (x.Length - i).CompareTo(y.Length - j);
            }
        }
    }
}

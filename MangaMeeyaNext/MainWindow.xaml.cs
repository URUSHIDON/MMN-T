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

namespace MangaMeeyaNext
{
    public partial class MainWindow : Window
    {
        private static readonly HashSet<string> SupportedImageExtensions =
            new(StringComparer.OrdinalIgnoreCase)
            {
                ".jpg", ".jpeg", ".png", ".bmp", ".gif", ".tif", ".tiff"
            };

        private readonly AppSettings _settings;
        private ZoomMode _zoomMode = ZoomMode.FitWindow;
        private List<string> _imageFiles = new();
        private int _currentIndex = -1;
        private bool _isFullScreen;
        private Rect _windowedBounds;
        private WindowState _windowedState;
        private WindowStyle _windowedStyle;
        private ResizeMode _windowedResizeMode;
        private bool _windowedTopmost;

        public MainWindow()
        {
            InitializeComponent();
            // 保存済み設定を読み込む
            _settings = AppSettings.Load();
            _settings.Toolbar ??= new ToolbarSettings();
            _settings.Toolbar.Normalize();

            // 表示状態を復元
            MenuBarVisibilityMenuItem.IsChecked = _settings.MenuBarVisible;
            ToolBarVisibilityMenuItem.IsChecked = _settings.ToolBarVisible;

            UpdateMenuBarVisibility();
            UpdateToolBarVisibility();
            RefreshToolBar();
            UpdatePageStatus();
        }

        private void Window_DragOver(object sender, DragEventArgs e)
        {
            e.Effects = HasSupportedDropItems(e.Data)
                ? DragDropEffects.Copy
                : DragDropEffects.None;
            e.Handled = true;
        }

        private void Window_Drop(object sender, DragEventArgs e)
        {
            if (!e.Data.GetDataPresent(DataFormats.FileDrop) ||
                e.Data.GetData(DataFormats.FileDrop) is not string[] paths)
            {
                return;
            }

            // 複数項目がドロップされた場合は、先頭の対応項目を読み込む。
            foreach (string path in paths)
            {
                if (Directory.Exists(path))
                {
                    LoadImagesFromFolder(path, null);
                    return;
                }

                if (File.Exists(path) &&
                    SupportedImageExtensions.Contains(Path.GetExtension(path)))
                {
                    LoadImagesFromFolder(Path.GetDirectoryName(path)!, path);
                    return;
                }
            }
        }

        private static bool HasSupportedDropItems(IDataObject data)
        {
            if (!data.GetDataPresent(DataFormats.FileDrop) ||
                data.GetData(DataFormats.FileDrop) is not string[] paths)
            {
                return false;
            }

            return paths.Any(path =>
                Directory.Exists(path) ||
                (File.Exists(path) &&
                 SupportedImageExtensions.Contains(Path.GetExtension(path))));
        }

        private void OpenFileMenuItem_Click(object sender, RoutedEventArgs e)
        {
            var dialog = new OpenFileDialog
            {
                Title = "画像ファイルを開く",
                Filter = "対応画像ファイル|*.jpg;*.jpeg;*.png;*.bmp;*.gif;*.tif;*.tiff|すべてのファイル|*.*",
                CheckFileExists = true,
                Multiselect = false
            };

            if (dialog.ShowDialog(this) == true)
            {
                LoadImagesFromFolder(Path.GetDirectoryName(dialog.FileName)!, dialog.FileName);
            }
        }

        private void OpenFolderMenuItem_Click(object sender, RoutedEventArgs e)
        {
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

        private void LoadImagesFromFolder(string folderPath, string? selectedFile)
        {
            try
            {
                var files = Directory.EnumerateFiles(folderPath)
                    .Where(file => SupportedImageExtensions.Contains(Path.GetExtension(file)))
                    .OrderBy(file => Path.GetFileName(file), NaturalFileNameComparer.Instance)
                    .ToList();

                if (files.Count == 0)
                {
                    _imageFiles.Clear();
                    _currentIndex = -1;
                    CurrentImage.Source = null;
                    CurrentImage.Visibility = Visibility.Collapsed;
                    ImagePlaceholder.Text = "このフォルダに対応画像ファイルがありません";
                    ImagePlaceholder.Visibility = Visibility.Visible;
                    UpdatePageStatus();
                    return;
                }

                _imageFiles = files;
                _currentIndex = selectedFile == null
                    ? 0
                    : _imageFiles.FindIndex(file =>
                        string.Equals(file, selectedFile, StringComparison.OrdinalIgnoreCase));

                if (_currentIndex < 0)
                {
                    _currentIndex = 0;
                }

                ShowCurrentImage();
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    $"フォルダを読み込めませんでした。\n\n{ex.Message}",
                    "読み込みエラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
        }

        private void ShowCurrentImage()
        {
            if (_currentIndex < 0 || _currentIndex >= _imageFiles.Count)
            {
                return;
            }

            string filePath = _imageFiles[_currentIndex];

            try
            {
                // OnLoadでファイルをメモリへ読み込み、ファイルロックを残さない
                var bitmap = new BitmapImage();
                bitmap.BeginInit();
                bitmap.CacheOption = BitmapCacheOption.OnLoad;
                bitmap.UriSource = new Uri(filePath, UriKind.Absolute);
                bitmap.EndInit();
                bitmap.Freeze();

                CurrentImage.Source = bitmap;
                CurrentImage.Visibility = Visibility.Visible;
                UpdateImageScale();
                ImagePlaceholder.Visibility = Visibility.Collapsed;
                FileStatusText.Text = Path.GetFileName(filePath);
            }
            catch (Exception ex)
            {
                CurrentImage.Source = null;
                CurrentImage.Visibility = Visibility.Collapsed;
                ImagePlaceholder.Text =
                    $"画像を読み込めません\n{Path.GetFileName(filePath)}\n{ex.Message}";
                ImagePlaceholder.Visibility = Visibility.Visible;
                FileStatusText.Text = Path.GetFileName(filePath);
            }

            UpdatePageStatus();
            RefreshToolBar();
        }

        private enum ZoomMode
        {
            FitWindow,
            FitWidth,
            FitHeight,
            OriginalSize
        }

        private void FitWindowMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetZoomMode(ZoomMode.FitWindow);

        private void FitWidthMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetZoomMode(ZoomMode.FitWidth);

        private void FitHeightMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetZoomMode(ZoomMode.FitHeight);

        private void OriginalSizeMenuItem_Click(object sender, RoutedEventArgs e) =>
            SetZoomMode(ZoomMode.OriginalSize);

        private void SetZoomMode(ZoomMode mode)
        {
            _zoomMode = mode;
            UpdateImageScale();
        }

        private void ImageViewport_SizeChanged(object sender, SizeChangedEventArgs e)
        {
            UpdateImageScale();
        }

        private void UpdateImageScale()
        {
            if (CurrentImage.Source is not BitmapSource bitmap ||
                bitmap.Width <= 0 || bitmap.Height <= 0)
            {
                ZoomStatusText.Text = "倍率: --";
                return;
            }

            double viewportWidth = ImageViewport.ActualWidth;
            double viewportHeight = ImageViewport.ActualHeight;

            // 表示領域のレイアウトが確定していない間は、SizeChanged後の再計算に任せる。
            if (viewportWidth <= 0 || viewportHeight <= 0)
            {
                ZoomStatusText.Text = "倍率: --";
                return;
            }

            // BitmapSource.Width / Height と WPF の ActualWidth / ActualHeight は
            // どちらもDIP単位。ディスプレイ全体ではなく、メニュー等を除いた
            // ImageViewportの実寸を基準に倍率を算出する。
            double scaleX = viewportWidth / bitmap.Width;
            double scaleY = viewportHeight / bitmap.Height;

            // ウィンドウに合わせる場合は、画像全体が表示領域内に収まる小さい方を採用。
            double scale = _zoomMode switch
            {
                ZoomMode.FitWindow => Math.Min(scaleX, scaleY),
                ZoomMode.FitWidth => scaleX,
                ZoomMode.FitHeight => scaleY,
                ZoomMode.OriginalSize => 1.0,
                _ => 1.0
            };

            if (double.IsNaN(scale) || double.IsInfinity(scale) || scale <= 0)
            {
                scale = 1.0;
            }

            // Width / Heightでレイアウト寸法を指定するため、Stretchも有効にして
            // BitmapSourceの画素を指定サイズへ実際に描画させる。
            CurrentImage.Width = bitmap.Width * scale;
            CurrentImage.Height = bitmap.Height * scale;
            ZoomStatusText.Text = $"倍率: {scale:P0}";

            // 問題の切り分け用。倍率表示にマウスを乗せると、計算に使った寸法と
            // 画像コントロールの実寸を確認できる（画面表示は増やさない）。
            ZoomStatusText.ToolTip =
                $"表示領域: {viewportWidth:F1} × {viewportHeight:F1} DIP\n" +
                $"画像: {bitmap.PixelWidth} × {bitmap.PixelHeight} px\n" +
                $"画像DIP寸法: {bitmap.Width:F1} × {bitmap.Height:F1}\n" +
                $"画像DPI: {bitmap.DpiX:F1} × {bitmap.DpiY:F1}\n" +
                $"算出倍率: {scale:P4}\n" +
                $"設定サイズ: {CurrentImage.Width:F1} × {CurrentImage.Height:F1} DIP\n" +
                $"実レイアウト: {CurrentImage.ActualWidth:F1} × {CurrentImage.ActualHeight:F1} DIP";
        }

        private void MovePage(int offset)
        {
            if (_imageFiles.Count == 0)
            {
                return;
            }

            int nextIndex = _currentIndex + offset;
            if (nextIndex < 0 || nextIndex >= _imageFiles.Count)
            {
                return;
            }

            _currentIndex = nextIndex;
            ShowCurrentImage();
        }

        private void PreviousPageMenuItem_Click(object sender, RoutedEventArgs e) =>
            MovePage(-1);

        private void NextPageMenuItem_Click(object sender, RoutedEventArgs e) =>
            MovePage(1);

        private void FirstPageMenuItem_Click(object sender, RoutedEventArgs e)
        {
            if (_imageFiles.Count > 0)
            {
                _currentIndex = 0;
                ShowCurrentImage();
            }
        }

        private void LastPageMenuItem_Click(object sender, RoutedEventArgs e)
        {
            if (_imageFiles.Count > 0)
            {
                _currentIndex = _imageFiles.Count - 1;
                ShowCurrentImage();
            }
        }

        private void UpdatePageStatus()
        {
            PageStatusText.Text = _currentIndex >= 0 && _imageFiles.Count > 0
                ? $"ページ: {_currentIndex + 1} / {_imageFiles.Count}"
                : "ページ: -- / --";

            if (_currentIndex < 0)
            {
                FileStatusText.Text = "ファイル: --";
            }

            RefreshToolBar();
        }

        private void ToolbarButton_Click(object sender, RoutedEventArgs e)
        {
            if (sender is not Button button || button.Tag is not string commandId)
            {
                return;
            }

            switch (commandId)
            {
                case "PreviousPage":
                    MovePage(-1);
                    break;
                case "NextPage":
                    MovePage(1);
                    break;
            }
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

                var button = new Button
                {
                    Tag = setting.CommandId,
                    ToolTip = definition.DisplayName,
                    IsEnabled = isPageNavigation && _imageFiles.Count > 0 &&
                        (setting.CommandId == "PreviousPage"
                            ? _currentIndex > 0
                            : _currentIndex < _imageFiles.Count - 1),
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

        // メニューバーが非表示でもショートカットで復帰できる
        private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
        {
            if (Keyboard.Modifiers == ModifierKeys.None && e.Key == Key.F11)
            {
                ToggleFullScreen();
                e.Handled = true;
                return;
            }

            if (_isFullScreen && Keyboard.Modifiers == ModifierKeys.None && e.Key == Key.Escape)
            {
                SetFullScreen(false);
                e.Handled = true;
                return;
            }

            if (Keyboard.Modifiers == ModifierKeys.None)
            {
                if (e.Key == Key.Left)
                {
                    MovePage(-1);
                    e.Handled = true;
                    return;
                }

                if (e.Key == Key.Right)
                {
                    MovePage(1);
                    e.Handled = true;
                    return;
                }
            }

            if (Keyboard.Modifiers != (ModifierKeys.Control | ModifierKeys.Shift))
            {
                return;
            }

            if (e.Key == Key.M)
            {
                MenuBarVisibilityMenuItem.IsChecked = !MenuBarVisibilityMenuItem.IsChecked;
                UpdateMenuBarVisibility();
                e.Handled = true;
            }
            else if (e.Key == Key.T)
            {
                ToolBarVisibilityMenuItem.IsChecked = !ToolBarVisibilityMenuItem.IsChecked;
                UpdateToolBarVisibility();
                e.Handled = true;
            }
        }

        // アプリ終了時に設定を保存
        private void Window_Closing(object? sender, System.ComponentModel.CancelEventArgs e)
        {
            _settings.MenuBarVisible = MenuBarVisibilityMenuItem.IsChecked;
            _settings.ToolBarVisible = ToolBarVisibilityMenuItem.IsChecked;

            try
            {
                _settings.Save();
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    $"設定を保存できませんでした。\n\n{ex.Message}",
                    "設定保存エラー",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
        }

        private sealed class NaturalFileNameComparer : IComparer<string>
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

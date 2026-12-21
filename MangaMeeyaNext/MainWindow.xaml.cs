
using System;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;

namespace MangaMeeyaNext
{
    public partial class MainWindow : Window
    {
        private readonly AppSettings _settings;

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

                var button = new Button
                {
                    ToolTip = definition.DisplayName,
                    IsEnabled = false,
                    Padding = new Thickness(6, 2, 6, 2),
                    Margin = new Thickness(1, 0, 1, 0),
                    MinWidth = 28
                };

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

        // メニューバーが非表示でもショートカットで復帰できる
        private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
        {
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
    }
}

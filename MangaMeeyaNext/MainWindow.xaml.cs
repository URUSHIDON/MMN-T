
using System;
using System.Windows;
using System.Windows.Input;

namespace MangaMeeyaNext
{
    public partial class MainWindow : Window
    {
        private AppSettings _settings;

        public MainWindow()
        {
            InitializeComponent();

            // 保存済み設定を読み込む
            _settings = AppSettings.Load();

            // 表示状態を復元
            MenuBarVisibilityMenuItem.IsChecked =
                _settings.MenuBarVisible;

            ToolBarVisibilityMenuItem.IsChecked =
                _settings.ToolBarVisible;

            UpdateMenuBarVisibility();
            UpdateToolBarVisibility();
        }

        // メニューバーの表示切り替え
        private void MenuBarVisibilityMenuItem_Click(
            object sender,
            RoutedEventArgs e)
        {
            UpdateMenuBarVisibility();
        }

        // ツールバーの表示切り替え
        private void ToolBarVisibilityMenuItem_Click(
            object sender,
            RoutedEventArgs e)
        {
            UpdateToolBarVisibility();
        }

        private void UpdateMenuBarVisibility()
        {
            MainMenu.Visibility =
                MenuBarVisibilityMenuItem.IsChecked
                    ? Visibility.Visible
                    : Visibility.Collapsed;
        }

        private void UpdateToolBarVisibility()
        {
            MainToolBarContainer.Visibility =
                ToolBarVisibilityMenuItem.IsChecked
                    ? Visibility.Visible
                    : Visibility.Collapsed;
        }

        // メニューバーが非表示でもショートカットで復帰できる
        private void Window_PreviewKeyDown(
            object sender,
            KeyEventArgs e)
        {
            if (Keyboard.Modifiers !=
                (ModifierKeys.Control | ModifierKeys.Shift))
            {
                return;
            }

            if (e.Key == Key.M)
            {
                MenuBarVisibilityMenuItem.IsChecked =
                    !MenuBarVisibilityMenuItem.IsChecked;

                UpdateMenuBarVisibility();
                e.Handled = true;
            }
            else if (e.Key == Key.T)
            {
                ToolBarVisibilityMenuItem.IsChecked =
                    !ToolBarVisibilityMenuItem.IsChecked;

                UpdateToolBarVisibility();
                e.Handled = true;
            }
        }

        // アプリ終了時に設定を保存
        private void Window_Closing(
            object? sender,
            System.ComponentModel.CancelEventArgs e)
        {
            _settings.MenuBarVisible =
                MenuBarVisibilityMenuItem.IsChecked;

            _settings.ToolBarVisible =
                ToolBarVisibilityMenuItem.IsChecked;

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


using System.Windows;
using System.Windows.Input;

namespace MangaMeeyaNext
{
    public partial class MainWindow : Window
    {
        public MainWindow()
        {
            InitializeComponent();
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
    }
}

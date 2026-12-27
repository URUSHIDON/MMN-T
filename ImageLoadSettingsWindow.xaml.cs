using System.Collections.Generic;
using System.Linq;
using System.Windows;

namespace MangaMeeyaNext;

public partial class ImageLoadSettingsWindow : Window
{
    public List<string>? ResultExtensions { get; private set; }

    public ImageLoadSettingsWindow(AppSettings settings)
    {
        InitializeComponent();
        SkipExtensionsTextBox.Text = string.Join(
            Environment.NewLine,
            ImageExtensionPolicy.NormalizeSkippedExtensions(settings.SkipImageExtensions));
    }

    private void OkButton_Click(object sender, RoutedEventArgs e)
    {
        string[] entries = SkipExtensionsTextBox.Text
            .Split(new[] { '\r', '\n', ',', ';' })
            .Select(value => value.Trim())
            .Where(value => value.Length > 0)
            .ToArray();

        if (!ImageExtensionPolicy.TryNormalizeSkippedExtensions(
                entries, out List<string> normalized, out List<string> invalid))
        {
            string details = string.Join(Environment.NewLine, invalid.Select(value => $"・{value}"));
            MessageBox.Show(
                this,
                "次の拡張子は登録できません。拡張子だけを入力してください（最大128件）。\n\n" + details,
                "入力内容の確認",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
            return;
        }

        ResultExtensions = normalized;
        DialogResult = true;
    }
}

using System.Globalization;
using System.Windows;
using System.Windows.Controls;

namespace MangaMeeyaNext;

public sealed record PerformanceSettingsValues(
    bool UseFixedCacheLimit,
    double CacheMemoryPercent,
    int CacheLimitMegabytes,
    int PrefetchForwardPages,
    int PrefetchBackwardPages,
    bool DoublePrefetchInSpreadMode);

public partial class PerformanceSettingsWindow : Window
{
    public PerformanceSettingsValues? ResultSettings { get; private set; }

    public PerformanceSettingsWindow(AppSettings settings)
    {
        InitializeComponent();
        CacheModeComboBox.SelectedIndex = settings.UseFixedCacheLimit ? 1 : 0;
        CacheMemoryPercentTextBox.Text = settings.CacheMemoryPercent.ToString(CultureInfo.CurrentCulture);
        CacheLimitMegabytesTextBox.Text = settings.CacheLimitMegabytes.ToString(CultureInfo.CurrentCulture);
        PrefetchForwardTextBox.Text = settings.PrefetchForwardPages.ToString(CultureInfo.CurrentCulture);
        PrefetchBackwardTextBox.Text = settings.PrefetchBackwardPages.ToString(CultureInfo.CurrentCulture);
        DoublePrefetchCheckBox.IsChecked = settings.DoublePrefetchInSpreadMode;
        UpdateCacheModeInputs();
    }

    private void CacheModeComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e) =>
        UpdateCacheModeInputs();

    private void UpdateCacheModeInputs()
    {
        if (CacheMemoryPercentTextBox == null || CacheLimitMegabytesTextBox == null)
            return;

        bool fixedMode = CacheModeComboBox.SelectedIndex == 1;
        CacheMemoryPercentTextBox.IsEnabled = !fixedMode;
        CacheLimitMegabytesTextBox.IsEnabled = fixedMode;
    }

    private void OkButton_Click(object sender, RoutedEventArgs e)
    {
        if (!double.TryParse(CacheMemoryPercentTextBox.Text, NumberStyles.Float,
                CultureInfo.CurrentCulture, out double percent) ||
            !double.IsFinite(percent) || percent < 1 || percent > 80)
        {
            ShowValidationError("物理メモリに対する割合は1～80の数値で入力してください。");
            return;
        }

        if (!int.TryParse(CacheLimitMegabytesTextBox.Text, out int fixedMegabytes) ||
            fixedMegabytes < 128 || fixedMegabytes > 65536)
        {
            ShowValidationError("固定容量は128～65536MBの整数で入力してください。");
            return;
        }

        if (!int.TryParse(PrefetchForwardTextBox.Text, out int forward) ||
            forward < 0 || forward > 100)
        {
            ShowValidationError("次方向の先読み枚数は0～100の整数で入力してください。");
            return;
        }

        if (!int.TryParse(PrefetchBackwardTextBox.Text, out int backward) ||
            backward < 0 || backward > 100)
        {
            ShowValidationError("前方向の先読み枚数は0～100の整数で入力してください。");
            return;
        }

        ResultSettings = new PerformanceSettingsValues(
            CacheModeComboBox.SelectedIndex == 1,
            percent,
            fixedMegabytes,
            forward,
            backward,
            DoublePrefetchCheckBox.IsChecked == true);
        DialogResult = true;
    }

    private void ShowValidationError(string message) =>
        MessageBox.Show(this, message, "入力内容の確認",
            MessageBoxButton.OK, MessageBoxImage.Warning);
}

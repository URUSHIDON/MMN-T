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
    bool DoublePrefetchInSpreadMode,
    string DecodeTemporaryDirectory,
    int FixedMoveSmallPages,
    int FixedMoveMediumPages,
    int FixedMoveLargePages,
    int PageJumpPages,
    int FixedImagePages,
    int RatioDivisions);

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
        FixedMoveSmallTextBox.Text = settings.FixedMoveSmallPages.ToString(CultureInfo.CurrentCulture);
        FixedMoveMediumTextBox.Text = settings.FixedMoveMediumPages.ToString(CultureInfo.CurrentCulture);
        FixedMoveLargeTextBox.Text = settings.FixedMoveLargePages.ToString(CultureInfo.CurrentCulture);
        PageJumpPagesBox.Text = settings.PageJumpPages.ToString(CultureInfo.CurrentCulture);
        FixedImagePagesBox.Text = settings.FixedImagePages.ToString(CultureInfo.CurrentCulture);
        RatioDivisionsBox.Text = settings.RatioDivisions.ToString(CultureInfo.CurrentCulture);
        DoublePrefetchCheckBox.IsChecked = settings.DoublePrefetchInSpreadMode;
        DecodeTemporaryDirectoryTextBox.Text = settings.DecodeTemporaryDirectory;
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

        if (!TryReadFixedMoveCount(FixedMoveSmallTextBox.Text, "固定移動・小", out int fixedSmall) ||
            !TryReadFixedMoveCount(FixedMoveMediumTextBox.Text, "固定移動・中", out int fixedMedium) ||
            !TryReadFixedMoveCount(FixedMoveLargeTextBox.Text, "固定移動・大", out int fixedLarge) ||
            !TryReadFixedMoveCount(PageJumpPagesBox.Text, "ページ単位移動", out int pageJumpPages) ||
            !TryReadFixedMoveCount(FixedImagePagesBox.Text, "固定枚数移動", out int fixedImagePages) ||
            !TryReadFixedMoveCount(RatioDivisionsBox.Text, "割合移動の分割数", out int ratioDivisions))
            return;

        string temporaryDirectory;
        try
        {
            temporaryDirectory = DecodeTemporaryDirectoryValidator.NormalizeAndValidate(DecodeTemporaryDirectoryTextBox.Text);
        }
        catch (Exception ex)
        {
            ShowValidationError(UserFacingErrorMessage.GetSummary(ex, "一時ファイル保存先の確認"));
            return;
        }

        ResultSettings = new PerformanceSettingsValues(
            CacheModeComboBox.SelectedIndex == 1,
            percent,
            fixedMegabytes,
            forward,
            backward,
            DoublePrefetchCheckBox.IsChecked == true,
            temporaryDirectory,
            fixedSmall,
            fixedMedium,
            fixedLarge,
            pageJumpPages,
            fixedImagePages,
            ratioDivisions);
        DialogResult = true;
    }

    private bool TryReadFixedMoveCount(string value, string sizeName, out int count)
    {
        if (int.TryParse(value, NumberStyles.Integer, CultureInfo.CurrentCulture, out count) &&
            count >= 1 && count <= 1000)
            return true;

        ShowValidationError($"{sizeName}の値は1～1000の整数で入力してください。");
        return false;
    }

    private void ShowValidationError(string message) =>
        MessageBox.Show(this, message, "入力内容の確認",
            MessageBoxButton.OK, MessageBoxImage.Warning);
}

using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace MangaMeeyaNext.Tests;

// Run only on a disposable hosted Windows runner. No desktop input, original binary or user images.
internal static class WheelReplay
{
    private readonly record struct Position(int Page, int First, int Last);
    private static readonly Position Bottom = new(1, 132, 191);
    private static readonly Position Top = new(2, 0, 59);
    private static readonly Position Rewound = new(1, 117, 176);
    private static readonly Position Advanced = new(2, 15, 74);

    public static void Run()
    {
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string config = Path.Combine(appData, "MangaMeeyaNext");
        if (string.IsNullOrEmpty(appData) || Directory.Exists(config))
            throw new InvalidOperationException("既存設定を使用せず、空のCI環境でのみ実行してください。");

        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(90));
        var dispatcher = Dispatcher.CurrentDispatcher;
        Exception? failure = null;
        _ = dispatcher.InvokeAsync(async () =>
        {
            try
            {
                await ReplayAsync(config, timeout.Token);
            }
            catch (Exception ex) { failure = ex; }
            finally { dispatcher.BeginInvokeShutdown(DispatcherPriority.Background); }
        });
        Dispatcher.Run();
        if (failure != null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
    }

    private static async Task ReplayAsync(string config, CancellationToken token)
    {
        string folder = Directory.CreateTempSubdirectory("mmn-wheel-").FullName;
        Directory.CreateDirectory(config);
        try
        {
            new AppSettings { SpreadMode = false, CoverAlone = false, RightToLeft = true, SusieLoaderMode = SusieLoaderMode.StandardOnly }.Save();
            new KeyConfigSettings { WheelUpAction = "ScrollPrevious", WheelDownAction = "ScrollNext" }.Save();
            for (int page = 1; page <= 3; page++) WriteBands(folder, page);

            var window = new MainWindow { ShowActivated = false, ShowInTaskbar = false };
            var closed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            window.Closed += (_, _) => closed.TrySetResult();
            window.ImageViewport.Width = 640;
            window.ImageViewport.Height = 480;
            window.Show();
            try
            {
                window.ExecuteCommand("OriginalSize");
                // Reuse actual edge input intervals from boundary.csv. Only the fourth interval
                // is compared across smooth settings. No intermediate capture during the burst.
                await TrialAsync(window, folder, [116, 100], Top, null, Bottom, token);
                await TrialAsync(window, folder, [116, 108, 180], Top, [115, 108, 187], Bottom, token);
                await TrialAsync(window, folder, [115, 108, 219], Advanced, [118, 100, 239], Rewound, token);

                // 既存の隔離済みウィンドウで、見開きの開始画像を直接ずらす経路も検証する。
                async Task CheckMove(string command, string pages)
                {
                    window.ExecuteCommand(command);
                    for (int i = 0; i < 200; i++)
                    {
                        if (window.PageStatusText.Text == $"ページ: {pages} / 3") return;
                        await Task.Delay(25, token);
                    }
                    throw new TimeoutException($"{command}: {window.PageStatusText.Text}");
                }
                await CheckMove("FirstPage", "1");
                await CheckMove("ToggleSpreadMode", "1-2");
                await CheckMove("ShiftImageForward", "2-3");
                await CheckMove("FixedImageForward", "3");
                await CheckMove("RatioImageBackward", "3");
                await CheckMove("PageJumpBackward", "1-2");
                await CheckMove("ToggleCoverAlone", "1");
                await WaitForAsync(() => window.LeftPageImage.Source != null &&
                    window.RightPageImage.Source == null && window.SpreadImagePanel.Visibility == Visibility.Visible,
                    "表紙が左側に配置されない", token);
                await CheckMove("ShiftImageForward", "1-2");
                await CheckMove("ShiftImageForward", "2-3");
                await CheckMove("ShiftImageBackward", "1-2");
                await CheckMove("FirstPage", "1");
                await CheckMove("NextPage", "2-3");
                await CheckMove("PreviousPage", "1");
                await CheckMove("ToggleCoverAlone", "1-2");
                WriteBands(folder, 4);
                await ReplaySpreadAsync(window, folder, token);
                await CheckLandscapeAsync(window, folder, token);
            }
            finally
            {
                window.Close();
                await closed.Task.WaitAsync(TimeSpan.FromSeconds(10));
            }
        }
        finally
        {
            Directory.Delete(folder, true);
            Directory.Delete(config, true);
        }
    }

    private static async Task WaitForAsync(Func<bool> ready, string message, CancellationToken token)
    {
        for (int i = 0; i < 200; i++)
        {
            await Task.Delay(25, token);
            if (ready()) return;
        }
        throw new TimeoutException(message);
    }

    private static async Task CheckLandscapeAsync(MainWindow window, string folder, CancellationToken token)
    {
        string mixed = Directory.CreateDirectory(Path.Combine(folder, "mixed")).FullName;
        WriteBands(mixed, 1);
        WriteBands(mixed, 2);
        var encoder = new BmpBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(BitmapSource.Create(480, 300, 96, 96,
            PixelFormats.Bgr24, null, new byte[480 * 300 * 3], 480 * 3)));
        using (var file = File.Create(Path.Combine(mixed, "03.bmp"))) encoder.Save(file);
        WriteBands(mixed, 4);
        window.LoadImagesFromFolder(mixed, Path.Combine(mixed, "03.bmp"));
        await WaitForAsync(() => window.PageStatusText.Text == "ページ: 3 / 4" &&
            window.CurrentImage.Visibility == Visibility.Visible, "横長単独表示", token);
        var item = window.LandscapeAloneMenuItem;
        item.IsChecked = false;
        item.RaiseEvent(new RoutedEventArgs(System.Windows.Controls.MenuItem.ClickEvent));
        await WaitForAsync(() => window.PageStatusText.Text == "ページ: 3-4 / 4" &&
            window.SpreadImagePanel.Visibility == Visibility.Visible &&
            window.RightPageImage.Width > window.LeftPageImage.Width, "横長と縦長の見開き", token);
        item.IsChecked = true;
        item.RaiseEvent(new RoutedEventArgs(System.Windows.Controls.MenuItem.ClickEvent));
        await WaitForAsync(() => window.PageStatusText.Text == "ページ: 3 / 4" &&
            window.CurrentImage.Visibility == Visibility.Visible, "横長単独への復帰", token);
    }

    // 原版の観察で左右に見えた幅は計623px。中央の17pxの色で列の切替を確認する。
    private static async Task ReplaySpreadAsync(MainWindow window, string folder, CancellationToken token)
    {
        var view = window.ImageViewport;
        view.Width = 623;
        view.Height = 460;
        view.UpdateLayout();
        window.LoadImagesFromFolder(folder, null);

        async Task CheckAsync(string pages, int red, int band)
        {
            string actual = "";
            for (int i = 0; i < 100; i++)
            {
                await Task.Delay(40, token);
                view.UpdateLayout();
                var bitmap = new RenderTargetBitmap(623, 460, 96, 96, PixelFormats.Pbgra32);
                bitmap.Render(view.Child);
                var pixel = new byte[4];
                bitmap.CopyPixels(new Int32Rect(311, 6, 1, 1), pixel, 4, 0);
                actual = $"{window.PageStatusText.Text}, R={pixel[2]}, band={pixel[1]}";
                if (window.PageStatusText.Text == $"ページ: {pages} / 4" &&
                    pixel[2] == red && pixel[1] == band && pixel[0] == 149) return;
            }
            throw new TimeoutException($"見開き {pages} R={red} band={band}: {actual}");
        }

        await CheckAsync("1-2", 97, 0);
        for (int i = 0; i < 10; i++) Send(window, -120);
        await CheckAsync("1-2", 97, 135);
        Send(window, -120);
        await CheckAsync("1-2", 177, 0);
        for (int i = 0; i < 10; i++) Send(window, -120);
        await CheckAsync("1-2", 177, 135);
        for (int i = 0; i < 2; i++) Send(window, -120);
        await CheckAsync("1-2", 177, 135);
        Send(window, -120);
        await CheckAsync("3-4", 217, 0);
        for (int i = 0; i < 3; i++) Send(window, 120);
        await CheckAsync("1-2", 177, 135);
    }

    private static async Task TrialAsync(MainWindow window, string folder, int[] intervals,
        Position reference, int[]? backIntervals, Position backReference, CancellationToken token)
    {
        window.LoadImagesFromFolder(folder, null);
        for (int i = 0; Read(window) != new Position(1, 0, 59); i++)
        {
            if (i >= 200)
            {
                var diagnostic = new RenderTargetBitmap(640, 480, 96, 96, PixelFormats.Pbgra32);
                diagnostic.Render(window.ImageViewport.Child);
                var sample = new byte[64];
                diagnostic.CopyPixels(new Int32Rect(320, 0, 1, 16), sample, 4, 0);
                Console.WriteLine($"wheel-probe pixels={Convert.ToHexString(sample)}");
                throw new TimeoutException($"初期表示を検出できません: {Read(window)}, {window.CurrentImage.Width}x{window.CurrentImage.Height}, {window.ImageViewport.ActualHeight}");
            }
            await Task.Delay(50, token);
        }

        for (int i = 1; i <= 9; i++)
        {
            Send(window, -120);
            await Task.Delay(800, token);
            int first = Math.Min(132, 15 * i);
            Expect(window, new Position(1, first, first + 59), $"approach {i}");
        }

        var actual = await BurstAsync(window, -120, intervals, reference, Top, Advanced, token);
        if (actual == Advanced)
        {
            Send(window, 120);
            Expect(window, Top, "return to top");
        }
        if (backIntervals != null)
        {
            await BurstAsync(window, 120, backIntervals, backReference, Bottom, Rewound, token);
            return;
        }
        for (int i = 1; i <= 3; i++)
        {
            Send(window, 120);
            await Task.Delay(800, token);
            Expect(window, i == 3 ? Bottom : Top, $"back {i}");
        }
    }

    private static async Task<Position?> BurstAsync(MainWindow window, int delta, int[] intervals,
        Position reference, Position edge, Position shifted, CancellationToken token)
    {
        var watch = Stopwatch.StartNew();
        var sent = new List<double>();
        for (int i = 0; i <= intervals.Length; i++)
        {
            if (i > 0)
            {
                double target = sent[^1] + intervals[i - 1];
                double wait = target - watch.Elapsed.TotalMilliseconds;
                if (wait > 20) await Task.Delay((int)wait - 20, token);
                while (watch.Elapsed.TotalMilliseconds < target)
                {
                    token.ThrowIfCancellationRequested();
                    await Dispatcher.Yield(DispatcherPriority.Background);
                }
            }
            sent.Add(watch.Elapsed.TotalMilliseconds);
            Send(window, delta);
        }
        await Task.Delay(800, token);
        var actual = Read(window);
        double gap = sent[^1] - sent[^2];
        bool control = intervals.Length == 2;
        bool onTime = sent.Zip(sent.Skip(1), (a, b) => b - a)
            .Zip(intervals, (measured, target) => Math.Abs(measured - target) <= 3).All(x => x);
        string comparison = !onTime ? "timing-review" : actual == reference ? "match" : "difference";
        Console.WriteLine(FormattableString.Invariant(
            $"wheel-replay delta={delta} shots={sent.Count} target={intervals[^1]}ms actual={gap:F2}ms original={reference} next={actual} comparison={comparison}"));
        if (onTime && actual != reference)
            throw new InvalidOperationException($"原版との表示差: {gap:F2}ms expected={reference}, got={actual}");
        if (actual != edge && (control || actual != shifted))
            throw new InvalidOperationException($"ページ送り後の表示範囲が不正です: {actual}");

        return actual;
    }

    private static void Send(MainWindow window, int delta)
    {
        var input = new MouseWheelEventArgs(Mouse.PrimaryDevice, Environment.TickCount, delta)
        {
            RoutedEvent = Mouse.MouseWheelEvent
        };
        window.ImageViewport.RaiseEvent(input);
        if (!input.Handled) throw new InvalidOperationException("ホイール未処理");
    }

    private static void Expect(MainWindow window, Position expected, string step)
    {
        var actual = Read(window);
        if (actual != expected)
            throw new InvalidOperationException($"{step}: expected {expected}, got {actual}");
    }

    private static Position? Read(MainWindow window)
    {
        var view = window.ImageViewport;
        view.UpdateLayout();
        var bitmap = new RenderTargetBitmap(640, 480, 96, 96, PixelFormats.Pbgra32);
        // RenderTargetBitmap includes the root visual's parent-relative offset.
        // The border sits below the menus; its child fills the border at (0,0).
        // The bitmap bounds provide the same 640 x 480 clip as the border.
        bitmap.Render(view.Child);
        byte[] pixels = new byte[480 * 4];
        bitmap.CopyPixels(new Int32Rect(320, 0, 1, 480), pixels, 4, 0);
        // BMP stores integer pixels per metre. WPF can interpolate band edges at
        // 96.012 DPI, so compare the centre of every band rather than its border.
        const int middle = 4 * 4;
        int page = pixels[middle + 2] switch { 97 => 1, 177 => 2, 217 => 3, _ => 0 };
        if (page == 0) return null;
        for (int y = 4; y < 480; y += 8)
        {
            int i = y * 4;
            if (pixels[i] != 149 || pixels[i + 1] != pixels[middle + 1] + y / 8 || pixels[i + 2] != pixels[middle + 2])
                return null;
        }
        return new Position(page, pixels[middle + 1], pixels[476 * 4 + 1]);
    }

    private static void WriteBands(string folder, int page)
    {
        byte[] pixels = new byte[320 * 1536 * 3];
        for (int i = 0; i < pixels.Length; i += 3)
        {
            pixels[i] = 149;
            pixels[i + 1] = (byte)(i / (320 * 3 * 8));
            pixels[i + 2] = (byte)(page switch { 3 => 217, 4 => 57, _ => 17 + 80 * page });
        }
        var image = BitmapSource.Create(320, 1536, 96, 96, PixelFormats.Bgr24, null, pixels, 320 * 3);
        var encoder = new BmpBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(image));
        using var stream = File.Create(Path.Combine(folder, $"{page:D2}.bmp"));
        encoder.Save(stream);
    }
}

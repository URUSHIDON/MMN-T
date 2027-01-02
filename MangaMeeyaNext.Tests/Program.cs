using static MangaMeeyaNext.VerticalPageScroll.Direction;
using ScrollResult = MangaMeeyaNext.VerticalPageScroll.Result;
using MangaMeeyaNext;
using System.Buffers.Binary;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext.Tests;

internal static class Program
{
    private static int _passed;
    private static int _failed;

    [STAThread]
    private static async Task Main()
    {
        if (Environment.GetEnvironmentVariable("GITHUB_ACTIONS") == "true" &&
            Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT") == "github-hosted")
            RunOnSta("原版のホイール時系列をMainWindowで再生し表示位置と往復を確認", WheelReplay.Run);

        Run("縦スクロールの割り当ては既定を変えず、通常と兼用を混在できる", () =>
        {
            var keys = new KeyConfigSettings();
            var gestures = new GestureSettings();
            Equal(false, VerticalScrollHost.IsAssigned(keys, gestures));
            Equal("PreviousPage", keys.WheelUpAction);
            Equal("NextPage", keys.WheelDownAction);
            keys.WheelUpAction = "ScrollPrevious";
            keys.WheelDownAction = "ScrollNext";
            keys.MiddleButtonAction = "ScrollUp";
            keys.XButton1Action = "ScrollDown";
            keys.Normalize();
            Equal(true, VerticalScrollHost.IsAssigned(keys, gestures));
            Equal("ScrollPrevious", keys.WheelUpAction);
            Equal("ScrollNext", keys.WheelDownAction);
            Equal("ScrollUp", keys.MiddleButtonAction);
            Equal("ScrollDown", keys.XButton1Action);
            Equal("ZoomIn", keys.CtrlWheelUpAction);
            foreach (var id in new[] { "ScrollUp", "ScrollDown", "ScrollPrevious", "ScrollNext" })
            {
                Equal(false, PointerCommandAvailability.CanDispatch(id, 0));
                Equal(true, PointerCommandAvailability.CanDispatch(id, 1));
                Equal("", CommandCatalog.Find(id)!.DefaultKeyGestures);
            }
        });

        RunOnSta("縦スクロールは単ページと見開きの両端を実際に描画し、前ページの下端へ戻る", () =>
        {
            foreach (int pages in new[] { 1, 2 })
            {
                var surface = new System.Windows.Controls.Grid();
                var strip = new System.Windows.Controls.StackPanel
                {
                    Orientation = System.Windows.Controls.Orientation.Horizontal,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                };
                surface.Children.Add(strip);
                for (int i = 0; i < pages; i++)
                {
                    var bands = new System.Windows.Controls.StackPanel { Width = 40 };
                    bands.Children.Add(new System.Windows.Controls.Border { Height = 120, Background = Brushes.Red });
                    bands.Children.Add(new System.Windows.Controls.Border { Height = 936, Background = Brushes.Green });
                    bands.Children.Add(new System.Windows.Controls.Border { Height = 480, Background = Brushes.Blue });
                    strip.Children.Add(bands);
                }
                var host = new VerticalScrollHost { Child = surface };
                var viewport = new System.Windows.Controls.Border { Child = host, ClipToBounds = true };
                int width = 40 * pages;
                void CheckColor(Color expected)
                {
                    viewport.Measure(new Size(width, 480));
                    viewport.Arrange(new Rect(0, 0, width, 480));
                    viewport.UpdateLayout();
                    var bitmap = new RenderTargetBitmap(width, 480, 96, 96, PixelFormats.Pbgra32);
                    bitmap.Render(viewport);
                    var pixel = new byte[4];
                    for (int x = 20; x < width; x += 40)
                    {
                        bitmap.CopyPixels(new Int32Rect(x, 1, 1, 1), pixel, 4, 0);
                        Equal(expected, Color.FromArgb(pixel[3], pixel[2], pixel[1], pixel[0]));
                    }
                }
                host.SetPage(1536, 480, true);
                CheckColor(Colors.Red);
                Equal(ScrollResult.Scrolled, host.Execute("ScrollDown"));
                CheckColor(Colors.Green);
                for (int i = 0; i < 8; i++) host.Execute("ScrollNext");
                CheckColor(Colors.Blue);
                for (int i = 0; i < 5; i++) Equal(ScrollResult.Unchanged, host.Execute("ScrollDown"));
                Equal(ScrollResult.Unchanged, host.Execute("ScrollNext"));
                Equal(ScrollResult.Unchanged, host.Execute("ScrollNext"));
                Equal(ScrollResult.NextPage, host.Execute("ScrollNext"));
                Equal(ScrollResult.Unchanged, host.Execute("ScrollUp"));
                host.SetPage(1536, 480, true, host.Session);
                CheckColor(Colors.Red);
                host.Execute("ScrollPrevious");
                host.Execute("ScrollPrevious");
                Equal(ScrollResult.PreviousPage, host.Execute("ScrollPrevious"));
                host.SetPage(1536, 480, true, host.Session);
                CheckColor(Colors.Blue);
                host.SetPage(1536, 480, false);
                Equal(true, host.Session == null);
                Near(0, surface.RenderTransform.Value.OffsetY);
                Equal(ScrollResult.Unchanged, host.Execute("ScrollNext"));
            }
        });

        Run("横にはみ出す見開きは同じ組で折り返し、最終端だけでタメを使う", () =>
        {
            var scroll = new VerticalPageScroll(1076, 0, 2, lastColumn: 1);
            for (int i = 0; i < 10; i++) Equal(ScrollResult.Scrolled, scroll.Step(Down, 115));
            Near(1076, scroll.Offset);
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 115, allowTurn: false));
            Equal(0, scroll.Column);
            Equal(ScrollResult.Scrolled, scroll.Step(Down, 115, wheelTimestamp: 1000));
            Equal(1, scroll.Column);
            Near(0, scroll.Offset);
            Equal(ScrollResult.Scrolled, scroll.Step(Down, 115, wheelTimestamp: 1100));
            Near(115, scroll.Offset);
            scroll.Step(Up, 115);
            Equal(ScrollResult.Scrolled, scroll.Step(Up, 115));
            Equal(0, scroll.Column);
            Near(1076, scroll.Offset);
            scroll.Step(Down, 115);
            scroll.Step(Down, 1076);
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 115));
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 115));
            Equal(ScrollResult.NextPage, scroll.Step(Down, 115));
            scroll.CancelTurn();
            Equal(1, scroll.Column);
            Near(1076, scroll.Offset);
            Equal(ScrollResult.NextPage, scroll.Step(Down, 115));
            scroll.CompleteTurn(1056);
            Equal(0, scroll.Column);
            Equal(0, scroll.LastColumn);
            Near(0, scroll.Offset);
            for (int i = 0; i < 2; i++) Equal(ScrollResult.Unchanged, scroll.Step(Up, 120));
            Equal(ScrollResult.PreviousPage, scroll.Step(Up, 120));
            scroll.CompleteTurn(1076, 1);
            Equal(1, scroll.Column);
            Near(1076, scroll.Offset);
        });

        RunOnSta("見開きの左右端・複数幅の往復・幅合わせと解除時の位置", () =>
        {
            var surface = new System.Windows.Controls.Grid();
            var host = new VerticalScrollHost { Child = surface };
            double X() => surface.RenderTransform.Value.OffsetX;
            foreach (bool rtl in new[] { true, false })
            {
                host.SetPage(400, 480, true, spreadWidth: 1320, viewportWidth: 600, rightToLeft: rtl);
                Near(rtl ? -720 : 0, X());
                host.Execute("ScrollNext");
                Near(rtl ? -120 : -600, X());
                host.Execute("ScrollNext");
                Near(rtl ? 0 : -720, X());
                host.Execute("ScrollPrevious");
                Near(rtl ? -120 : -600, X());
                host.Execute("ScrollPrevious");
                Near(rtl ? -720 : 0, X());
            }
            host.SetPage(1536, 480, true, spreadWidth: 480, viewportWidth: 623);
            for (int i = 0; i < 9; i++) host.Execute("ScrollNext");
            Near(1056, host.Session!.Offset);
            for (int i = 0; i < 2; i++) Equal(ScrollResult.Unchanged, host.Execute("ScrollNext"));
            Equal(ScrollResult.NextPage, host.Execute("ScrollNext"));
            host.SetPage(1536, 480, true, host.Session, 640, 623);
            Near(-17, X());
            host.SetPage(1536, 480, true, spreadWidth: 623.0000001, viewportWidth: 623);
            Near(0, X());
            Equal(0, host.Session!.LastColumn);
            host.SetPage(1536, 480, true, spreadWidth: 640, viewportWidth: 623);
            host.SetPage(1536, 480, false);
            Near(0, X());
            Equal(true, host.Session == null);
        });

        Run("ページ送りを起こしたホイールからの間隔で冒頭を保護し、連打で延長しない", () =>
        {
            var scroll = new VerticalPageScroll(1056, 1056, 2);
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120, wheelTimestamp: 780));
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120, wheelTimestamp: 890));
            Equal(ScrollResult.NextPage, scroll.Step(Down, 120, wheelTimestamp: 1000));
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120, wheelTimestamp: 1100));
            scroll.CompleteTurn(1056);
            foreach (int gap in new[] { 180, 197, 199 })
            {
                Equal(ScrollResult.Unchanged, scroll.Step(Down, 120, wheelTimestamp: 1000 + gap));
                Near(0, scroll.Offset);
            }
            Equal(ScrollResult.Scrolled, scroll.Step(Down, 120, wheelTimestamp: 1200));
            Near(120, scroll.Offset);
            Equal(ScrollResult.Scrolled, scroll.Step(Down, 120, wheelTimestamp: 1201));
        });

        Run("前ページへ戻った直後の上ホイールは原版の4条件と一致する", () =>
        {
            foreach (int gap in new[] { 116, 187, 239, 260 })
            {
                var scroll = new VerticalPageScroll(720, 0, 2);
                Equal(ScrollResult.Unchanged, scroll.Step(Up, 120, wheelTimestamp: 780));
                Equal(ScrollResult.Unchanged, scroll.Step(Up, 120, wheelTimestamp: 890));
                Equal(ScrollResult.PreviousPage, scroll.Step(Up, 120, wheelTimestamp: 1000));
                scroll.CompleteTurn(1056);
                Near(1056, scroll.Offset);
                var result = scroll.Step(Up, 120, wheelTimestamp: 1000 + gap);
                Equal(gap <= 187 ? ScrollResult.Unchanged : ScrollResult.Scrolled, result);
                Near(gap <= 187 ? 1056 : 936, scroll.Offset);
            }
        });

        Run("下端の保護は同方向の兼用ホイールだけに適用し、連打で延長しない", () =>
        {
            VerticalPageScroll Back()
            {
                var scroll = new VerticalPageScroll(500, 0, 0);
                Equal(ScrollResult.PreviousPage, scroll.Step(Up, 120, wheelTimestamp: 100));
                scroll.CompleteTurn(1056);
                return scroll;
            }
            var scroll = Back();
            Equal(ScrollResult.Unchanged, scroll.Step(Up, 120, wheelTimestamp: 299));
            Equal(ScrollResult.Scrolled, scroll.Step(Up, 120, wheelTimestamp: 300));
            Equal(ScrollResult.NextPage, Back().Step(Down, 120, wheelTimestamp: 101));
            Equal(ScrollResult.Scrolled, Back().Step(Up, 120));
            Equal(ScrollResult.Scrolled, Back().Step(Up, 120, allowTurn: false, wheelTimestamp: 101));
        });

        Run("原版の実測間隔を時刻の折り返しをまたいで照合する", () =>
        {
            foreach (int gap in new[] { 180, 197, 203, 219 })
            {
                int start = int.MaxValue - 50;
                var scroll = new VerticalPageScroll(100, 100, 0);
                Equal(ScrollResult.NextPage, scroll.Step(Down, 120, wheelTimestamp: start));
                scroll.CompleteTurn(1056);
                scroll.Step(Down, 120, wheelTimestamp: unchecked(start + gap));
                Near(gap <= 197 ? 0 : 120, scroll.Offset);
            }
        });

        Run("逆方向、通常スクロール、キー、収まるページ、取消には冒頭保護を持ち越さない", () =>
        {
            VerticalPageScroll Turn(int? timestamp = 100, double maximum = 1056)
            {
                var scroll = new VerticalPageScroll(100, 100, 0);
                Equal(ScrollResult.NextPage, scroll.Step(Down, 120, wheelTimestamp: timestamp));
                scroll.CompleteTurn(maximum);
                return scroll;
            }
            Equal(ScrollResult.PreviousPage, Turn().Step(Up, 120, wheelTimestamp: 101));
            Equal(ScrollResult.Scrolled, Turn().Step(Down, 120, allowTurn: false, wheelTimestamp: 101));
            Equal(ScrollResult.Scrolled, Turn().Step(Down, 120));
            Equal(ScrollResult.Scrolled, Turn(null).Step(Down, 120, wheelTimestamp: 101));
            Equal(ScrollResult.NextPage, Turn(maximum: 0).Step(Down, 120, wheelTimestamp: 101));
            var cancelled = new VerticalPageScroll(100, 100, 0);
            Equal(ScrollResult.NextPage, cancelled.Step(Down, 120, wheelTimestamp: 100));
            cancelled.CancelTurn();
            Equal(ScrollResult.NextPage, cancelled.Step(Down, 120, wheelTimestamp: 101));
        });

        Run("原版の縦スクロールは下端到達とタメを分離し、前ページの下端へ戻る", () =>
        {
            var scroll = new VerticalPageScroll(132 * 8, 0, 2);
            for (int input = 1; input <= 9; input++)
            {
                Equal(ScrollResult.Scrolled, scroll.Step(Down, 120));
                Near(Math.Min(15 * input, 132) * 8, scroll.Offset);
            }
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120));
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120));
            Equal(ScrollResult.NextPage, scroll.Step(Down, 120));
            Equal(true, scroll.IsTurning);
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120));
            Near(1056, scroll.Offset);
            scroll.CompleteTurn(800);
            Near(0, scroll.Offset);
            Equal(false, scroll.IsTurning);
            Equal(ScrollResult.Scrolled, scroll.Step(Down, 120));
            Near(120, scroll.Offset);
            Equal(ScrollResult.Scrolled, scroll.Step(Up, 120));
            Equal(ScrollResult.Unchanged, scroll.Step(Up, 120));
            Equal(ScrollResult.Unchanged, scroll.Step(Up, 120));
            Equal(ScrollResult.PreviousPage, scroll.Step(Up, 120));
            scroll.CompleteTurn(1056);
            Near(1056, scroll.Offset);
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120));
        });

        Run("下端で1回入力後に1段戻って下端へ戻ると残り2入力で進む", () =>
        {
            var scroll = new VerticalPageScroll(1056, 1056, 2);
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120));
            Equal(ScrollResult.Scrolled, scroll.Step(Up, 120));
            Near(117 * 8, scroll.Offset);
            Equal(ScrollResult.Scrolled, scroll.Step(Down, 120));
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 120));
            Equal(ScrollResult.NextPage, scroll.Step(Down, 120));
        });

        Run("通常スクロールは端で止まり、タメ0の兼用操作は次の入力で進む", () =>
        {
            var plain = new VerticalPageScroll(12.5, 0, null);
            Equal(ScrollResult.Scrolled, plain.Step(Down, 120));
            for (int i = 0; i < 5; i++)
                Equal(ScrollResult.Unchanged, plain.Step(Down, 120));
            Near(12.5, plain.Offset);

            var combined = new VerticalPageScroll(12.5, 12.5, 0);
            Equal(ScrollResult.NextPage, combined.Step(Down, 120));
            combined.CancelTurn();
            Near(12.5, combined.Offset);
            Equal(ScrollResult.NextPage, combined.Step(Down, 120));
            combined.CompleteTurn(0);
            Equal(ScrollResult.PreviousPage, combined.Step(Up, 120));
        });

        Run("上下端のタメは独立し、移動中の入力は次のページへ持ち越さない", () =>
        {
            var scroll = new VerticalPageScroll(0, 0, 2);
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 1));
            Equal(ScrollResult.Unchanged, scroll.Step(Up, 1));
            Equal(ScrollResult.Unchanged, scroll.Step(Down, 1));
            Equal(ScrollResult.NextPage, scroll.Step(Down, 1));
            Equal(ScrollResult.Unchanged, scroll.Step(Up, 1));
            scroll.CompleteTurn(0);
            Equal(ScrollResult.Unchanged, scroll.Step(Up, 1));
            Equal(ScrollResult.Unchanged, scroll.Step(Up, 1));
            Equal(ScrollResult.PreviousPage, scroll.Step(Up, 1));
        });

        Run("ウィンドウ配置は仮想画面内の表示可能範囲へ正規化する", () =>
        {
            var virtualBounds = new Rect(-1920, 0, 3840, 1080);
            Equal(true, WindowPlacementNormalizer.TryNormalize(
                -1800, 100, 1200, 800, true, virtualBounds, out WindowPlacement unchanged));
            Near(-1800, unchanged.Left);
            Near(100, unchanged.Top);
            Near(1200, unchanged.Width);
            Near(800, unchanged.Height);
            Equal(true, unchanged.IsMaximized);

            Equal(true, WindowPlacementNormalizer.TryNormalize(
                5000, 5000, 800, 600, false, virtualBounds, out WindowPlacement moved));
            Near(1856, moved.Left);
            Near(1016, moved.Top);

            Equal(true, WindowPlacementNormalizer.TryNormalize(
                -5000, -5000, 5000, 2000, false, virtualBounds, out WindowPlacement oversized));
            Near(3840, oversized.Width);
            Near(1080, oversized.Height);
            Near(-5000, oversized.Left);
            Near(-1016, oversized.Top);
        });

        Run("ウィンドウ配置は不正値を拒否し旧設定JSONと互換性を保つ", () =>
        {
            var bounds = new Rect(0, 0, 1920, 1080);
            Equal(false, WindowPlacementNormalizer.TryNormalize(
                double.NaN, 0, 800, 600, false, bounds, out _));
            Equal(false, WindowPlacementNormalizer.TryNormalize(
                0, 0, double.PositiveInfinity, 600, false, bounds, out _));
            Equal(false, WindowPlacementNormalizer.TryNormalize(
                0, 0, 800, 600, false, Rect.Empty, out _));

            AppSettings legacy = System.Text.Json.JsonSerializer.Deserialize<AppSettings>("{}")!;
            legacy.Normalize();
            Equal(null, legacy.WindowLeft);
            Equal(null, legacy.WindowTop);
            Equal(null, legacy.WindowWidth);
            Equal(null, legacy.WindowHeight);
            Equal(false, legacy.WindowMaximized);

            legacy.WindowLeft = -120;
            legacy.WindowTop = 40;
            legacy.WindowWidth = 900;
            legacy.WindowHeight = 700;
            legacy.WindowMaximized = true;
            string json = System.Text.Json.JsonSerializer.Serialize(legacy);
            AppSettings restored = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(json)!;
            restored.Normalize();
            Equal(legacy.WindowLeft, restored.WindowLeft);
            Equal(legacy.WindowTop, restored.WindowTop);
            Equal(legacy.WindowWidth, restored.WindowWidth);
            Equal(legacy.WindowHeight, restored.WindowHeight);
            Equal(true, restored.WindowMaximized);
        });

        Run("倍率計算は単ページの各フィット方式を正しく算出する", () =>
        {
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 1600, 1200, ImageScaleMode.FitWindow, 1, out double fitWindow));
            Near(0.5, fitWindow);
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 1600, 1200, ImageScaleMode.FitWidth, 1, out double fitWidth));
            Near(0.5, fitWidth);
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 1600, 1200, ImageScaleMode.FitHeight, 1, out double fitHeight));
            Near(0.5, fitHeight);
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 400, 300, ImageScaleMode.FitWindow, 1, out double smallImage));
            Near(2.0, smallImage);
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 1600, 1200, ImageScaleMode.OriginalSize, 1, out double original));
            Near(1.0, original);
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 1600, 1200, ImageScaleMode.Custom, 1.75, out double custom));
            Near(1.75, custom);
        });

        Run("倍率計算は幅・高さの制約が異なる場合に正しく算出する", () =>
        {
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 1600, 400, ImageScaleMode.FitWindow, 1, out double widthLimited));
            Near(0.5, widthLimited);
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 400, 1200, ImageScaleMode.FitWindow, 1, out double heightLimited));
            Near(0.5, heightLimited);
            Equal(true, ImageScaleCalculator.TryCalculate(800, 600, 1600, 400, ImageScaleMode.FitHeight, 1, out double fitHeight));
            Near(1.5, fitHeight);
        });

        Run("倍率計算は見開き合成寸法を使う", () =>
        {
            Equal(true, ImageScaleCalculator.TryCalculate(1200, 800, 2400, 1000, ImageScaleMode.FitWindow, 1, out double spread));
            Near(0.5, spread);
            Equal(true, ImageScaleCalculator.TryCalculate(1200, 800, 1600, 900, ImageScaleMode.FitWindow, 1, out double blankSide));
            Near(0.75, blankSide);
        });

        Run("倍率計算は無効な寸法・倍率を拒否する", () =>
        {
            Equal(false, ImageScaleCalculator.TryCalculate(0, 600, 1600, 1200, ImageScaleMode.FitWindow, 1, out _));
            Equal(false, ImageScaleCalculator.TryCalculate(800, 600, 0, 1200, ImageScaleMode.FitWindow, 1, out _));
            Equal(false, ImageScaleCalculator.TryCalculate(double.NaN, 600, 1600, 1200, ImageScaleMode.FitWindow, 1, out _));
            Equal(false, ImageScaleCalculator.TryCalculate(800, 600, 1600, 1200, ImageScaleMode.Custom, double.PositiveInfinity, out _));
        });

        Run("画像サイズに合わせる計算は枠寸法を加えて中央配置する", () =>
        {
            var current = new Rect(100, 100, 1000, 800);
            var screen = new Rect(0, 0, 1920, 1080);
            Equal(true, WindowImageSizingCalculator.TryCalculate(
                current, 980, 700, 800, 600, screen, out WindowImageSizingPlan plan));
            Near(190, plan.Placement.Left);
            Near(150, plan.Placement.Top);
            Near(820, plan.Placement.Width);
            Near(700, plan.Placement.Height);
            Equal(ImageScaleMode.OriginalSize, plan.ScaleMode);
        });

        Run("画面より大きい画像は画面内へ制限してFitWindowにする", () =>
        {
            var current = new Rect(-800, 100, 1200, 800);
            var screen = new Rect(-1920, 0, 3840, 1080);
            Equal(true, WindowImageSizingCalculator.TryCalculate(
                current, 1180, 700, 5000, 3000, screen, out WindowImageSizingPlan plan));
            Near(3840, plan.Placement.Width);
            Near(1080, plan.Placement.Height);
            Equal(ImageScaleMode.FitWindow, plan.ScaleMode);
            Equal(true, plan.Placement.Left >= screen.Left);
            Equal(true, plan.Placement.Top >= screen.Top);
            Equal(true, plan.Placement.Left + plan.Placement.Width <= screen.Right);
            Equal(true, plan.Placement.Top + plan.Placement.Height <= screen.Bottom);
        });

        Run("画像サイズに合わせる計算は無効な寸法を拒否する", () =>
        {
            var current = new Rect(0, 0, 1000, 800);
            var screen = new Rect(0, 0, 1920, 1080);
            Equal(false, WindowImageSizingCalculator.TryCalculate(
                current, 980, 700, 0, 600, screen, out _));
            Equal(false, WindowImageSizingCalculator.TryCalculate(
                current, double.NaN, 700, 800, 600, screen, out _));
            Equal(false, WindowImageSizingCalculator.TryCalculate(
                current, 1100, 700, 800, 600, screen, out _));
        });

        Run("ページ移動要求は固定移動枚数を保持して合算する", () =>
        {
            Equal(5, PageMovementDelta.Accumulate(0, 5));
            Equal(10, PageMovementDelta.Accumulate(5, 5));
            Equal(7, PageMovementDelta.Accumulate(10, -3));
            Equal(-8, PageMovementDelta.Accumulate(-5, -3));
            Equal(1000, PageMovementDelta.Accumulate(999, 10));
            Equal(-1000, PageMovementDelta.Accumulate(-999, -10));
        });
        Run("原版観察06・07の全32条件を画像番号と表示範囲で照合する", () =>
        {
            int frames = 0;
            void Replay(int count, bool spread, int id, int value, int forwardSteps, string observations)
            {
                var settings = new AppSettings();
                string prefix = id switch
                {
                    1 => "Normal", 3 => "ShiftImage", 5 => "PageJump", 7 => "FixedImage", 9 => "RatioImage",
                    _ => throw new ArgumentOutOfRangeException(nameof(id))
                };
                if (id == 5) settings.PageJumpPages = value;
                if (id == 7) settings.FixedImagePages = value;
                if (id == 9) settings.RatioDivisions = value;
                int current = 0;
                int step = 0;
                foreach (string expected in observations.Split(' '))
                {
                    if (step > 0)
                    {
                        bool forward = step <= forwardSteps;
                        if (id == 1)
                            current = forward
                                ? DisplayLayoutPlanner.FindNextStartIndex(count, current, spread, false, _ => false)
                                : DisplayLayoutPlanner.FindPreviousStartIndex(count, current, spread, false, _ => false);
                        else
                            current = ImagePageMove.Target(prefix + (forward ? "Forward" : "Backward"),
                                current, count, spread, settings) ?? throw new InvalidOperationException(prefix);
                    }
                    int end = DisplayLayoutPlanner.GetDisplayEndIndex(count, current, spread, false, _ => false);
                    Equal(expected, end == current ? $"{current + 1}" : $"{end + 1},{current + 1}");
                    step++;
                    frames++;
                }
            }
            // 左から右の画像番号。先頭を含め、実測の往路と復路を順に記録。
            Replay(41, false, 1, 1, 5, "1 2 3 4 5 6 5 4 3 2 1");
            Replay(41, false, 3, 1, 5, "1 2 3 4 5 6 5 4 3 2 1");
            Replay(41, false, 5, 5, 5, "1 6 11 16 21 26 21 16 11 6 1");
            Replay(41, false, 7, 30, 2, "1 31 41 11 1");
            Replay(41, false, 9, 4, 4, "1 11 21 31 41 31 21 11 1");
            Replay(41, true, 1, 1, 5, "2,1 4,3 6,5 8,7 10,9 12,11 10,9 8,7 6,5 4,3 2,1");
            Replay(41, true, 3, 1, 5, "2,1 3,2 4,3 5,4 6,5 7,6 6,5 5,4 4,3 3,2 2,1");
            Replay(41, true, 5, 5, 4, "2,1 12,11 22,21 32,31 41 32,31 22,21 12,11 2,1");
            Replay(41, true, 7, 30, 2, "2,1 32,31 41 12,11 2,1");
            Replay(41, true, 9, 4, 4, "2,1 12,11 22,21 32,31 41 32,31 22,21 12,11 2,1");
            Replay(42, false, 1, 1, 5, "1 2 3 4 5 6 5 4 3 2 1");
            Replay(42, false, 3, 1, 5, "1 2 3 4 5 6 5 4 3 2 1");
            Replay(42, false, 5, 5, 5, "1 6 11 16 21 26 21 16 11 6 1");
            Replay(42, false, 7, 30, 2, "1 31 42 12 1");
            Replay(42, false, 9, 4, 5, "1 11 21 31 41 42 32 22 12 2 1");
            Replay(42, true, 1, 1, 5, "2,1 4,3 6,5 8,7 10,9 12,11 10,9 8,7 6,5 4,3 2,1");
            Replay(42, true, 3, 1, 5, "2,1 3,2 4,3 5,4 6,5 7,6 6,5 5,4 4,3 3,2 2,1");
            Replay(42, true, 5, 5, 4, "2,1 12,11 22,21 32,31 42,41 32,31 22,21 12,11 2,1");
            Replay(42, true, 7, 30, 2, "2,1 32,31 42 13,12 2,1");
            Replay(42, true, 9, 4, 4, "2,1 12,11 22,21 32,31 42,41 32,31 22,21 12,11 2,1");
            Replay(39, false, 9, 4, 5, "1 10 19 28 37 39 30 21 12 3 1");
            Replay(40, false, 9, 4, 4, "1 11 21 31 40 30 20 10 1");
            Replay(41, false, 9, 3, 4, "1 14 27 40 41 28 15 2 1");
            Replay(42, false, 9, 5, 6, "1 9 17 25 33 41 42 34 26 18 10 2 1");
            Replay(42, false, 5, 7, 6, "1 8 15 22 29 36 42 35 28 21 14 7 1");
            Replay(42, false, 7, 15, 3, "1 16 31 42 27 12 1");
            Replay(39, true, 9, 4, 5, "2,1 11,10 20,19 29,28 38,37 39 31,30 22,21 13,12 4,3 2,1");
            Replay(40, true, 9, 4, 4, "2,1 12,11 22,21 32,31 40 31,30 21,20 11,10 2,1");
            Replay(41, true, 9, 3, 3, "2,1 15,14 28,27 41,40 28,27 15,14 2,1");
            Replay(42, true, 9, 5, 5, "2,1 10,9 18,17 26,25 34,33 42,41 34,33 26,25 18,17 10,9 2,1");
            Replay(42, true, 5, 7, 3, "2,1 16,15 30,29 42 29,28 15,14 2,1");
            Replay(42, true, 7, 15, 3, "2,1 17,16 32,31 42 28,27 13,12 2,1");
            Equal(300, frames);
        });

        Run("原版観察08・09の少数画像で分割数をまたぐ割合移動", () =>
        {
            foreach (var (count, divisions, spread, moved) in new[]
            {
                (2, 4, false, false), (3, 4, false, false), (3, 4, true, false), (4, 4, false, true),
                (2, 2, false, true), (3, 3, false, true), (3, 3, true, true), (4, 5, false, false)
            })
            {
                var settings = new AppSettings { RatioDivisions = divisions };
                Equal<int?>(moved ? 1 : null, ImagePageMove.Target("RatioImageForward", 0, count, spread, settings));
                Equal<int?>(moved ? 0 : null, ImagePageMove.Target("RatioImageBackward", 1, count, spread, settings));
            }
        });

        Run("原版観察09の表紙と偶数末尾、見開きの組み直し", () =>
        {
            var settings = new AppSettings();
            Equal<int?>(1, ImagePageMove.Target("RatioImageForward", 0, 9, true, settings, true));
            Equal<int?>(0, ImagePageMove.Target("ShiftImageForward", 0, 9, true, settings, true));
            int page = 0;
            foreach (int expected in new[] { 1, 3, 5, 7 })
            {
                page = DisplayLayoutPlanner.FindNextStartIndex(8, page, true, true, _ => false);
                Equal(expected, page);
            }
            Equal(7, DisplayLayoutPlanner.GetDisplayEndIndex(8, page, true, true, _ => false));
            foreach (int expected in new[] { 5, 3, 1, 0 })
            {
                page = DisplayLayoutPlanner.FindPreviousStartIndex(8, page, true, true, _ => false);
                Equal(expected, page);
            }
            var legacy = System.Text.Json.JsonSerializer.Deserialize<AppSettings>("{}")!;
            Equal(true, legacy.LandscapeAlone);
            legacy.LandscapeAlone = false;
            Equal(false, System.Text.Json.JsonSerializer.Deserialize<AppSettings>(
                System.Text.Json.JsonSerializer.Serialize(legacy))!.LandscapeAlone);
        });

        Run("画像番号移動の互換設定・割り当て・端の停止", () =>
        {
            var settings = System.Text.Json.JsonSerializer.Deserialize<AppSettings>("{}")!;
            Equal(5, settings.PageJumpPages);
            Equal(30, settings.FixedImagePages);
            Equal(4, settings.RatioDivisions);
            Equal<int?>(null, ImagePageMove.Target("RatioImageForward", 0, 2, true, settings));
            Equal<int?>(null, ImagePageMove.Target("NextPage", 0, 2, true, settings));
            Equal<int?>(null, ImagePageMove.Target("FixedImageForward", -1, 0, false, settings));
            foreach (string prefix in new[] { "ShiftImage", "PageJump", "FixedImage", "RatioImage" })
            foreach (string direction in new[] { "Forward", "Backward" })
            {
                string id = prefix + direction;
                Equal(true, CommandCatalog.Find(id) is { IsImplemented: true, CanAssignToKeyboard: true,
                    CanAssignToPointer: true, CanShowInToolbar: true, DefaultKeyGestures: "" });
                int edge = direction == "Forward" ? 9 : 0;
                Equal(false, ToolbarCommandAvailability.IsEnabled(id, edge, 10));
                Equal(true, ToolbarCommandAvailability.IsEnabled(id, 4, 10));
                Equal<int?>(edge, ImagePageMove.Target(id, edge, 10, true, settings));
            }
            settings.PageJumpPages = 0;
            settings.FixedImagePages = 1234;
            settings.RatioDivisions = 7;
            settings.Normalize();
            var restored = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(
                System.Text.Json.JsonSerializer.Serialize(settings))!;
            Equal(1, restored.PageJumpPages);
            Equal(1000, restored.FixedImagePages);
            Equal(7, restored.RatioDivisions);
        });

        Run("固定移動・小中大は既定値・範囲正規化・JSON互換性を維持する", () =>
        {
            var defaults = new AppSettings();
            Equal(1, defaults.FixedMoveSmallPages);
            Equal(5, defaults.FixedMoveMediumPages);
            Equal(10, defaults.FixedMoveLargePages);
            defaults.FixedMoveSmallPages = 0;
            defaults.FixedMoveMediumPages = 5000;
            defaults.FixedMoveLargePages = -10;
            defaults.Normalize();
            Equal(1, defaults.FixedMoveSmallPages);
            Equal(1000, defaults.FixedMoveMediumPages);
            Equal(1, defaults.FixedMoveLargePages);
            AppSettings legacy = System.Text.Json.JsonSerializer.Deserialize<AppSettings>("{}")!;
            legacy.Normalize();
            Equal(1, legacy.FixedMoveSmallPages);
            Equal(5, legacy.FixedMoveMediumPages);
            Equal(10, legacy.FixedMoveLargePages);
            string json = System.Text.Json.JsonSerializer.Serialize(defaults);
            AppSettings restored = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(json)!;
            restored.Normalize();
            Equal(defaults.FixedMoveSmallPages, restored.FixedMoveSmallPages);
            Equal(defaults.FixedMoveMediumPages, restored.FixedMoveMediumPages);
            Equal(defaults.FixedMoveLargePages, restored.FixedMoveLargePages);
        });

        Run("固定移動・小中大はキー・マウス・ツールバー共通コマンドへ登録される", () =>
        {
            string[] ids = { "FixedMoveSmallBackward", "FixedMoveSmallForward", "FixedMoveMediumBackward", "FixedMoveMediumForward", "FixedMoveLargeBackward", "FixedMoveLargeForward" };
            foreach (string id in ids)
            {
                Equal(true, CommandCatalog.IsImplemented(id));
                Equal(true, CommandCatalog.KeyboardCommands.Any(x => x.CommandId == id));
                Equal(true, CommandCatalog.PointerCommands.Any(x => x.CommandId == id));
                Equal(true, CommandCatalog.ToolbarCommands.Any(x => x.CommandId == id));
            }
        });
        Run("ウィンドウ最小化・最大化はキー・マウス・ツールバー共通コマンドへ登録される", () =>
        {
            var defaultKeyBindings = KeyConfigSettings.CreateDefaultBindings();
            foreach (string id in new[] { "MinimizeWindow", "MaximizeWindow" })
            {
                Equal(true, CommandCatalog.IsImplemented(id));
                Equal(true, CommandCatalog.KeyboardCommands.Any(x => x.CommandId == id));
                Equal(true, CommandCatalog.PointerCommands.Any(x => x.CommandId == id));
                Equal(true, CommandCatalog.ToolbarCommands.Any(x => x.CommandId == id));
                Equal(string.Empty, defaultKeyBindings.Single(x => x.CommandId == id).Gestures);
                Equal(true, PointerCommandAvailability.CanDispatch(id, 0));
                Equal(true, ToolbarCommandAvailability.IsEnabled(id, -1, 0));
            }
        });
        Run("ウィンドウ状態コマンドは全画面中の最大化要求で通常状態を変更しない", () =>
        {
            Equal(true, WindowStateCommandPolicy.TryGetTargetState(
                "MinimizeWindow", false, out var normalMinimize));
            Equal(System.Windows.WindowState.Minimized, normalMinimize);
            Equal(true, WindowStateCommandPolicy.TryGetTargetState(
                "MinimizeWindow", true, out var fullScreenMinimize));
            Equal(System.Windows.WindowState.Minimized, fullScreenMinimize);
            Equal(true, WindowStateCommandPolicy.TryGetTargetState(
                "MaximizeWindow", false, out var normalMaximize));
            Equal(System.Windows.WindowState.Maximized, normalMaximize);
            Equal(false, WindowStateCommandPolicy.TryGetTargetState(
                "MaximizeWindow", true, out _));
            Equal(false, WindowStateCommandPolicy.TryGetTargetState(
                "UnknownCommand", false, out _));
        });

        Run("最小化中も直前の通常・最大化状態を保持する", () =>
        {
            var history = new WindowStateHistory();
            Equal(System.Windows.WindowState.Normal, history.LastNonMinimizedState);
            history.Observe(System.Windows.WindowState.Maximized);
            history.Observe(System.Windows.WindowState.Minimized);
            Equal(System.Windows.WindowState.Maximized, history.LastNonMinimizedState);
            Equal(true, history.ShouldPersistAsMaximized(System.Windows.WindowState.Minimized));
            history.Observe(System.Windows.WindowState.Normal);
            Equal(System.Windows.WindowState.Normal, history.LastNonMinimizedState);
            Equal(false, history.ShouldPersistAsMaximized(System.Windows.WindowState.Minimized));
            Equal(false, history.ShouldPersistAsMaximized(System.Windows.WindowState.Normal));
            Equal(true, history.ShouldPersistAsMaximized(System.Windows.WindowState.Maximized));
            history.SetLastNonMinimizedState(System.Windows.WindowState.Minimized);
            Equal(System.Windows.WindowState.Normal, history.LastNonMinimizedState);
            history.SetLastNonMinimizedState(System.Windows.WindowState.Maximized);
            Equal(System.Windows.WindowState.Maximized, history.LastNonMinimizedState);
            Equal(true, history.ShouldPersistAsMaximized(System.Windows.WindowState.Minimized));
        });

        Run("一時保存先エラーは複合例外内でも主原因として案内する", () =>
        {
            var storageError = new DecodeTemporaryStorageException(
                new DirectoryNotFoundException("D:\\private\\missing"));
            var combined = new InvalidOperationException(
                "複数ローダーが失敗", new AggregateException(
                    new NotSupportedException("Susieプラグインなし"), storageError));
            string summary = ImageLoadErrorMessage.GetSummary(combined);
            Equal(true, summary.Contains("一時保存先フォルダー", StringComparison.Ordinal));
            Equal(false, summary.Contains("D:\\private", StringComparison.Ordinal));
            Equal(true, combined.ToString().Contains("DirectoryNotFoundException", StringComparison.Ordinal));
        });
        Run("一時保存先と無関係な画像エラーは元の概要を維持する", () =>
        {
            const string expected = "画像形式が不正です。";
            Equal(expected, ImageLoadErrorMessage.GetSummary(new InvalidDataException(expected)));
        });

        Run("書庫デコード一時保存先の空欄はOS既定を維持する", () =>
        {
            Equal(string.Empty, DecodeTemporaryDirectoryValidator.NormalizeAndValidate(null));
            Equal(string.Empty, DecodeTemporaryDirectoryValidator.NormalizeAndValidate("  "));
        });

        Run("書庫デコード一時保存先は環境変数を展開し作成後に書込テストファイルを残さない", () =>
        {
            const string variableName = "MMN_TEST_DECODE_TEMP_ROOT";
            string? previousValue = Environment.GetEnvironmentVariable(variableName);
            string root = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext.DecodeTempValidation.{Guid.NewGuid():N}");
            try
            {
                Environment.SetEnvironmentVariable(variableName, root);
                string configured = $"%{variableName}%{Path.DirectorySeparatorChar}nested{Path.DirectorySeparatorChar}decode";
                string actual = DecodeTemporaryDirectoryValidator.NormalizeAndValidate(configured);
                string expected = Path.GetFullPath(Path.Combine(root, "nested", "decode"));
                Equal(expected, actual);
                Equal(true, Directory.Exists(expected));
                Equal(0, Directory.GetFiles(expected, "*", SearchOption.TopDirectoryOnly).Length);
            }
            finally
            {
                Environment.SetEnvironmentVariable(variableName, previousValue);
                if (Directory.Exists(root))
                    Directory.Delete(root, recursive: true);
            }
        });

        Run("書庫デコード一時保存先が既存ファイルと競合する場合は拒否し元ファイルを保持する", () =>
        {
            string blocker = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext.DecodeTempFile.{Guid.NewGuid():N}");
            const string original = "keep-existing-file";
            File.WriteAllText(blocker, original);
            try
            {
                bool failed = false;
                try
                {
                    _ = DecodeTemporaryDirectoryValidator.NormalizeAndValidate(blocker);
                }
                catch (IOException)
                {
                    failed = true;
                }

                Equal(true, failed);
                Equal(original, File.ReadAllText(blocker));
            }
            finally
            {
                File.Delete(blocker);
            }
        });

        Run("書庫デコード一時保存先はsettings.jsonへ保存・復元される", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext.DecodeTempSettings.{Guid.NewGuid():N}");
            string settingsPath = Path.Combine(directory, "settings.json");
            string configured = Path.Combine(directory, ".", "decode");
            try
            {
                var settings = new AppSettings { DecodeTemporaryDirectory = configured };
                settings.Normalize();
                string expected = Path.GetFullPath(configured);
                Equal(expected, settings.DecodeTemporaryDirectory);

                AppSettings.SaveToFile(
                    settingsPath,
                    System.Text.Json.JsonSerializer.Serialize(settings));
                AppSettings restored = AppSettings.LoadFromFile(
                    settingsPath,
                    () => new AppSettings(),
                    value => value.Normalize(),
                    out string? warning);
                Equal(null, warning);
                Equal(expected, restored.DecodeTemporaryDirectory);
            }
            finally
            {
                if (Directory.Exists(directory))
                    Directory.Delete(directory, recursive: true);
            }
        });

        Run("ファイルアクセス例外はパスを表示せず確認事項を案内する", () =>
        {
            var error = new UnauthorizedAccessException("アクセス拒否: 'C:\\private\\secret\\folder'");
            string summary = UserFacingErrorMessage.GetSummary(error, "フォルダーの読み込み");
            Equal(true, summary.Contains("アクセス権限", StringComparison.Ordinal));
            Equal(false, summary.Contains("C:\\private", StringComparison.Ordinal));
        });
        Run("ファイル不在は移動・削除の確認を案内する", () =>
        {
            var error = new FileNotFoundException("missing", "D:\\private\\book.zip");
            string summary = UserFacingErrorMessage.GetSummary(error, "書庫の読み込み");
            Equal(true, summary.Contains("見つかりません", StringComparison.Ordinal));
            Equal(false, summary.Contains("D:\\private", StringComparison.Ordinal));
        });
        Run("複数ローダー失敗の概要には内部例外メッセージを連結しない", () =>
        {
            var error = new InvalidOperationException(
                "raw path C:\\private\\secret",
                new AggregateException(new IOException("D:\\private\\file")));
            string summary = UserFacingErrorMessage.GetSummary(error, "画像の読み込み");
            Equal(true, summary.Contains("複数の処理", StringComparison.Ordinal));
            Equal(false, summary.Contains("C:\\private", StringComparison.Ordinal));
            Equal(false, summary.Contains("D:\\private", StringComparison.Ordinal));
        });
        Run("形式固有のエラー概要は維持しパスだけを伏せる", () =>
        {
            string summary = UserFacingErrorMessage.GetSummary(
                new NotSupportedException("拡張子 .webp に対応するプラグインがありません。対象: 'C:\\private\\a.webp'"),
                "画像の読み込み");
            Equal(true, summary.Contains(".webp", StringComparison.Ordinal));
            Equal(false, summary.Contains("C:\\private", StringComparison.Ordinal));
        });

        Run("設定ファイル読み込みは破損時に有効なバックアップを復元する", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext-settings-recovery-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            string path = Path.Combine(directory, "settings.json");
            try
            {
                File.WriteAllText(path, "{ invalid json");
                File.WriteAllText(path + ".bak", "{\"Value\":\"recovered\"}");
                SettingsFileTestData loaded = AppSettings.LoadFromFile(
                    path, () => new SettingsFileTestData(), value => { }, out string? warning);
                Equal("recovered", loaded.Value);
                Equal("{\"Value\":\"recovered\"}", File.ReadAllText(path));
                Equal(true, File.Exists(path + ".corrupt"));
                Equal(true, warning!.Contains("バックアップから復元", StringComparison.Ordinal));
            }
            finally { Directory.Delete(directory, recursive: true); }
        });

        Run("設定ファイル読み込みは本体とバックアップが破損しても両方を保管する", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext-settings-damaged-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            string path = Path.Combine(directory, "settings.json");
            try
            {
                const string primary = "{ broken primary";
                const string backup = "{ broken backup";
                File.WriteAllText(path, primary);
                File.WriteAllText(path + ".bak", backup);
                SettingsFileTestData loaded = AppSettings.LoadFromFile(
                    path, () => new SettingsFileTestData { Value = "default" }, value => { }, out string? warning);
                Equal("default", loaded.Value);
                Equal(primary, File.ReadAllText(path + ".corrupt"));
                Equal(backup, File.ReadAllText(path + ".bak.corrupt"));
                Equal(true, warning!.Contains("既定値を使用", StringComparison.Ordinal));
            }
            finally { Directory.Delete(directory, recursive: true); }
        });

        Run("設定ファイル保存は更新前の内容をbakへ保持する", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext-settings-save-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            string path = Path.Combine(directory, "settings.json");
            try
            {
                File.WriteAllText(path, "{\"Value\":1}");
                AppSettings.SaveToFile(path, "{\"Value\":2}");
                Equal("{\"Value\":1}", File.ReadAllText(path + ".bak"));
                Equal("{\"Value\":2}", File.ReadAllText(path));
                Equal(0, Directory.GetFiles(directory, "*.tmp", SearchOption.TopDirectoryOnly).Length);
            }
            finally { Directory.Delete(directory, recursive: true); }
        });

        Run("設定ファイル保存はバックアップ作成失敗時に既存ファイルを保持する", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext-settings-backup-failure-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            string path = Path.Combine(directory, "settings.json");
            try
            {
                const string original = "{\"Value\":1}";
                File.WriteAllText(path, original);
                Directory.CreateDirectory(path + ".bak");
                bool failed = false;
                try { AppSettings.SaveToFile(path, "{\"Value\":2}"); }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { failed = true; }
                Equal(true, failed);
                Equal(original, File.ReadAllText(path));
            }
            finally { Directory.Delete(directory, recursive: true); }
        });

        Run("キー・ジェスチャー・Susie設定は有効なバックアップから復元して警告を集約する", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext-config-recovery-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            string keyPath = Path.Combine(directory, "keyconfig.json");
            string gesturePath = Path.Combine(directory, "gestures.json");
            string pluginPath = Path.Combine(directory, "plugins.json");
            try
            {
                AppSettings.BeginConfigurationLoad();
                File.WriteAllText(keyPath, "{ broken");
                const string keyBackup = "{\"WheelUpAction\":\"ZoomIn\"}";
                File.WriteAllText(keyPath + ".bak", keyBackup);
                KeyConfigSettings key = KeyConfigSettings.Load(keyPath);
                Equal("ZoomIn", key.WheelUpAction);
                Equal(keyBackup, File.ReadAllText(keyPath));
                Equal(true, File.Exists(keyPath + ".corrupt"));

                File.WriteAllText(gesturePath, "{ broken");
                const string gestureBackup = "{\"MinimumDistance\":55}";
                File.WriteAllText(gesturePath + ".bak", gestureBackup);
                GestureSettings gesture = GestureSettings.Load(gesturePath);
                Equal(55.0, gesture.MinimumDistance);
                Equal(gestureBackup, File.ReadAllText(gesturePath));
                Equal(true, File.Exists(gesturePath + ".corrupt"));

                File.WriteAllText(pluginPath, "{ broken");
                var pluginBackupSettings = new PluginCatalogSettings
                {
                    RegisteredDirectories = new List<string> { @"C:\Plugins" }
                };
                string pluginBackup = System.Text.Json.JsonSerializer.Serialize(pluginBackupSettings);
                File.WriteAllText(pluginPath + ".bak", pluginBackup);
                PluginCatalogSettings plugins = PluginCatalogSettings.Load(pluginPath);
                Equal(@"C:\Plugins", plugins.RegisteredDirectories.Single());
                Equal(pluginBackup, File.ReadAllText(pluginPath));
                Equal(true, File.Exists(pluginPath + ".corrupt"));

                Equal(true, AppSettings.LastLoadWarning!.Contains("keyconfig.json", StringComparison.Ordinal));
                Equal(true, AppSettings.LastLoadWarning.Contains("gestures.json", StringComparison.Ordinal));
                Equal(true, AppSettings.LastLoadWarning.Contains("plugins.json", StringComparison.Ordinal));
            }
            finally { Directory.Delete(directory, recursive: true); }
        });

        Run("3種類の追加設定は本体とバックアップの両方が破損しても退避し既定値で起動する", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext-config-damaged-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            string keyPath = Path.Combine(directory, "keyconfig.json");
            string gesturePath = Path.Combine(directory, "gestures.json");
            string pluginPath = Path.Combine(directory, "plugins.json");
            try
            {
                AppSettings.BeginConfigurationLoad();
                foreach (string path in new[] { keyPath, gesturePath, pluginPath })
                {
                    File.WriteAllText(path, "{ broken primary");
                    File.WriteAllText(path + ".bak", "{ broken backup");
                }

                KeyConfigSettings key = KeyConfigSettings.Load(keyPath);
                GestureSettings gesture = GestureSettings.Load(gesturePath);
                PluginCatalogSettings plugins = PluginCatalogSettings.Load(pluginPath);
                Equal("PreviousPage", key.WheelUpAction);
                Equal(35.0, gesture.MinimumDistance);
                Equal(0, plugins.Plugins.Count);

                foreach (string path in new[] { keyPath, gesturePath, pluginPath })
                {
                    Equal(true, File.Exists(path + ".corrupt"));
                    Equal(true, File.Exists(path + ".bak.corrupt"));
                }
                Equal(true, AppSettings.LastLoadWarning!.Contains("keyconfig.json", StringComparison.Ordinal));
                Equal(true, AppSettings.LastLoadWarning.Contains("gestures.json", StringComparison.Ordinal));
                Equal(true, AppSettings.LastLoadWarning.Contains("plugins.json", StringComparison.Ordinal));

                // 既定値を初回保存する際に破損したバックアップを上書きせず、
                // その次の保存から新しい正常バックアップを作成する。
                key.Save(keyPath);
                gesture.Save(gesturePath);
                plugins.Save(pluginPath);
                foreach (string path in new[] { keyPath, gesturePath, pluginPath })
                {
                    Equal("{ broken backup", File.ReadAllText(path + ".bak"));
                    Equal("{ broken backup", File.ReadAllText(path + ".bak.corrupt"));
                }
                key.Save(keyPath);
                gesture.Save(gesturePath);
                plugins.Save(pluginPath);
                foreach (string path in new[] { keyPath, gesturePath, pluginPath })
                    Equal(true, File.Exists(path + ".bak"));
            }
            finally { Directory.Delete(directory, recursive: true); }
        });

        Run("キー・ジェスチャー・Susie設定の保存も共通のバックアップ保護を使う", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext-config-save-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            string keyPath = Path.Combine(directory, "keyconfig.json");
            string gesturePath = Path.Combine(directory, "gestures.json");
            string pluginPath = Path.Combine(directory, "plugins.json");
            try
            {
                File.WriteAllText(keyPath, "{\"WheelUpAction\":\"PreviousPage\"}");
                File.WriteAllText(gesturePath, "{\"MinimumDistance\":35}");
                File.WriteAllText(pluginPath, "{\"SchemaVersion\":1}");
                new KeyConfigSettings { WheelUpAction = "ZoomIn" }.Save(keyPath);
                new GestureSettings { MinimumDistance = 60 }.Save(gesturePath);
                new PluginCatalogSettings { SchemaVersion = 2 }.Save(pluginPath);
                Equal(true, File.Exists(keyPath + ".bak"));
                Equal(true, File.Exists(gesturePath + ".bak"));
                Equal(true, File.Exists(pluginPath + ".bak"));
                Equal(true, File.ReadAllText(keyPath + ".bak").Contains("PreviousPage", StringComparison.Ordinal));
                Equal(true, File.ReadAllText(gesturePath + ".bak").Contains("35", StringComparison.Ordinal));
                Equal(true, File.ReadAllText(pluginPath + ".bak").Contains("SchemaVersion", StringComparison.Ordinal));
            }
            finally { Directory.Delete(directory, recursive: true); }
        });

        Run("単ページと見開きの切替で非表示画像ソースを解放", () =>
        {
            Exception? failure = null;
            var thread = new Thread(() =>
            {
                try
                {
                    static BitmapSource CreateImage(byte value)
                    {
                        byte[] pixels = new byte[16];
                        Array.Fill(pixels, value);
                        var bitmap = BitmapSource.Create(2, 2, 96, 96, PixelFormats.Bgra32, null, pixels, 8);
                        bitmap.Freeze();
                        return bitmap;
                    }

                    var current = new System.Windows.Controls.Image();
                    var left = new System.Windows.Controls.Image();
                    var right = new System.Windows.Controls.Image();
                    BitmapSource singleImage = CreateImage(1);
                    BitmapSource leftImage = CreateImage(2);
                    BitmapSource rightImage = CreateImage(3);

                    DisplayImageSourcePresenter.ShowSpread(current, left, right, leftImage, rightImage);
                    Equal(true, current.Source is null);
                    Equal(true, ReferenceEquals(leftImage, left.Source));
                    Equal(true, ReferenceEquals(rightImage, right.Source));

                    DisplayImageSourcePresenter.ShowSinglePage(current, left, right, singleImage);
                    Equal(true, ReferenceEquals(singleImage, current.Source));
                    Equal(true, left.Source is null);
                    Equal(true, right.Source is null);

                    DisplayImageSourcePresenter.ShowSpread(current, left, right, leftImage, rightImage);
                    Equal(true, current.Source is null);
                    Equal(true, ReferenceEquals(leftImage, left.Source));
                    Equal(true, ReferenceEquals(rightImage, right.Source));
                }
                catch (Exception ex) { failure = ex; }
            });
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            thread.Join();
            if (failure is not null)
                throw new InvalidOperationException("STAスレッドでの画像ソース解放テストに失敗しました。", failure);
        });
        Run("エラー表示内のマウス入力を閲覧領域の割り当てから除外する", () =>
        {
            Exception? failure = null;
            var thread = new Thread(() =>
            {
                try
                {
                    var errorPanel = new System.Windows.Controls.StackPanel();
                    var errorButton = new System.Windows.Controls.Button();
                    var outsideButton = new System.Windows.Controls.Button();
                    errorPanel.Children.Add(errorButton);
                    Equal(true, ErrorInteractionInputGuard.IsWithinErrorUi(errorButton, errorPanel));
                    Equal(false, ErrorInteractionInputGuard.IsWithinErrorUi(outsideButton, errorPanel));
                    Equal(false, ErrorInteractionInputGuard.IsWithinErrorUi(null, errorPanel));
                }
                catch (Exception ex)
                {
                    failure = ex;
                }
            });
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            thread.Join();
            if (failure is not null)
                throw new InvalidOperationException("STAスレッドでの入力ガードテストに失敗しました。", failure);
        });

        Run("画像未読込でもポインター入力からファイル/フォルダーを開ける", () =>
        {
            Equal(true, PointerCommandAvailability.CanDispatch("OpenFile", 0));
            Equal(true, PointerCommandAvailability.CanDispatch("OpenFolder", 0));
            Equal(true, PointerCommandAvailability.CanDispatch("OpenFile", 12));
            Equal(true, PointerCommandAvailability.CanDispatch("OpenFolder", 12));
        });

        Run("画像未読込時のポインター入力は表示切替・ズーム・ウィンドウ操作を許可しページ操作を抑止する", () =>
        {
            foreach (string command in new[]
            {
                "ZoomIn", "ZoomOut", "FitWindow", "FitWidth", "FitHeight", "OriginalSize", "FitImageToWindow",
                "ToggleMenuBar", "ToggleToolBar", "ToggleFullScreen",
                "ToggleSpreadMode", "ToggleReadingDirection", "ToggleCoverAlone",
                "MinimizeWindow", "MaximizeWindow"
            }) Equal(true, PointerCommandAvailability.CanDispatch(command, 0));
            foreach (string command in new[]
            {
                "PreviousPage", "NextPage", "FirstPage", "LastPage", "GoToPage", "ShowThumbnails"
            }) Equal(false, PointerCommandAvailability.CanDispatch(command, 0));
            Equal(true, PointerCommandAvailability.CanDispatch("NextPage", 1));
            Equal(true, PointerCommandAvailability.CanDispatch("ShowThumbnails", 1));
        });

        Run("ポインター入力は未割当て・未知コマンド・不正なページ数を実行しない", () =>
        {
            Equal(false, PointerCommandAvailability.CanDispatch(null, 0));
            Equal(false, PointerCommandAvailability.CanDispatch("None", 0));
            Equal(false, PointerCommandAvailability.CanDispatch("UnknownCommand", 5));
            Equal(false, PointerCommandAvailability.CanDispatch("OpenFile", -1));
        });

        Run("ジェスチャー移動距離は新しい区間だけを累積しリセットできる", () =>
        {
            var tracker = new GesturePathLengthTracker();
            Equal(0d, tracker.Add(new Point(0, 0)));
            Equal(5d, tracker.Add(new Point(3, 4)));
            Equal(5d, tracker.Add(new Point(3, 4)));
            Equal(10d, tracker.Add(new Point(6, 8)));
            tracker.Reset();
            Equal(0d, tracker.Length);
            Equal(0d, tracker.Add(new Point(10, 10)));
            Equal(10d, tracker.Add(new Point(10, 20)));
        });

        Run("ジェスチャー方向プレビューは4点ごとに更新し最終認識を間引かない", () =>
        {
            Equal(true, GesturePreviewThrottle.ShouldRefresh(0, 1));
            Equal(false, GesturePreviewThrottle.ShouldRefresh(1, 4));
            Equal(true, GesturePreviewThrottle.ShouldRefresh(1, 5));
            Equal(false, GesturePreviewThrottle.ShouldRefresh(5, 8));
            Equal(true, GesturePreviewThrottle.ShouldRefresh(5, 9));
            Equal(false, GesturePreviewThrottle.ShouldRefresh(9, 0));
        });

        Run("ジェスチャー認識は短いL字の折れ曲がりを斜め1本へ潰さない", () =>
        {
            var settings = new GestureSettings
            {
                MinimumDistance = 35,
                Strictness = 0,
                AllowDiagonal = true
            };
            Point[] points = { new(0, 0), new(20, 0), new(20, 20) };
            Equal("R>D", GesturePathRecognizer.Recognize(points, settings));
        });

        Run("長いジェスチャー軌跡を再帰スタックに依存せず認識する", () =>
        {
            const int pointCount = 20000;
            var points = new Point[pointCount];
            for (int i = 0; i < pointCount; i++)
                points[i] = new Point(i, i * 0.1 + Math.Sin(i * 0.1) * 0.5);

            var settings = new GestureSettings
            {
                MinimumDistance = 35,
                Strictness = 65,
                AllowDiagonal = true
            };
            Equal("R", GesturePathRecognizer.Recognize(points, settings));
        });

        Run("ジェスチャー認識は8方向設定で斜め方向を認識する", () =>
        {
            var settings = new GestureSettings { AllowDiagonal = true };
            Point[] points = { new(0, 0), new(50, 50) };
            Equal("DR", GesturePathRecognizer.Recognize(points, settings));
        });

        Run("ジェスチャー認識は8方向すべてを正しい方角へ分類する", () =>
        {
            var settings = new GestureSettings { AllowDiagonal = true };
            (Point End, string Expected)[] cases =
            {
                (new Point(50, 0), "R"),
                (new Point(50, 50), "DR"),
                (new Point(0, 50), "D"),
                (new Point(-50, 50), "DL"),
                (new Point(-50, 0), "L"),
                (new Point(-50, -50), "UL"),
                (new Point(0, -50), "U"),
                (new Point(50, -50), "UR")
            };

            foreach ((Point end, string expected) in cases)
                Equal(expected, GesturePathRecognizer.Recognize(
                    new[] { new Point(0, 0), end }, settings));
        });

        Run("ジェスチャー認識は4方向設定で上下左右を正しく分類する", () =>
        {
            var settings = new GestureSettings { AllowDiagonal = false };
            (Point End, string Expected)[] cases =
            {
                (new Point(50, 0), "R"),
                (new Point(0, 50), "D"),
                (new Point(-50, 0), "L"),
                (new Point(0, -50), "U")
            };

            foreach ((Point end, string expected) in cases)
                Equal(expected, GesturePathRecognizer.Recognize(
                    new[] { new Point(0, 0), end }, settings));
        });

        Run("ジェスチャー認識は最小区間距離未満を除外し境界値を受け入れる", () =>
        {
            var settings = new GestureSettings { MinimumDistance = 35, AllowDiagonal = true };
            Equal(string.Empty, GesturePathRecognizer.Recognize(
                new[] { new Point(0, 0), new Point(8.74, 0) }, settings));
            Equal("R", GesturePathRecognizer.Recognize(
                new[] { new Point(0, 0), new Point(8.75, 0) }, settings));
        });

        Run("ジェスチャー認識は重複点と完全停止軌跡を安全に扱う", () =>
        {
            var settings = new GestureSettings { AllowDiagonal = true };
            Point[] repeated =
            {
                new(0, 0), new(0, 0), new(50, 0), new(50, 0)
            };
            Point[] stationary = { new(10, 10), new(10, 10), new(10, 10) };

            Equal("R", GesturePathRecognizer.Recognize(repeated, settings));
            Equal(string.Empty, GesturePathRecognizer.Recognize(stationary, settings));
            Equal(string.Empty, GesturePathRecognizer.Recognize(
                Array.Empty<Point>(), settings));
            Equal(string.Empty, GesturePathRecognizer.Recognize(
                new[] { new Point(0, 0) }, settings));
        });

        Run("ジェスチャー認識は4方向設定で斜め移動を縦横へ分類する", () =>
        {
            var settings = new GestureSettings { AllowDiagonal = false };
            Point[] points = { new(0, 0), new(30, 60) };
            Equal("D", GesturePathRecognizer.Recognize(points, settings));
        });

        Run("ジェスチャー判定厳しさは折れ曲がりの保持に反映する", () =>
        {
            Point[] points = { new(0, 0), new(10, 5), new(40, 0) };
            var tolerant = new GestureSettings
            {
                MinimumDistance = 35,
                Strictness = 0,
                AllowDiagonal = true
            };
            var strict = new GestureSettings
            {
                MinimumDistance = 35,
                Strictness = 100,
                AllowDiagonal = true
            };
            Equal("R", GesturePathRecognizer.Recognize(points, tolerant));
            Equal("DR>R", GesturePathRecognizer.Recognize(points, strict));
        });

        Run("ジェスチャー認識は短い直線の揺れを単純化する", () =>
        {
            var settings = new GestureSettings
            {
                MinimumDistance = 35,
                Strictness = 65,
                AllowDiagonal = true
            };
            Point[] points = { new(0, 0), new(20, 2), new(40, -2), new(60, 0) };
            Equal("R", GesturePathRecognizer.Recognize(points, settings));
        });

        Run("ジェスチャー登録と実行で共通の認識設定は境界付近の方向列を保持する", () =>
        {
            var settings = new GestureSettings
            {
                MinimumDistance = 35,
                Strictness = 65,
                AllowDiagonal = true
            };
            // 旧登録処理の固定epsilonでは単一のDRへ単純化されるが、
            // 実行時と同じ設定ではR>DRの折れ曲がりを保持する。
            Point[] points = { new(0, 0), new(20, 3), new(40, 17) };
            Equal("R>DR", GesturePathRecognizer.Recognize(points, settings));
        });

        Run("斜め認識OFFでも既存の斜めジェスチャー割り当てを保持する", () =>
        {
            var settings = new GestureSettings
            {
                Enabled = true,
                AllowDiagonal = false,
                Bindings = new List<GestureBindingSetting>
                {
                    new() { CommandId = "NextPage", Gesture = "UR>L" }
                }
            };
            settings.Normalize();
            Equal(false, settings.AllowDiagonal);
            Equal("UR>L", settings.Bindings.Single(x => x.CommandId == "NextPage").Gesture);
        });

        await RunAsync("大量フォルダーの自然順ソート中もキャンセルを定期確認する", async () =>
        {
            string folder = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext-sort-{Guid.NewGuid():N}");
            Directory.CreateDirectory(folder);
            try
            {
                const int fileCount = 2048;
                for (int i = 0; i < fileCount; i++)
                {
                    string path = Path.Combine(folder, $"page-{fileCount - i:D5}.jpg");
                    await File.WriteAllBytesAsync(path, Array.Empty<byte>());
                }

                using var cancellation = new CancellationTokenSource();
                int comparisons = 0;
                var comparer = Comparer<string>.Create((left, right) =>
                {
                    if (Interlocked.Increment(ref comparisons) == 1)
                        cancellation.Cancel();
                    return StringComparer.Ordinal.Compare(left, right);
                });

                bool wasCancelled = false;
                try
                {
                    await FolderImageEnumerator.EnumerateAsync(
                        folder, _ => true, comparer, cancellation.Token)
                        .WaitAsync(TimeSpan.FromSeconds(10));
                }
                catch (OperationCanceledException)
                {
                    wasCancelled = true;
                }

                Equal(true, wasCancelled);
                Equal(true, comparisons > 0);
            }
            finally
            {
                Directory.Delete(folder, recursive: true);
            }
        });

        await RunAsync("ページ移動調停は同方向の連続入力を合算して一つずつ処理する", async () =>
        {
            var coordinator = new PageNavigationCoordinator();
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var directions = new List<int>();
            int calls = 0;
            async Task<PageNavigationStepResult> Step(int direction, CancellationToken token)
            {
                directions.Add(direction);
                if (Interlocked.Increment(ref calls) == 1)
                {
                    started.TrySetResult();
                    await release.Task.WaitAsync(token);
                }
                return PageNavigationStepResult.Moved;
            }
            Task first = coordinator.EnqueueAsync(2, Step, ex => throw ex, () => true);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Task second = coordinator.EnqueueAsync(1, Step, ex => throw ex, () => true);
            Equal(3, coordinator.PendingDelta);
            release.TrySetResult();
            await Task.WhenAll(first, second).WaitAsync(TimeSpan.FromSeconds(5));
            Equal(3, calls);
            Equal("1,1,1", string.Join(",", directions));
            Equal(0, coordinator.PendingDelta);
        });

        await RunAsync("ページ移動調停は方向反転時に古い待機をキャンセルして反対方向へ進む", async () =>
        {
            var coordinator = new PageNavigationCoordinator();
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var cancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var directions = new List<int>();
            int calls = 0;
            async Task<PageNavigationStepResult> Step(int direction, CancellationToken token)
            {
                directions.Add(direction);
                if (Interlocked.Increment(ref calls) == 1)
                {
                    started.TrySetResult();
                    try { await Task.Delay(Timeout.Infinite, token); }
                    catch (OperationCanceledException) { cancelled.TrySetResult(); throw; }
                }
                return PageNavigationStepResult.Moved;
            }
            Task first = coordinator.EnqueueAsync(2, Step, ex => throw ex, () => true);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Task second = coordinator.EnqueueAsync(-3, Step, ex => throw ex, () => true);
            await Task.WhenAll(first, second).WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, cancelled.Task.IsCompleted);
            Equal("1,-1", string.Join(",", directions));
            Equal(0, coordinator.PendingDelta);
        });

        await RunAsync("ソース切替によるページ移動キャンセル後は新しい要求だけを処理する", async () =>
        {
            var coordinator = new PageNavigationCoordinator();
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var observedSources = new List<string>();
            string source = "A";
            int calls = 0;
            async Task<PageNavigationStepResult> Step(int direction, CancellationToken token)
            {
                if (Interlocked.Increment(ref calls) == 1)
                {
                    started.TrySetResult();
                    await Task.Delay(Timeout.Infinite, token);
                }
                observedSources.Add(source);
                return PageNavigationStepResult.Moved;
            }
            Task oldRequest = coordinator.EnqueueAsync(1, Step, ex => throw ex, () => true);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            source = "B";
            coordinator.Cancel();
            Task newRequest = coordinator.EnqueueAsync(1, Step, ex => throw ex, () => true);
            await Task.WhenAll(oldRequest, newRequest).WaitAsync(TimeSpan.FromSeconds(5));
            Equal(1, observedSources.Count);
            Equal("B", observedSources[0]);
            Equal(0, coordinator.PendingDelta);
        });

        await RunAsync("ページ移動調停は処理例外を通知して保留要求を破棄する", async () =>
        {
            var coordinator = new PageNavigationCoordinator();
            Exception? reported = null;
            Task run = coordinator.EnqueueAsync(
                4,
                (_, _) => throw new InvalidOperationException("navigation failed"),
                ex => reported = ex,
                () => true);
            await run.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, reported is InvalidOperationException);
            Equal(0, coordinator.PendingDelta);
        });

        await RunAsync("ページ移動調停は要求トークン外のTaskCanceledExceptionをエラー通知する", async () =>
        {
            var coordinator = new PageNavigationCoordinator();
            Exception? reported = null;
            Task run = coordinator.EnqueueAsync(
                1,
                (_, _) => throw new TaskCanceledException("unexpected cancellation"),
                ex => reported = ex,
                () => true);
            await run.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, reported is TaskCanceledException);
            Equal(0, coordinator.PendingDelta);
        });

        await RunAsync("ページ移動調停は古い結果の再試行で保留枚数を消費しない", async () =>
        {
            var coordinator = new PageNavigationCoordinator();
            var directions = new List<int>();
            int calls = 0;
            Task<PageNavigationStepResult> Step(int direction, CancellationToken token)
            {
                directions.Add(direction);
                return Task.FromResult(
                    Interlocked.Increment(ref calls) == 1
                        ? PageNavigationStepResult.Retry
                        : PageNavigationStepResult.Moved);
            }

            await coordinator.EnqueueAsync(2, Step, ex => throw ex, () => true)
                .WaitAsync(TimeSpan.FromSeconds(5));
            Equal(3, calls);
            Equal("1,1,1", string.Join(",", directions));
            Equal(0, coordinator.PendingDelta);
        });

        await RunAsync("ページ移動調停は表示境界で残りの要求を停止する", async () =>
        {
            var coordinator = new PageNavigationCoordinator();
            int calls = 0;
            await coordinator.EnqueueAsync(
                5,
                (_, _) =>
                {
                    calls++;
                    return Task.FromResult(PageNavigationStepResult.Stop);
                },
                ex => throw ex,
                () => true).WaitAsync(TimeSpan.FromSeconds(5));

            Equal(1, calls);
            Equal(0, coordinator.PendingDelta);
        });

        await RunAsync("横長画像の並列判定はページシーク時のキャンセルを通常終了として扱う", async () =>
        {
            var cache = new ImageLandscapeCache();
            var bothStarted = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            int opened = 0;
            Func<CancellationToken, Stream> blocking = _ =>
            {
                if (Interlocked.Increment(ref opened) == 2)
                    bothStarted.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new MemoryStream(Array.Empty<byte>());
            };

            using var seekCancellation = new CancellationTokenSource();
            Task ensureLandscape = Parallel.ForEachAsync(
                new[] { "seek-image-1", "seek-image-2", "seek-image-3" },
                new ParallelOptions
                {
                    CancellationToken = seekCancellation.Token,
                    MaxDegreeOfParallelism = 2
                },
                async (key, token) =>
                {
                    await cache.GetAsync(key, blocking, token).ConfigureAwait(false);
                });

            bool cancelledAsExpected = false;
            try
            {
                await bothStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
                seekCancellation.Cancel();

                try
                {
                    await ensureLandscape.WaitAsync(TimeSpan.FromSeconds(5));
                }
                catch (OperationCanceledException) when (seekCancellation.IsCancellationRequested)
                {
                    cancelledAsExpected = true;
                }

                Equal(true, cancelledAsExpected);
            }
            finally
            {
                seekCancellation.Cancel();
                release.TrySetResult();
                try
                {
                    await ensureLandscape.WaitAsync(TimeSpan.FromSeconds(5));
                }
                catch (OperationCanceledException)
                {
                    // 期待したキャンセル後の後始末。読み取り本体は解放してから排出する。
                }
                await cache.ClearAndWaitForPendingReadsAsync().WaitAsync(TimeSpan.FromSeconds(5));
            }

            Equal(0, cache.PendingReadCount);
        });

        await RunAsync("横長画像ヘッダー判定は共有され、待機キャンセルとソース切替を分離する", async () =>
        {
            var cache = new ImageLandscapeCache();
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            int openCount = 0;
            Func<Stream> open = () =>
            {
                Interlocked.Increment(ref openCount);
                started.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new MemoryStream(Array.Empty<byte>());
            };

            using var cancellation = new CancellationTokenSource();
            Task<bool> cancelledWaiter = cache.GetAsync("shared-image", open, cancellation.Token);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Task<bool> activeWaiter = cache.GetAsync("shared-image", open);
            cancellation.Cancel();

            bool wasCancelled = false;
            try { await cancelledWaiter; }
            catch (OperationCanceledException) { wasCancelled = true; }
            Equal(true, wasCancelled);

            release.SetResult();
            Equal(false, await activeWaiter.WaitAsync(TimeSpan.FromSeconds(5)));
            Equal(1, openCount);
            Equal(true, cache.TryGet("shared-image", out bool cached));
            Equal(false, cached);

            cache.Clear();
            await cache.GetAsync("shared-image", () =>
            {
                Interlocked.Increment(ref openCount);
                return new MemoryStream(Array.Empty<byte>());
            });
            Equal(2, openCount);
        });

        await RunAsync("横長画像判定元が独立して投げたキャンセル例外を通常ページ扱いにしない", async () =>
        {
            var cache = new ImageLandscapeCache();
            bool propagated = false;
            try
            {
                await cache.GetAsync("unexpected-cancellation", _ =>
                    throw new OperationCanceledException("読み取り元内部の予期しないキャンセル")).WaitAsync(TimeSpan.FromSeconds(5));
            }
            catch (OperationCanceledException)
            {
                propagated = true;
            }

            Equal(true, propagated);
            Equal(false, cache.TryGet("unexpected-cancellation", out _));
            await cache.ClearAndWaitForPendingReadsAsync().WaitAsync(TimeSpan.FromSeconds(5));
        });

        await RunAsync("書庫切替時は横長画像読み取りの待機者後始末まで完了を待つ", async () =>
        {
            var cache = new ImageLandscapeCache();
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            Task<bool> waiter = cache.GetAsync("retiring-image", _ =>
            {
                started.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new MemoryStream(Array.Empty<byte>());
            });

            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Task retirement = cache.ClearAndWaitForPendingReadsAsync();
            bool wasCancelled = false;
            try { await waiter.WaitAsync(TimeSpan.FromSeconds(5)); }
            catch (OperationCanceledException) { wasCancelled = true; }
            Equal(true, wasCancelled);
            Equal(1, cache.PendingReadCount);
            Equal(false, retirement.IsCompleted);

            release.SetResult();
            await retirement.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(0, cache.PendingReadCount);
        });

        await RunAsync("最後の待機者がキャンセルした横長画像判定は未開始の読み取り枠待ちも中止する", async () =>
        {
            var cache = new ImageLandscapeCache();
            var bothStarted = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            int opened = 0;
            Func<CancellationToken, Stream> blocking = _ =>
            {
                if (Interlocked.Increment(ref opened) == 2)
                    bothStarted.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new MemoryStream(Array.Empty<byte>());
            };

            Task<bool> first = cache.GetAsync("occupied-1", blocking);
            Task<bool> second = cache.GetAsync("occupied-2", blocking);
            await bothStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

            using var cancellation = new CancellationTokenSource();
            Task<bool> queued = cache.GetAsync(
                "cancelled-before-open",
                _ =>
                {
                    Interlocked.Increment(ref opened);
                    return new MemoryStream(Array.Empty<byte>());
                },
                cancellation.Token);
            cancellation.Cancel();

            bool wasCancelled = false;
            try { await queued; }
            catch (OperationCanceledException) { wasCancelled = true; }
            Equal(true, wasCancelled);

            release.SetResult();
            await Task.WhenAll(first, second).WaitAsync(TimeSpan.FromSeconds(5));
            await cache.ClearAndWaitForPendingReadsAsync().WaitAsync(TimeSpan.FromSeconds(5));
            Equal(2, opened);
        });

        await RunAsync("最後の待機者が離れた画像への新しい要求はキャンセル済みタスクを再利用しない", async () =>
        {
            var cache = new ImageLandscapeCache();
            var started = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            int opened = 0;

            using var cancellation = new CancellationTokenSource();
            Task<bool> oldWaiter = cache.GetAsync("same-image", _ =>
            {
                Interlocked.Increment(ref opened);
                started.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new MemoryStream(Array.Empty<byte>());
            }, cancellation.Token);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            cancellation.Cancel();

            bool wasCancelled = false;
            try { await oldWaiter; }
            catch (OperationCanceledException) { wasCancelled = true; }
            Equal(true, wasCancelled);

            Task<bool> newWaiter = cache.GetAsync(
                "same-image",
                _ =>
                {
                    Interlocked.Increment(ref opened);
                    return new MemoryStream(Array.Empty<byte>());
                });

            release.SetResult();
            Equal(false, await newWaiter.WaitAsync(TimeSpan.FromSeconds(5)));
            await cache.ClearAndWaitForPendingReadsAsync().WaitAsync(TimeSpan.FromSeconds(5));
            Equal(2, opened);
        });

        await RunAsync("待機者ゼロになった実行中ヘッダー読み取りも書庫破棄まで追跡する", async () =>
        {
            var cache = new ImageLandscapeCache();
            var started = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var streamDisposed = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);

            using var cancellation = new CancellationTokenSource();
            Task<bool> waiter = cache.GetAsync("archive://abandoned/0", _ =>
            {
                started.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new TrackingStream(
                    new MemoryStream(Array.Empty<byte>()),
                    () => streamDisposed.TrySetResult());
            }, cancellation.Token);

            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(1, cache.PendingReadCount);
            cancellation.Cancel();
            bool wasCancelled = false;
            try { await waiter; }
            catch (OperationCanceledException) { wasCancelled = true; }
            Equal(true, wasCancelled);

            Task drain = cache.ClearAndWaitForPendingReadsAsync();
            await Task.Yield();
            Equal(false, drain.IsCompleted);

            release.SetResult();
            await drain.WaitAsync(TimeSpan.FromSeconds(5));
            await streamDisposed.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, drain.IsCompleted);
        });

        await RunAsync("共有中の横長画像判定は一方の待機者キャンセルで継続", async () =>
        {
            var cache = new ImageLandscapeCache();
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            int openCount = 0;
            Func<CancellationToken, Stream> open = _ =>
            {
                Interlocked.Increment(ref openCount);
                started.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new MemoryStream(Array.Empty<byte>());
            };

            using var cancellation = new CancellationTokenSource();
            Task<bool> cancelledWaiter = cache.GetAsync("shared-image", open, cancellation.Token);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Task<bool> remainingWaiter = cache.GetAsync(
                "shared-image",
                _ =>
                {
                    Interlocked.Increment(ref openCount);
                    return new MemoryStream(Array.Empty<byte>());
                });

            cancellation.Cancel();
            bool wasCancelled = false;
            try { await cancelledWaiter; }
            catch (OperationCanceledException) { wasCancelled = true; }
            Equal(true, wasCancelled);

            release.SetResult();
            Equal(false, await remainingWaiter.WaitAsync(TimeSpan.FromSeconds(5)));
            await cache.ClearAndWaitForPendingReadsAsync().WaitAsync(TimeSpan.FromSeconds(5));
            Equal(1, openCount);
        });

        await RunAsync("ソース切替時に古い横長画像判定の待機列をキャンセルする", async () =>
        {
            var cache = new ImageLandscapeCache();
            var bothStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            int openCount = 0;

            Func<CancellationToken, Stream> oldSource = _ =>
            {
                if (Interlocked.Increment(ref openCount) == 2)
                    bothStarted.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new MemoryStream(Array.Empty<byte>());
            };

            Task<bool> first = cache.GetAsync("old-image-1", oldSource);
            Task<bool> second = cache.GetAsync("old-image-2", oldSource);
            await bothStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Task<bool> queued = cache.GetAsync("old-image-3", oldSource);

            cache.Clear();

            async Task ExpectCancellation(Task<bool> task)
            {
                try
                {
                    await task;
                    throw new InvalidOperationException("旧ソースの判定待機がキャンセルされませんでした。");
                }
                catch (OperationCanceledException) { }
            }

            await Task.WhenAll(
                ExpectCancellation(first),
                ExpectCancellation(second),
                ExpectCancellation(queued));
            Equal(2, openCount);

            release.SetResult();
            await cache.GetAsync("new-image", _ => new MemoryStream(Array.Empty<byte>()))
                .WaitAsync(TimeSpan.FromSeconds(5));
            Equal(false, cache.TryGet("old-image-1", out _));
            Equal(false, cache.TryGet("old-image-2", out _));
            Equal(false, cache.TryGet("old-image-3", out _));
            Equal(true, cache.TryGet("new-image", out _));
        });

        await RunAsync("書庫破棄前に実行中の横長画像ヘッダー読み取り完了を待つ", async () =>
        {
            var cache = new ImageLandscapeCache();
            var started = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var streamDisposed = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);

            Task<bool> read = cache.GetAsync("archive://old/0", _ =>
            {
                started.TrySetResult();
                release.Task.GetAwaiter().GetResult();
                return new TrackingStream(
                    new MemoryStream(Array.Empty<byte>()),
                    () => streamDisposed.TrySetResult());
            });

            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Task drain = cache.ClearAndWaitForPendingReadsAsync();
            await Task.Yield();
            Equal(false, drain.IsCompleted);

            bool waiterCancelled = false;
            try { await read; }
            catch (OperationCanceledException) { waiterCancelled = true; }
            Equal(true, waiterCancelled);

            release.SetResult();
            await drain.WaitAsync(TimeSpan.FromSeconds(5));
            await streamDisposed.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, drain.IsCompleted);
            Equal(false, cache.TryGet("archive://old/0", out _));
        });

        await RunAsync("横長画像ヘッダーの同時読み取り数を全体で制限する", async () =>
        {
            var cache = new ImageLandscapeCache();
            int active = 0;
            int maximum = 0;
            Task<bool>[] reads = Enumerable.Range(0, 8)
                .Select(index => cache.GetAsync($"image-{index}", () =>
                {
                    int current = Interlocked.Increment(ref active);
                    int observed;
                    do
                    {
                        observed = Volatile.Read(ref maximum);
                        if (current <= observed) break;
                    }
                    while (Interlocked.CompareExchange(ref maximum, current, observed) != observed);

                    Thread.Sleep(25);
                    Interlocked.Decrement(ref active);
                    return new MemoryStream(Array.Empty<byte>());
                }))
                .ToArray();

            await Task.WhenAll(reads).WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, maximum <= 2);
        });

        await RunAsync("終了時の書庫オープン待機は進行中の要求完了まで戻らない", async () =>
        {
            var tracker = new ArchiveOpenTaskTracker();
            var first = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var second = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            tracker.Track(first.Task);

            Task wait = tracker.WaitForPendingAsync();
            await Task.Yield();
            Equal(false, wait.IsCompleted);

            tracker.Track(second.Task);
            first.SetResult();
            await Task.Yield();
            Equal(false, wait.IsCompleted);

            second.SetResult();
            await wait.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, wait.IsCompleted);
        });

        await RunAsync("終了時の書庫破棄はキャッシュ読み込み完了後に実行する", async () =>
        {
            var pendingLoads = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            bool archiveDisposed = false;
            Task disposal = ArchiveDisposalCoordinator.DisposeAfterPendingLoadsAsync(
                () => pendingLoads.Task,
                () => archiveDisposed = true);

            await Task.Yield();
            Equal(false, archiveDisposed);
            pendingLoads.SetResult();
            await disposal.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, archiveDisposed);
        });

        await RunAsync("キャッシュ待機が失敗しても書庫破棄を実行する", async () =>
        {
            bool archiveDisposed = false;
            bool waitFailed = false;
            try
            {
                await ArchiveDisposalCoordinator.DisposeAfterPendingLoadsAsync(
                    () => Task.FromException(new IOException("テスト用待機失敗")),
                    () => archiveDisposed = true);
            }
            catch (IOException) { waitFailed = true; }
            Equal(true, waitFailed);
            Equal(true, archiveDisposed);
        });

        await RunAsync("見開きの先頭画像が失敗しても後続画像を取得する", async () =>
        {
            SpreadImageLoadResult<string> result = await SpreadImageLoadCoordinator.LoadAsync(
                (path, _) => path == "broken"
                    ? Task.FromException<string>(new InvalidDataException("先頭画像が破損"))
                    : Task.FromResult(path),
                "broken", "healthy");
            Equal<string?>(null, result.FirstImage);
            Equal("先頭画像が破損", result.FirstError?.Message);
            Equal("healthy", result.SecondImage);
            Equal<Exception?>(null, result.SecondError);
        });

        await RunAsync("見開きの後続画像が失敗しても先頭画像を保持する", async () =>
        {
            SpreadImageLoadResult<string> result = await SpreadImageLoadCoordinator.LoadAsync(
                (path, _) => path == "broken"
                    ? Task.FromException<string>(new InvalidDataException("後続画像が破損"))
                    : Task.FromResult(path),
                "healthy", "broken");
            Equal("healthy", result.FirstImage);
            Equal<Exception?>(null, result.FirstError);
            Equal<string?>(null, result.SecondImage);
            Equal("後続画像が破損", result.SecondError?.Message);
        });

        await RunAsync("見開きの両画像が失敗した場合は両方のエラーを保持する", async () =>
        {
            SpreadImageLoadResult<string> result = await SpreadImageLoadCoordinator.LoadAsync(
                (path, _) => Task.FromException<string>(new InvalidDataException(path)),
                "broken-left", "broken-right");
            Equal<string?>(null, result.FirstImage);
            Equal("broken-left", result.FirstError?.Message);
            Equal<string?>(null, result.SecondImage);
            Equal("broken-right", result.SecondError?.Message);
        });

        await RunAsync("見開き2枚の読み込みを並行して開始する", async () =>
        {
            var bothStarted = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            int started = 0;

            Task<SpreadImageLoadResult<string>> loading = SpreadImageLoadCoordinator.LoadAsync(
                async (path, _) =>
                {
                    if (Interlocked.Increment(ref started) == 2)
                        bothStarted.TrySetResult();
                    await release.Task.ConfigureAwait(false);
                    return path;
                },
                "left", "right");

            await bothStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));
            release.TrySetResult();
            SpreadImageLoadResult<string> result = await loading;

            Equal(2, started);
            Equal("left", result.FirstImage);
            Equal("right", result.SecondImage);
            Equal<Exception?>(null, result.FirstError);
            Equal<Exception?>(null, result.SecondError);
        });

        await RunAsync("見開きの単独末尾ページは2枚目を読み込まない", async () =>
        {
            int calls = 0;
            SpreadImageLoadResult<string> result = await SpreadImageLoadCoordinator.LoadAsync(
                (path, _) =>
                {
                    calls++;
                    return Task.FromResult(path);
                },
                "last-page", null);
            Equal(1, calls);
            Equal("last-page", result.FirstImage);
            Equal<Exception?>(null, result.FirstError);
            Equal<string?>(null, result.SecondImage);
            Equal<Exception?>(null, result.SecondError);
        });

        await RunAsync("見開き読み込みはキャンセルを呼び出し元へ伝播する", async () =>
        {
            using var cancellation = new CancellationTokenSource();
            cancellation.Cancel();
            bool canceled = false;
            try
            {
                await SpreadImageLoadCoordinator.LoadAsync(
                    (path, token) => Task.FromResult(path),
                    "first", "second", cancellation.Token);
            }
            catch (OperationCanceledException) { canceled = true; }
            Equal(true, canceled);
        });

        await RunAsync("見開き左右の読み込み中にキャンセルされたら両方を中断する", async () =>
        {
            using var cancellation = new CancellationTokenSource();
            var bothStarted = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            int calls = 0;
            bool canceled = false;

            Task<SpreadImageLoadResult<string>> loading = SpreadImageLoadCoordinator.LoadAsync(
                async (path, token) =>
                {
                    if (Interlocked.Increment(ref calls) == 2)
                        bothStarted.TrySetResult();
                    await Task.Delay(Timeout.Infinite, token);
                    return path;
                },
                "first", "second", cancellation.Token);

            await bothStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));
            cancellation.Cancel();

            try
            {
                await loading;
            }
            catch (OperationCanceledException) { canceled = true; }

            Equal(true, canceled);
            Equal(2, calls);
        });

        Run("エラー詳細の展開状態は既定OFFで設定JSONへ保存される", () =>
        {
            var defaults = new AppSettings();
            Equal(false, defaults.ErrorDetailsExpanded);
            string json = System.Text.Json.JsonSerializer.Serialize(
                new AppSettings { ErrorDetailsExpanded = true });
            AppSettings restored = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(json)!;
            Equal(true, restored.ErrorDetailsExpanded);
        });

        Run("設定ファイルの原子的保存は書き込み失敗時に既存ファイルを保持する", () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext-atomic-{Guid.NewGuid():N}");
            Directory.CreateDirectory(directory);
            string path = Path.Combine(directory, "settings.json");
            try
            {
                AtomicFile.WriteAllText(path, "{\"version\":1}");
                Equal("{\"version\":1}", File.ReadAllText(path));

                bool writeFailed = false;
                try
                {
                    AtomicFile.WriteAllText(path, writer =>
                    {
                        writer.Write("{\"version\":2");
                        throw new IOException("テスト用の書き込み失敗");
                    });
                }
                catch (IOException) { writeFailed = true; }

                Equal(true, writeFailed);
                Equal("{\"version\":1}", File.ReadAllText(path));
                Equal(0, Directory.GetFiles(directory, "*.tmp", SearchOption.TopDirectoryOnly).Length);

                AtomicFile.WriteAllText(path, "{\"version\":3}");
                Equal("{\"version\":3}", File.ReadAllText(path));
                Equal(0, Directory.GetFiles(directory, "*.tmp", SearchOption.TopDirectoryOnly).Length);
            }
            finally
            {
                Directory.Delete(directory, recursive: true);
            }
        });

        Run("画像読み込みスキップ拡張子はドット・大小文字・重複を正規化する", () =>
        {
            bool valid = ImageExtensionPolicy.TryNormalizeSkippedExtensions(
                new[] { " exe ", ".MSI", "txt", "exe", "", "bad/path", ".tar.gz" },
                out List<string> normalized,
                out List<string> invalid);

            Equal(false, valid);
            Equal(true, normalized.SequenceEqual(new[] { ".exe", ".msi", ".txt" }));
            Equal(2, invalid.Count);
        });

        Run("読み込みスキップ拡張子はSusie対応判定より優先される", () =>
        {
            foreach ((string path, string[] skipped) in new[]
            {
                ("archive/notes.TXT", new[] { ".txt" }),
                ("archive/setup.EXE", new[] { ".exe" })
            })
            {
                bool pluginSupportWasQueried = false;
                bool candidate = ImageExtensionPolicy.IsImageCandidate(
                    path,
                    skipped,
                    _ =>
                    {
                        pluginSupportWasQueried = true;
                        return true;
                    });

                Equal(false, candidate);
                Equal(false, pluginSupportWasQueried);
            }
        });

        Run("WebPとSusie独自拡張子は画像候補となり、スキップ設定が優先される", () =>
        {
            Equal(true, ImageExtensionPolicy.IsImageCandidate("page.webp", Array.Empty<string>(), null));
            Equal(true, ImageExtensionPolicy.IsImageCandidate("page.custom", Array.Empty<string>(), _ => true));
            Equal(false, ImageExtensionPolicy.IsImageCandidate("page.custom", new[] { "CUSTOM" }, _ => true));
        });

        Run("画像読み込みスキップ拡張子の既定値とsettings.json互換性", () =>
        {
            var defaults = new AppSettings();
            Equal(true, defaults.SkipImageExtensions.Contains(".exe"));
            Equal(true, defaults.SkipImageExtensions.Contains(".msi"));
            Equal(false, defaults.SkipImageExtensions.Contains(".txt"));

            AppSettings restoredOld = System.Text.Json.JsonSerializer.Deserialize<AppSettings>("{}")!;
            restoredOld.Normalize();
            Equal(true, restoredOld.SkipImageExtensions.Contains(".exe"));

            var configured = new AppSettings { SkipImageExtensions = new List<string> { "TXT", ".exe", "txt" } };
            configured.Normalize();
            Equal(true, configured.SkipImageExtensions.SequenceEqual(new[] { ".txt", ".exe" }));

            string json = System.Text.Json.JsonSerializer.Serialize(configured);
            AppSettings restored = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(json)!;
            restored.Normalize();
            Equal(true, restored.SkipImageExtensions.SequenceEqual(configured.SkipImageExtensions));
        });

        Run("書庫デコード一時フォルダー設定は正規化して保存・復元する", () =>
        {
            var settings = new AppSettings
            {
                DecodeTemporaryDirectory = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext.DecodeTempSettings")
            };
            settings.Normalize();
            Equal(Path.GetFullPath(settings.DecodeTemporaryDirectory), settings.DecodeTemporaryDirectory);

            string json = System.Text.Json.JsonSerializer.Serialize(settings);
            AppSettings restored = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(json)!;
            restored.Normalize();
            Equal(settings.DecodeTemporaryDirectory, restored.DecodeTemporaryDirectory);

            var legacy = System.Text.Json.JsonSerializer.Deserialize<AppSettings>("{}")!;
            legacy.Normalize();
            Equal("", legacy.DecodeTemporaryDirectory);
        });

        await RunAsync("フォルダー画像列挙は拡張子フィルター適用後に指定比較規則で整列する", async () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext-folder-{Guid.NewGuid():N}");
            Directory.CreateDirectory(directory);
            try
            {
                foreach (string name in new[] { "page10.jpg", "page2.jpg", "cover.png", "notes.txt" })
                    File.WriteAllText(Path.Combine(directory, name), "");

                List<string> files = await FolderImageEnumerator.EnumerateAsync(
                    directory,
                    path => Path.GetExtension(path) is ".jpg" or ".png",
                    Comparer<string>.Create((left, right) =>
                        StringComparer.OrdinalIgnoreCase.Compare(left, right)));

                Equal(3, files.Count);
                Equal("cover.png", Path.GetFileName(files[0]));
                Equal("page10.jpg", Path.GetFileName(files[1]));
                Equal("page2.jpg", Path.GetFileName(files[2]));
            }
            finally
            {
                Directory.Delete(directory, recursive: true);
            }
        });

        await RunAsync("フォルダー画像列挙はキャンセルを走査中に伝播する", async () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext-folder-cancel-{Guid.NewGuid():N}");
            Directory.CreateDirectory(directory);
            using var cancellation = new CancellationTokenSource();
            try
            {
                File.WriteAllText(Path.Combine(directory, "one.jpg"), "");
                File.WriteAllText(Path.Combine(directory, "two.jpg"), "");

                bool canceled = false;
                try
                {
                    await FolderImageEnumerator.EnumerateAsync(
                        directory,
                        path =>
                        {
                            cancellation.Cancel();
                            return true;
                        },
                        StringComparer.OrdinalIgnoreCase,
                        cancellation.Token);
                }
                catch (OperationCanceledException) { canceled = true; }

                Equal(true, canceled);
            }
            finally
            {
                Directory.Delete(directory, recursive: true);
            }
        });

        if (Environment.GetEnvironmentVariable("MMN_SUSIE_INTEGRATION") == "1")
            await RunAsync("SusieBridgeProcessManagerの実プロセス結合テスト", RunSusieProcessManagerIntegrationAsync);
        Run("Susieローダー優先順位の既定値は標準ローダー優先", () =>
            Equal(SusieLoaderMode.StandardFirst, new AppSettings().SusieLoaderMode));

        Run("不正なSusieローダー優先順位は標準ローダー優先へ補正", () =>
        {
            var settings = new AppSettings { SusieLoaderMode = (SusieLoaderMode)999 };
            settings.Normalize();
            Equal(SusieLoaderMode.StandardFirst, settings.SusieLoaderMode);
        });

        Run("Susieローダー優先順位の4方式はsettings.jsonで文字列として往復", () =>
        {
            foreach (SusieLoaderMode mode in Enum.GetValues<SusieLoaderMode>())
            {
                string json = System.Text.Json.JsonSerializer.Serialize(
                    new AppSettings { SusieLoaderMode = mode });
                AppSettings restored = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(json)!;
                Equal(mode, restored.SusieLoaderMode);
            }
        });
        await RunAsync("Susieブリッジ要求の制御フレーム往復", async () =>
        {
            var request = new SusieBridgeRequest
            {
                Operation = SusieBridgeOperations.GetPicture,
                PluginPath = @"C:\Plugins\if_sample.spi",
                FilePath = @"C:\Images\sample.jpg",
                InputOffset = 128,
                InputLength = 4096
            };
            using var stream = new MemoryStream();
            await SusieBridgeProtocol.WriteRequestAsync(stream, request);
            stream.Position = 0;
            SusieBridgeRequest received = await SusieBridgeProtocol.ReadRequestAsync(stream);
            Equal(request.ProtocolVersion, received.ProtocolVersion);
            Equal(request.RequestId, received.RequestId);
            Equal(request.Operation, received.Operation);
            Equal(request.PluginPath, received.PluginPath);
            Equal(request.FilePath, received.FilePath);
            Equal(request.InputOffset, received.InputOffset);
            Equal(request.InputLength, received.InputLength);
        });

        await RunAsync("Ping要求はプラグインパスなしで受信可能", async () =>
        {
            byte[] body = System.Text.Encoding.UTF8.GetBytes(
                "{\"protocolVersion\":1,\"requestId\":\"ping-null-path\",\"operation\":\"ping\",\"pluginPath\":null}");
            byte[] frame = new byte[sizeof(int) + body.Length];
            BinaryPrimitives.WriteInt32LittleEndian(frame, body.Length);
            body.CopyTo(frame.AsSpan(sizeof(int)));

            using var stream = new MemoryStream(frame);
            SusieBridgeRequest received = await SusieBridgeProtocol.ReadRequestAsync(stream);
            Equal(SusieBridgeOperations.Ping, received.Operation);
        });


        await RunAsync("Susieプラグイン情報応答の制御フレーム往復", async () =>
        {
            var response = new SusieBridgeResponse
            {
                RequestId = "plugin-info-test",
                Success = true,
                PluginApiType = "00IN",
                PluginName = "テスト画像プラグイン",
                DefaultExtension = "tst",
                PluginFormatName = "CI用のテストプラグイン"
            };
            using var stream = new MemoryStream();
            await SusieBridgeProtocol.WriteResponseAsync(stream, response);
            stream.Position = 0;
            SusieBridgeResponse received = await SusieBridgeProtocol.ReadResponseAsync(stream);
            Equal(response.PluginApiType, received.PluginApiType);
            Equal(response.PluginName, received.PluginName);
            Equal(response.DefaultExtension, received.DefaultExtension);
            Equal(response.PluginFormatName, received.PluginFormatName);
        });


        await RunAsync("IsSupported応答は対応/非対応のfalseを含めて往復する", async () =>
        {
            foreach (bool supported in new[] { true, false })
            {
                var response = new SusieBridgeResponse
                {
                    RequestId = supported ? "supported" : "unsupported",
                    Success = true,
                    FileSupported = supported
                };
                using var stream = new MemoryStream();
                await SusieBridgeProtocol.WriteResponseAsync(stream, response);
                stream.Position = 0;
                SusieBridgeResponse received = await SusieBridgeProtocol.ReadResponseAsync(stream);
                Equal(supported, received.FileSupported);
                Equal(true, received.Success);
            }
        });

        await RunAsync("IsSupported要求は判定対象ファイルパス必須", async () =>
        {
            using var stream = new MemoryStream();
            bool rejected = false;
            try
            {
                await SusieBridgeProtocol.WriteRequestAsync(stream, new SusieBridgeRequest
                {
                    Operation = SusieBridgeOperations.IsSupported,
                    PluginPath = @"C:\\Plugins\\if_sample.spi"
                });
            }
            catch (InvalidDataException) { rejected = true; }
            Equal(true, rejected);
        });

        await RunAsync("GetPicture画像ペイロードの2ブロック転送", async () =>
        {
            var expected = new SusiePicturePayload(new byte[] { 1, 2, 3, 4 }, new byte[] { 5, 6, 7 });
            var response = new SusieBridgeResponse
            {
                RequestId = "picture-payload-test", Success = true, PayloadLength = 7,
                PictureInfoBlockLength = 4, PictureBitsLength = 3
            };
            using var stream = new MemoryStream();
            await SusieBridgeProtocol.WriteResponseAsync(stream, response);
            await SusieBridgeProtocol.WritePicturePayloadAsync(stream, expected);
            stream.Position = 0;
            SusieBridgeResponse receivedResponse = await SusieBridgeProtocol.ReadResponseAsync(stream);
            SusiePicturePayload received = await SusieBridgeProtocol.ReadPicturePayloadAsync(stream, receivedResponse);
            Equal(Convert.ToHexString(expected.InfoBlock), Convert.ToHexString(received.InfoBlock));
            Equal(Convert.ToHexString(expected.Bits), Convert.ToHexString(received.Bits));
        });

        await RunAsync("GetPicture画像ペイロード512MiB上限を拒否", async () =>
        {
            bool rejected = false;
            try
            {
                using var stream = new MemoryStream();
                await SusieBridgeProtocol.WriteResponseAsync(stream, new SusieBridgeResponse
                {
                    RequestId = "oversized-picture", Success = true,
                    PayloadLength = SusieBridgeProtocol.MaximumPicturePayloadBytes + 1
                });
            }
            catch (InvalidDataException) { rejected = true; }
            Equal(true, rejected);
        });

        await RunAsync("GetPicture画像ペイロード途中切断を拒否", async () =>
        {
            var response = new SusieBridgeResponse
            {
                RequestId = "truncated-picture", Success = true, PayloadLength = 7,
                PictureInfoBlockLength = 4, PictureBitsLength = 3
            };
            using var stream = new MemoryStream(new byte[] { 1, 2, 3, 4, 5 });
            bool rejected = false;
            try { await SusieBridgeProtocol.ReadPicturePayloadAsync(stream, response); }
            catch (InvalidDataException) { rejected = true; }
            Equal(true, rejected);
        });

        await RunAsync("GetPictureはディスク入力のパス必須・メモリ入力ペイロードを往復", async () =>
        {
            bool missingPathRejected = false;
            try
            {
                using var stream = new MemoryStream();
                await SusieBridgeProtocol.WriteRequestAsync(stream, new SusieBridgeRequest
                {
                    Operation = SusieBridgeOperations.GetPicture,
                    PluginPath = @"C:\Plugins\if_sample.spi"
                });
            }
            catch (InvalidDataException) { missingPathRejected = true; }
            Equal(true, missingPathRejected);

            byte[] expected = { 0x01, 0x02, 0x03, 0x04, 0x05 };
            var memoryRequest = new SusieBridgeRequest
            {
                Operation = SusieBridgeOperations.GetPicture,
                PluginPath = @"C:\Plugins\if_sample.spi",
                InputIsMemory = true,
                InputLength = expected.Length,
                InputData = expected
            };
            using var memoryStream = new MemoryStream();
            await SusieBridgeProtocol.WriteRequestAsync(memoryStream, memoryRequest);
            memoryStream.Position = 0;
            SusieBridgeRequest received = await SusieBridgeProtocol.ReadRequestAsync(memoryStream);
            Equal(true, received.InputIsMemory);
            Equal<long?>(expected.Length, received.InputLength);
            Equal(null, received.FilePath);
            Equal(Convert.ToHexString(expected), Convert.ToHexString(received.InputData!));
        });

        await RunAsync("GetPictureメモリ入力の不正サイズと欠落データを拒否", async () =>
        {
            bool missingDataRejected = false;
            try
            {
                using var stream = new MemoryStream();
                await SusieBridgeProtocol.WriteRequestAsync(stream, new SusieBridgeRequest
                {
                    Operation = SusieBridgeOperations.GetPicture,
                    PluginPath = @"C:\Plugins\if_sample.spi",
                    InputIsMemory = true,
                    InputLength = 4
                });
            }
            catch (InvalidDataException) { missingDataRejected = true; }
            Equal(true, missingDataRejected);

            bool oversizedRejected = false;
            try
            {
                using var stream = new MemoryStream();
                await SusieBridgeProtocol.WriteRequestAsync(stream, new SusieBridgeRequest
                {
                    Operation = SusieBridgeOperations.GetPicture,
                    PluginPath = @"C:\Plugins\if_sample.spi",
                    InputIsMemory = true,
                    InputLength = SusieBridgeProtocol.MaximumPicturePayloadBytes + 1,
                    InputData = Array.Empty<byte>()
                });
            }
            catch (InvalidDataException) { oversizedRejected = true; }
            Equal(true, oversizedRejected);
        });

        await RunAsync("GetPictureメモリ入力の途中切断を拒否", async () =>
        {
            using var complete = new MemoryStream();
            await SusieBridgeProtocol.WriteRequestAsync(complete, new SusieBridgeRequest
            {
                Operation = SusieBridgeOperations.GetPicture,
                PluginPath = @"C:\Plugins\if_sample.spi",
                InputIsMemory = true,
                InputLength = 5,
                InputData = new byte[] { 1, 2, 3, 4, 5 }
            });
            byte[] frame = complete.ToArray();
            using var truncated = new MemoryStream(frame, 0, frame.Length - 1, writable: false);
            bool rejected = false;
            try { await SusieBridgeProtocol.ReadRequestAsync(truncated); }
            catch (InvalidDataException) { rejected = true; }
            Equal(true, rejected);
        });

        await RunAsync("GetPicture画像ペイロードの不正なブロック長を拒否", async () =>
        {
            bool rejected = false;
            try
            {
                using var stream = new MemoryStream();
                await SusieBridgeProtocol.WriteResponseAsync(stream, new SusieBridgeResponse
                {
                    RequestId = "bad-picture-length", Success = true, PayloadLength = 8,
                    PictureInfoBlockLength = 4, PictureBitsLength = 3
                });
            }
            catch (InvalidDataException) { rejected = true; }
            Equal(true, rejected);
        });

        await RunAsync("GetPictureInfo要求のファイル入力とオフセットを往復", async () =>
        {
            var request = new SusieBridgeRequest
            {
                Operation = SusieBridgeOperations.GetPictureInfo,
                PluginPath = @"C:\Plugins\if_sample.spi",
                FilePath = @"C:\Images\sample.tst",
                InputOffset = 128
            };
            using var stream = new MemoryStream();
            await SusieBridgeProtocol.WriteRequestAsync(stream, request);
            stream.Position = 0;
            SusieBridgeRequest received = await SusieBridgeProtocol.ReadRequestAsync(stream);
            Equal(request.Operation, received.Operation);
            Equal(request.FilePath, received.FilePath);
            Equal(request.InputOffset, received.InputOffset);
            Equal(false, received.InputIsMemory);
        });

        await RunAsync("GetPictureInfoはディスク入力のパス必須・メモリ入力を許可", async () =>
        {
            bool missingPathRejected = false;
            try
            {
                using var stream = new MemoryStream();
                await SusieBridgeProtocol.WriteRequestAsync(stream, new SusieBridgeRequest
                {
                    Operation = SusieBridgeOperations.GetPictureInfo,
                    PluginPath = @"C:\Plugins\if_sample.spi"
                });
            }
            catch (InvalidDataException) { missingPathRejected = true; }
            Equal(true, missingPathRejected);

            byte[] expected = { 9, 8, 7, 6 };
            using var memoryStream = new MemoryStream();
            await SusieBridgeProtocol.WriteRequestAsync(memoryStream, new SusieBridgeRequest
            {
                Operation = SusieBridgeOperations.GetPictureInfo,
                PluginPath = @"C:\Plugins\if_sample.spi",
                InputIsMemory = true,
                InputLength = expected.Length,
                InputData = expected
            });
            memoryStream.Position = 0;
            SusieBridgeRequest received = await SusieBridgeProtocol.ReadRequestAsync(memoryStream);
            Equal(SusieBridgeOperations.GetPictureInfo, received.Operation);
            Equal(Convert.ToHexString(expected), Convert.ToHexString(received.InputData!));
        });

        await RunAsync("GetPictureInfo応答の各項目を往復", async () =>
        {
            var response = new SusieBridgeResponse
            {
                RequestId = "picture-info-test",
                Success = true,
                PictureLeft = 1,
                PictureTop = 2,
                PictureWidth = 640,
                PictureHeight = 480,
                PictureXDensity = 96,
                PictureYDensity = 96,
                PictureColorDepth = 24
            };
            using var stream = new MemoryStream();
            await SusieBridgeProtocol.WriteResponseAsync(stream, response);
            stream.Position = 0;
            SusieBridgeResponse received = await SusieBridgeProtocol.ReadResponseAsync(stream);
            Equal(response.PictureLeft, received.PictureLeft);
            Equal(response.PictureTop, received.PictureTop);
            Equal(response.PictureWidth, received.PictureWidth);
            Equal(response.PictureHeight, received.PictureHeight);
            Equal(response.PictureXDensity, received.PictureXDensity);
            Equal(response.PictureYDensity, received.PictureYDensity);
            Equal(response.PictureColorDepth, received.PictureColorDepth);
        });

        await RunAsync("Susieブリッジ応答の制御フレーム往復", async () =>
        {
            var response = new SusieBridgeResponse
            {
                RequestId = "test-request",
                Success = false,
                ErrorCode = "PLUGIN_NOT_FOUND",
                ErrorMessage = "プラグインを読み込めません。",
                PayloadLength = 0
            };
            using var stream = new MemoryStream();
            await SusieBridgeProtocol.WriteResponseAsync(stream, response);
            stream.Position = 0;
            SusieBridgeResponse received = await SusieBridgeProtocol.ReadResponseAsync(stream);
            Equal(response.RequestId, received.RequestId);
            Equal(response.Success, received.Success);
            Equal(response.ErrorCode, received.ErrorCode);
            Equal(response.ErrorMessage, received.ErrorMessage);
            Equal(response.PayloadLength, received.PayloadLength);
        });

        await RunAsync("Susieブリッジは過大なフレーム長を割り当て前に拒否", async () =>
        {
            byte[] header = new byte[sizeof(int)];
            BinaryPrimitives.WriteInt32LittleEndian(
                header, SusieBridgeProtocol.MaximumControlMessageBytes + 1);
            using var stream = new MemoryStream(header);
            bool rejected = false;
            try { await SusieBridgeProtocol.ReadRequestAsync(stream); }
            catch (InvalidDataException) { rejected = true; }
            Equal(true, rejected);
        });

        await RunAsync("Susieブリッジは途中切断されたフレームを拒否", async () =>
        {
            byte[] truncated = { 8, 0, 0, 0, (byte)'{', (byte)'}' };
            using var stream = new MemoryStream(truncated);
            bool rejected = false;
            try { await SusieBridgeProtocol.ReadRequestAsync(stream); }
            catch (InvalidDataException) { rejected = true; }
            Equal(true, rejected);
        });

        await RunAsync("Susieブリッジは未対応操作を送信前に拒否", async () =>
        {
            using var stream = new MemoryStream();
            bool rejected = false;
            try
            {
                await SusieBridgeProtocol.WriteRequestAsync(stream, new SusieBridgeRequest
                {
                    Operation = "execute-arbitrary-code",
                    PluginPath = @"C:\Plugins\sample.spi"
                });
            }
            catch (InvalidDataException) { rejected = true; }
            Equal(true, rejected);
        });

        Run("ブリッジの名前付きパイプはプラグインごとに一意", () =>
        {
            Guid instance = Guid.NewGuid();
            string first = SusieBridgeProcessManager.CreatePipeName(instance, @"C:\Plugins\first.spi");
            string second = SusieBridgeProcessManager.CreatePipeName(instance, @"C:\Plugins\second.spi");
            Equal(false, first == second);
            Equal(first, SusieBridgeProcessManager.CreatePipeName(instance, @"C:\Plugins\first.spi"));
            Equal(true, first.StartsWith("MangaMeeyaNext-", StringComparison.Ordinal));
        });

        Run("ブリッジ障害はプラグイン単位で追跡し、成功で連続失敗を解除", () =>
        {
            var policy = new SusieBridgeFailurePolicy(3, TimeSpan.FromMinutes(1));
            DateTimeOffset now = DateTimeOffset.UtcNow;
            Equal(false, policy.RecordFailure(@"C:\Plugins\a.spi", now));
            Equal(false, policy.RecordFailure(@"C:\Plugins\b.spi", now));
            Equal(false, policy.RecordFailure(@"C:\Plugins\a.spi", now.AddSeconds(1)));
            policy.RecordSuccess(@"C:\Plugins\a.spi");
            Equal(false, policy.RecordFailure(@"C:\Plugins\a.spi", now.AddSeconds(2)));
            Equal(false, policy.IsDisabled(@"C:\Plugins\a.spi"));
            Equal(false, policy.RecordFailure(@"C:\Plugins\b.spi", now.AddSeconds(2)));
            Equal(true, policy.RecordFailure(@"C:\Plugins\b.spi", now.AddSeconds(3)));
            Equal(true, policy.IsDisabled(@"C:\Plugins\b.spi"));
            Equal(false, policy.IsDisabled(@"C:\Plugins\a.spi"));
            policy.Reset(@"C:\Plugins\b.spi");
            Equal(false, policy.IsDisabled(@"C:\Plugins\b.spi"));
        });

        Run("ブリッジ障害履歴は時間窓を過ぎると古い失敗を数えない", () =>
        {
            var policy = new SusieBridgeFailurePolicy(2, TimeSpan.FromSeconds(10));
            DateTimeOffset now = DateTimeOffset.UtcNow;
            Equal(false, policy.RecordFailure(@"C:\Plugins\time.spi", now));
            Equal(false, policy.RecordFailure(@"C:\Plugins\time.spi", now.AddSeconds(11)));
            Equal(false, policy.IsDisabled(@"C:\Plugins\time.spi"));
        });

        Run("連続障害による一時無効化はユーザーの有効設定を保持", () =>
        {
            var policy = new SusieBridgeFailurePolicy(3, TimeSpan.FromMinutes(1));
            var plugin = new SusiePluginEntry
            {
                Path = @"C:\Plugins\temporary-disable.spi",
                IsEnabled = true
            };
            DateTimeOffset now = DateTimeOffset.UtcNow;
            Equal(false, policy.RecordFailure(plugin, now));
            Equal(false, policy.RecordFailure(plugin, now.AddSeconds(1)));
            Equal(true, policy.RecordFailure(plugin, now.AddSeconds(2)));
            Equal(true, plugin.IsAutoDisabled);
            Equal(true, plugin.IsEnabled);
        });

        Run("Susieプラグインの一時無効化状態はJSONで保持される", () =>
        {
            var settings = new PluginCatalogSettings
            {
                Plugins = new List<SusiePluginEntry>
                {
                    new()
                    {
                        Path = @"C:\Plugins\temporary-disable.spi",
                        IsEnabled = true,
                        IsAutoDisabled = true
                    }
                }
            };
            string json = System.Text.Json.JsonSerializer.Serialize(settings);
            PluginCatalogSettings restored =
                System.Text.Json.JsonSerializer.Deserialize<PluginCatalogSettings>(json)!;
            Equal(true, restored.Plugins.Single().IsAutoDisabled);
            Equal(true, restored.Plugins.Single().IsEnabled);
        });

        Run("共通コマンドカタログはIDが一意で、割り当て先ごとの一覧が整合する", () =>
        {
            Equal(CommandCatalog.All.Count, CommandCatalog.All.Select(x => x.CommandId).Distinct(StringComparer.Ordinal).Count());
            Equal(true, CommandCatalog.KeyboardCommands.All(x => x.CanAssignToKeyboard && x.IsImplemented));
            Equal(true, CommandCatalog.PointerCommands.All(x => x.CanAssignToPointer && x.IsImplemented));
            Equal(true, CommandCatalog.ToolbarCommands.All(x => x.CanShowInToolbar && x.IsImplemented));
            Equal(41, CommandCatalog.KeyboardCommands.Count);
            Equal(41, CommandCatalog.PointerCommands.Count);
            Equal(37, CommandCatalog.ToolbarCommands.Count);
            Equal(true, CommandCatalog.All.All(x => CommandCatalog.Find(x.CommandId) == x));
            Equal(41, CommandCatalog.All.Count);
            Equal(true, CommandCatalog.All.Where(x => x.CommandId.StartsWith("Toggle", StringComparison.Ordinal))
                .All(x => x.IsImplemented && x.CanAssignToKeyboard && x.CanAssignToPointer && x.CanShowInToolbar));
            Equal(true, CommandCatalog.Find("GoToPage") is { IsImplemented: true, CanAssignToKeyboard: true, CanAssignToPointer: true, CanShowInToolbar: true });
            Equal(true, CommandCatalog.Find("ShowThumbnails") is { IsImplemented: true, CanAssignToKeyboard: true, CanAssignToPointer: true, CanShowInToolbar: true });
            Equal(true, CommandCatalog.Find("OpenFile") is { IsImplemented: true, CanAssignToKeyboard: true, CanAssignToPointer: true, CanShowInToolbar: true, DefaultKeyGestures: "Ctrl+O" });
            Equal(true, CommandCatalog.Find("OpenFolder") is { IsImplemented: true, CanAssignToKeyboard: true, CanAssignToPointer: true, CanShowInToolbar: true, DefaultKeyGestures: "Ctrl+Shift+O" });
        });

        Run("キー割り当ては同一操作の異なるコマンド間重複を検出する", () =>
        {
            var bindings = new[]
            {
                new KeyBindingSetting { CommandId = "NextPage", Gestures = "Ctrl+Left;PageDown" },
                new KeyBindingSetting { CommandId = "PreviousPage", Gestures = "Control+Left" },
                new KeyBindingSetting { CommandId = "ZoomIn", Gestures = "Ctrl+Right" }
            };
            var conflicts = KeyConfigSettings.FindConflicts(bindings);
            Equal(1, conflicts.Count);
            Equal("NextPage", conflicts[0].FirstCommandId);
            Equal("PreviousPage", conflicts[0].ConflictingCommandId);
        });

        Run("同じコマンド内の別名重複と修飾キー違いは競合にしない", () =>
        {
            var bindings = new[]
            {
                new KeyBindingSetting { CommandId = "NextPage", Gestures = "Ctrl+Left;Control+Left" },
                new KeyBindingSetting { CommandId = "PreviousPage", Gestures = "Shift+Left" }
            };
            Equal(0, KeyConfigSettings.FindConflicts(bindings).Count);
        });

        Run("アプリ固定ショートカットへの割り当ては競合として検出する", () =>
        {
            var bindings = new[]
            {
                new KeyBindingSetting
                {
                    CommandId = "NextPage",
                    Gestures = "Ctrl+Shift+M;Control+Shift+T;F11;Escape"
                }
            };
            var conflicts = KeyConfigSettings.FindConflicts(bindings);
            Equal(4, conflicts.Count);
            Equal("__reserved.ToggleMenuBar", conflicts[0].FirstCommandId);
            Equal("__reserved.ToggleToolBar", conflicts[1].FirstCommandId);
            Equal("__reserved.ToggleFullScreen", conflicts[2].FirstCommandId);
            Equal("__reserved.ExitFullScreen", conflicts[3].FirstCommandId);
            Equal("NextPage", conflicts[0].ConflictingCommandId);
            Equal("NextPage", conflicts[1].ConflictingCommandId);
        });

        Run("JSON由来の重複キー割り当ては正規化後も保持して競合を検出", () =>
        {
            var source = new KeyConfigSettings
            {
                KeyboardBindings = new List<KeyBindingSetting>
                {
                    new() { CommandId = "NextPage", Gestures = "Ctrl+Shift+K" },
                    new() { CommandId = "PreviousPage", Gestures = "Control+Shift+K" }
                }
            };
            var settings = System.Text.Json.JsonSerializer.Deserialize<KeyConfigSettings>(
                System.Text.Json.JsonSerializer.Serialize(source))!;

            settings.Normalize();

            Equal(1, KeyConfigSettings.FindConflicts(settings.KeyboardBindings).Count);
            Equal("Ctrl+Shift+K", settings.KeyboardBindings.Single(x => x.CommandId == "NextPage").Gestures);
            Equal("Control+Shift+K", settings.KeyboardBindings.Single(x => x.CommandId == "PreviousPage").Gestures);
        });

        Run("キー設定の既定割り当ては共通コマンドカタログから生成", () =>
        {
            var defaults = KeyConfigSettings.CreateDefaultBindings();
            Equal(CommandCatalog.KeyboardCommands.Count, defaults.Count);
            foreach (var command in CommandCatalog.KeyboardCommands)
                Equal(command.DefaultKeyGestures,
                    defaults.Single(x => x.CommandId == command.CommandId).Gestures);
        });

        Run("キー設定のnull配列要素を除外して有効な割り当てを保持", () =>
        {
            var bindings = KeyConfigSettings.CreateDefaultBindings();
            string commandId = bindings[0].CommandId;
            bindings[0].Gestures = "Ctrl+Shift+K";
            bindings.Add(null!);

            var settings = new KeyConfigSettings { KeyboardBindings = bindings };
            settings.Normalize();

            Equal(false, settings.KeyboardBindings.Any(binding => binding is null));
            Equal(CommandCatalog.KeyboardCommands.Count, settings.KeyboardBindings.Count);
            Equal("Ctrl+Shift+K",
                settings.KeyboardBindings.Single(binding => binding.CommandId == commandId).Gestures);
        });

        Run("null要素付きの旧ジェスチャー既定値を誤って移行扱いしない", () =>
        {
            var bindings = new List<GestureBindingSetting>
            {
                new() { CommandId = "NextPage", Gesture = "L" },
                new() { CommandId = "PreviousPage", Gesture = "R" },
                new() { CommandId = "FirstPage", Gesture = "UL" },
                new() { CommandId = "LastPage", Gesture = "UR" },
                new() { CommandId = "ZoomIn", Gesture = "U" },
                new() { CommandId = "ZoomOut", Gesture = "D" },
                new() { CommandId = "FitWindow", Gesture = "DL" },
                new() { CommandId = "OriginalSize", Gesture = "DR" },
                null!
            };
            var settings = new GestureSettings { Enabled = true, Bindings = bindings };

            settings.Normalize();

            Equal(true, settings.Enabled);
            Equal(CommandCatalog.PointerCommands.Count, settings.Bindings.Count);
        });

        Run("ジェスチャー設定のnull配列要素を除外して有効な割り当てを保持", () =>
        {
            var bindings = GestureSettings.CreateDefaultBindings();
            string commandId = bindings[0].CommandId;
            bindings[0].Gesture = "R>D";
            bindings.Add(null!);
            bindings.Add(new GestureBindingSetting { CommandId = null!, Gesture = "U" });

            var settings = new GestureSettings { Enabled = true, Bindings = bindings };
            settings.Normalize();

            Equal(false, settings.Bindings.Any(binding => binding is null));
            Equal(CommandCatalog.PointerCommands.Count, settings.Bindings.Count);
            Equal("R>D",
                settings.Bindings.Single(binding => binding.CommandId == commandId).Gesture);
        });

        Run("JSON由来の重複ジェスチャーは正規化後も保持して競合を検出", () =>
        {
            var source = new GestureSettings
            {
                Bindings = new List<GestureBindingSetting>
                {
                    new() { CommandId = "NextPage", Gesture = "R>D" },
                    new() { CommandId = "PreviousPage", Gesture = "r > d" },
                    new() { CommandId = "ZoomIn", Gesture = "" }
                }
            };
            var settings = System.Text.Json.JsonSerializer.Deserialize<GestureSettings>(
                System.Text.Json.JsonSerializer.Serialize(source))!;

            settings.Normalize();
            var conflicts = GestureSettings.FindConflicts(settings.Bindings);

            Equal(1, conflicts.Count);
            Equal("R>D", conflicts[0].Gesture);
            // Normalize後はコマンドカタログ順になるため、実行時に先に評価される割り当てを確認する。
            Equal("PreviousPage", conflicts[0].FirstCommandId);
            Equal("NextPage", conflicts[0].ConflictingCommandId);
            Equal("R>D", settings.Bindings.Single(x => x.CommandId == "NextPage").Gesture);
            Equal("r > d", settings.Bindings.Single(x => x.CommandId == "PreviousPage").Gesture);
        });

        Run("ジェスチャー競合検出は同一コマンド内の重複や不正値を競合にしない", () =>
        {
            var bindings = new GestureBindingSetting[]
            {
                new() { CommandId = "NextPage", Gesture = "R>D" },
                new() { CommandId = "NextPage", Gesture = "r > d" },
                new() { CommandId = "PreviousPage", Gesture = "not-a-direction" },
                null!
            };

            Equal(0, GestureSettings.FindConflicts(bindings).Count);
        });

        Run("サイドボタンX1/X2は既定で無効、割り当てとJSON往復に対応", () =>
        {
            var defaults = new KeyConfigSettings();
            Equal("None", defaults.XButton1Action);
            Equal("None", defaults.XButton2Action);
            var configured = new KeyConfigSettings { XButton1Action = "NextPage", XButton2Action = "PreviousPage" };
            string json = System.Text.Json.JsonSerializer.Serialize(configured);
            var restored = System.Text.Json.JsonSerializer.Deserialize<KeyConfigSettings>(json)!;
            restored.Normalize();
            Equal("NextPage", restored.XButton1Action);
            Equal("PreviousPage", restored.XButton2Action);
        });

        Run("不正なサイドボタン割り当ては何もしないへ補正", () =>
        {
            var settings = new KeyConfigSettings { XButton1Action = "UnknownCommand", XButton2Action = "NextPage" };
            settings.Normalize();
            Equal("None", settings.XButton1Action);
            Equal("NextPage", settings.XButton2Action);
        });

        Run("ジェスチャー設定のNaN・無限大は安全な既定値へ補正", () =>
        {
            var settings = new GestureSettings
            {
                MinimumDistance = double.NaN,
                Strictness = double.PositiveInfinity
            };
            settings.Normalize();
            Equal(35.0, settings.MinimumDistance);
            Equal(65.0, settings.Strictness);

            settings.MinimumDistance = double.NegativeInfinity;
            settings.Strictness = double.NaN;
            settings.Normalize();
            Equal(35.0, settings.MinimumDistance);
            Equal(65.0, settings.Strictness);
        });

        Run("不正なツールバー表示モードはアイコンのみへ補正", () =>
        {
            var settings = new ToolbarSettings { DisplayMode = (ToolbarDisplayMode)999 };
            settings.Normalize();
            Equal(ToolbarDisplayMode.IconOnly, settings.DisplayMode);
        });

        Run("ファイル・フォルダーを開くツールバーボタンは画像未読込でも有効", () =>
        {
            Equal(true, ToolbarCommandAvailability.IsEnabled("OpenFile", -1, 0));
            Equal(true, ToolbarCommandAvailability.IsEnabled("OpenFolder", -1, 0));
        });

        Run("ツールバーのページ操作は画像数と現在位置に応じて有効状態を切り替える", () =>
        {
            Equal(false, ToolbarCommandAvailability.IsEnabled("PreviousPage", 0, 3));
            Equal(true, ToolbarCommandAvailability.IsEnabled("NextPage", 0, 3));
            Equal(true, ToolbarCommandAvailability.IsEnabled("PreviousPage", 2, 3));
            Equal(false, ToolbarCommandAvailability.IsEnabled("NextPage", 2, 3));
            Equal(false, ToolbarCommandAvailability.IsEnabled("FirstPage", 0, 3));
            Equal(true, ToolbarCommandAvailability.IsEnabled("LastPage", 0, 3));
            Equal(false, ToolbarCommandAvailability.IsEnabled("GoToPage", -1, 0));
            Equal(false, ToolbarCommandAvailability.IsEnabled("ShowThumbnails", -1, 0));
        });

        Run("ツールバーのズーム・表示切替・ウィンドウ操作は画像未読込でも有効", () =>
        {
            Equal(true, ToolbarCommandAvailability.IsEnabled("ZoomIn", -1, 0));
            Equal(true, ToolbarCommandAvailability.IsEnabled("FitWindow", -1, 0));
            Equal(true, ToolbarCommandAvailability.IsEnabled("ToggleSpreadMode", -1, 0));
            Equal(true, ToolbarCommandAvailability.IsEnabled("MinimizeWindow", -1, 0));
            Equal(true, ToolbarCommandAvailability.IsEnabled("MaximizeWindow", -1, 0));
            Equal(true, ToolbarCommandAvailability.IsEnabled("FitImageToWindow", -1, 0));
            Equal(false, ToolbarCommandAvailability.IsEnabled("UnknownCommand", -1, 0));
        });

        Run("ツールバー設定のButtons欠落・空配列は既定ボタンから復元する", () =>
        {
            foreach (var settings in new[]
            {
                new ToolbarSettings { Buttons = null! },
                new ToolbarSettings { Buttons = new() }
            })
            {
                settings.Normalize();

                Equal(37, settings.Buttons.Count);
                Equal(true, settings.Buttons.Take(6).All(button => button.IsVisible));
                Equal(true, settings.Buttons.Skip(6).All(button => !button.IsVisible));
                Equal(37, settings.Buttons.Select(button => button.CommandId).Distinct().Count());
            }
        });

        Run("ツールバー設定は重複コマンドの最小Orderを採用し順序を連番化する", () =>
        {
            var settings = new ToolbarSettings
            {
                Buttons = new()
                {
                    new() { CommandId = "ZoomOut", IsVisible = true, Order = 30 },
                    new() { CommandId = "NextPage", IsVisible = false, Order = 20 },
                    new() { CommandId = "PreviousPage", IsVisible = true, Order = 10 },
                    new() { CommandId = "NextPage", IsVisible = true, Order = 5 }
                }
            };

            settings.Normalize();

            Equal(37, settings.Buttons.Count);
            Equal("NextPage", settings.Buttons[0].CommandId);
            Equal(true, settings.Buttons[0].IsVisible);
            Equal("PreviousPage", settings.Buttons[1].CommandId);
            Equal("ZoomOut", settings.Buttons[2].CommandId);
            Equal(37, settings.Buttons.Select(button => button.CommandId).Distinct().Count());
            for (int index = 0; index < settings.Buttons.Count; index++)
                Equal(index, settings.Buttons[index].Order);
            Equal(false, settings.Buttons.Single(button => button.CommandId == "ShowThumbnails").IsVisible);
        });

        Run("ツールバーは実装済み29コマンドを候補として保持できる", () =>
        {
            var settings = new ToolbarSettings();
            settings.Normalize();
            Equal(37, settings.Buttons.Count);
            Equal(true, settings.Buttons.All(x => CommandCatalog.Find(x.CommandId)?.CanShowInToolbar == true));
            Equal(true, settings.Buttons.Where(x => x.CommandId is "FirstPage" or "LastPage" or "FitHeight" or "OriginalSize")
                .All(x => !x.IsVisible));
            Equal(false, settings.Buttons.Single(x => x.CommandId == "GoToPage").IsVisible);
            Equal(false, settings.Buttons.Single(x => x.CommandId == "ShowThumbnails").IsVisible);
            Equal(false, settings.Buttons.Single(x => x.CommandId == "MinimizeWindow").IsVisible);
            Equal(false, settings.Buttons.Single(x => x.CommandId == "MaximizeWindow").IsVisible);
            Equal(false, settings.Buttons.Single(x => x.CommandId == "FitImageToWindow").IsVisible);
            Equal(true, settings.Buttons.Where(x => x.CommandId.StartsWith("Toggle", StringComparison.Ordinal))
                .All(x => !x.IsVisible));
        });

        Run("ジェスチャー設定も共通コマンドカタログの全ポインター操作を利用", () =>
        {
            var defaults = GestureSettings.CreateDefaultBindings();
            Equal(CommandCatalog.PointerCommands.Count, defaults.Count);
            Equal(true, CommandCatalog.PointerCommands.All(command =>
                defaults.Any(binding => binding.CommandId == command.CommandId)));
        });

        Run("Susieプラグイン拡張子とアーキテクチャの分類", () =>
        {
            Equal(SusiePluginArchitecture.X86, PluginCatalogService.GetArchitecture("sample.spi"));
            Equal(SusiePluginArchitecture.X64, PluginCatalogService.GetArchitecture("sample.sph"));
            Equal(SusiePluginArchitecture.Arm64, PluginCatalogService.GetArchitecture("sample.spha"));
            Equal(false, PluginCatalogService.IsSusiePluginFile("legacy.PLG"));
        });

        Run("Susieプラグイン検出・登録解除は元ファイルを削除しない", () =>
        {
            string temp = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext.PluginTests." + Guid.NewGuid().ToString("N"));
            string appBase = Path.Combine(temp, "app");
            string appPlugins = Path.Combine(appBase, "Plugins");
            string external = Path.Combine(temp, "external");
            Directory.CreateDirectory(appPlugins);
            Directory.CreateDirectory(external);
            try
            {
                File.WriteAllBytes(Path.Combine(appPlugins, "if-test.spi"), Array.Empty<byte>());
                File.WriteAllBytes(Path.Combine(external, "if-test64.sph"), Array.Empty<byte>());
                File.WriteAllBytes(Path.Combine(external, "legacy.PLG"), Array.Empty<byte>());

                var settings = new PluginCatalogSettings();
                PluginCatalogService.RegisterDirectory(settings, external);
                var catalog = new PluginCatalogService(appBase);
                catalog.Refresh(settings);
                Equal(2, settings.Plugins.Count);
                var x86 = settings.Plugins.Single(p => p.Extension == ".spi");
                var x64 = settings.Plugins.Single(p => p.Extension == ".sph");
                Equal(SusiePluginArchitecture.X86, x86.Architecture);
                Equal(SusiePluginArchitecture.X64, x64.Architecture);

                PluginCatalogService.UnregisterPlugin(settings, x64);
                catalog.Refresh(settings);
                Equal(1, settings.Plugins.Count);
                Equal(true, File.Exists(x64.Path));
            }
            finally
            {
                Directory.Delete(temp, true);
            }
        });


        Run("Susie新規検出プラグインは既存の最大優先順位の末尾へ追加する", () =>
        {
            string temp = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext.PluginPriorityAppend." + Guid.NewGuid().ToString("N"));
            string appBase = Path.Combine(temp, "app");
            string appPlugins = Path.Combine(appBase, "Plugins");
            string unavailable = Path.Combine(temp, "unavailable");
            Directory.CreateDirectory(appPlugins);
            string newPluginPath = Path.Combine(appPlugins, "new-plugin.spi");
            File.WriteAllBytes(newPluginPath, Array.Empty<byte>());
            try
            {
                var settings = new PluginCatalogSettings();
                settings.Plugins.Add(new SusiePluginEntry
                {
                    Path = Path.Combine(unavailable, "first.spi"), SourceDirectory = unavailable,
                    Priority = 0, IsPresent = false, IsPresenceKnown = false
                });
                settings.Plugins.Add(new SusiePluginEntry
                {
                    Path = Path.Combine(unavailable, "second.spi"), SourceDirectory = unavailable,
                    Priority = 2, IsPresent = false, IsPresenceKnown = false
                });
                settings.Plugins.Add(new SusiePluginEntry
                {
                    Path = Path.Combine(unavailable, "third.spi"), SourceDirectory = unavailable,
                    Priority = 3, IsPresent = false, IsPresenceKnown = false
                });

                new PluginCatalogService(appBase).Refresh(settings);

                var added = settings.Plugins.Single(p => p.Path == newPluginPath);
                Equal(4, added.Priority);
                Equal(0, settings.Plugins.Single(p => p.Path.EndsWith("first.spi")).Priority);
                Equal(2, settings.Plugins.Single(p => p.Path.EndsWith("second.spi")).Priority);
                Equal(3, settings.Plugins.Single(p => p.Path.EndsWith("third.spi")).Priority);
            }
            finally
            {
                Directory.Delete(temp, true);
            }
        });

        Run("Susieプラグインが1件だけなら古い優先順位を0へ正規化する", () =>
        {
            var settings = new PluginCatalogSettings();
            settings.Plugins.Add(new SusiePluginEntry
            {
                Path = @"C:\Plugins\only.spi",
                Priority = 13
            });
            settings.Plugins.Add(new SusiePluginEntry
            {
                Path = @"C:\Plugins\second.spi",
                Priority = 20
            });

            Equal(false, PluginCatalogService.NormalizeSinglePluginPriority(settings));
            Equal(13, settings.Plugins.Single(p => p.FileName == "only.spi").Priority);
            Equal(20, settings.Plugins.Single(p => p.FileName == "second.spi").Priority);

            settings.Plugins.RemoveAll(p => p.FileName == "second.spi");
            Equal(true, PluginCatalogService.NormalizeSinglePluginPriority(settings));
            Equal(0, settings.Plugins.Single().Priority);
            Equal(false, PluginCatalogService.NormalizeSinglePluginPriority(settings));
        });

        Run("単独Susieプラグインの境界移動は古い優先順位を0へ修復する", () =>
        {
            var settings = new PluginCatalogSettings();
            var only = new SusiePluginEntry { Path = @"C:\Plugins\only.spi", Priority = 13 };
            settings.Plugins.Add(only);

            Equal(true, PluginCatalogService.MovePluginPriority(settings, only, -1));
            Equal(0, only.Priority);
            Equal(false, PluginCatalogService.MovePluginPriority(settings, only, -1));
            Equal(0, only.Priority);
        });

        Run("Susieプラグインの優先順位移動は順序を更新して連番へ正規化する", () =>
        {
            var settings = new PluginCatalogSettings();
            var first = new SusiePluginEntry { Path = @"C:\Plugins\first.spi", Priority = 0 };
            var middle = new SusiePluginEntry { Path = @"C:\Plugins\middle.spi", Priority = 13 };
            var last = new SusiePluginEntry { Path = @"C:\Plugins\last.spi", Priority = 20 };
            settings.Plugins.AddRange(new[] { first, middle, last });

            Equal(true, PluginCatalogService.MovePluginPriority(settings, last, -1));
            Equal("first.spi", settings.Plugins[0].FileName);
            Equal("last.spi", settings.Plugins[1].FileName);
            Equal("middle.spi", settings.Plugins[2].FileName);
            Equal(0, settings.Plugins[0].Priority);
            Equal(1, settings.Plugins[1].Priority);
            Equal(2, settings.Plugins[2].Priority);

            Equal(false, PluginCatalogService.MovePluginPriority(settings, first, -1));
            Equal(0, first.Priority);
        });

        Run("Susieプラグインの一括整理は確認済みのファイルなし登録だけを削除し、実ファイルに触れない", () =>
        {
            string temp = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext.PluginMissingCleanup." + Guid.NewGuid().ToString("N"));
            string plugins = Path.Combine(temp, "Plugins");
            Directory.CreateDirectory(plugins);
            string presentPath = Path.Combine(plugins, "present.spi");
            string staleButExistingPath = Path.Combine(plugins, "stale.sph");
            string missingPath = Path.Combine(plugins, "missing.sph");
            File.WriteAllBytes(presentPath, Array.Empty<byte>());
            File.WriteAllBytes(staleButExistingPath, Array.Empty<byte>());
            try
            {
                var settings = new PluginCatalogSettings();
                settings.RegisteredDirectories.Add(plugins);
                settings.IgnoredPluginPaths.Add(Path.Combine(plugins, "ignored.spi"));
                settings.Plugins.Add(new SusiePluginEntry
                {
                    Path = presentPath, SourceDirectory = plugins,
                    IsPresent = true, IsPresenceKnown = true, Priority = 4
                });
                settings.Plugins.Add(new SusiePluginEntry
                {
                    Path = staleButExistingPath, SourceDirectory = plugins,
                    IsPresent = false, IsPresenceKnown = true, Priority = 13
                });
                settings.Plugins.Add(new SusiePluginEntry
                {
                    Path = missingPath, SourceDirectory = plugins,
                    IsPresent = false, IsPresenceKnown = true, Priority = 20
                });

                int removed = PluginCatalogService.RemoveMissingPlugins(settings);

                Equal(1, removed);
                Equal(2, settings.Plugins.Count);
                Equal(true, settings.Plugins.Any(p => p.Path == presentPath));
                Equal(true, settings.Plugins.Any(p => p.Path == staleButExistingPath));
                Equal(0, settings.Plugins.Single(p => p.Path == presentPath).Priority);
                Equal(1, settings.Plugins.Single(p => p.Path == staleButExistingPath).Priority);
                Equal(true, File.Exists(presentPath));
                Equal(true, File.Exists(staleButExistingPath));
                Equal(true, Directory.Exists(plugins));
                Equal(1, settings.RegisteredDirectories.Count);
                Equal(1, settings.IgnoredPluginPaths.Count);
            }
            finally
            {
                Directory.Delete(temp, true);
            }
        });

        Run("Susieプラグインの存在確認は未接続フォルダーをファイルなしと誤認せず一括整理対象から除外する", () =>
        {
            string temp = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext.PluginUnavailableRoot." + Guid.NewGuid().ToString("N"));
            string appBase = Path.Combine(temp, "app");
            string external = Path.Combine(temp, "external");
            Directory.CreateDirectory(Path.Combine(appBase, "Plugins"));
            Directory.CreateDirectory(external);
            string pluginPath = Path.Combine(external, "external.spi");
            File.WriteAllBytes(pluginPath, Array.Empty<byte>());
            try
            {
                var settings = new PluginCatalogSettings();
                PluginCatalogService.RegisterDirectory(settings, external);
                var catalog = new PluginCatalogService(appBase);
                catalog.Refresh(settings);
                Equal(true, settings.Plugins.Single().IsPresenceKnown);
                Equal(true, settings.Plugins.Single().IsPresent);

                Directory.Delete(external, true);
                catalog.Refresh(settings);

                Equal(false, settings.Plugins.Single().IsPresenceKnown);
                Equal(true, settings.Plugins.Single().IsPresent);
                Equal("フォルダー未確認", settings.Plugins.Single().StatusLabel);
                Equal(0, PluginCatalogService.RemoveMissingPlugins(settings));
                Equal(1, settings.Plugins.Count);
            }
            finally
            {
                Directory.Delete(temp, true);
            }
        });

        Run("Susieプラグインの削除済みファイルは親フォルダーの正常走査後にだけファイルなしと判定する", () =>
        {
            string temp = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext.PluginMissingDetection." + Guid.NewGuid().ToString("N"));
            string appBase = Path.Combine(temp, "app");
            string appPlugins = Path.Combine(appBase, "Plugins");
            Directory.CreateDirectory(appPlugins);
            string deletedPath = Path.Combine(appPlugins, "deleted.spi");
            try
            {
                var settings = new PluginCatalogSettings();
                settings.Plugins.Add(new SusiePluginEntry
                {
                    Path = deletedPath, SourceDirectory = appPlugins,
                    IsPresent = true, IsPresenceKnown = true
                });
                new PluginCatalogService(appBase).Refresh(settings);

                Equal(false, settings.Plugins.Single().IsPresent);
                Equal(true, settings.Plugins.Single().IsPresenceKnown);
                Equal("ファイルなし", settings.Plugins.Single().StatusLabel);
                Equal(1, PluginCatalogService.RemoveMissingPlugins(settings));
                Equal(0, settings.Plugins.Count);
            }
            finally
            {
                Directory.Delete(temp, true);
            }
        });

        Run("Susieプラグイン設定は原子的に保存し既存バックアップを維持", () =>
        {
            string temp = Path.Combine(Path.GetTempPath(), "MangaMeeyaNext.PluginSettingsSave." + Guid.NewGuid().ToString("N"));
            string file = Path.Combine(temp, "plugins.json");
            Directory.CreateDirectory(temp);
            try
            {
                var settings = new PluginCatalogSettings();
                settings.RegisteredDirectories.Add(@"C:\Plugins\Old");
                settings.Save(file);
                string original = File.ReadAllText(file);

                settings.RegisteredDirectories.Add(@"D:\Plugins\New");
                settings.Save(file);

                string saved = File.ReadAllText(file);
                using var savedDocument = System.Text.Json.JsonDocument.Parse(saved);
                bool containsNewDirectory = savedDocument.RootElement
                    .GetProperty("RegisteredDirectories")
                    .EnumerateArray()
                    .Any(entry => entry.GetString() == @"D:\Plugins\New");
                Equal(true, containsNewDirectory);
                Equal(original, File.ReadAllText(file + ".bak"));
                Equal(2, Directory.GetFiles(temp).Length);
                Equal(2, savedDocument.RootElement
                    .GetProperty("RegisteredDirectories").GetArrayLength());
            }
            finally
            {
                Directory.Delete(temp, true);
            }
        });

        Run("単ページ表示は常に1枚", () =>
            Equal(3, End(6, 3, false, false)));

        Run("表紙単独の次から通常見開き", () =>
        {
            Equal(0, End(5, 0, true, true));
            Equal(2, End(5, 1, true, true));
            Equal(4, End(5, 3, true, true));
        });

        Run("表紙単独を無効にすると先頭から見開き", () =>
            Equal(1, End(4, 0, true, false)));

        Run("横長の結合見開き画像は単独", () =>
            Equal(2, End(5, 2, true, false, 2)));

        Run("横長画像の直前2ページは通常の見開き", () =>
        {
            Equal(1, End(5, 0, true, false, 4));
            Equal(3, End(5, 2, true, false, 4));
            Equal(false, DisplayLayoutPlanner.IsSinglePageDisplay(5, 2, true, false, IsLandscape(4)));
            Equal(false, DisplayLayoutPlanner.IsSinglePageDisplay(5, 3, true, false, IsLandscape(4)));
        });

        Run("横長画像だけを単独表示してページ送りする", () =>
        {
            Equal(4, End(5, 4, true, false, 4));
            Equal(true, DisplayLayoutPlanner.IsSinglePageDisplay(5, 4, true, false, IsLandscape(4)));
            Equal(2, DisplayLayoutPlanner.FindNextStartIndex(5, 0, true, false, IsLandscape(4)));
            Equal(4, DisplayLayoutPlanner.FindNextStartIndex(5, 2, true, false, IsLandscape(4)));
            Equal(2, DisplayLayoutPlanner.FindPreviousStartIndex(5, 4, true, false, IsLandscape(4)));
        });

        Run("奇数枚の末尾は空白を伴う見開きレイアウト", () =>
        {
            Equal(4, End(5, 4, true, false));
            Equal(false, DisplayLayoutPlanner.IsSinglePageDisplay(5, 4, true, false, _ => false));
        });

        Run("縦長の表紙は空白付きの見開き、横長と1枚だけの表紙は単ページ", () =>
        {
            Equal(false, DisplayLayoutPlanner.IsSinglePageDisplay(5, 0, true, true, _ => false));
            Equal(true, DisplayLayoutPlanner.IsSinglePageDisplay(1, 0, true, true, _ => false));
            Equal(true, DisplayLayoutPlanner.IsSinglePageDisplay(5, 2, true, false, IsLandscape(2)));
            Equal(false, DisplayLayoutPlanner.IsSinglePageDisplay(5, 1, true, false, IsLandscape(2)));
            Equal(false, DisplayLayoutPlanner.IsSinglePageDisplay(5, 1, true, false, _ => false));
        });

        Run("見開き中のページ指定は表示単位先頭へ正規化", () =>
        {
            Equal(0, Normalize(5, 1, true, false));
            Equal(2, Normalize(5, 3, true, false));
            Equal(4, Normalize(5, 4, true, false));
        });

        Run("横長ページを含むページ指定の正規化", () =>
        {
            Equal(0, Normalize(5, 1, true, false, 2));
            Equal(2, Normalize(5, 2, true, false, 2));
            Equal(3, Normalize(5, 4, true, false, 2));
        });

        Run("前後移動は表示単位を飛ばさない", () =>
        {
            Equal(2, DisplayLayoutPlanner.FindNextStartIndex(6, 0, true, false, _ => false));
            Equal(0, DisplayLayoutPlanner.FindPreviousStartIndex(6, 2, true, false, _ => false));
        });

        Run("前ページ検索は全横長パターンの有効な表示位置で正しい", () =>
        {
            for (int count = 1; count <= 8; count++)
            {
                for (int mask = 0; mask < (1 << count); mask++)
                {
                    foreach (bool coverAlone in new[] { false, true })
                    {
                        bool IsWide(int page) => (mask & (1 << page)) != 0;
                        var starts = new List<int>();
                        int index = 0;
                        while (index < count)
                        {
                            starts.Add(index);
                            int end = DisplayLayoutPlanner.GetDisplayEndIndex(
                                count, index, true, coverAlone, IsWide);
                            index = Math.Max(index + 1, end + 1);
                        }

                        for (int i = 1; i < starts.Count; i++)
                        {
                            Equal(starts[i - 1],
                                DisplayLayoutPlanner.FindPreviousStartIndex(
                                    count, starts[i], true, coverAlone, IsWide));
                        }
                    }
                }
            }
        });

        Run("見開きレイアウトの全横長パターンでページ指定と前後移動が整合する", () =>
        {
            for (int count = 1; count <= 8; count++)
            {
                for (int mask = 0; mask < (1 << count); mask++)
                {
                    foreach (bool coverAlone in new[] { false, true })
                    {
                        bool IsWide(int page) => (mask & (1 << page)) != 0;
                        var starts = new List<int>();
                        int index = 0;
                        while (index < count)
                        {
                            starts.Add(index);
                            int end = DisplayLayoutPlanner.GetDisplayEndIndex(
                                count, index, true, coverAlone, IsWide);
                            Equal(true, end >= index && end < count);
                            Equal(coverAlone && count == 1 || IsWide(index),
                                DisplayLayoutPlanner.IsSinglePageDisplay(
                                    count, index, true, coverAlone, IsWide));

                            for (int page = index; page <= end; page++)
                            {
                                Equal(index, DisplayLayoutPlanner.NormalizeStartIndex(
                                    count, page, true, coverAlone, IsWide));
                            }

                            index = end + 1;
                        }

                        Equal(starts[^1], DisplayLayoutPlanner.FindLastStartIndex(
                            count, true, coverAlone, IsWide));

                        for (int i = 0; i < starts.Count; i++)
                        {
                            int expectedPrevious = i == 0 ? -1 : starts[i - 1];
                            int expectedNext = i + 1 == starts.Count ? -1 : starts[i + 1];
                            Equal(expectedPrevious, DisplayLayoutPlanner.FindPreviousStartIndex(
                                count, starts[i], true, coverAlone, IsWide));
                            Equal(expectedNext, DisplayLayoutPlanner.FindNextStartIndex(
                                count, starts[i], true, coverAlone, IsWide));
                        }
                    }
                }
            }
        });

        Run("固定移動・小中大は混在見開きの表示単位数で移動する", () =>
        {
            const int pageCount = 12;
            bool IsWide(int page) => page is 4 or 8;
            var settings = new AppSettings();

            int Move(int startIndex, int units, int direction)
            {
                int current = startIndex;
                for (int i = 0; i < units; i++)
                {
                    int next = direction > 0
                        ? DisplayLayoutPlanner.FindNextStartIndex(
                            pageCount, current, true, true, IsWide)
                        : DisplayLayoutPlanner.FindPreviousStartIndex(
                            pageCount, current, true, true, IsWide);
                    if (next < 0)
                        break;
                    current = next;
                }

                return current;
            }

            // 表示開始位置は 0(表紙), 1, 3, 4(横長), 5, 7, 8(横長), 9, 11(奇数末尾)。
            Equal(1, Move(0, settings.FixedMoveSmallPages, 1));
            Equal(7, Move(0, settings.FixedMoveMediumPages, 1));
            Equal(11, Move(0, settings.FixedMoveLargePages, 1));
            Equal(9, Move(11, settings.FixedMoveSmallPages, -1));
            Equal(4, Move(11, settings.FixedMoveMediumPages, -1));
            Equal(0, Move(11, settings.FixedMoveLargePages, -1));

            // 先頭/末尾では残りの移動量を消費せず、その場で停止する。
            Equal(0, Move(0, settings.FixedMoveSmallPages, -1));
            Equal(11, Move(11, settings.FixedMoveSmallPages, 1));
        });

        Run("最後の表示単位を検索", () =>
            Equal(4, DisplayLayoutPlanner.FindLastStartIndex(5, true, false, _ => false)));

        Run("空一覧・範囲外を安全に処理", () =>
        {
            Equal(-1, DisplayLayoutPlanner.FindLastStartIndex(0, true, false, _ => false));
            Equal(-1, Normalize(0, 0, true, false));
            Equal(0, Normalize(3, -10, false, false));
            Equal(2, Normalize(3, 99, false, false));
        });

        Run("サムネイルは縦横比を維持して指定枠へ縮小", () =>
        {
            var source = BitmapSource.Create(
                400, 200, 96, 96, PixelFormats.Bgra32, null,
                new byte[400 * 200 * 4], 400 * 4);
            BitmapSource thumbnail = ThumbnailImageProcessor.CreateThumbnail(source, 100, 100);
            Equal(100, thumbnail.PixelWidth);
            Equal(50, thumbnail.PixelHeight);
            Equal(true, thumbnail.IsFrozen);
        });

        Run("サムネイルは小さい画像を拡大しない", () =>
        {
            var source = BitmapSource.Create(
                20, 10, 96, 96, PixelFormats.Bgra32, null,
                new byte[20 * 10 * 4], 20 * 4);
            BitmapSource thumbnail = ThumbnailImageProcessor.CreateThumbnail(source, 100, 100);
            Equal(20, thumbnail.PixelWidth);
            Equal(10, thumbnail.PixelHeight);
        });

        Run("サムネイルの不正な表示枠を拒否", () =>
        {
            var source = BitmapSource.Create(
                2, 2, 96, 96, PixelFormats.Bgra32, null,
                new byte[16], 8);
            bool rejected = false;
            try { ThumbnailImageProcessor.CreateThumbnail(source, 0, 100); }
            catch (ArgumentOutOfRangeException) { rejected = true; }
            Equal(true, rejected);
        });

        Run("指定した書庫のキャッシュだけを解放しピン留めも解除", async () =>
        {
            using var cache = new ImageCacheService(128);
            static BitmapSource CreateFrozenImage()
            {
                var bitmap = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                bitmap.Freeze();
                return bitmap;
            }

            const string oldArchiveKey = "archive://retired-book/0";
            const string activeArchiveKey = "archive://active-book/0";
            await cache.GetDecodedAsync(oldArchiveKey, _ => Task.FromResult(CreateFrozenImage()));
            await cache.GetDecodedAsync(activeArchiveKey, _ => Task.FromResult(CreateFrozenImage()));
            cache.SetPinnedKeys(new[]
            {
                oldArchiveKey,
                activeArchiveKey,
                "archive://not-cached/0"
            });
            Equal(3, cache.PinnedKeyCount);
            Equal(2, cache.PinnedImageCount);
            Equal(32L, cache.PinnedBytes);

            cache.RemoveCachedKeys(new[] { oldArchiveKey });
            Equal(2, cache.PinnedKeyCount);
            Equal(1, cache.PinnedImageCount);
            Equal(16L, cache.PinnedBytes);
            Equal(false, cache.IsCachedKey(oldArchiveKey));
            Equal(true, cache.IsCachedKey(activeArchiveKey));
            Equal(16L, cache.CurrentBytes);
            Equal(2, cache.PinnedKeyCount);
            Equal(1, cache.PinnedImageCount);
            Equal(16L, cache.PinnedBytes);

            // 旧キーが再登録された場合も、以前のピン留め状態を引き継がずLRU対象になる。
            await cache.GetDecodedAsync(oldArchiveKey, _ => Task.FromResult(CreateFrozenImage()));
            cache.SetBudget(16);
            Equal(false, cache.IsCachedKey(oldArchiveKey));
            Equal(true, cache.IsCachedKey(activeArchiveKey));
            Equal(16L, cache.CurrentBytes);
            Equal(2, cache.PinnedKeyCount);
            Equal(1, cache.PinnedImageCount);
            Equal(16L, cache.PinnedBytes);
        });

        Run("LRUは最近使われていない画像から解放", () =>
        {
            var cache = new WeightedLruCache<string, string>(10, StringComparer.OrdinalIgnoreCase);
            cache.Add("a", "A", 4);
            cache.Add("b", "B", 4);
            cache.TryGet("a", out _);
            cache.Add("c", "C", 4);
            Equal(false, cache.TryGet("b", out _));
            Equal(true, cache.TryGet("a", out _));
            Equal(true, cache.TryGet("c", out _));
            Equal(8L, cache.CurrentWeight);
        });

        Run("ピン留め画像は容量超過時も保持", () =>
        {
            var cache = new WeightedLruCache<string, string>(10);
            cache.Add("visible", "V", 8);
            cache.SetPinnedKeys(new[] { "visible" });
            Equal(false, cache.Add("next", "N", 4));
            Equal(true, cache.TryGet("visible", out _));
            Equal(8L, cache.CurrentWeight);
        });

        Run("キャッシュ容量の拡大後は新しい上限で画像を登録", () =>
        {
            var cache = new WeightedLruCache<string, string>(8);
            cache.SetCapacity(32);
            Equal(true, cache.Add("expanded", "image", 16));
            Equal(32L, cache.Capacity);
            Equal(16L, cache.CurrentWeight);
        });

        Run("キャッシュ容量の参照・更新・登録を並行しても整合性を維持", () =>
        {
            var cache = new WeightedLruCache<int, int>(64);
            Parallel.For(0, 8, worker =>
            {
                for (int i = 0; i < 2000; i++)
                {
                    cache.SetCapacity((i + worker) % 2 == 0 ? 64 : 128);
                    _ = cache.Capacity;
                    cache.Add(worker * 2000 + i, i, 1);
                }
            });

            cache.SetCapacity(256);
            Equal(256L, cache.Capacity);
            Equal(true, cache.CurrentWeight <= cache.Capacity);
        });

        await RunAsync("書庫内画像キーも表示中キャッシュとしてピン留め", async () =>
        {
            using var cache = new ImageCacheService(16);
            static BitmapSource CreateImage()
            {
                var bitmap = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                bitmap.Freeze();
                return bitmap;
            }

            const string visibleArchiveKey = "archive://book/0";
            const string nextArchiveKey = "archive://book/1";
            await cache.GetDecodedAsync(
                visibleArchiveKey, _ => Task.FromResult(CreateImage()));
            cache.SetPinnedPaths(new[] { visibleArchiveKey });

            await cache.GetDecodedAsync(
                nextArchiveKey, _ => Task.FromResult(CreateImage()));

            Equal(true, cache.IsCachedKey(visibleArchiveKey));
            Equal(false, cache.IsCachedKey(nextArchiveKey));
        });

        await RunAsync("書庫切替時の待機は対象書庫の読み込みだけを待つ", async () =>
        {
            using var cache = new ImageCacheService(1024);
            var archiveStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var unrelatedStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseArchive = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseUnrelated = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);

            static BitmapSource CreateFrozenImage()
            {
                var bitmap = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                bitmap.Freeze();
                return bitmap;
            }

            Task<BitmapSource> archiveLoad = cache.GetDecodedAsync(
                "archive://old-book/0",
                _ =>
                {
                    archiveStarted.TrySetResult(true);
                    return releaseArchive.Task;
                });
            Task<BitmapSource> unrelatedLoad = cache.GetDecodedAsync(
                "C:\\unrelated\\page.png",
                _ =>
                {
                    unrelatedStarted.TrySetResult(true);
                    return releaseUnrelated.Task;
                });

            await Task.WhenAll(archiveStarted.Task, unrelatedStarted.Task)
                .WaitAsync(TimeSpan.FromSeconds(5));
            Equal(2, cache.InflightCount);

            Task scopedWait = cache.WaitForPendingLoadsAsync(new[] { "archive://old-book/0" });
            Equal(false, scopedWait.IsCompleted);

            releaseArchive.SetResult(CreateFrozenImage());
            await scopedWait.WaitAsync(TimeSpan.FromSeconds(5));
            cache.RemoveCachedKeys(new[] { "archive://old-book/0" });
            Equal(false, cache.IsCachedKey("archive://old-book/0"));
            Equal(false, unrelatedLoad.IsCompleted);

            releaseUnrelated.SetResult(CreateFrozenImage());
            await Task.WhenAll(archiveLoad, unrelatedLoad).WaitAsync(TimeSpan.FromSeconds(5));
        });

        await RunAsync("待機者がいなくなった先読みはデコード枠待機中にキャンセル", async () =>
        {
            using var cache = new ImageCacheService(1024);
            static BitmapSource CreateFrozenImage()
            {
                var bitmap = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                bitmap.Freeze();
                return bitmap;
            }

            var firstStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var secondStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseFirst = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseSecond = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);

            Task<BitmapSource> first = cache.GetDecodedAsync(
                "blocker-1",
                async _ =>
                {
                    firstStarted.TrySetResult(true);
                    return await releaseFirst.Task;
                });
            Task<BitmapSource> second = cache.GetDecodedAsync(
                "blocker-2",
                async _ =>
                {
                    secondStarted.TrySetResult(true);
                    return await releaseSecond.Task;
                });
            await Task.WhenAll(firstStarted.Task, secondStarted.Task)
                .WaitAsync(TimeSpan.FromSeconds(5));

            int stalePrefetchDecodeCount = 0;
            using var prefetchCancellation = new CancellationTokenSource();
            Task<BitmapSource> stalePrefetch = cache.GetDecodedAsync(
                "stale-prefetch",
                _ =>
                {
                    Interlocked.Increment(ref stalePrefetchDecodeCount);
                    return Task.FromResult(CreateFrozenImage());
                },
                prefetchCancellation.Token);

            prefetchCancellation.Cancel();
            bool canceled = false;
            try { await stalePrefetch; }
            catch (OperationCanceledException) { canceled = true; }
            Equal(true, canceled);

            Task<BitmapSource> visible = cache.GetDecodedAsync(
                "new-visible-page",
                _ => Task.FromResult(CreateFrozenImage()));

            releaseFirst.SetResult(CreateFrozenImage());
            releaseSecond.SetResult(CreateFrozenImage());
            await Task.WhenAll(first, second, visible).WaitAsync(TimeSpan.FromSeconds(5));
            Equal(0, stalePrefetchDecodeCount);
        });

        await RunAsync("キャンセル済みでも実行中の書庫読み込みは終了待機で追跡", async () =>
        {
            using var cache = new ImageCacheService(1024);
            static BitmapSource CreateFrozenImage()
            {
                var bitmap = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                bitmap.Freeze();
                return bitmap;
            }

            var decodeStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseDecode = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            using var cancellation = new CancellationTokenSource();

            Task<BitmapSource> prefetch = cache.GetDecodedAsync(
                "archive://retiring-book/0",
                async _ =>
                {
                    decodeStarted.TrySetResult(true);
                    // このテスト用デコーダーはキャンセルを無視し、書庫ストリームの保持を模擬する。
                    return await releaseDecode.Task;
                },
                cancellation.Token);
            await decodeStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

            cancellation.Cancel();
            bool canceled = false;
            try { await prefetch; }
            catch (OperationCanceledException) { canceled = true; }
            Equal(true, canceled);

            Task retirementWait = cache.WaitForPendingLoadsAsync(
                new[] { "archive://retiring-book/0" });
            await Task.Yield();
            Equal(false, retirementWait.IsCompleted);

            releaseDecode.SetResult(CreateFrozenImage());
            await retirementWait.WaitAsync(TimeSpan.FromSeconds(5));
            // デコーダーがキャンセルを無視して完了しても、待機者のいない画像は登録しない。
            Equal(false, cache.IsCachedKey("archive://retiring-book/0"));
        });

        await RunAsync("表示要求が共有している先読みは表示完了まで継続", async () =>
        {
            using var cache = new ImageCacheService(1024);
            static BitmapSource CreateFrozenImage()
            {
                var bitmap = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                bitmap.Freeze();
                return bitmap;
            }

            var decodeStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseDecode = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            int decodeCount = 0;
            using var prefetchCancellation = new CancellationTokenSource();

            Task<BitmapSource> prefetch = cache.GetDecodedAsync(
                "shared-page",
                async _ =>
                {
                    Interlocked.Increment(ref decodeCount);
                    decodeStarted.TrySetResult(true);
                    return await releaseDecode.Task;
                },
                prefetchCancellation.Token);
            await decodeStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

            Task<BitmapSource> display =
                PrefetchPromotionCoordinator.StartDisplayAndCancelPrefetch(
                    () => cache.GetDecodedAsync(
                        "shared-page",
                        _ =>
                        {
                            Interlocked.Increment(ref decodeCount);
                            return Task.FromResult(CreateFrozenImage());
                        }),
                    () => prefetchCancellation.Cancel());
            bool prefetchCanceled = false;
            try { await prefetch; }
            catch (OperationCanceledException) { prefetchCanceled = true; }
            Equal(true, prefetchCanceled);

            releaseDecode.SetResult(CreateFrozenImage());
            BitmapSource displayed = await display.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, displayed.IsFrozen);
            Equal(1, decodeCount);
        });

        Run("容量縮小時はピン留め以外を解放", () =>
        {
            var cache = new WeightedLruCache<string, string>(20);
            cache.Add("pinned", "P", 8);
            cache.Add("old", "O", 8);
            cache.SetPinnedKeys(new[] { "pinned" });
            cache.SetCapacity(10);
            Equal(true, cache.TryGet("pinned", out _));
            Equal(false, cache.TryGet("old", out _));
            Equal(8L, cache.CurrentWeight);
        });

        Run("先読み・キャッシュ設定の範囲外値を安全な既定範囲へ補正", () =>
        {
            var settings = new AppSettings
            {
                CacheMemoryPercent = double.NaN,
                CacheLimitMegabytes = 999999,
                PrefetchForwardPages = -5,
                PrefetchBackwardPages = 999
            };
            settings.Normalize();
            Equal(20.0, settings.CacheMemoryPercent);
            Equal(65536, settings.CacheLimitMegabytes);
            Equal(0, settings.PrefetchForwardPages);
            Equal(100, settings.PrefetchBackwardPages);
        });

        Run("キャッシュ容量は物理メモリ割合で算出", () =>
        {
            var settings = new AppSettings { CacheMemoryPercent = 20 };
            Equal(2L * 1024 * 1024 * 1024,
                CacheBudgetCalculator.ResolveBytes(settings, 10UL * 1024 * 1024 * 1024));
        });

        Run("固定MB指定は物理メモリ割合より優先", () =>
        {
            var settings = new AppSettings
            {
                UseFixedCacheLimit = true,
                CacheLimitMegabytes = 768,
                CacheMemoryPercent = 20
            };
            Equal(768L * 1024 * 1024,
                CacheBudgetCalculator.ResolveBytes(settings, 64UL * 1024 * 1024 * 1024));
        });

        Run("割合指定のキャッシュ上限を安全に制限", () =>
        {
            var settings = new AppSettings { CacheMemoryPercent = 80 };
            Equal(4L * 1024 * 1024 * 1024,
                CacheBudgetCalculator.ResolveBytes(settings, 128UL * 1024 * 1024 * 1024));
        });

        await RunAsync("画像キャッシュ破棄後はキャッシュ済み・新規キーの読み込みを拒否", async () =>
        {
            using var cache = new ImageCacheService(1024);
            var bitmap = BitmapSource.Create(
                2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
            bitmap.Freeze();
            await cache.GetDecodedAsync("cached-before-dispose", _ => Task.FromResult<BitmapSource>(bitmap));

            cache.Dispose();
            int decodeCount = 0;
            foreach (string key in new[] { "cached-before-dispose", "new-after-dispose" })
            {
                bool rejected = false;
                try
                {
                    await cache.GetDecodedAsync(key, _ =>
                    {
                        Interlocked.Increment(ref decodeCount);
                        return Task.FromResult<BitmapSource>(bitmap);
                    });
                }
                catch (ObjectDisposedException) { rejected = true; }
                Equal(true, rejected);
            }
            Equal(0, decodeCount);
        });

        await RunAsync("WPF画像デコードはフリーズ済み画像を返しファイルをロックしない", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-cache-{Guid.NewGuid():N}.png");
            try
            {
                var source = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null,
                    new byte[16], 8);
                var encoder = new PngBitmapEncoder();
                encoder.Frames.Add(BitmapFrame.Create(source));
                using (var output = new FileStream(path, FileMode.CreateNew, FileAccess.Write))
                    encoder.Save(output);

                using var cache = new ImageCacheService(1024 * 1024);
                BitmapSource[] loaded = await Task.WhenAll(
                    cache.GetAsync(path), cache.GetAsync(path));

                Equal(true, ReferenceEquals(loaded[0], loaded[1]));
                Equal(true, loaded[0].IsFrozen);
                Equal(2, loaded[0].PixelWidth);
                Equal(16L, cache.CurrentBytes);

                // デコード後に元ファイルを削除できることを確認する。
                File.Delete(path);
                Equal(false, File.Exists(path));
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("破損画像のデコード失敗を呼び出し元へ返す", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-invalid-{Guid.NewGuid():N}.png");
            try
            {
                await File.WriteAllBytesAsync(path, new byte[] { 1, 2, 3, 4, 5, 6 });
                using var cache = new ImageCacheService(1024 * 1024);
                bool failed = false;
                try
                {
                    await cache.GetAsync(path);
                }
                catch
                {
                    failed = true;
                }
                Equal(true, failed);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });


        await RunAsync("書庫画像エントリの自然順ソートは安定し、元のインデックスを保持する", () =>
        {
            var entries = new[]
            {
                new ArchiveImageEntry(0, "page10.jpg", "page10.jpg", 1, false, true),
                new ArchiveImageEntry(1, "page2.jpg", "page2.jpg", 1, false, true),
                new ArchiveImageEntry(2, "Page2.jpg", "Page2.jpg", 1, false, true),
                new ArchiveImageEntry(3, "page1.jpg", "page1.jpg", 1, false, true)
            };
            ArchiveImageEntry[] sorted = ArchiveImageEntrySorter.Sort(
                entries, MainWindow.NaturalFileNameComparer.Instance);
            Equal(3, sorted[0].Index);
            Equal(1, sorted[1].Index);
            Equal(2, sorted[2].Index);
            Equal(0, sorted[3].Index);
            return Task.CompletedTask;
        });

        await RunAsync("大量書庫エントリのソート途中キャンセルを検出する", () =>
        {
            const int count = 4096;
            var entries = Enumerable.Range(0, count)
                .Select(i => new ArchiveImageEntry(
                    i, $"page-{count - i:D5}.jpg", $"page-{count - i:D5}.jpg", 1, false, true))
                .ToArray();
            using var cancellation = new CancellationTokenSource();
            int comparisons = 0;
            var comparer = Comparer<string>.Create((left, right) =>
            {
                if (Interlocked.Increment(ref comparisons) == 1)
                    cancellation.Cancel();
                return StringComparer.Ordinal.Compare(left, right);
            });

            bool wasCancelled = false;
            try { _ = ArchiveImageEntrySorter.Sort(entries, comparer, cancellation.Token); }
            catch (OperationCanceledException) { wasCancelled = true; }
            Equal(true, wasCancelled);
            Equal(true, comparisons > 0);
            return Task.CompletedTask;
        });

        await RunAsync("ZIP書庫から対応画像だけを格納順で列挙", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-{Guid.NewGuid():N}.zip");
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    foreach (string name in new[] { "chapter/page10.jpg", "notes.txt", "chapter/page2.png" })
                    {
                        var entry = zip.CreateEntry(name);
                        await using var stream = entry.Open();
                        await stream.WriteAsync(new byte[] { 1, 2, 3, 4 });
                    }
                }

                using var collection = ArchiveImageCollection.Open(path);
                Equal(2, collection.Images.Count);
                Equal("chapter/page10.jpg", collection.Images[0].EntryPath);
                Equal("page10.jpg", collection.Images[0].DisplayName);
                Equal("chapter/page2.png", collection.Images[1].EntryPath);
                Equal(4L, collection.Images[0].UncompressedSize);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("RAR5書庫から画像エントリを列挙・展開しヘッダー寸法を取得", async () =>
        {
            byte[] imageBytes = CreateTinyPngBytes();
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-rar5-{Guid.NewGuid():N}.rar");
            try
            {
                await File.WriteAllBytesAsync(path, RarTestArchiveBuilder.Create(
                    ("chapter/page1.png", imageBytes),
                    ("notes.txt", new byte[] { 1, 2, 3 })));

                using var collection = ArchiveImageCollection.Open(path);
                Equal(1, collection.Images.Count);
                Equal(Path.Combine("chapter", "page1.png"), collection.Images[0].EntryPath);
                Equal((long)imageBytes.Length, collection.Images[0].UncompressedSize);

                using MemoryStream image = await collection.OpenImageAsync(collection.Images[0]);
                Equal(true, image.ToArray().SequenceEqual(imageBytes));

                using Stream headerStream = collection.OpenImageStream(collection.Images[0]);
                Equal(false, headerStream.CanSeek);
                Equal(new ImageDimensions(2, 2), ImageHeaderReader.TryReadDimensions(headerStream));
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        // 外部のCC0テストデータをCIで取得した場合に、WinRAR実生成の圧縮RARを検証する。
        string? realRarFixtureDirectory = Environment.GetEnvironmentVariable("MMN_REAL_RAR_FIXTURE_DIR");
        if (!string.IsNullOrWhiteSpace(realRarFixtureDirectory))
        {
            await RunAsync("WinRAR実生成RAR3の圧縮画像を列挙・ランダム読み込み", () =>
                VerifyRealRarFixtureAsync(realRarFixtureDirectory, "rar3.rar"));
            await RunAsync("WinRAR実生成RAR3 solidの画像を列挙・ランダム読み込み", () =>
                VerifyRealRarFixtureAsync(realRarFixtureDirectory, "rar3-solid.rar"));
            await RunAsync("WinRAR実生成RAR5の圧縮画像を列挙・ランダム読み込み", () =>
                VerifyRealRarFixtureAsync(realRarFixtureDirectory, "rar5.rar"));
            await RunAsync("WinRAR実生成RAR5 solidの画像を列挙・ランダム読み込み", () =>
                VerifyRealRarFixtureAsync(realRarFixtureDirectory, "rar5-solid.rar"));
        }

        await RunAsync("ZIP書庫の画像エントリを安全に読み出す", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-read-{Guid.NewGuid():N}.zip");
            byte[] expected = { 10, 20, 30, 40, 50 };
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("image.jpg");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(expected);
                }

                using var collection = ArchiveImageCollection.Open(path);
                using MemoryStream image = await collection.OpenImageAsync(collection.Images[0]);
                Equal(true, image.ToArray().SequenceEqual(expected));
                Equal(true, image.CanSeek);
                Equal(0L, image.Position);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("書庫画像の展開上限を読み込み前に検証", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-limit-{Guid.NewGuid():N}.zip");
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("large.png");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(new byte[32]);
                }

                using var collection = ArchiveImageCollection.Open(path, maximumImageBytes: 16);
                bool rejected = false;
                try { using var ignored = await collection.OpenImageAsync(collection.Images[0]); }
                catch (InvalidDataException) { rejected = true; }
                Equal(true, rejected);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("書庫画像読み込みはキャンセルを尊重", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-cancel-{Guid.NewGuid():N}.zip");
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("image.png");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(new byte[] { 1 });
                }

                using var collection = ArchiveImageCollection.Open(path);
                using var cts = new CancellationTokenSource();
                cts.Cancel();
                bool cancelled = false;
                try { using var ignored = await collection.OpenImageAsync(collection.Images[0], cts.Token); }
                catch (OperationCanceledException) { cancelled = true; }
                Equal(true, cancelled);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("書庫退役完了後に実ファイルを直ちに名前変更・削除できる", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-retirement-{Guid.NewGuid():N}.zip");
            string renamedPath = path + ".retired";
            ArchiveImageCollection? collection = null;
            Stream? decodeStream = null;
            Stream? headerStream = null;
            var waitStarted = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseRetirement = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("image.png");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(new byte[] { 1, 2, 3, 4 });
                }

                collection = ArchiveImageCollection.Open(path);
                decodeStream = collection.OpenImageDecodeStream(collection.Images[0]);
                headerStream = collection.OpenImageStream(collection.Images[0]);

                Task retirement = ArchiveDisposalCoordinator.DisposeAfterPendingLoadsAsync(
                    async () =>
                    {
                        waitStarted.TrySetResult();
                        await releaseRetirement.Task.ConfigureAwait(false);
                    },
                    collection.Dispose);

                await waitStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
                Equal(false, retirement.IsCompleted);

                // 実際の書庫ストリームのリースを解放してから退役処理を完了させる。
                decodeStream.Dispose();
                decodeStream = null;
                headerStream.Dispose();
                headerStream = null;
                releaseRetirement.SetResult();
                await retirement.WaitAsync(TimeSpan.FromSeconds(5));

                File.Move(path, renamedPath);
                Equal(true, File.Exists(renamedPath));
                File.Delete(renamedPath);
                Equal(false, File.Exists(renamedPath));
                Equal(false, File.Exists(path));
            }
            finally
            {
                releaseRetirement.TrySetResult();
                decodeStream?.Dispose();
                headerStream?.Dispose();
                collection?.Dispose();
                if (File.Exists(path)) File.Delete(path);
                if (File.Exists(renamedPath)) File.Delete(renamedPath);
            }
        });

        Run("対応書庫拡張子を限定", () =>
        {
            Equal(true, ArchiveImageCollection.IsSupportedArchive("book.ZIP"));
            Equal(true, ArchiveImageCollection.IsSupportedArchive("book.rar"));
            Equal(false, ArchiveImageCollection.IsSupportedArchive("book.7z"));
            Equal(false, ArchiveImageCollection.IsSupportedArchive("book.exe"));
        });


        await RunAsync("任意デコーダーの結果を共通画像キャッシュへ登録", async () =>
        {
            using var cache = new ImageCacheService(1024 * 1024);
            int decodeCount = 0;
            async Task<BitmapSource> Decode(CancellationToken token)
            {
                token.ThrowIfCancellationRequested();
                Interlocked.Increment(ref decodeCount);
                await Task.Yield();
                var bitmap = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                bitmap.Freeze();
                return bitmap;
            }

            BitmapSource first = await cache.GetDecodedAsync("susie-test://same-image", Decode);
            BitmapSource second = await cache.GetDecodedAsync("susie-test://same-image", Decode);
            Equal(1, decodeCount);
            Equal(true, ReferenceEquals(first, second));
            Equal(true, first.IsFrozen);
            Equal(1, cache.CachedCount);
        });


        await RunAsync("共有デコード中に一方の待機者がキャンセルしても他方は継続", async () =>
        {
            using var cache = new ImageCacheService(1024 * 1024);
            var decodeStarted = new TaskCompletionSource(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseDecode = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            int decodeCount = 0;

            async Task<BitmapSource> Decode(CancellationToken token)
            {
                Interlocked.Increment(ref decodeCount);
                decodeStarted.TrySetResult();
                return await releaseDecode.Task;
            }

            using var cancellation = new CancellationTokenSource();
            Task<BitmapSource> cancelledWaiter = cache.GetDecodedAsync(
                "shared-decode://same-image", Decode, cancellation.Token);
            await decodeStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Task<BitmapSource> remainingWaiter = cache.GetDecodedAsync(
                "shared-decode://same-image",
                _ => throw new InvalidOperationException("共有デコードが再実行されました。"));

            cancellation.Cancel();
            bool wasCancelled = false;
            try { await cancelledWaiter; }
            catch (OperationCanceledException) { wasCancelled = true; }
            Equal(true, wasCancelled);

            var bitmap = BitmapSource.Create(
                2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
            bitmap.Freeze();
            releaseDecode.SetResult(bitmap);

            BitmapSource result = await remainingWaiter.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(true, ReferenceEquals(bitmap, result));
            Equal(true, result.IsFrozen);
            Equal(1, decodeCount);
            Equal(1, cache.CachedCount);
        });

        await RunAsync("書庫画像を共通画像キャッシュ経由でデコード", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-cache-{Guid.NewGuid():N}.zip");
            byte[] pngBytes = CreateTinyPngBytes();
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("page.png");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(pngBytes);
                }

                using var collection = ArchiveImageCollection.Open(path);
                using var cache = new ImageCacheService(1024 * 1024);
                string cacheKey = $"archive://{Guid.NewGuid():N}/{collection.Images[0].EntryPath}";
                async Task<BitmapSource> DecodeEntry(CancellationToken token)
                {
                    using MemoryStream imageStream = await collection.OpenImageAsync(collection.Images[0], token);
                    if (!imageStream.TryGetBuffer(out ArraySegment<byte> segment) || segment.Array is null)
                        throw new InvalidDataException("書庫画像データのメモリ領域を取得できません。");
                    var imageData = new ReadOnlyMemory<byte>(
                        segment.Array, segment.Offset, checked((int)imageStream.Length));
                    return await ImageCacheService.DecodeMemoryAsync(imageData, token);
                }

                BitmapSource first = await cache.GetDecodedAsync(cacheKey, DecodeEntry);
                BitmapSource second = await cache.GetDecodedAsync(cacheKey, DecodeEntry);
                Equal(true, ReferenceEquals(first, second));
                Equal(true, first.IsFrozen);
                Equal(2, first.PixelWidth);
                Equal(2, first.PixelHeight);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });


        await RunAsync("書庫の非シーク可能ストリームを一時ファイル経由で正しくデコード", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-stream-{Guid.NewGuid():N}.zip");
            var fixtures = new (string Name, byte[] Bytes)[]
            {
                ("page.jpg", CreateTinyImageBytes(new JpegBitmapEncoder())),
                ("page.jpeg", CreateTinyImageBytes(new JpegBitmapEncoder())),
                ("page.png", CreateTinyPngBytes()),
                ("page.bmp", CreateTinyImageBytes(new BmpBitmapEncoder())),
                ("page.gif", CreateTinyImageBytes(new GifBitmapEncoder())),
                ("page.tif", CreateTinyImageBytes(new TiffBitmapEncoder())),
                ("page.tiff", CreateTinyImageBytes(new TiffBitmapEncoder())),
                // 拡張子と実データ形式が異なっても、内容から形式を判定する。
                ("mismatched.jpg", CreateTinyPngBytes())
            };

            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    foreach (var fixture in fixtures)
                    {
                        var entry = zip.CreateEntry(fixture.Name);
                        await using var output = entry.Open();
                        await output.WriteAsync(fixture.Bytes);
                    }
                }

                using var collection = ArchiveImageCollection.Open(path);
                var temporaryFilesBefore = Directory.GetFiles(
                    Path.GetTempPath(), "MangaMeeyaNext-decode-*.tmp")
                    .ToHashSet(StringComparer.OrdinalIgnoreCase);

                foreach (var fixture in fixtures)
                {
                    ArchiveImageEntry archiveEntry = collection.Images.Single(
                        entry => entry.EntryPath == fixture.Name);

                    // アプリ本来のArchiveEntryLeaseStreamをそのまま渡す経路を検証する。
                    using (Stream directStream = collection.OpenImageDecodeStream(archiveEntry))
                    {
                        BitmapSource directImage = ImageCacheService.DecodeStream(directStream);
                        Equal(2, directImage.PixelWidth);
                        Equal(2, directImage.PixelHeight);
                        Equal(true, directImage.IsFrozen);
                    }

                    // CanSeek=falseを明示した経路では一時ファイルへ退避し、後片付けも検証する。
                    using (Stream imageStream = collection.OpenImageDecodeStream(archiveEntry))
                    using (var nonSeekableStream = new NonSeekableReadStream(imageStream))
                    {
                        BitmapSource image = ImageCacheService.DecodeStream(nonSeekableStream);
                        Equal(2, image.PixelWidth);
                        Equal(2, image.PixelHeight);
                        Equal(true, image.IsFrozen);
                    }
                }

                string[] leftoverTemporaryFiles = Directory.GetFiles(
                    Path.GetTempPath(), "MangaMeeyaNext-decode-*.tmp")
                    .Where(file => !temporaryFilesBefore.Contains(file))
                    .ToArray();
                Equal(0, leftoverTemporaryFiles.Length);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("非Seek書庫デコードは指定フォルダーを使い一時ファイルを残さない", async () =>
        {
            string directory = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext.DecodeTempCustom.{Guid.NewGuid():N}");
            Directory.CreateDirectory(directory);
            try
            {
                using var source = new NonSeekableReadStream(new MemoryStream(CreateTinyPngBytes()));
                BitmapSource image = ImageCacheService.DecodeStream(source, temporaryDirectory: directory);
                Equal(2, image.PixelWidth);
                Equal(2, image.PixelHeight);
                Equal(0, Directory.GetFiles(directory, "MangaMeeyaNext-decode-*.tmp").Length);
            }
            finally
            {
                Directory.Delete(directory, recursive: true);
            }
        });

        await RunAsync("指定一時フォルダーが利用できない場合はOS TEMPへ黙ってフォールバックしない", async () =>
        {
            string blocker = Path.Combine(Path.GetTempPath(), $"MangaMeeyaNext.DecodeTempBlocker.{Guid.NewGuid():N}");
            File.WriteAllText(blocker, "not a directory");
            try
            {
                using var source = new NonSeekableReadStream(new MemoryStream(CreateTinyPngBytes()));
                bool failed = false;
                try
                {
                    _ = ImageCacheService.DecodeStream(source, temporaryDirectory: blocker);
                }
                catch (DecodeTemporaryStorageException)
                {
                    failed = true;
                }
                Equal(true, failed);
                Equal(true, File.Exists(blocker));
            }
            finally
            {
                File.Delete(blocker);
            }
        });

        await RunAsync("書庫退役タスクは完了直後に追跡集合から除去される", async () =>
        {
            var tracker = new ArchiveRetirementTaskTracker();
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            Task retirement = Task.Run(async () =>
            {
                started.TrySetResult();
                await release.Task;
            });
            tracker.Track(retirement);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(1, tracker.PendingCount);

            release.SetResult();
            await retirement.WaitAsync(TimeSpan.FromSeconds(5));
            bool removed = SpinWait.SpinUntil(
                () => tracker.PendingCount == 0,
                TimeSpan.FromSeconds(5));
            Equal(true, removed);
        });

        await RunAsync("書庫退役タスクは終了処理で完了を待ち新規登録を停止", async () =>
        {
            var tracker = new ArchiveRetirementTaskTracker();
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            Task retirement = Task.Run(async () =>
            {
                started.TrySetResult();
                await release.Task;
            });
            tracker.Track(retirement);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(1, tracker.PendingCount);

            Task shutdown = tracker.StopAndWaitForPendingAsync();
            await Task.Delay(25);
            Equal(false, shutdown.IsCompleted);
            release.SetResult();
            await shutdown.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(0, tracker.PendingCount);

            bool rejected = false;
            try { tracker.Track(Task.CompletedTask); }
            catch (InvalidOperationException) { rejected = true; }
            Equal(true, rejected);
        });
        await RunAsync("書庫画像のデコードストリームを閉じるまでArchive破棄を待つ", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-stream-dispose-{Guid.NewGuid():N}.zip");
            byte[] pngBytes = CreateTinyPngBytes();
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("page.png");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(pngBytes);
                }

                ArchiveImageCollection collection = ArchiveImageCollection.Open(path);
                Stream imageStream = collection.OpenImageDecodeStream(collection.Images[0]);
                collection.StopAcceptingReads();
                bool newReadRejected = false;
                try { using var ignored = collection.OpenImageDecodeStream(collection.Images[0]); }
                catch (ObjectDisposedException) { newReadRejected = true; }
                Equal(true, newReadRejected);
                Equal(true, imageStream.CanRead);
                var disposeStarted = new TaskCompletionSource(
                    TaskCreationOptions.RunContinuationsAsynchronously);
                Task disposeTask = Task.Run(() =>
                {
                    disposeStarted.TrySetResult();
                    collection.Dispose();
                });
                await disposeStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
                await Task.Delay(50);
                Equal(false, disposeTask.IsCompleted);
                imageStream.Dispose();
                await disposeTask.WaitAsync(TimeSpan.FromSeconds(5));
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("別の書庫のエントリを誤って読み込まない", async () =>
        {
            string firstPath = Path.Combine(Path.GetTempPath(), $"mangameeya-owner-a-{Guid.NewGuid():N}.zip");
            string secondPath = Path.Combine(Path.GetTempPath(), $"mangameeya-owner-b-{Guid.NewGuid():N}.zip");
            try
            {
                foreach (string path in new[] { firstPath, secondPath })
                {
                    using var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite);
                    using var zip = new System.IO.Compression.ZipArchive(
                        file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false);
                    var entry = zip.CreateEntry("same.png");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(new byte[] { 1 });
                }

                using var first = ArchiveImageCollection.Open(firstPath);
                using var second = ArchiveImageCollection.Open(secondPath);
                bool rejected = false;
                try { using var ignored = await second.OpenImageAsync(first.Images[0]); }
                catch (ArgumentException) { rejected = true; }
                Equal(true, rejected);
            }
            finally
            {
                if (File.Exists(firstPath)) File.Delete(firstPath);
                if (File.Exists(secondPath)) File.Delete(secondPath);
            }
        });

        Run("書庫画像の展開上限はメモリストリームの範囲内", () =>
        {
            bool rejected = false;
            try { using var ignored = ArchiveImageCollection.Open("invalid.zip", (long)int.MaxValue + 1); }
            catch (ArgumentOutOfRangeException) { rejected = true; }
            Equal(true, rejected);
        });


        await RunAsync("書庫ヘッダー用ストリームを閉じた後も次の読み込みが可能", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-lease-{Guid.NewGuid():N}.zip");
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    foreach (string name in new[] { "one.png", "two.png" })
                    {
                        var entry = zip.CreateEntry(name);
                        await using var stream = entry.Open();
                        await stream.WriteAsync(new byte[] { 1, 2, 3 });
                    }
                }

                using var collection = ArchiveImageCollection.Open(path);
                using (collection.OpenImageStream(collection.Images[0])) { }
                using MemoryStream next = await collection.OpenImageAsync(collection.Images[1]);
                Equal(3L, next.Length);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });


        await RunAsync("書庫破棄開始後は新規ヘッダー読み取りを拒否し既存リースの解放を待つ", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-dispose-gate-{Guid.NewGuid():N}.zip");
            ArchiveImageCollection? collection = null;
            Stream? activeLease = null;
            Task? disposal = null;
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("page.png");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(new byte[] { 1, 2, 3 });
                }

                collection = ArchiveImageCollection.Open(path);
                activeLease = collection.OpenImageStream(collection.Images[0]);
                disposal = Task.Run(collection.Dispose);

                bool newReadRejected = false;
                DateTime deadline = DateTime.UtcNow.AddSeconds(5);
                while (DateTime.UtcNow < deadline && !newReadRejected)
                {
                    using var cancellation = new CancellationTokenSource(TimeSpan.FromMilliseconds(20));
                    try
                    {
                        using Stream unexpected = collection.OpenImageStream(
                            collection.Images[0], cancellation.Token);
                    }
                    catch (ObjectDisposedException)
                    {
                        newReadRejected = true;
                    }
                    catch (OperationCanceledException)
                    {
                        // Disposeが破棄状態を公開する前は、既存リースのゲート待ちでタイムアウトする。
                    }
                    if (!newReadRejected) await Task.Delay(10);
                }

                Equal(true, newReadRejected);
                Equal(false, disposal.IsCompleted);
                activeLease.Dispose();
                activeLease = null;
                await disposal.WaitAsync(TimeSpan.FromSeconds(5));

                bool rejectedAfterDispose = false;
                try
                {
                    using Stream ignored = collection.OpenImageStream(collection.Images[0]);
                }
                catch (ObjectDisposedException) { rejectedAfterDispose = true; }
                Equal(true, rejectedAfterDispose);
            }
            finally
            {
                activeLease?.Dispose();
                if (disposal is not null)
                    await disposal.WaitAsync(TimeSpan.FromSeconds(5));
                else
                    collection?.Dispose();
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("書庫ヘッダー読み取りのゲート待機をキャンセルできる", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-header-gate-cancel-{Guid.NewGuid():N}.zip");
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    foreach (string name in new[] { "one.png", "two.png" })
                    {
                        var entry = zip.CreateEntry(name);
                        await using var stream = entry.Open();
                        await stream.WriteAsync(new byte[] { 1, 2, 3 });
                    }
                }

                using var collection = ArchiveImageCollection.Open(path);
                using Stream firstLease = collection.OpenImageStream(collection.Images[0]);
                using var cancellation = new CancellationTokenSource();
                Task<Stream> waiting = Task.Run(() =>
                    collection.OpenImageStream(collection.Images[1], cancellation.Token));
                await Task.Delay(50);
                cancellation.Cancel();

                bool cancelled = false;
                try
                {
                    using Stream ignored = await waiting.WaitAsync(TimeSpan.FromSeconds(5));
                }
                catch (OperationCanceledException) { cancelled = true; }
                Equal(true, cancelled);

                firstLease.Dispose();
                using Stream nextLease = collection.OpenImageStream(collection.Images[1]);
                Equal(true, nextLease.CanRead);
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("書庫ヘッダー判定と画像展開が独立して進行する", async () =>
        {
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-independent-{Guid.NewGuid():N}.zip");
            byte[] pngBytes = CreateTinyPngBytes();
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("page.png");
                    await using var stream = entry.Open();
                    await stream.WriteAsync(pngBytes);
                }

                using var collection = ArchiveImageCollection.Open(path);
                using Stream headerLease = collection.OpenImageStream(collection.Images[0]);
                Task<MemoryStream> imageRead = collection.OpenImageAsync(collection.Images[0]);
                Task completed = await Task.WhenAny(imageRead, Task.Delay(TimeSpan.FromSeconds(2)));
                bool completedWhileHeaderHeld = ReferenceEquals(completed, imageRead);
                headerLease.Dispose();
                using MemoryStream image = await imageRead;
                Equal(true, completedWhileHeaderHeld);
                Equal(true, image.ToArray().SequenceEqual(pngBytes));
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        await RunAsync("シーク不可ストリームから主要画像形式の寸法を取得", async () =>
        {
            var fixtures = new (string Name, byte[] Bytes)[]
            {
                ("page.png", CreateTinyPngBytes()),
                ("page.jpg", CreateTinyImageBytes(new JpegBitmapEncoder())),
                ("page.gif", CreateTinyImageBytes(new GifBitmapEncoder())),
                ("page.bmp", CreateTinyImageBytes(new BmpBitmapEncoder())),
                ("page.tif", CreateTinyImageBytes(new TiffBitmapEncoder()))
            };
            string path = Path.Combine(Path.GetTempPath(), $"mangameeya-archive-header-{Guid.NewGuid():N}.zip");
            try
            {
                using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    file, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    foreach (var fixture in fixtures)
                    {
                        var entry = zip.CreateEntry(fixture.Name);
                        await using var stream = entry.Open();
                        await stream.WriteAsync(fixture.Bytes);
                    }
                }

                using var collection = ArchiveImageCollection.Open(path);
                foreach (var fixture in fixtures)
                {
                    ArchiveImageEntry entry = collection.Images.Single(x => x.EntryPath == fixture.Name);
                    using Stream imageStream = collection.OpenImageStream(entry);
                    Equal(false, imageStream.CanSeek);
                    ImageDimensions? dimensions = ImageHeaderReader.TryReadDimensions(imageStream);
                    Equal(new ImageDimensions(2, 2), dimensions);
                }
            }
            finally
            {
                if (File.Exists(path)) File.Delete(path);
            }
        });

        Run("BMPのBITMAPCOREHEADERから幅と高さを正しく取得", () =>
        {
            // 14-byte BITMAPFILEHEADER + 12-byte OS/2 CORE header + 3 rows of 8-byte 24bpp pixels.
            byte[] bmp = new byte[50];
            bmp[0] = (byte)'B';
            bmp[1] = (byte)'M';
            BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(2, 4), (uint)bmp.Length);
            BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(10, 4), 26);
            BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(14, 4), 12);
            BinaryPrimitives.WriteUInt16LittleEndian(bmp.AsSpan(18, 2), 2);
            BinaryPrimitives.WriteUInt16LittleEndian(bmp.AsSpan(20, 2), 3);
            BinaryPrimitives.WriteUInt16LittleEndian(bmp.AsSpan(22, 2), 1);
            BinaryPrimitives.WriteUInt16LittleEndian(bmp.AsSpan(24, 2), 24);

            using var stream = new MemoryStream(bmp);
            Equal(new ImageDimensions(2, 3), ImageHeaderReader.TryReadDimensions(stream));
        });

        Run("BMPの不正なDIBサイズと画素オフセットを拒否", () =>
        {
            byte[] invalidDib = new byte[54];
            invalidDib[0] = (byte)'B';
            invalidDib[1] = (byte)'M';
            BinaryPrimitives.WriteUInt32LittleEndian(invalidDib.AsSpan(10, 4), 54);
            BinaryPrimitives.WriteUInt32LittleEndian(invalidDib.AsSpan(14, 4), 24);
            using (var invalidDibStream = new MemoryStream(invalidDib))
                Equal<ImageDimensions?>(null, ImageHeaderReader.TryReadDimensions(invalidDibStream));

            byte[] invalidOffset = new byte[38];
            invalidOffset[0] = (byte)'B';
            invalidOffset[1] = (byte)'M';
            BinaryPrimitives.WriteUInt32LittleEndian(invalidOffset.AsSpan(10, 4), 25);
            BinaryPrimitives.WriteUInt32LittleEndian(invalidOffset.AsSpan(14, 4), 12);
            BinaryPrimitives.WriteUInt16LittleEndian(invalidOffset.AsSpan(18, 2), 2);
            BinaryPrimitives.WriteUInt16LittleEndian(invalidOffset.AsSpan(20, 2), 3);
            BinaryPrimitives.WriteUInt16LittleEndian(invalidOffset.AsSpan(22, 2), 1);
            using var invalidOffsetStream = new MemoryStream(invalidOffset);
            Equal<ImageDimensions?>(null, ImageHeaderReader.TryReadDimensions(invalidOffsetStream));
        });

        Run("切り詰められた画像ヘッダーを安全に拒否", () =>
        {
            using var stream = new MemoryStream(new byte[] { 0xFF, 0xD8, 0xFF, 0xC0 });
            Equal<ImageDimensions?>(null, ImageHeaderReader.TryReadDimensions(stream));
        });


        Run("巨大なTIFF IFDオフセットを上限内で拒否", () =>
        {
            byte[] header = { (byte)'I', (byte)'I', 42, 0, 1, 0, 0, 1 };
            using var stream = new MemoryStream(header);
            Equal<ImageDimensions?>(null, ImageHeaderReader.TryReadDimensions(stream));
            Equal(8L, stream.Position);
        });


        Run("Susie DIB 24bit BI_RGBの上下反転とFreeze", () =>
        {
            byte[] info = CreateDibInfo(2, 2, 24);
            byte[] bits = { 1, 2, 3, 4, 5, 6, 0, 0, 7, 8, 9, 10, 11, 12, 0, 0 };
            BitmapSource bitmap = SusieDibDecoder.Decode(info, bits);
            Equal(2, bitmap.PixelWidth);
            Equal(2, bitmap.PixelHeight);
            Equal(true, bitmap.IsFrozen);
            Equal(PixelFormats.Bgr24, bitmap.Format);
            byte[] pixels = new byte[16];
            bitmap.CopyPixels(pixels, 8, 0);
            Equal((byte)7, pixels[0]);
            Equal((byte)8, pixels[1]);
            Equal((byte)9, pixels[2]);
            Equal((byte)1, pixels[8]);
        });

        Run("Susie DIB 8bitパレットを解釈", () =>
        {
            byte[] info = CreateDibInfo(2, 1, 8, colorsUsed: 2);
            info[40] = 0; info[41] = 0; info[42] = 255;
            info[44] = 0; info[45] = 255; info[46] = 0;
            BitmapSource bitmap = SusieDibDecoder.Decode(info, new byte[] { 0, 1, 0, 0 });
            Equal(PixelFormats.Indexed8, bitmap.Format);
            Equal(2, bitmap.Palette!.Colors.Count);
            Equal(Color.FromRgb(255, 0, 0), bitmap.Palette.Colors[0]);
            Equal(Color.FromRgb(0, 255, 0), bitmap.Palette.Colors[1]);
        });

        Run("Susie DIB 16bit BITFIELDSをBGRAへ変換", () =>
        {
            byte[] info = CreateDibInfo(1, 1, 16, compression: 3, headerSize: 52);
            BinaryPrimitives.WriteUInt32LittleEndian(info.AsSpan(40, 4), 0xF800);
            BinaryPrimitives.WriteUInt32LittleEndian(info.AsSpan(44, 4), 0x07E0);
            BinaryPrimitives.WriteUInt32LittleEndian(info.AsSpan(48, 4), 0x001F);
            BitmapSource bitmap = SusieDibDecoder.Decode(info, new byte[] { 0x00, 0xF8, 0, 0 });
            Equal(PixelFormats.Bgra32, bitmap.Format);
            byte[] pixel = new byte[4];
            bitmap.CopyPixels(pixel, 4, 0);
            Equal((byte)255, pixel[2]);
            Equal((byte)0, pixel[1]);
            Equal((byte)0, pixel[0]);
            Equal((byte)255, pixel[3]);
        });

        Run("Susie DIBの不正ヘッダーと圧縮形式を拒否", () =>
        {
            bool badHeader = false;
            try { SusieDibDecoder.Decode(new byte[40], new byte[4]); }
            catch (InvalidDataException) { badHeader = true; }
            Equal(true, badHeader);

            byte[] rle = CreateDibInfo(1, 1, 8, compression: 1, colorsUsed: 1);
            bool unsupported = false;
            try { SusieDibDecoder.Decode(rle, new byte[4]); }
            catch (NotSupportedException) { unsupported = true; }
            Equal(true, unsupported);
        });

        Console.WriteLine($"結果: 成功 {_passed} / 失敗 {_failed}");
        if (_failed > 0)
            Environment.ExitCode = 1;
    }



    private static async Task RunSusieProcessManagerIntegrationAsync()
    {
        await RunSusieProcessManagerArchitectureAsync(
            SusiePluginArchitecture.X86,
            Environment.GetEnvironmentVariable("MMN_SUSIE_BRIDGE_X86"),
            Environment.GetEnvironmentVariable("MMN_SUSIE_TEST_PLUGIN_X86"));
        await RunSusieProcessManagerArchitectureAsync(
            SusiePluginArchitecture.X64,
            Environment.GetEnvironmentVariable("MMN_SUSIE_BRIDGE_X64"),
            Environment.GetEnvironmentVariable("MMN_SUSIE_TEST_PLUGIN_X64"));

        await RunRealIfPngIntegrationAsync(
            SusiePluginArchitecture.X86,
            Environment.GetEnvironmentVariable("MMN_SUSIE_BRIDGE_X86"),
            Environment.GetEnvironmentVariable("MMN_SUSIE_REAL_IFPNG_X86"));
        await RunRealIfPngIntegrationAsync(
            SusiePluginArchitecture.X64,
            Environment.GetEnvironmentVariable("MMN_SUSIE_BRIDGE_X64"),
            Environment.GetEnvironmentVariable("MMN_SUSIE_REAL_IFPNG_X64"));
    }

    private static async Task RunRealIfPngIntegrationAsync(
        SusiePluginArchitecture architecture, string? bridgePath, string? pluginPath)
    {
        if (string.IsNullOrWhiteSpace(bridgePath) || string.IsNullOrWhiteSpace(pluginPath) ||
            !File.Exists(bridgePath) || !File.Exists(pluginPath))
            throw new FileNotFoundException($"{architecture}実在ifpng結合テストのBridgeまたはプラグインがありません。");

        string tempDirectory = Path.Combine(
            Path.GetTempPath(), "MangaMeeyaNext.RealIfPng." + architecture + "." + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tempDirectory);
        string pngPath = Path.Combine(tempDirectory, "real-plugin.png");
        byte[] pngBytes = Convert.FromBase64String(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==");
        await File.WriteAllBytesAsync(pngPath, pngBytes);

        var plugin = new SusiePluginEntry
        {
            Path = pluginPath,
            Architecture = architecture,
            IsEnabled = true,
            IsPresent = true
        };

        try
        {
            await using (var manager = new SusieBridgeProcessManager(
                _ => bridgePath,
                startupTimeout: TimeSpan.FromSeconds(15),
                requestTimeout: TimeSpan.FromSeconds(15)))
            {
                await manager.StartPluginAsync(plugin);

                SusieBridgeResponse supported = await manager.SendAsync(
                    plugin, SusieBridgeOperations.IsSupported, pngPath);
                Equal(true, supported.Success);
                Equal(true, supported.FileSupported);

                SusieBridgeResponse fileInfo = await manager.SendAsync(
                    plugin, SusieBridgeOperations.GetPictureInfo, pngPath);
                Equal(true, fileInfo.Success);
                Equal<int?>(1, fileInfo.PictureWidth);
                Equal<int?>(1, fileInfo.PictureHeight);

                SusiePicturePayload filePayload = await manager.GetPicturePayloadAsync(plugin, pngPath);
                BitmapSource fileBitmap = SusieDibDecoder.Decode(filePayload);
                Equal(1, fileBitmap.PixelWidth);
                Equal(1, fileBitmap.PixelHeight);
                Equal(true, fileBitmap.IsFrozen);

                SusieBridgeResponse memoryInfo = await manager.SendAsync(
                    plugin, SusieBridgeOperations.GetPictureInfo,
                    memoryInput: new ReadOnlyMemory<byte>(pngBytes));
                Equal(true, memoryInfo.Success);
                Equal<int?>(1, memoryInfo.PictureWidth);
                Equal<int?>(1, memoryInfo.PictureHeight);

                SusiePicturePayload memoryPayload = await manager.GetPicturePayloadAsync(
                    plugin, new ReadOnlyMemory<byte>(pngBytes));
                BitmapSource memoryBitmap = SusieDibDecoder.Decode(memoryPayload);
                Equal(1, memoryBitmap.PixelWidth);
                Equal(1, memoryBitmap.PixelHeight);
                Equal(true, memoryBitmap.IsFrozen);
            }

            // サービス経由でも実在プラグインを利用し、ファイル入力と書庫相当のメモリ入力を確認する。
            await using var loader = new SusieImageLoaderService(
                _ => bridgePath,
                new[]
                {
                    new SusiePluginEntry
                    {
                        Path = pluginPath,
                        Architecture = architecture,
                        IsEnabled = true,
                        IsPresent = true
                    }
                },
                startupTimeout: TimeSpan.FromSeconds(15),
                requestTimeout: TimeSpan.FromSeconds(15));
            await loader.InitializeAsync();
            Equal(true, loader.SupportsExtension(".png"));
            Equal(true, loader.SupportsExtension("png"));

            BitmapSource serviceFileBitmap = await loader.LoadImageAsync(
                pngPath,
                _ => throw new InvalidOperationException("SusieOnlyでは標準デコーダーを呼び出しません。"),
                SusieLoaderMode.SusieOnly);
            Equal(1, serviceFileBitmap.PixelWidth);
            Equal(1, serviceFileBitmap.PixelHeight);
            Equal(true, serviceFileBitmap.IsFrozen);

            BitmapSource serviceMemoryBitmap = await loader.LoadImageAsync(
                new ReadOnlyMemory<byte>(pngBytes),
                ".png",
                _ => throw new InvalidOperationException("SusieOnlyでは標準デコーダーを呼び出しません。"),
                SusieLoaderMode.SusieOnly);
            Equal(1, serviceMemoryBitmap.PixelWidth);
            Equal(1, serviceMemoryBitmap.PixelHeight);
            Equal(true, serviceMemoryBitmap.IsFrozen);

            string? realRarFixtureDirectory = Environment.GetEnvironmentVariable("MMN_REAL_RAR_FIXTURE_DIR");
            if (string.IsNullOrWhiteSpace(realRarFixtureDirectory))
                throw new InvalidOperationException("実RARテストデータのディレクトリが設定されていません。");

            foreach (string fixtureName in new[]
            {
                "rar3.rar",
                "rar3-solid.rar",
                "rar5.rar",
                "rar5-solid.rar"
            })
            {
                await RunAsync(
                    $"実RAR {fixtureName} と実在ifpng {architecture} の書庫画像デコード",
                    () => VerifyRealRarSusieIfPngAsync(loader, realRarFixtureDirectory, fixtureName));
            }
        }
        finally
        {
            try { Directory.Delete(tempDirectory, recursive: true); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }

    private static async Task RunSusieProcessManagerArchitectureAsync(
        SusiePluginArchitecture architecture, string? bridgePath, string? pluginPath)
    {
        if (string.IsNullOrWhiteSpace(bridgePath) || string.IsNullOrWhiteSpace(pluginPath))
            throw new InvalidOperationException($"{architecture}結合テストの実行ファイル/DLLパスが設定されていません。");
        if (!File.Exists(bridgePath) || !File.Exists(pluginPath))
            throw new FileNotFoundException($"{architecture}結合テスト用のブリッジまたはDLLが見つかりません。");

        string tempDirectory = Path.Combine(Path.GetTempPath(),
            "MangaMeeyaNext.SusieManagerTests." + architecture + "." + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tempDirectory);
        string supportedFile = Path.Combine(tempDirectory, "supported.tst");
        string unsupportedFile = Path.Combine(tempDirectory, "unsupported.jpg");
        string serializedFile = Path.Combine(tempDirectory, "serialized.tst");
        string verySlowFile = Path.Combine(tempDirectory, "very-slow.tst");
        string nativeCrashFile = Path.Combine(tempDirectory, "native-crash.tst");
        string secondPluginPath = Path.Combine(tempDirectory, "second-plugin" + Path.GetExtension(pluginPath));
        await File.WriteAllTextAsync(supportedFile, "test");
        await File.WriteAllTextAsync(unsupportedFile, "test");
        await File.WriteAllTextAsync(serializedFile, "test");
        await File.WriteAllTextAsync(verySlowFile, "test");
        await File.WriteAllTextAsync(nativeCrashFile, "test");
        File.Copy(pluginPath, secondPluginPath);

        var plugin = new SusiePluginEntry
        {
            Path = pluginPath,
            Architecture = architecture,
            IsEnabled = true,
            IsPresent = true
        };
        var secondPlugin = new SusiePluginEntry
        {
            Path = secondPluginPath,
            Architecture = architecture,
            IsEnabled = true,
            IsPresent = true
        };

        try
        {
            await using var manager = new SusieBridgeProcessManager(
                requestedArchitecture => requestedArchitecture == architecture
                    ? bridgePath
                    : throw new NotSupportedException($"この試験では{architecture}のみ使用します。"),
                startupTimeout: TimeSpan.FromSeconds(10),
                requestTimeout: TimeSpan.FromMilliseconds(1200));

            await manager.StartPluginAsync(plugin);
            await manager.StartPluginAsync(secondPlugin);
            Equal(2, manager.ActivePluginPaths.Count);

            bool invalidOperationRejected = false;
            try { await manager.SendAsync(plugin, "invalid-operation", supportedFile); }
            catch (InvalidDataException) { invalidOperationRejected = true; }
            Equal(true, invalidOperationRejected);
            Equal(2, manager.ActivePluginPaths.Count);

            bool invalidOffsetRejected = false;
            try { await manager.GetPicturePayloadAsync(plugin, supportedFile, inputOffset: -1); }
            catch (InvalidDataException) { invalidOffsetRejected = true; }
            Equal(true, invalidOffsetRejected);
            Equal(2, manager.ActivePluginPaths.Count);

            SusieBridgeResponse supported = await manager.SendAsync(
                plugin, SusieBridgeOperations.IsSupported, supportedFile);
            Equal(true, supported.Success);
            Equal(true, supported.FileSupported);

            SusieBridgeResponse unsupported = await manager.SendAsync(
                plugin, SusieBridgeOperations.IsSupported, unsupportedFile);
            Equal(true, unsupported.Success);
            Equal(false, unsupported.FileSupported);

            SusieBridgeResponse pictureInfo = await manager.SendAsync(
                plugin, SusieBridgeOperations.GetPictureInfo, supportedFile);
            Equal(true, pictureInfo.Success);
            Equal<int?>(640, pictureInfo.PictureWidth);
            Equal<int?>(480, pictureInfo.PictureHeight);

            SusiePicturePayload payload = await manager.GetPicturePayloadAsync(plugin, supportedFile);
            Equal(40, payload.InfoBlock.Length);
            Equal(16, payload.Bits.Length);
            Equal("01020304050600000708090A0B0C0000", Convert.ToHexString(payload.Bits));

            // Susie IFのflag=1を使い、パスではなくBridgeから受け取った生バイト列を渡す。
            byte[] memoryInput = { (byte)'M', (byte)'M', (byte)'N', (byte)'T', (byte)'E', (byte)'S', (byte)'T' };
            SusieBridgeResponse memoryPictureInfo = await manager.SendAsync(
                plugin, SusieBridgeOperations.GetPictureInfo,
                memoryInput: new ReadOnlyMemory<byte>(memoryInput));
            Equal(true, memoryPictureInfo.Success);
            Equal<int?>(320, memoryPictureInfo.PictureWidth);
            Equal<int?>(240, memoryPictureInfo.PictureHeight);
            SusiePicturePayload memoryPayload = await manager.GetPicturePayloadAsync(
                plugin, new ReadOnlyMemory<byte>(memoryInput));
            Equal("01020304050600000708090A0B0C0000", Convert.ToHexString(memoryPayload.Bits));

            // GetPictureのバイナリ転送中に同一プラグインへ別要求を出しても、要求単位で直列化される。
            Task<SusiePicturePayload> serializedPictureTask =
                manager.GetPicturePayloadAsync(plugin, serializedFile);
            await Task.Delay(50);
            Task<SusieBridgeResponse> serializedSupportedTask =
                manager.SendAsync(plugin, SusieBridgeOperations.IsSupported, supportedFile);
            SusiePicturePayload serializedPicture = await serializedPictureTask;
            SusieBridgeResponse serializedSupported = await serializedSupportedTask;
            Equal(16, serializedPicture.Bits.Length);
            Equal(true, serializedSupported.Success);
            Equal(true, serializedSupported.FileSupported);

            // 一方を停止しても、別プラグインのBridgeは継続利用できる。
            await manager.StopPluginAsync(plugin);
            Equal(1, manager.ActivePluginPaths.Count);
            SusieBridgeResponse secondStillWorks = await manager.SendAsync(
                secondPlugin, SusieBridgeOperations.IsSupported, supportedFile);
            Equal(true, secondStillWorks.Success);
            Equal(true, secondStillWorks.FileSupported);
            await manager.StopPluginAsync(secondPlugin);
            Equal(0, manager.ActivePluginPaths.Count);

            await manager.StartPluginAsync(plugin);
            using (var cancellation = new CancellationTokenSource(TimeSpan.FromMilliseconds(150)))
            {
                bool canceled = false;
                try
                {
                    await manager.GetPicturePayloadAsync(plugin, verySlowFile, cancellationToken: cancellation.Token);
                }
                catch (OperationCanceledException) { canceled = true; }
                Equal(true, canceled);
                Equal(0, manager.ActivePluginPaths.Count);
            }

            await manager.StartPluginAsync(plugin);
            bool timedOut = false;
            try { await manager.GetPicturePayloadAsync(plugin, verySlowFile); }
            catch (OperationCanceledException) { timedOut = true; }
            Equal(true, timedOut);
            Equal(0, manager.ActivePluginPaths.Count);
            Equal(true, plugin.IsEnabled);
            Equal(false, string.IsNullOrWhiteSpace(plugin.LastError));

            await manager.StartPluginAsync(plugin);
            SusiePicturePayload recovered = await manager.GetPicturePayloadAsync(plugin, supportedFile);
            Equal("01020304050600000708090A0B0C0000", Convert.ToHexString(recovered.Bits));
            Equal("", plugin.LastError);

            // ネイティブDLLのFailFastで対象Bridgeだけが終了し、別プラグインは継続利用できる。
            await manager.StartPluginAsync(secondPlugin);
            bool nativeCrashIsolated = false;
            try
            {
                await manager.GetPicturePayloadAsync(plugin, nativeCrashFile);
            }
            catch (Exception ex) when (ex is IOException or InvalidDataException or OperationCanceledException)
            {
                // Bridgeプロセス終了時はEOF/IO例外になる場合に加え、
                // 名前付きパイプの終了通知が要求タイムアウトに達してOperationCanceledExceptionになる場合もある。
                // 呼び出し元キャンセルは指定していないため、ここでは異常終了として扱い、
                // 後続のワーカー除去・別プラグイン継続利用の検証で隔離を確認する。
                nativeCrashIsolated = true;
            }
            Equal(true, nativeCrashIsolated);
            Equal(true, plugin.IsEnabled);
            Equal(false, plugin.IsAutoDisabled);
            Equal(false, string.IsNullOrWhiteSpace(plugin.LastError));
            Equal(1, manager.ActivePluginPaths.Count);
            Equal(true, manager.ActivePluginPaths.Contains(Path.GetFullPath(secondPlugin.Path)));
            SusieBridgeResponse survivorAfterNativeCrash = await manager.SendAsync(
                secondPlugin, SusieBridgeOperations.IsSupported, supportedFile);
            Equal(true, survivorAfterNativeCrash.Success);
            Equal(true, survivorAfterNativeCrash.FileSupported);

            await manager.StopPluginAsync(secondPlugin);
            Equal(0, manager.ActivePluginPaths.Count);

            // Bridge再起動のPing成功では障害履歴を消さず、連続タイムアウトで当該プラグインだけを無効化する。
            string repeatedTimeoutPluginPath = Path.Combine(
                tempDirectory, "repeated-timeout-plugin" + Path.GetExtension(pluginPath));
            File.Copy(pluginPath, repeatedTimeoutPluginPath);
            var repeatedTimeoutPlugin = new SusiePluginEntry
            {
                Path = repeatedTimeoutPluginPath,
                Architecture = architecture,
                IsEnabled = true,
                IsPresent = true
            };
            await manager.StartPluginAsync(secondPlugin);
            for (int failure = 1; failure <= 3; failure++)
            {
                await manager.StartPluginAsync(repeatedTimeoutPlugin);
                bool repeatedRequestTimedOut = false;
                try
                {
                    await manager.GetPicturePayloadAsync(
                        repeatedTimeoutPlugin, verySlowFile);
                }
                catch (OperationCanceledException) { repeatedRequestTimedOut = true; }
                Equal(true, repeatedRequestTimedOut);
                Equal(true, repeatedTimeoutPlugin.IsEnabled);
                Equal(failure >= 3, repeatedTimeoutPlugin.IsAutoDisabled);
            }
            Equal(false, string.IsNullOrWhiteSpace(repeatedTimeoutPlugin.LastError));
            Equal(1, manager.ActivePluginPaths.Count);
            SusieBridgeResponse unaffectedPluginResponse = await manager.SendAsync(
                secondPlugin, SusieBridgeOperations.IsSupported, supportedFile);
            Equal(true, unaffectedPluginResponse.Success);
            Equal(true, unaffectedPluginResponse.FileSupported);
            await manager.StopPluginAsync(secondPlugin);
            Equal(0, manager.ActivePluginPaths.Count);

            // 実際のローダーサービスを通し、GetPluginInfo→IsSupported→GetPicture→DIB変換を検証する。
            var loaderPlugin = new SusiePluginEntry
            {
                Path = pluginPath,
                Architecture = architecture,
                IsEnabled = true,
                IsPresent = true
            };
            await using var loader = new SusieImageLoaderService(
                requestedArchitecture => requestedArchitecture == architecture
                    ? bridgePath
                    : throw new NotSupportedException(),
                new[] { loaderPlugin },
                startupTimeout: TimeSpan.FromSeconds(10),
                requestTimeout: TimeSpan.FromSeconds(10));
            await loader.InitializeAsync();
            Equal("", loader.Plugins.Single(item =>
                string.Equals(item.Path, pluginPath, StringComparison.OrdinalIgnoreCase)).LastError);
            Equal(true, loader.SupportsExtension(".tst"));
            Equal(true, loader.SupportsExtension("tst"));
            Equal(false, loader.SupportsExtension("jpg"));
            BitmapSource susieImage = await loader.LoadImageAsync(
                supportedFile,
                _ => throw new InvalidOperationException("この試験では標準デコーダーを使用しません。"),
                SusieLoaderMode.SusieOnly);
            Equal(2, susieImage.PixelWidth);
            Equal(2, susieImage.PixelHeight);
            Equal(true, susieImage.IsFrozen);

            bool unusedMemoryRead = false;
            BitmapSource streamedStandardImage = await loader.LoadImageAsync(
                _ => Task.FromResult(BitmapSource.Create(
                    3, 2, 96, 96, PixelFormats.Bgra32, null, new byte[24], 12)),
                _ =>
                {
                    unusedMemoryRead = true;
                    return Task.FromResult(ReadOnlyMemory<byte>.Empty);
                },
                ".tst",
                SusieLoaderMode.StandardOnly);
            Equal(3, streamedStandardImage.PixelWidth);
            Equal(false, unusedMemoryRead);

            BitmapSource streamedSusieFallbackImage = await loader.LoadImageAsync(
                _ => Task.FromException<BitmapSource>(
                    new InvalidDataException("標準ストリームデコード失敗")),
                _ => Task.FromResult(new ReadOnlyMemory<byte>(memoryInput)),
                ".tst",
                SusieLoaderMode.StandardFirst);
            Equal(2, streamedSusieFallbackImage.PixelWidth);
            Equal(true, streamedSusieFallbackImage.IsFrozen);

            BitmapSource memorySusieImage = await loader.LoadImageAsync(
                new ReadOnlyMemory<byte>(memoryInput),
                ".tst",
                _ => throw new InvalidOperationException("SusieOnlyでは標準デコーダーを呼び出しません。"),
                SusieLoaderMode.SusieOnly);
            Equal(2, memorySusieImage.PixelWidth);
            Equal(2, memorySusieImage.PixelHeight);
            Equal(true, memorySusieImage.IsFrozen);

            // ZIPエントリの独自拡張子を列挙し、エントリのメモリをSusie IFへ直接渡す。
            string memoryArchivePath = Path.Combine(tempDirectory, "susie-memory-input.zip");
            try
            {
                using (var archiveFile = new FileStream(
                    memoryArchivePath, FileMode.CreateNew, FileAccess.ReadWrite))
                using (var zip = new System.IO.Compression.ZipArchive(
                    archiveFile, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: false))
                {
                    var entry = zip.CreateEntry("chapter/page.tst");
                    await using var entryStream = entry.Open();
                    await entryStream.WriteAsync(memoryInput);
                }

                using var collection = ArchiveImageCollection.Open(
                    memoryArchivePath,
                    isSupportedImage: entryPath => Path.GetExtension(entryPath)
                        .Equals(".tst", StringComparison.OrdinalIgnoreCase));
                Equal(1, collection.Images.Count);
                using MemoryStream archiveImageStream = await collection.OpenImageAsync(collection.Images[0]);
                if (!archiveImageStream.TryGetBuffer(out ArraySegment<byte> archiveSegment) ||
                    archiveSegment.Array is null)
                    throw new InvalidDataException("ZIPエントリのメモリ領域を取得できません。");
                var archiveImageData = new ReadOnlyMemory<byte>(
                    archiveSegment.Array, archiveSegment.Offset, checked((int)archiveImageStream.Length));
                BitmapSource archiveSusieImage = await loader.LoadImageAsync(
                    archiveImageData,
                    Path.GetExtension(collection.Images[0].EntryPath),
                    _ => throw new InvalidOperationException("SusieOnlyでは標準デコーダーを呼び出しません。"),
                    SusieLoaderMode.SusieOnly);
                Equal(2, archiveSusieImage.PixelWidth);
                Equal(2, archiveSusieImage.PixelHeight);
                Equal(true, archiveSusieImage.IsFrozen);
            }
            finally
            {
                if (File.Exists(memoryArchivePath)) File.Delete(memoryArchivePath);
            }

            // RAR5エントリの生データも、ZIPと同じSusieメモリ入力経路へ接続する。
            string rarMemoryArchivePath = Path.Combine(tempDirectory, "susie-memory-input.rar");
            try
            {
                await File.WriteAllBytesAsync(
                    rarMemoryArchivePath,
                    RarTestArchiveBuilder.Create(("chapter/page.tst", memoryInput)));

                using var collection = ArchiveImageCollection.Open(
                    rarMemoryArchivePath,
                    isSupportedImage: entryPath => Path.GetExtension(entryPath)
                        .Equals(".tst", StringComparison.OrdinalIgnoreCase));
                Equal(1, collection.Images.Count);
                using MemoryStream archiveImageStream = await collection.OpenImageAsync(collection.Images[0]);
                BitmapSource archiveSusieImage = await loader.LoadImageAsync(
                    new ReadOnlyMemory<byte>(archiveImageStream.ToArray()),
                    Path.GetExtension(collection.Images[0].EntryPath),
                    _ => throw new InvalidOperationException("SusieOnlyでは標準デコーダーを呼び出しません。"),
                    SusieLoaderMode.SusieOnly);
                Equal(2, archiveSusieImage.PixelWidth);
                Equal(2, archiveSusieImage.PixelHeight);
                Equal(true, archiveSusieImage.IsFrozen);
            }
            finally
            {
                if (File.Exists(rarMemoryArchivePath)) File.Delete(rarMemoryArchivePath);
            }

            BitmapSource fallbackImage = await loader.LoadImageAsync(
                supportedFile,
                _ => Task.FromException<BitmapSource>(
                    new InvalidDataException("標準ローダーの失敗を再現")),
                SusieLoaderMode.StandardFirst);
            Equal(2, fallbackImage.PixelWidth);
            Equal(2, fallbackImage.PixelHeight);

            BitmapSource standardImage = await loader.LoadImageAsync(
                supportedFile,
                _ => Task.FromResult(BitmapSource.Create(
                    1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4)),
                SusieLoaderMode.StandardOnly);
            Equal(1, standardImage.PixelWidth);
            Equal(1, standardImage.PixelHeight);

            BitmapSource susieFirstImage = await loader.LoadImageAsync(
                supportedFile,
                _ => Task.FromResult(BitmapSource.Create(
                    1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4)),
                SusieLoaderMode.SusieFirst);
            Equal(2, susieFirstImage.PixelWidth);
            Equal(2, susieFirstImage.PixelHeight);

            BitmapSource susieFirstFallbackImage = await loader.LoadImageAsync(
                unsupportedFile,
                _ => Task.FromResult(BitmapSource.Create(
                    1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4)),
                SusieLoaderMode.SusieFirst);
            Equal(1, susieFirstFallbackImage.PixelWidth);
            Equal(1, susieFirstFallbackImage.PixelHeight);

            bool susieFirstFileErrorCombined = false;
            try
            {
                await loader.LoadImageAsync(
                    unsupportedFile,
                    _ => Task.FromException<BitmapSource>(new InvalidDataException("標準ファイルデコード失敗")),
                    SusieLoaderMode.SusieFirst);
            }
            catch (InvalidOperationException ex)
            {
                susieFirstFileErrorCombined =
                    ex.Message.Contains("Susieローダー") &&
                    ex.Message.Contains("標準ファイルデコード失敗") &&
                    ex.InnerException is AggregateException;
            }
            Equal(true, susieFirstFileErrorCombined);

            bool susieFirstStreamErrorCombined = false;
            try
            {
                await loader.LoadImageAsync(
                    _ => Task.FromException<BitmapSource>(new InvalidDataException("標準ストリームデコード失敗")),
                    _ => Task.FromResult(new ReadOnlyMemory<byte>(memoryInput)),
                    ".unknown",
                    SusieLoaderMode.SusieFirst);
            }
            catch (InvalidOperationException ex)
            {
                susieFirstStreamErrorCombined =
                    ex.Message.Contains("Susieローダー") &&
                    ex.Message.Contains("標準ストリームデコード失敗") &&
                    ex.InnerException is AggregateException;
            }
            Equal(true, susieFirstStreamErrorCombined);

            bool susieFirstMemoryErrorCombined = false;
            try
            {
                await loader.LoadImageAsync(
                    new ReadOnlyMemory<byte>(memoryInput),
                    ".unknown",
                    _ => Task.FromException<BitmapSource>(new InvalidDataException("標準メモリデコード失敗")),
                    SusieLoaderMode.SusieFirst);
            }
            catch (InvalidOperationException ex)
            {
                susieFirstMemoryErrorCombined =
                    ex.Message.Contains("Susieローダー") &&
                    ex.Message.Contains("標準メモリデコード失敗") &&
                    ex.InnerException is AggregateException;
            }
            Equal(true, susieFirstMemoryErrorCombined);

            // 読み込み中のリロードは完了を待ち、リロード中に始まった次の読み込みは新しい一覧を使う。
            string replacementPluginPath = Path.Combine(
                tempDirectory, "reload-replacement" + Path.GetExtension(pluginPath));
            File.Copy(pluginPath, replacementPluginPath);
            var replacementPlugin = new SusiePluginEntry
            {
                Path = replacementPluginPath,
                Architecture = architecture,
                IsEnabled = true,
                IsPresent = true
            };
            var decoderStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseDecoder = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            Task<BitmapSource> inFlightLoad = loader.LoadImageAsync(
                supportedFile,
                _ =>
                {
                    decoderStarted.TrySetResult(true);
                    return releaseDecoder.Task;
                },
                SusieLoaderMode.StandardFirst);
            await decoderStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

            Task reloadTask = loader.ReloadAsync(new[] { replacementPlugin });
            await Task.Delay(100);
            Equal(false, reloadTask.IsCompleted);

            Task<BitmapSource> queuedLoad = loader.LoadImageAsync(
                supportedFile,
                _ =>
                {
                    BitmapSource bitmap = BitmapSource.Create(
                        1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4);
                    bitmap.Freeze();
                    return Task.FromResult(bitmap);
                },
                SusieLoaderMode.StandardFirst);
            await Task.Delay(50);
            Equal(false, queuedLoad.IsCompleted);

            BitmapSource releasedBitmap = BitmapSource.Create(
                1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4);
            releasedBitmap.Freeze();
            releaseDecoder.SetResult(releasedBitmap);
            BitmapSource completedInFlight = await inFlightLoad;
            await reloadTask;
            BitmapSource completedQueued = await queuedLoad;
            Equal(1, completedInFlight.PixelWidth);
            Equal(1, completedQueued.PixelWidth);
            Equal(replacementPluginPath, loader.Plugins.Single().Path);
            Equal("", loader.Plugins.Single().LastError);
            BitmapSource afterReloadImage = await loader.LoadImageAsync(
                supportedFile,
                _ => throw new InvalidOperationException("この試験では標準デコーダーを使用しません。"),
                SusieLoaderMode.SusieOnly);
            Equal(2, afterReloadImage.PixelWidth);
            Equal(2, afterReloadImage.PixelHeight);

            // 初期化に失敗するDLLを優先順位先頭に置いても、後続の正常DLLで読み込みを継続する。
            string badPluginPath = Path.Combine(tempDirectory, "bad-plugin" + Path.GetExtension(pluginPath));
            string healthyPluginPath = Path.Combine(tempDirectory, "healthy-plugin" + Path.GetExtension(pluginPath));
            File.Copy(pluginPath, badPluginPath);
            File.Copy(pluginPath, healthyPluginPath);
            var badPlugin = new SusiePluginEntry
            {
                Path = badPluginPath,
                Architecture = architecture,
                IsEnabled = true,
                IsPresent = true,
                Priority = 0
            };
            var healthyPlugin = new SusiePluginEntry
            {
                Path = healthyPluginPath,
                Architecture = architecture,
                IsEnabled = true,
                IsPresent = true,
                Priority = 1
            };
            await using (var failureIsolationLoader = new SusieImageLoaderService(
                requestedArchitecture => requestedArchitecture == architecture
                    ? bridgePath
                    : throw new NotSupportedException(),
                new[] { badPlugin, healthyPlugin },
                startupTimeout: TimeSpan.FromSeconds(10),
                requestTimeout: TimeSpan.FromSeconds(10)))
            {
                await failureIsolationLoader.InitializeAsync();
                SusiePluginEntry failedRuntimePlugin = failureIsolationLoader.Plugins.Single(
                    item => string.Equals(item.Path, badPluginPath, StringComparison.OrdinalIgnoreCase));
                SusiePluginEntry healthyRuntimePlugin = failureIsolationLoader.Plugins.Single(
                    item => string.Equals(item.Path, healthyPluginPath, StringComparison.OrdinalIgnoreCase));
                Equal(false, string.IsNullOrWhiteSpace(failedRuntimePlugin.LastError));
                Equal("", healthyRuntimePlugin.LastError);
                Equal(true, healthyRuntimePlugin.IsEnabled);

                BitmapSource continuedImage = await failureIsolationLoader.LoadImageAsync(
                    supportedFile,
                    _ => throw new InvalidOperationException("この試験では標準デコーダーを使用しません。"),
                    SusieLoaderMode.SusieOnly);
                Equal(2, continuedImage.PixelWidth);
                Equal(2, continuedImage.PixelHeight);
                Equal(true, continuedImage.IsFrozen);
            }

            // Bridge起動済みローダーの終了要求は進行中の読み込みを待ち、後続要求を拒否する。
            var disposalDecoderStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseDisposalDecoder = new TaskCompletionSource<BitmapSource>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            Task<BitmapSource> activeDisposalLoad = loader.LoadImageAsync(
                supportedFile,
                _ =>
                {
                    disposalDecoderStarted.TrySetResult(true);
                    return releaseDisposalDecoder.Task;
                },
                SusieLoaderMode.StandardFirst);
            await disposalDecoderStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

            Task disposeTask = loader.DisposeAsync().AsTask();
            await Task.Delay(100);
            Equal(false, disposeTask.IsCompleted);

            Task<BitmapSource> loadQueuedForDisposal = loader.LoadImageAsync(
                supportedFile,
                _ => throw new InvalidOperationException("破棄待ちの読み込みはデコーダーを開始してはいけません。"),
                SusieLoaderMode.StandardFirst);
            await Task.Delay(50);
            Equal(false, loadQueuedForDisposal.IsCompleted);

            BitmapSource disposalBitmap = BitmapSource.Create(
                1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4);
            disposalBitmap.Freeze();
            releaseDisposalDecoder.SetResult(disposalBitmap);
            BitmapSource completedDisposalLoad = await activeDisposalLoad;
            await disposeTask.WaitAsync(TimeSpan.FromSeconds(5));
            Equal(1, completedDisposalLoad.PixelWidth);

            bool disposedLoadRejected = false;
            try
            {
                await loadQueuedForDisposal.WaitAsync(TimeSpan.FromSeconds(5));
            }
            catch (ObjectDisposedException) { disposedLoadRejected = true; }
            Equal(true, disposedLoadRejected);
            // 明示的な二重Disposeとawait usingによるスコープ終了時のDisposeが安全であることも確認。
            await loader.DisposeAsync();
        }
        finally
        {
            try { Directory.Delete(tempDirectory, recursive: true); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }

    private static async Task VerifyRealRarSusieIfPngAsync(
        SusieImageLoaderService loader, string fixtureDirectory, string fixtureName)
    {
        string path = Path.Combine(fixtureDirectory, fixtureName);
        if (!File.Exists(path))
            throw new FileNotFoundException("CIで取得した実RARテストデータがありません。", path);

        using var collection = ArchiveImageCollection.Open(
            path,
            isSupportedImage: entryPath => Path.GetExtension(entryPath)
                .Equals(".png", StringComparison.OrdinalIgnoreCase));
        Equal(1, collection.Images.Count);

        ArchiveImageEntry entry = collection.Images[0];
        using Stream headerStream = collection.OpenImageStream(entry);
        ImageDimensions? dimensions = ImageHeaderReader.TryReadDimensions(headerStream);
        Equal(true, dimensions.HasValue);

        using MemoryStream imageStream = await collection.OpenImageAsync(entry);
        BitmapSource bitmap = await loader.LoadImageAsync(
            new ReadOnlyMemory<byte>(imageStream.ToArray()),
            Path.GetExtension(entry.EntryPath),
            _ => throw new InvalidOperationException("SusieOnlyでは標準デコーダーを呼び出しません。"),
            SusieLoaderMode.SusieOnly);

        Equal(dimensions!.Value.Width, bitmap.PixelWidth);
        Equal(dimensions.Value.Height, bitmap.PixelHeight);
        Equal(true, bitmap.IsFrozen);
    }

    private static async Task VerifyRealRarFixtureAsync(string fixtureDirectory, string fixtureName)
    {
        string path = Path.Combine(fixtureDirectory, fixtureName);
        if (!File.Exists(path))
            throw new FileNotFoundException("CIで取得した実RARテストデータがありません。", path);

        using var collection = ArchiveImageCollection.Open(path);
        Equal(2, collection.Images.Count);
        Equal(true, collection.Images.Any(entry => entry.EntryPath == "testfile.jpg"));
        Equal(true, collection.Images.Any(entry => entry.EntryPath == "testfile.png"));

        // Solid書庫は順方向・逆方向・同一エントリ再要求を行い、Readerの再開位置を検証する。
        IEnumerable<ArchiveImageEntry> requestOrder = collection.Images
            .Concat(collection.Images.Reverse())
            .Concat(collection.Images.Take(1));
        foreach (ArchiveImageEntry entry in requestOrder)
        {
            using MemoryStream image = await collection.OpenImageAsync(entry);
            Equal(true, image.Length > 0);
            Equal(entry.UncompressedSize, image.Length);

            using Stream headerStream = collection.OpenImageStream(entry);
            ImageDimensions? dimensions = ImageHeaderReader.TryReadDimensions(headerStream);
            Equal(true, dimensions.HasValue);
            Equal(true, dimensions!.Value.Width > 0);
            Equal(true, dimensions.Value.Height > 0);
        }
    }

    private static byte[] CreateDibInfo(int width, int height, ushort bitCount,
        uint compression = 0, uint colorsUsed = 0, int headerSize = 40)
    {
        byte[] info = new byte[headerSize + (bitCount <= 8 ? checked((int)(colorsUsed == 0 ? 1u << bitCount : colorsUsed) * 4) : 0)];
        BinaryPrimitives.WriteInt32LittleEndian(info.AsSpan(0, 4), headerSize);
        BinaryPrimitives.WriteInt32LittleEndian(info.AsSpan(4, 4), width);
        BinaryPrimitives.WriteInt32LittleEndian(info.AsSpan(8, 4), height);
        BinaryPrimitives.WriteUInt16LittleEndian(info.AsSpan(12, 2), 1);
        BinaryPrimitives.WriteUInt16LittleEndian(info.AsSpan(14, 2), bitCount);
        BinaryPrimitives.WriteUInt32LittleEndian(info.AsSpan(16, 4), compression);
        BinaryPrimitives.WriteUInt32LittleEndian(info.AsSpan(32, 4), colorsUsed);
        return info;
    }

    private static byte[] CreateTinyPngBytes() =>
        CreateTinyImageBytes(new PngBitmapEncoder());

    private static byte[] CreateTinyImageBytes(BitmapEncoder encoder)
    {
        var source = BitmapSource.Create(
            2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
        encoder.Frames.Add(BitmapFrame.Create(source));
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }

    private static int End(int count, int start, bool spread, bool cover, int landscapeIndex = -1) =>
        DisplayLayoutPlanner.GetDisplayEndIndex(count, start, spread, cover, IsLandscape(landscapeIndex));

    private static int Normalize(int count, int index, bool spread, bool cover, int landscapeIndex = -1) =>
        DisplayLayoutPlanner.NormalizeStartIndex(count, index, spread, cover, IsLandscape(landscapeIndex));

    private static Func<int, bool> IsLandscape(int index) => page => page == index;

    private static async Task RunAsync(string name, Func<Task> test)
    {
        try
        {
            await test();
            _passed++;
            Console.WriteLine($"[成功] {name}");
        }
        catch (Exception ex)
        {
            _failed++;
            Console.WriteLine($"[失敗] {name}: {ex.Message}");
        }
    }

    private sealed class NonSeekableReadStream : Stream
    {
        private readonly Stream _inner;

        public NonSeekableReadStream(Stream inner) => _inner = inner;

        public override bool CanRead => _inner.CanRead;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position
        {
            get => throw new NotSupportedException();
            set => throw new NotSupportedException();
        }

        public override int Read(byte[] buffer, int offset, int count) =>
            _inner.Read(buffer, offset, count);
        public override int Read(Span<byte> buffer) => _inner.Read(buffer);
        public override ValueTask<int> ReadAsync(
            Memory<byte> buffer, CancellationToken cancellationToken = default) =>
            _inner.ReadAsync(buffer, cancellationToken);
        public override Task<int> ReadAsync(
            byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
            _inner.ReadAsync(buffer, offset, count, cancellationToken);
        public override int ReadByte() => _inner.ReadByte();
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            // 内側の書庫リースは呼び出し側が所有する。
            base.Dispose(disposing);
        }
    }

    private sealed class TrackingStream : Stream
    {
        private readonly Stream _inner;
        private readonly Action _onDispose;

        public TrackingStream(Stream inner, Action onDispose)
        {
            _inner = inner;
            _onDispose = onDispose;
        }

        public override bool CanRead => _inner.CanRead;
        public override bool CanSeek => _inner.CanSeek;
        public override bool CanWrite => _inner.CanWrite;
        public override long Length => _inner.Length;
        public override long Position { get => _inner.Position; set => _inner.Position = value; }
        public override void Flush() => _inner.Flush();
        public override int Read(byte[] buffer, int offset, int count) =>
            _inner.Read(buffer, offset, count);
        public override long Seek(long offset, SeekOrigin origin) => _inner.Seek(offset, origin);
        public override void SetLength(long value) => _inner.SetLength(value);
        public override void Write(byte[] buffer, int offset, int count) => _inner.Write(buffer, offset, count);

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _inner.Dispose();
                _onDispose();
            }
            base.Dispose(disposing);
        }
    }

    private static void RunOnSta(string name, Action test)
    {
        Run(name, () =>
        {
            Exception? failure = null;
            var thread = new Thread(() =>
            {
                try { test(); }
                catch (Exception ex) { failure = ex; }
            });
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            thread.Join();
            if (failure != null)
                System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
        });
    }

    private static void Run(string name, Action test)
    {
        try
        {
            test();
            _passed++;
            Console.WriteLine($"[成功] {name}");
        }
        catch (Exception ex)
        {
            _failed++;
            Console.WriteLine($"[失敗] {name}: {ex.Message}");
        }
    }

    public sealed class SettingsFileTestData
    {
        public string Value { get; set; } = "";
    }

    private static void Near(double expected, double actual,
        [System.Runtime.CompilerServices.CallerLineNumber] int callerLine = 0)
    {
        if (!double.IsFinite(actual) || Math.Abs(expected - actual) > 1e-10)
            throw new InvalidOperationException($"期待値={expected} / 実際={actual} (Program.cs:{callerLine})");
    }

    private static void Equal<T>(
        T expected, T actual,
        [System.Runtime.CompilerServices.CallerLineNumber] int callerLine = 0)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
            throw new InvalidOperationException($"期待値={expected} / 実際={actual} (Program.cs:{callerLine})");
    }
}

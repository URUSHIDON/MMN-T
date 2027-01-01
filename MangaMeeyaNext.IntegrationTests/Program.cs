using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using MangaMeeyaNext;

internal static class Program
{
    [STAThread]
    private static async Task<int> Main()
    {
        try
        {
            string diagnosticsPath = Path.Combine(
                Path.GetTempPath(), $"MangaMeeyaNext-decode-temp-{Environment.ProcessId}.tsv");
            if (File.Exists(diagnosticsPath))
                File.Delete(diagnosticsPath);
            Environment.SetEnvironmentVariable("MMN_DECODE_TEMP_TRACE", "1");
            await VerifyTemporaryDecodeDiagnosticsAsync(diagnosticsPath);
            await VerifyThumbnailWindowLifecycleAsync();
            await VerifyThumbnailWindowConcurrencyAsync();
            await VerifyThumbnailSelectionAsync();
            await VerifyToolbarCustomizationDialogAsync();
            await VerifyThumbnailFailureIsolationAsync();

            string fixtureDirectory = RequireEnvironmentPath("MMN_REAL_RAR_FIXTURE_DIR");
            await RunArchitectureAsync(
                SusiePluginArchitecture.X86,
                RequireEnvironmentPath("MMN_SUSIE_BRIDGE_X86"),
                RequireEnvironmentPath("MMN_SUSIE_REAL_IFPNG_X86"),
                fixtureDirectory);
            await RunArchitectureAsync(
                SusiePluginArchitecture.X64,
                RequireEnvironmentPath("MMN_SUSIE_BRIDGE_X64"),
                RequireEnvironmentPath("MMN_SUSIE_REAL_IFPNG_X64"),
                fixtureDirectory);

            Console.WriteLine("実RAR → 実在Susie ifpng → ImageCacheService 統合テスト: 8ケース成功");
            return 0;
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine($"統合テスト失敗: {exception}");
            return 1;
        }
    }

    private static async Task VerifyThumbnailWindowLifecycleAsync()
    {
        var dispatcherReady = new TaskCompletionSource<Dispatcher>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var dispatcherThread = new Thread(() =>
        {
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            dispatcherReady.TrySetResult(dispatcher);
            Dispatcher.Run();
        })
        {
            IsBackground = true,
            Name = "MMN thumbnail integration test UI"
        };
        dispatcherThread.SetApartmentState(ApartmentState.STA);
        dispatcherThread.Start();

        Dispatcher uiDispatcher = await dispatcherReady.Task.WaitAsync(TimeSpan.FromSeconds(10));
        ThumbnailWindow? pageSwitchWindow = null;
        ThumbnailWindow? closeWindow = null;
        try
        {
            var oldLoadsStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var newLoadsStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseNewLoads = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var oldLoadCancelled = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            int oldLoadCount = 0;
            int newLoadCount = 0;
            BitmapSource source = await uiDispatcher.InvokeAsync(() =>
            {
                BitmapSource image = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                image.Freeze();
                return image;
            }).Task;

            pageSwitchWindow = await uiDispatcher.InvokeAsync(() =>
            {
                var window = new ThumbnailWindow(
                    Enumerable.Range(0, 24).Select(index => $"page-{index:D2}.png").ToArray(),
                    0,
                    async (index, token) =>
                    {
                        if (index < 12)
                        {
                            if (Interlocked.Increment(ref oldLoadCount) == 2)
                                oldLoadsStarted.TrySetResult(true);
                            try
                            {
                                await Task.Delay(Timeout.InfiniteTimeSpan, token);
                            }
                            catch (OperationCanceledException) when (token.IsCancellationRequested)
                            {
                                oldLoadCancelled.TrySetResult(true);
                                throw;
                            }
                        }

                        if (Interlocked.Increment(ref newLoadCount) == 2)
                            newLoadsStarted.TrySetResult(true);
                        await releaseNewLoads.Task.WaitAsync(token);
                        return source;
                    });
                window.Show();
                return window;
            }).Task;

            await oldLoadsStarted.Task.WaitAsync(TimeSpan.FromSeconds(10));
            await uiDispatcher.InvokeAsync(() =>
            {
                var nextButton = (Button?)pageSwitchWindow!.FindName("NextButton")
                    ?? throw new InvalidOperationException("サムネイルの次ページボタンが見つかりません。");
                nextButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            }).Task;

            await oldLoadCancelled.Task.WaitAsync(TimeSpan.FromSeconds(10));
            await newLoadsStarted.Task.WaitAsync(TimeSpan.FromSeconds(10));

            ThumbnailItem[] switchedItems = await uiDispatcher.InvokeAsync(() =>
            {
                var itemsControl = (ItemsControl?)pageSwitchWindow!.FindName("ThumbnailItemsControl")
                    ?? throw new InvalidOperationException("サムネイル一覧コントロールが見つかりません。");
                return (itemsControl.ItemsSource as IEnumerable<ThumbnailItem>)?.ToArray()
                    ?? throw new InvalidOperationException("サムネイル一覧の項目ソースが不正です。");
            }).Task;
            if (switchedItems.Length != 12 || switchedItems[0].Index != 12 ||
                switchedItems[^1].Index != 23)
                throw new InvalidDataException("一覧切替後に新しいページ範囲へ更新されていません。");

            releaseNewLoads.TrySetResult(true);
            DateTime loadDeadline = DateTime.UtcNow.AddSeconds(10);
            while (DateTime.UtcNow < loadDeadline)
            {
                bool allLoaded = await uiDispatcher.InvokeAsync(
                    () => switchedItems.All(item => item.Thumbnail is { IsFrozen: true })).Task;
                if (allLoaded)
                    break;
                await Task.Delay(20);
            }
            if (switchedItems.Any(item => item.Thumbnail is not { IsFrozen: true }))
                throw new TimeoutException("切替後のサムネイル画像がすべて読み込まれませんでした。");

            var closeLoadStarted = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            var closeLoadCancelled = new TaskCompletionSource<bool>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            closeWindow = await uiDispatcher.InvokeAsync(() =>
            {
                var window = new ThumbnailWindow(
                    Enumerable.Range(0, 12).Select(index => $"close-{index:D2}.png").ToArray(),
                    0,
                    async (_, token) =>
                    {
                        closeLoadStarted.TrySetResult(true);
                        try
                        {
                            await Task.Delay(Timeout.InfiniteTimeSpan, token);
                        }
                        catch (OperationCanceledException) when (token.IsCancellationRequested)
                        {
                            closeLoadCancelled.TrySetResult(true);
                            throw;
                        }

                        return source;
                    });
                window.Show();
                return window;
            }).Task;

            await closeLoadStarted.Task.WaitAsync(TimeSpan.FromSeconds(10));
            await uiDispatcher.InvokeAsync(() =>
            {
                closeWindow!.Close();
                closeWindow = null;
            }).Task;
            await closeLoadCancelled.Task.WaitAsync(TimeSpan.FromSeconds(10));

            Console.WriteLine("成功: サムネイル一覧のページ切替・旧要求キャンセル・閉じる時の読み込みキャンセル");
        }
        finally
        {
            await uiDispatcher.InvokeAsync(() =>
            {
                pageSwitchWindow?.Close();
                closeWindow?.Close();
            }).Task;
            uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Background);
            if (!dispatcherThread.Join(TimeSpan.FromSeconds(10)))
                throw new TimeoutException("サムネイル統合テスト用Dispatcherが終了しませんでした。");
        }
    }

    private static async Task VerifyThumbnailWindowConcurrencyAsync()
    {
        var dispatcherReady = new TaskCompletionSource<Dispatcher>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var dispatcherThread = new Thread(() =>
        {
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            dispatcherReady.TrySetResult(dispatcher);
            Dispatcher.Run();
        })
        {
            IsBackground = true,
            Name = "MMN thumbnail concurrency test UI"
        };
        dispatcherThread.SetApartmentState(ApartmentState.STA);
        dispatcherThread.Start();

        Dispatcher uiDispatcher = await dispatcherReady.Task.WaitAsync(TimeSpan.FromSeconds(10));
        ThumbnailWindow? window = null;
        var twoLoadsStarted = new TaskCompletionSource<bool>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseLoads = new TaskCompletionSource<bool>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var allLoadsCompleted = new TaskCompletionSource<bool>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        int activeLoads = 0;
        int maximumConcurrentLoads = 0;
        int startedLoads = 0;
        int completedLoads = 0;

        try
        {
            BitmapSource source = await uiDispatcher.InvokeAsync(() =>
            {
                BitmapSource image = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                image.Freeze();
                return image;
            }).Task;

            window = await uiDispatcher.InvokeAsync(() =>
            {
                var thumbnailWindow = new ThumbnailWindow(
                    Enumerable.Range(0, 12).Select(index => $"concurrency-{index:D2}.png").ToArray(),
                    0,
                    async (_, token) =>
                    {
                        int active = Interlocked.Increment(ref activeLoads);
                        int observed;
                        while (active > (observed = Volatile.Read(ref maximumConcurrentLoads)) &&
                               Interlocked.CompareExchange(
                                   ref maximumConcurrentLoads, active, observed) != observed)
                        {
                        }

                        if (Interlocked.Increment(ref startedLoads) == 2)
                            twoLoadsStarted.TrySetResult(true);

                        try
                        {
                            await releaseLoads.Task.WaitAsync(token);
                            return source;
                        }
                        finally
                        {
                            Interlocked.Decrement(ref activeLoads);
                            if (Interlocked.Increment(ref completedLoads) == 12)
                                allLoadsCompleted.TrySetResult(true);
                        }
                    });
                thumbnailWindow.Show();
                return thumbnailWindow;
            }).Task;

            await twoLoadsStarted.Task.WaitAsync(TimeSpan.FromSeconds(10));

            // Loadedイベント内のページ読み込み列挙が終わった後に確認する。
            // 2件をゲートで保持しているため、3件目が開始していれば上限違反を確定できる。
            int startedBeforeRelease = await uiDispatcher.InvokeAsync(
                () => Volatile.Read(ref startedLoads)).Task;
            int activeBeforeRelease = Volatile.Read(ref activeLoads);
            int maximumBeforeRelease = Volatile.Read(ref maximumConcurrentLoads);
            if (startedBeforeRelease != 2 || activeBeforeRelease != 2 || maximumBeforeRelease != 2)
            {
                throw new InvalidDataException(
                    $"サムネイル読み込み並列数が2件に制限されていません。" +
                    $"開始={startedBeforeRelease}, 実行中={activeBeforeRelease}, 最大={maximumBeforeRelease}");
            }

            releaseLoads.TrySetResult(true);
            await allLoadsCompleted.Task.WaitAsync(TimeSpan.FromSeconds(10));

            if (Volatile.Read(ref startedLoads) != 12 ||
                Volatile.Read(ref maximumConcurrentLoads) != 2 ||
                Volatile.Read(ref activeLoads) != 0)
            {
                throw new InvalidDataException(
                    $"サムネイル読み込み完了後の並列数集計が不正です。" +
                    $"開始={startedLoads}, 最大={maximumConcurrentLoads}, 実行中={activeLoads}");
            }

            Console.WriteLine("成功: サムネイル画像読み込みの最大同時実行数2件");
        }
        finally
        {
            releaseLoads.TrySetResult(true);
            await uiDispatcher.InvokeAsync(() =>
            {
                window?.Close();
            }).Task;
            uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Background);
            if (!dispatcherThread.Join(TimeSpan.FromSeconds(10)))
                throw new TimeoutException("サムネイル並列数テスト用Dispatcherが終了しませんでした。");
        }
    }

    private static async Task VerifyThumbnailSelectionAsync()
    {
        var dispatcherReady = new TaskCompletionSource<Dispatcher>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var dispatcherThread = new Thread(() =>
        {
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            dispatcherReady.TrySetResult(dispatcher);
            Dispatcher.Run();
        })
        {
            IsBackground = true,
            Name = "MMN thumbnail selection test UI"
        };
        dispatcherThread.SetApartmentState(ApartmentState.STA);
        dispatcherThread.Start();

        Dispatcher uiDispatcher = await dispatcherReady.Task.WaitAsync(TimeSpan.FromSeconds(10));
        var firstPageLoaded = new TaskCompletionSource<bool>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var secondPageLoaded = new TaskCompletionSource<bool>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var selectionActionFailed = new TaskCompletionSource<Exception>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        int firstPageLoadCount = 0;
        int secondPageLoadCount = 0;
        ThumbnailWindow? window = null;

        try
        {
            BitmapSource source = await uiDispatcher.InvokeAsync(() =>
            {
                BitmapSource image = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                image.Freeze();
                return image;
            }).Task;

            var dialogTask = uiDispatcher.InvokeAsync(() =>
            {
                var dialog = new ThumbnailWindow(
                    Enumerable.Range(0, 24).Select(index => $"selection-{index:D2}.png").ToArray(),
                    0,
                    (index, token) =>
                    {
                        token.ThrowIfCancellationRequested();
                        if (index < 12)
                        {
                            if (Interlocked.Increment(ref firstPageLoadCount) == 12)
                                firstPageLoaded.TrySetResult(true);
                        }
                        else if (Interlocked.Increment(ref secondPageLoadCount) == 12)
                        {
                            secondPageLoaded.TrySetResult(true);
                        }

                        return Task.FromResult(source);
                    });

                window = dialog;
                dialog.Loaded += (sender, args) =>
                {
                    _ = SelectSecondPageItemAsync(dialog);
                };
                bool? result = dialog.ShowDialog();
                return (Result: result, SelectedIndex: dialog.SelectedIndex);
            }).Task;

            async Task SelectSecondPageItemAsync(ThumbnailWindow window)
            {
                try
                {
                    await firstPageLoaded.Task.WaitAsync(TimeSpan.FromSeconds(10));
                    await uiDispatcher.InvokeAsync(() =>
                    {
                        var nextButton = (Button?)window.FindName("NextButton")
                            ?? throw new InvalidOperationException("サムネイルの次ページボタンが見つかりません。");
                        nextButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    }).Task;

                    await secondPageLoaded.Task.WaitAsync(TimeSpan.FromSeconds(10));
                    await uiDispatcher.InvokeAsync(() =>
                    {
                        var itemsControl = (ItemsControl?)window.FindName("ThumbnailItemsControl")
                            ?? throw new InvalidOperationException("サムネイル一覧コントロールが見つかりません。");
                        itemsControl.UpdateLayout();
                        DependencyObject container = itemsControl.ItemContainerGenerator.ContainerFromIndex(1)
                            ?? throw new InvalidOperationException("2件目のサムネイルコンテナが生成されていません。");
                        Button button = FindVisualChild<Button>(container)
                            ?? throw new InvalidOperationException("サムネイル選択ボタンが見つかりません。");
                        button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    }).Task;
                }
                catch (Exception exception)
                {
                    selectionActionFailed.TrySetResult(exception);
                }
            }

            (bool? Result, int? SelectedIndex) dialogResult =
                await dialogTask.WaitAsync(TimeSpan.FromSeconds(15));
            if (selectionActionFailed.Task.IsCompleted)
                throw new InvalidOperationException(
                    "サムネイル選択操作の実行に失敗しました。",
                    await selectionActionFailed.Task);
            if (dialogResult.Result != true || dialogResult.SelectedIndex != 13)
            {
                throw new InvalidDataException(
                    $"2ページ目の2件目を選択した結果が不正です。DialogResult={dialogResult.Result}, " +
                    $"SelectedIndex={dialogResult.SelectedIndex}");
            }

            Console.WriteLine("成功: サムネイル選択でモーダルウィンドウが確定し、2ページ目の絶対インデックス13を返す");
        }
        finally
        {
            await uiDispatcher.InvokeAsync(() => window?.Close()).Task;
            uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Background);
            if (!dispatcherThread.Join(TimeSpan.FromSeconds(10)))
                throw new TimeoutException("サムネイル選択テスト用Dispatcherが終了しませんでした。");
        }
    }

    private static T? FindVisualChild<T>(DependencyObject parent)
        where T : DependencyObject
    {
        for (int index = 0; index < VisualTreeHelper.GetChildrenCount(parent); index++)
        {
            DependencyObject child = VisualTreeHelper.GetChild(parent, index);
            if (child is T match)
                return match;

            T? nested = FindVisualChild<T>(child);
            if (nested is not null)
                return nested;
        }

        return null;
    }

    private static async Task VerifyToolbarCustomizationDialogAsync()
    {
        var dispatcherReady = new TaskCompletionSource<Dispatcher>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var dispatcherThread = new Thread(() =>
        {
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            dispatcherReady.TrySetResult(dispatcher);
            Dispatcher.Run();
        })
        {
            IsBackground = true,
            Name = "MMN toolbar customization integration test UI"
        };
        dispatcherThread.SetApartmentState(ApartmentState.STA);
        dispatcherThread.Start();

        Dispatcher uiDispatcher = await dispatcherReady.Task.WaitAsync(TimeSpan.FromSeconds(10));
        var interactionFailed = new TaskCompletionSource<Exception>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        ToolbarCustomizationWindow? activeDialog = null;
        try
        {
            var originalSettings = new ToolbarSettings();
            originalSettings.Normalize();

            var dialogTask = uiDispatcher.InvokeAsync(() =>
            {
                var dialog = new ToolbarCustomizationWindow(originalSettings);
                activeDialog = dialog;
                dialog.ContentRendered += (_, _) =>
                {
                    try
                    {
                        var displayMode = (ComboBox?)dialog.FindName("DisplayModeComboBox")
                            ?? throw new InvalidOperationException("ツールバー表示形式の選択欄が見つかりません。");
                        displayMode.SelectedIndex = (int)ToolbarDisplayMode.TextOnly;

                        var buttonList = (ListBox?)dialog.FindName("ButtonListBox")
                            ?? throw new InvalidOperationException("ツールバーボタン一覧が見つかりません。");
                        var option = ((IEnumerable<ToolbarButtonOption>?)buttonList.ItemsSource)?
                            .Single(item => item.CommandId == "ShowThumbnails")
                            ?? throw new InvalidOperationException("ShowThumbnailsの設定項目がありません。");
                        buttonList.ScrollIntoView(option);
                        buttonList.UpdateLayout();
                        int optionIndex = buttonList.Items.IndexOf(option);
                        DependencyObject container = buttonList.ItemContainerGenerator.ContainerFromIndex(optionIndex)
                            ?? throw new InvalidOperationException("ShowThumbnailsの項目コンテナが生成されていません。");
                        CheckBox checkbox = FindVisualChild<CheckBox>(container)
                            ?? throw new InvalidOperationException("ShowThumbnailsのチェックボックスが見つかりません。");
                        checkbox.IsChecked = true;

                        Button okButton = FindButtonByContent(dialog, "OK")
                            ?? throw new InvalidOperationException("ツールバー設定のOKボタンが見つかりません。");
                        okButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    }
                    catch (Exception exception)
                    {
                        interactionFailed.TrySetResult(exception);
                        dialog.Close();
                    }
                };

                bool? result = dialog.ShowDialog();
                return (Result: result, Settings: dialog.ResultSettings);
            }).Task;

            (bool? Result, ToolbarSettings? Settings) result =
                await dialogTask.WaitAsync(TimeSpan.FromSeconds(10));
            if (interactionFailed.Task.IsCompleted)
                throw new InvalidOperationException(
                    "ツールバー設定ダイアログの操作に失敗しました。",
                    await interactionFailed.Task);
            if (result.Result != true || result.Settings is null)
                throw new InvalidDataException("ツールバー設定のOK操作でダイアログが確定しませんでした。");
            if (result.Settings.DisplayMode != ToolbarDisplayMode.TextOnly)
                throw new InvalidDataException("ツールバー表示形式の変更が確定結果へ反映されていません。");
            if (!result.Settings.Buttons.Single(button => button.CommandId == "ShowThumbnails").IsVisible)
                throw new InvalidDataException("ShowThumbnailsの表示状態が確定結果へ反映されていません。");
            if (!originalSettings.Buttons.Select(button => button.CommandId)
                .SequenceEqual(result.Settings.Buttons.Select(button => button.CommandId)))
                throw new InvalidDataException("表示形式・表示状態の変更でツールバーボタン順が変化しています。");

            if (originalSettings.DisplayMode != ToolbarDisplayMode.IconOnly ||
                originalSettings.Buttons.Single(button => button.CommandId == "ShowThumbnails").IsVisible)
            {
                throw new InvalidDataException("ダイアログ編集中に元のToolbarSettingsが変更されています。");
            }

            Console.WriteLine("成功: ツールバー設定ダイアログの表示形式・ボタン表示を確定し、入力設定を非破壊");
        }
        finally
        {
            await uiDispatcher.InvokeAsync(() =>
            {
                if (activeDialog?.IsVisible == true)
                    activeDialog.Close();
            }).Task;
            uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Background);
            if (!dispatcherThread.Join(TimeSpan.FromSeconds(10)))
                throw new TimeoutException("ツールバー設定統合テスト用Dispatcherが終了しませんでした。");
        }
    }

    private static Button? FindButtonByContent(DependencyObject parent, string content)
    {
        for (int index = 0; index < VisualTreeHelper.GetChildrenCount(parent); index++)
        {
            DependencyObject child = VisualTreeHelper.GetChild(parent, index);
            if (child is Button button && string.Equals(
                button.Content as string, content, StringComparison.Ordinal))
                return button;

            Button? nested = FindButtonByContent(child, content);
            if (nested is not null)
                return nested;
        }

        return null;
    }

    private static async Task VerifyThumbnailFailureIsolationAsync()
    {
        var dispatcherReady = new TaskCompletionSource<Dispatcher>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var dispatcherThread = new Thread(() =>
        {
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            dispatcherReady.TrySetResult(dispatcher);
            Dispatcher.Run();
        })
        {
            IsBackground = true,
            Name = "MMN thumbnail failure integration test UI"
        };
        dispatcherThread.SetApartmentState(ApartmentState.STA);
        dispatcherThread.Start();

        Dispatcher uiDispatcher = await dispatcherReady.Task.WaitAsync(TimeSpan.FromSeconds(10));
        ThumbnailWindow? window = null;
        var allLoadAttemptsFinished = new TaskCompletionSource<bool>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        int loadAttempts = 0;

        try
        {
            BitmapSource source = await uiDispatcher.InvokeAsync(() =>
            {
                BitmapSource image = BitmapSource.Create(
                    2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
                image.Freeze();
                return image;
            }).Task;

            window = await uiDispatcher.InvokeAsync(() =>
            {
                var thumbnailWindow = new ThumbnailWindow(
                    Enumerable.Range(0, 12).Select(index => $"failure-{index:D2}.png").ToArray(),
                    0,
                    async (index, token) =>
                    {
                        await Task.Yield();
                        token.ThrowIfCancellationRequested();
                        if (index == 4)
                            throw new InvalidDataException("intentional thumbnail test failure");

                        if (Interlocked.Increment(ref loadAttempts) == 11)
                            allLoadAttemptsFinished.TrySetResult(true);
                        return source;
                    });
                thumbnailWindow.Show();
                return thumbnailWindow;
            }).Task;

            // 失敗項目も含め、12件すべてのローダー呼び出しが終了するまで待つ。
            // 失敗項目は例外を投げる前にカウントする。
            // そのため成功11件の完了を待ち、失敗項目の状態反映をDispatcher上で確認する。
            await allLoadAttemptsFinished.Task.WaitAsync(TimeSpan.FromSeconds(10));

            DateTime deadline = DateTime.UtcNow.AddSeconds(10);
            ThumbnailItem[] items = Array.Empty<ThumbnailItem>();
            while (DateTime.UtcNow < deadline)
            {
                items = await uiDispatcher.InvokeAsync(() =>
                {
                    var itemsControl = (ItemsControl?)window!.FindName("ThumbnailItemsControl")
                        ?? throw new InvalidOperationException("サムネイル一覧コントロールが見つかりません。");
                    return (itemsControl.ItemsSource as IEnumerable<ThumbnailItem>)?.ToArray()
                        ?? throw new InvalidOperationException("サムネイル一覧の項目ソースが不正です。");
                }).Task;

                bool failureReported = items.Length == 12 &&
                    items[4].Thumbnail is null &&
                    items[4].StatusText == "読み込み失敗";
                bool otherItemsLoaded = items.Where((_, index) => index != 4)
                    .All(item => item.Thumbnail is { IsFrozen: true });
                if (failureReported && otherItemsLoaded)
                    break;

                await Task.Delay(20);
            }

            if (items.Length != 12 ||
                items[4].Thumbnail is not null ||
                items[4].StatusText != "読み込み失敗" ||
                items.Where((_, index) => index != 4)
                    .Any(item => item.Thumbnail is not { IsFrozen: true }))
            {
                throw new InvalidDataException(
                    "1件のサムネイル読み込み失敗が他項目へ波及したか、失敗表示が正しくありません。");
            }

            Console.WriteLine("成功: サムネイル1件の読み込み失敗を個別表示し、他11件の読み込みを継続");
        }
        finally
        {
            await uiDispatcher.InvokeAsync(() => window?.Close()).Task;
            uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Background);
            if (!dispatcherThread.Join(TimeSpan.FromSeconds(10)))
                throw new TimeoutException("サムネイル失敗分離テスト用Dispatcherが終了しませんでした。");
        }
    }

    private static async Task VerifyTemporaryDecodeDiagnosticsAsync(string diagnosticsPath)
    {
        string privateDirectoryName = $"MMN-private-diagnostic-path-{Guid.NewGuid():N}";
        string privateDirectory = Path.Combine(Path.GetTempPath(), privateDirectoryName);
        Directory.CreateDirectory(privateDirectory);
        byte[] validPng = CreateTinyPngBytes();
        byte[] invalidImage = { 0x13, 0x37, 0x42, 0x99 };
        try
        {
            // Seek可能な通常ストリームは一時ファイル退避・診断の対象外であることを確認する。
            using (var seekableSource = new MemoryStream(validPng, writable: false))
            {
                BitmapSource seekableImage = ImageCacheService.DecodeStream(
                    seekableSource, temporaryDirectory: privateDirectory);
                if (seekableImage.PixelWidth != 2 ||
                    seekableImage.PixelHeight != 2 ||
                    !seekableImage.IsFrozen)
                    throw new InvalidDataException("Seek可能ストリームのデコード結果が不正です。");
            }
            if (Directory.GetFiles(privateDirectory, "MangaMeeyaNext-decode-*.tmp").Length != 0)
                throw new IOException("Seek可能ストリームのデコードで一時ファイルが作成されました。");

            using (var source = new NonSeekableReadStream(new MemoryStream(validPng)))
            {
                BitmapSource image = ImageCacheService.DecodeStream(
                    source, temporaryDirectory: privateDirectory);
                if (image.PixelWidth != 2 || image.PixelHeight != 2 || !image.IsFrozen)
                    throw new InvalidDataException("診断テスト用PNGのデコード結果が不正です。");
            }

            bool decodeFailed = false;
            try
            {
                using var source = new NonSeekableReadStream(new MemoryStream(invalidImage));
                _ = ImageCacheService.DecodeStream(source, temporaryDirectory: privateDirectory);
            }
            catch (Exception)
            {
                decodeFailed = true;
            }
            if (!decodeFailed)
                throw new InvalidOperationException("不正画像が失敗として記録されませんでした。");

            using (var cancellation = new CancellationTokenSource())
            using (var source = new NonSeekableReadStream(
                new MemoryStream(validPng), () => cancellation.Cancel()))
            {
                bool cancelled = false;
                try
                {
                    _ = ImageCacheService.DecodeStream(
                        source, cancellation.Token, privateDirectory);
                }
                catch (OperationCanceledException)
                {
                    cancelled = true;
                }
                if (!cancelled)
                    throw new InvalidOperationException("デコード中のキャンセルが発生しませんでした。");
            }

            string[] lines = await File.ReadAllLinesAsync(diagnosticsPath);
            if (lines.Length != 4)
                throw new InvalidDataException($"診断TSVの行数が不正です: {lines.Length}");
            string expectedHeader =
                "utc\toutcome\tattempt_bytes\ttotal_copied_bytes\tattempts\tsuccesses\tcancellations\tfailures\telapsed_ms";
            if (!string.Equals(lines[0], expectedHeader, StringComparison.Ordinal))
                throw new InvalidDataException("診断TSVのヘッダーが不正です。");

            string[][] rows = lines.Skip(1).Select(line => line.Split('\t')).ToArray();
            if (rows.Any(row => row.Length != 9))
                throw new InvalidDataException("診断TSVの列数が不正です。");
            if (rows[0][1] != "success" || rows[1][1] != "failed" || rows[2][1] != "cancelled")
                throw new InvalidDataException("診断TSVの成功・失敗・キャンセル分類が不正です。");

            long successBytes = long.Parse(rows[0][2], System.Globalization.CultureInfo.InvariantCulture);
            long failureBytes = long.Parse(rows[1][2], System.Globalization.CultureInfo.InvariantCulture);
            long cancelledBytes = long.Parse(rows[2][2], System.Globalization.CultureInfo.InvariantCulture);
            if (successBytes != validPng.Length ||
                failureBytes != invalidImage.Length ||
                cancelledBytes != validPng.Length)
                throw new InvalidDataException("診断TSVの試行ごとの退避バイト数が不正です。");

            long cumulative = successBytes + failureBytes + cancelledBytes;
            if (long.Parse(rows[2][3], System.Globalization.CultureInfo.InvariantCulture) != cumulative ||
                rows[2][4] != "3" || rows[2][5] != "1" ||
                rows[2][6] != "1" || rows[2][7] != "1")
                throw new InvalidDataException("診断TSVの累積バイト数または件数が不正です。");

            string log = string.Join(Environment.NewLine, lines);
            if (log.Contains(privateDirectoryName, StringComparison.Ordinal) ||
                log.Contains("image.png", StringComparison.Ordinal) ||
                log.Contains("archive.rar", StringComparison.Ordinal))
                throw new InvalidDataException("診断TSVに個別パスまたはファイル名が含まれています。");
            if (Directory.GetFiles(privateDirectory, "MangaMeeyaNext-decode-*.tmp").Length != 0)
                throw new IOException("診断テスト後に一時デコードファイルが残っています。");

            Console.WriteLine("成功: 一時デコード診断TSVの分類・集計・匿名性");
        }
        finally
        {
            if (Directory.Exists(privateDirectory))
                Directory.Delete(privateDirectory, recursive: true);
        }
    }

    private static byte[] CreateTinyPngBytes()
    {
        var source = BitmapSource.Create(
            2, 2, 96, 96, PixelFormats.Bgra32, null, new byte[16], 8);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(source));
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }

    private sealed class NonSeekableReadStream : Stream
    {
        private readonly Stream _inner;
        private Action? _afterRead;

        public NonSeekableReadStream(Stream inner, Action? afterRead = null)
        {
            _inner = inner;
            _afterRead = afterRead;
        }

        public override bool CanRead => _inner.CanRead;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position
        {
            get => throw new NotSupportedException();
            set => throw new NotSupportedException();
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            int read = _inner.Read(buffer, offset, count);
            if (read > 0)
                Interlocked.Exchange(ref _afterRead, null)?.Invoke();
            return read;
        }

        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            if (disposing)
                _inner.Dispose();
            base.Dispose(disposing);
        }
    }

    private static string RequireEnvironmentPath(string name)
    {
        string? value = Environment.GetEnvironmentVariable(name);
        if (string.IsNullOrWhiteSpace(value) || !File.Exists(value) && name != "MMN_REAL_RAR_FIXTURE_DIR")
            throw new InvalidOperationException($"環境変数 {name} に有効なパスが設定されていません。");
        if (name == "MMN_REAL_RAR_FIXTURE_DIR" && !Directory.Exists(value))
            throw new DirectoryNotFoundException("実RARテストデータのディレクトリがありません。");
        return Path.GetFullPath(value);
    }

    private static async Task RunArchitectureAsync(
        SusiePluginArchitecture architecture,
        string bridgePath,
        string pluginPath,
        string fixtureDirectory)
    {
        var plugin = new SusiePluginEntry
        {
            Path = pluginPath,
            Architecture = architecture,
            IsEnabled = true,
            IsPresent = true,
            Priority = 0
        };

        await using var loader = new SusieImageLoaderService(
            requestedArchitecture => requestedArchitecture == architecture
                ? bridgePath
                : throw new NotSupportedException($"未対応のbit数です: {requestedArchitecture}"),
            new[] { plugin },
            startupTimeout: TimeSpan.FromSeconds(15),
            requestTimeout: TimeSpan.FromSeconds(15));

        await loader.InitializeAsync();
        if (!loader.SupportsExtension(".png"))
            throw new InvalidOperationException($"{architecture}: ifpngがPNG拡張子を宣言していません。");

        foreach (string fixtureName in new[]
        {
            "rar3.rar",
            "rar3-solid.rar",
            "rar5.rar",
            "rar5-solid.rar"
        })
        {
            await VerifyArchiveThroughImageCacheAsync(
                loader, architecture, fixtureDirectory, fixtureName);
        }
    }

    private static async Task VerifyArchiveThroughImageCacheAsync(
        SusieImageLoaderService loader,
        SusiePluginArchitecture architecture,
        string fixtureDirectory,
        string fixtureName)
    {
        string archivePath = Path.Combine(fixtureDirectory, fixtureName);
        if (!File.Exists(archivePath))
            throw new FileNotFoundException($"実RARテストデータがありません: {fixtureName}");

        using var archive = ArchiveImageCollection.Open(
            archivePath,
            isSupportedImage: entryPath => Path.GetExtension(entryPath)
                .Equals(".png", StringComparison.OrdinalIgnoreCase));
        if (archive.Images.Count != 1)
            throw new InvalidDataException($"{fixtureName}: PNG画像数が1ではありません（{archive.Images.Count}）。");

        ArchiveImageEntry entry = archive.Images[0];
        using (Stream headerStream = archive.OpenImageStream(entry))
        {
            ImageDimensions? dimensions = ImageHeaderReader.TryReadDimensions(headerStream);
            if (!dimensions.HasValue)
                throw new InvalidDataException($"{fixtureName}: PNGヘッダー寸法を取得できません。");

            using var cache = new ImageCacheService(4 * 1024 * 1024);
            string cacheKey = $"archive://real-rar-susie-cache/{architecture}/{fixtureName}/0";

            BitmapSource bitmap = await cache.GetDecodedAsync(cacheKey, async cancellationToken =>
            {
                using MemoryStream imageStream = await archive.OpenImageAsync(entry, cancellationToken);
                if (!imageStream.TryGetBuffer(out ArraySegment<byte> segment) || segment.Array is null)
                    throw new InvalidDataException("書庫画像データのメモリバッファを取得できません。");

                var imageData = new ReadOnlyMemory<byte>(
                    segment.Array, segment.Offset, checked((int)imageStream.Length));
                return await loader.LoadImageAsync(
                    imageData,
                    Path.GetExtension(entry.EntryPath),
                    _ => throw new InvalidOperationException(
                        "SusieOnlyでは標準デコーダーを呼び出しません。"),
                    SusieLoaderMode.SusieOnly,
                    cancellationToken);
            });

            if (bitmap.PixelWidth != dimensions.Value.Width ||
                bitmap.PixelHeight != dimensions.Value.Height)
                throw new InvalidDataException(
                    $"{fixtureName}/{architecture}: ヘッダー寸法 {dimensions.Value.Width}x{dimensions.Value.Height} と" +
                    $"デコード寸法 {bitmap.PixelWidth}x{bitmap.PixelHeight} が一致しません。");
            if (!bitmap.IsFrozen)
                throw new InvalidOperationException($"{fixtureName}/{architecture}: BitmapSourceがFreezeされていません。");
            if (!cache.IsCachedKey(cacheKey) || cache.CachedCount != 1)
                throw new InvalidOperationException($"{fixtureName}/{architecture}: デコード結果がキャッシュへ正常登録されていません。");

            // 2回目はデコーダーを呼ばず、同じBitmapSourceがキャッシュから返ることを確認する。
            BitmapSource cached = await cache.GetDecodedAsync(
                cacheKey,
                _ => throw new InvalidOperationException("キャッシュヒット時に再デコードされました。"));
            if (!ReferenceEquals(bitmap, cached))
                throw new InvalidOperationException($"{fixtureName}/{architecture}: キャッシュヒットで同じBitmapSourceが返りません。");
        }

        Console.WriteLine($"成功: {fixtureName} / {architecture} / ImageCacheService");
    }
}

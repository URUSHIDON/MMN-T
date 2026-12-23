namespace MangaMeeyaNext;

/// <summary>
/// 表示対象になった先読み画像を共有デコードから切り離さないよう、
/// 表示要求の登録後に残りの先読み待機者をキャンセルする。
/// </summary>
public static class PrefetchPromotionCoordinator
{
    public static Task<T> StartDisplayAndCancelPrefetch<T>(
        Func<Task<T>> startDisplay,
        Action cancelPrefetch)
    {
        ArgumentNullException.ThrowIfNull(startDisplay);
        ArgumentNullException.ThrowIfNull(cancelPrefetch);

        Task<T> displayTask;
        try
        {
            // asyncメソッドは最初のawaitまで同期実行されるため、
            // 呼び出し元の共有読み込み待機者がここで登録される。
            displayTask = startDisplay();
        }
        finally
        {
            cancelPrefetch();
        }

        return displayTask
            ?? throw new InvalidOperationException("表示読み込みタスクが作成されませんでした。");
    }
}

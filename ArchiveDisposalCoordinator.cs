namespace MangaMeeyaNext;

/// <summary>
/// キャッシュの読み込みが完了してから、その読み込み元となる書庫を破棄する。
/// </summary>
public static class ArchiveDisposalCoordinator
{
    public static async Task DisposeAfterPendingLoadsAsync(
        Func<Task> waitForPendingLoads,
        Action? disposeArchive)
    {
        ArgumentNullException.ThrowIfNull(waitForPendingLoads);
        try
        {
            await waitForPendingLoads().ConfigureAwait(false);
        }
        finally
        {
            disposeArchive?.Invoke();
        }
    }
}

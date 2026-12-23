namespace MangaMeeyaNext;

/// <summary>
/// アプリ終了時に、進行中の書庫オープン処理がすべて終了するまで追跡する。
/// </summary>
public sealed class ArchiveOpenTaskTracker
{
    private readonly object _sync = new();
    private readonly HashSet<Task> _pending = new();

    public void Track(Task task)
    {
        ArgumentNullException.ThrowIfNull(task);
        lock (_sync)
            _pending.Add(task);

        _ = task.ContinueWith(
            completed =>
            {
                lock (_sync)
                    _pending.Remove(completed);
            },
            CancellationToken.None,
            TaskContinuationOptions.ExecuteSynchronously,
            TaskScheduler.Default);
    }

    public async Task WaitForPendingAsync()
    {
        while (true)
        {
            Task[] pending;
            lock (_sync)
            {
                _pending.RemoveWhere(task => task.IsCompleted);
                pending = _pending.ToArray();
            }

            if (pending.Length == 0)
                return;

            try
            {
                await Task.WhenAll(pending).ConfigureAwait(false);
            }
            catch
            {
                // 個々のオープン処理の失敗は呼び出し元で処理済み。完了だけを待つ。
            }
        }
    }
}

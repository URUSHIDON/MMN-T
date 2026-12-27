namespace MangaMeeyaNext;

/// <summary>書庫切替時に開始した非同期退役処理を追跡し、終了前に全て回収する。</summary>
public sealed class ArchiveRetirementTaskTracker
{
    private readonly object _sync = new();
    private readonly HashSet<Task> _pending = new();
    private bool _accepting = true;

    public int PendingCount
    {
        get
        {
            lock (_sync)
                return _pending.Count;
        }
    }

    public void Track(Task task)
    {
        ArgumentNullException.ThrowIfNull(task);
        lock (_sync)
        {
            if (!_accepting)
                throw new InvalidOperationException("書庫退役タスクの受付は停止しています。");
            _pending.Add(task);
        }

        // 完了タスクが次の書庫切替やアプリ終了まで残り続けないよう、完了時点で追跡集合から外す。
        // 例外もこの継続処理内で観測し、未観測例外として残さない。
        _ = task.ContinueWith(
            completed =>
            {
                _ = completed.Exception;
                lock (_sync)
                    _pending.Remove(completed);
            },
            CancellationToken.None,
            TaskContinuationOptions.ExecuteSynchronously,
            TaskScheduler.Default);
    }

    /// <summary>新規登録を停止し、登録済みの退役処理が全て完了するまで待機する。</summary>
    public async Task StopAndWaitForPendingAsync()
    {
        Task[] pending;
        lock (_sync)
        {
            _accepting = false;
            pending = _pending.ToArray();
        }

        while (pending.Length > 0)
        {
            try
            {
                await Task.WhenAll(pending).ConfigureAwait(false);
            }
            catch
            {
                // 個々の後始末の失敗で他の書庫の回収を止めない。例外は下で観測する。
            }

            lock (_sync)
            {
                pending = _pending.ToArray();
            }
        }
    }

}

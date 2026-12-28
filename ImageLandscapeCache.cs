using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace MangaMeeyaNext;

/// <summary>
/// 画像ヘッダーの横長判定をバックグラウンドで共有・キャッシュする。
/// 同じ画像を複数要求が待機している間は共有し、最後の待機者が離れた未完了要求はキャンセルする。
/// </summary>
public sealed class ImageLandscapeCache
{
    private sealed class PendingRead
    {
        public PendingRead(
            (long Generation, string Key) key,
            string originalKey,
            CancellationToken generationToken)
        {
            Key = key;
            OriginalKey = originalKey;
            Cancellation = CancellationTokenSource.CreateLinkedTokenSource(generationToken);
        }

        public (long Generation, string Key) Key { get; }
        public string OriginalKey { get; }
        public CancellationTokenSource Cancellation { get; }
        public Task<bool> ReadTask { get; set; } = System.Threading.Tasks.Task.FromResult(false);
        public int WaiterCount { get; set; }
        public bool Completed { get; set; }
        public TaskCompletionSource Drained { get; } =
            new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private readonly object _gate = new();
    private readonly SemaphoreSlim _readSlots = new(2, 2);
    private readonly Dictionary<string, bool> _results =
        new(StringComparer.OrdinalIgnoreCase);
    private CancellationTokenSource _generationCancellation = new();
    private readonly Dictionary<(long Generation, string Key), PendingRead> _pending = new();
    // 待機者が離れた要求も、同期I/Oが終わるまでは書庫破棄待ちの対象に残す。
    private readonly HashSet<PendingRead> _activeReads = new();
    private long _generation;

    public int PendingReadCount
    {
        get { lock (_gate) return _activeReads.Count; }
    }

    public bool TryGet(string key, out bool isLandscape)
    {
        ArgumentNullException.ThrowIfNull(key);
        lock (_gate)
            return _results.TryGetValue(key, out isLandscape);
    }

    public Task<bool> GetAsync(
        string key,
        Func<Stream> openStream,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(openStream);
        return GetAsync(key, _ => openStream(), cancellationToken);
    }

    public async Task<bool> GetAsync(
        string key,
        Func<CancellationToken, Stream> openStream,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(key);
        ArgumentNullException.ThrowIfNull(openStream);
        cancellationToken.ThrowIfCancellationRequested();

        PendingRead pendingRead;
        lock (_gate)
        {
            if (_results.TryGetValue(key, out bool cached))
                return cached;

            var pendingKey = (_generation, key.ToUpperInvariant());
            if (!_pending.TryGetValue(pendingKey, out PendingRead? existing) ||
                existing is null || existing.Cancellation.IsCancellationRequested)
            {
                // タスク開始前に最初の待機者を登録し、即時完了との競合を防ぐ。
                pendingRead = new PendingRead(
                    pendingKey, key, _generationCancellation.Token)
                {
                    WaiterCount = 1
                };
                _pending[pendingKey] = pendingRead;
                _activeReads.Add(pendingRead);
                pendingRead.ReadTask = System.Threading.Tasks.Task.Run(async () =>
                {
                    bool slotAcquired = false;
                    try
                    {
                        await _readSlots.WaitAsync(pendingRead.Cancellation.Token)
                            .ConfigureAwait(false);
                        slotAcquired = true;
                        pendingRead.Cancellation.Token.ThrowIfCancellationRequested();
                        using Stream stream = openStream(pendingRead.Cancellation.Token);
                        ImageDimensions? dimensions = ImageHeaderReader.TryReadDimensions(stream);
                        pendingRead.Cancellation.Token.ThrowIfCancellationRequested();
                        return dimensions is { } size && size.Width > size.Height;
                    }
                    catch (OperationCanceledException)
                    {
                        // 要求自身のキャンセルだけでなく、読み取り元が独立して通知したキャンセルも
                        // 「通常ページ」と誤判定せず、呼び出し元へ失敗として伝える。
                        throw;
                    }
                    catch
                    {
                        // ヘッダーを取得できない画像は通常ページとして扱う。
                        return false;
                    }
                    finally
                    {
                        if (slotAcquired)
                            _readSlots.Release();
                    }
                });

                _ = pendingRead.ReadTask.ContinueWith(
                    completed => CompletePendingRead(pendingRead, completed),
                    CancellationToken.None,
                    TaskContinuationOptions.ExecuteSynchronously,
                    TaskScheduler.Default);
            }
            else
            {
                pendingRead = existing;
                pendingRead.WaiterCount++;
            }
        }

        try
        {
            using var linkedCancellation = CancellationTokenSource.CreateLinkedTokenSource(
                cancellationToken, pendingRead.Cancellation.Token);
            return await pendingRead.ReadTask.WaitAsync(linkedCancellation.Token)
                .ConfigureAwait(false);
        }
        finally
        {
            ReleaseWaiter(pendingRead);
        }
    }

    private void CompletePendingRead(PendingRead pendingRead, Task<bool> completed)
    {
        bool disposeCancellation = false;
        bool removedFromActiveReads = false;
        lock (_gate)
        {
            pendingRead.Completed = true;
            if (completed.Status == TaskStatus.RanToCompletion &&
                pendingRead.Key.Generation == _generation &&
                !pendingRead.Cancellation.IsCancellationRequested)
            {
                _results[pendingRead.OriginalKey] = completed.Result;
            }

            if (_pending.TryGetValue(pendingRead.Key, out PendingRead? current) &&
                ReferenceEquals(current, pendingRead))
            {
                _pending.Remove(pendingRead.Key);
            }

            if (pendingRead.WaiterCount == 0)
            {
                removedFromActiveReads = _activeReads.Remove(pendingRead);
                disposeCancellation = true;
            }
        }

        if (removedFromActiveReads)
            pendingRead.Drained.TrySetResult();
        if (disposeCancellation)
            pendingRead.Cancellation.Dispose();
    }

    private void ReleaseWaiter(PendingRead pendingRead)
    {
        bool cancelRead = false;
        bool disposeCancellation = false;
        bool removedFromActiveReads = false;
        lock (_gate)
        {
            pendingRead.WaiterCount--;
            if (pendingRead.WaiterCount == 0)
            {
                if (pendingRead.Completed)
                {
                    removedFromActiveReads = _activeReads.Remove(pendingRead);
                    disposeCancellation = true;
                }
                else if (!pendingRead.ReadTask.IsCompleted)
                {
                    // 同じ画像を待つ他の要求がなければ、未開始のI/Oを含めて古い要求を止める。
                    if (_pending.TryGetValue(pendingRead.Key, out PendingRead? current) &&
                        ReferenceEquals(current, pendingRead))
                    {
                        _pending.Remove(pendingRead.Key);
                    }
                    cancelRead = true;
                }
                // Task完了後・継続処理前の競合窓では、完了継続側に後始末を任せる。
            }
        }

        if (cancelRead)
        {
            try
            {
                pendingRead.Cancellation.Cancel();
            }
            catch (ObjectDisposedException)
            {
                // 読み取り完了の継続処理が先にCTSを破棄した場合は何もしない。
            }
        }
        if (removedFromActiveReads)
            pendingRead.Drained.TrySetResult();
        if (disposeCancellation)
            pendingRead.Cancellation.Dispose();
    }

    /// <summary>フォルダー／書庫切替時に旧ソースの結果を無効化する。</summary>
    public void Clear() =>
        _ = ClearAndWaitForPendingReadsAsync();

    /// <summary>
    /// 現在の世代を無効化して全ての読み取り要求をキャンセルし、実行中のヘッダー読み取りが
    /// ストリームを解放するまで待機する。書庫破棄前の同期に使用する。
    /// </summary>
    public Task ClearAndWaitForPendingReadsAsync()
    {
        PendingRead[] pendingReads;
        CancellationTokenSource previousGeneration;
        lock (_gate)
        {
            _generation++;
            _results.Clear();
            pendingReads = _activeReads.ToArray();
            _pending.Clear();
            previousGeneration = _generationCancellation;
            _generationCancellation = new CancellationTokenSource();
        }

        // 先にキャンセルして、SemaphoreSlim待機中と実行中の旧要求を解除する。
        previousGeneration.Cancel();
        previousGeneration.Dispose();
        return WaitForReadsToFinishAsync(pendingReads);
    }

    private static async Task WaitForReadsToFinishAsync(PendingRead[] pendingReads)
    {
        if (pendingReads.Length == 0)
            return;

        try
        {
            // GetAsyncの待機側がキャンセル済みでも、実際の同期I/OとStream.Disposeの
            // 完了を待つ。ArchiveImageCollectionの破棄はこの後に行う。
            await Task.WhenAll(pendingReads.Select(read => read.ReadTask)).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            // ソース切替・終了・待機者不在に伴うキャンセルは正常な完了として扱う。
        }
        catch
        {
            // 個別ヘッダーの失敗で書庫解放を妨げない。
        }

        // 読み取りTaskの完了直後はGetAsync側のfinallyがまだ実行中の可能性がある。
        // 全待機者の後始末も終わってから戻ることで、旧世代のPendingRead参照を残さない。
        await Task.WhenAll(pendingReads.Select(read => read.Drained.Task)).ConfigureAwait(false);
    }
}

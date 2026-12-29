using System;
using System.Threading;
using System.Threading.Tasks;

namespace MangaMeeyaNext;

internal enum PageNavigationStepResult
{
    Moved,
    Retry,
    Stop
}

/// <summary>
/// 非同期の表示単位判定を伴うページ移動要求を直列化する。
/// 同方向の入力は合算し、逆方向への反転では古い待機だけをキャンセルする。
/// </summary>
internal sealed class PageNavigationCoordinator
{
    private readonly object _gate = new();
    private int _pendingDelta;
    private bool _isProcessing;
    private CancellationTokenSource? _activeCancellation;
    private Task? _processingTask;

    public int PendingDelta
    {
        get { lock (_gate) return _pendingDelta; }
    }

    public Task EnqueueAsync(
        int requestedDelta,
        Func<int, CancellationToken, Task<PageNavigationStepResult>> processStepAsync,
        Action<Exception> onError,
        Func<bool> canContinue)
    {
        ArgumentNullException.ThrowIfNull(processStepAsync);
        ArgumentNullException.ThrowIfNull(onError);
        ArgumentNullException.ThrowIfNull(canContinue);
        if (requestedDelta == 0)
            return Task.CompletedTask;

        CancellationTokenSource? cancellationToRequest = null;
        Task task;
        TaskCompletionSource? completion = null;
        lock (_gate)
        {
            bool continuesSameDirection = _isProcessing &&
                _pendingDelta != 0 &&
                Math.Sign(_pendingDelta) == Math.Sign(requestedDelta);
            if (!continuesSameDirection)
                cancellationToRequest = _activeCancellation;

            _pendingDelta = PageMovementDelta.Accumulate(_pendingDelta, requestedDelta);
            if (_isProcessing)
            {
                task = _processingTask ?? Task.CompletedTask;
            }
            else
            {
                _isProcessing = true;
                completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                _processingTask = completion.Task;
                task = completion.Task;
            }
        }

        CancelSafely(cancellationToRequest);
        if (completion is not null)
            _ = ProcessQueueAsync(processStepAsync, onError, canContinue, completion);
        return task;
    }

    /// <summary>ソース切替・ページ指定・終了など、現在の移動要求を無効化する。</summary>
    public void Cancel()
    {
        CancellationTokenSource? cancellation;
        lock (_gate)
        {
            _pendingDelta = 0;
            cancellation = _activeCancellation;
        }
        CancelSafely(cancellation);
    }

    private async Task ProcessQueueAsync(
        Func<int, CancellationToken, Task<PageNavigationStepResult>> processStepAsync,
        Action<Exception> onError,
        Func<bool> canContinue,
        TaskCompletionSource completion)
    {
        try
        {
            while (true)
            {
                int direction;
                CancellationTokenSource stepCancellation;
                lock (_gate)
                {
                    if (!canContinue())
                        _pendingDelta = 0;
                    if (_pendingDelta == 0)
                    {
                        _isProcessing = false;
                        _processingTask = null;
                        _activeCancellation = null;
                        completion.TrySetResult();
                        return;
                    }
                    direction = Math.Sign(_pendingDelta);
                    stepCancellation = new CancellationTokenSource();
                    _activeCancellation = stepCancellation;
                }

                PageNavigationStepResult result;
                try
                {
                    result = await processStepAsync(direction, stepCancellation.Token);
                }
                catch (OperationCanceledException) when (stepCancellation.IsCancellationRequested)
                {
                    // 方向反転・ソース切替などで古くなった待機だけを破棄し、最新要求を再評価する。
                    continue;
                }
                catch (Exception ex)
                {
                    lock (_gate)
                        _pendingDelta = 0;
                    onError(ex);
                    continue;
                }
                finally
                {
                    lock (_gate)
                    {
                        if (ReferenceEquals(_activeCancellation, stepCancellation))
                            _activeCancellation = null;
                    }
                    stepCancellation.Dispose();
                }

                lock (_gate)
                {
                    switch (result)
                    {
                        case PageNavigationStepResult.Moved:
                            if (_pendingDelta != 0 && Math.Sign(_pendingDelta) == direction)
                                _pendingDelta -= direction;
                            break;
                        case PageNavigationStepResult.Retry:
                            break;
                        case PageNavigationStepResult.Stop:
                            _pendingDelta = 0;
                            break;
                        default:
                            throw new ArgumentOutOfRangeException(nameof(result));
                    }
                }
            }
        }
        finally
        {
            lock (_gate)
            {
                if (ReferenceEquals(_processingTask, completion.Task))
                {
                    _isProcessing = false;
                    _processingTask = null;
                    _activeCancellation = null;
                }
            }
            completion.TrySetResult();
        }
    }

    private static void CancelSafely(CancellationTokenSource? cancellation)
    {
        if (cancellation is null)
            return;
        try
        {
            cancellation.Cancel();
        }
        catch (ObjectDisposedException)
        {
            // 読み取り完了とキャンセル要求が競合した場合は、既に後始末済みとして扱う。
        }
    }
}

using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

namespace MangaMeeyaNext;

/// <summary>
/// 画像ヘッダーの横長判定をバックグラウンドで共有・キャッシュする。
/// 読み込み要求の待機だけをキャンセルでき、共有中のヘッダー読み取りは他の要求のために継続する。
/// </summary>
public sealed class ImageLandscapeCache
{
    private readonly object _gate = new();
    private readonly SemaphoreSlim _readSlots = new(2, 2);
    private readonly Dictionary<string, bool> _results =
        new(StringComparer.OrdinalIgnoreCase);
    private CancellationTokenSource _generationCancellation = new();
    private readonly Dictionary<(long Generation, string Key), Task<bool>> _pending = new();
    private long _generation;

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

        Task<bool> readTask;
        long generation;
        CancellationToken generationToken;
        string normalizedKey = key.ToUpperInvariant();
        var pendingKey = default((long Generation, string Key));

        lock (_gate)
        {
            if (_results.TryGetValue(key, out bool cached))
                return cached;

            generation = _generation;
            generationToken = _generationCancellation.Token;
            pendingKey = (generation, normalizedKey);
            if (!_pending.TryGetValue(pendingKey, out Task<bool>? existing))
            {
                readTask = Task.Run(async () =>
                {
                    await _readSlots.WaitAsync(generationToken).ConfigureAwait(false);
                    try
                    {
                        generationToken.ThrowIfCancellationRequested();
                        using Stream stream = openStream(generationToken);
                        ImageDimensions? dimensions = ImageHeaderReader.TryReadDimensions(stream);
                        generationToken.ThrowIfCancellationRequested();
                        return dimensions is { } size && size.Width > size.Height;
                    }
                    catch (OperationCanceledException) when (generationToken.IsCancellationRequested)
                    {
                        throw;
                    }
                    catch
                    {
                        // ヘッダーを取得できない画像は通常ページとして扱う。
                        return false;
                    }
                    finally
                    {
                        _readSlots.Release();
                    }
                });

                // 待機側がキャンセル／破棄されても、完了結果の登録とタスク解放を行う。
                _ = readTask.ContinueWith(
                    completed =>
                    {
                        lock (_gate)
                        {
                            if (completed.Status == TaskStatus.RanToCompletion &&
                                generation == _generation)
                                _results[key] = completed.Result;

                            if (_pending.TryGetValue(pendingKey, out Task<bool>? current) &&
                                ReferenceEquals(current, completed))
                                _pending.Remove(pendingKey);
                        }
                    },
                    CancellationToken.None,
                    TaskContinuationOptions.ExecuteSynchronously,
                    TaskScheduler.Default);
                _pending.Add(pendingKey, readTask);
            }
            else
            {
                readTask = existing;
            }
        }

        using var linkedCancellation = CancellationTokenSource.CreateLinkedTokenSource(
            cancellationToken, generationToken);
        bool result = await readTask.WaitAsync(linkedCancellation.Token).ConfigureAwait(false);
        lock (_gate)
        {
            if (generation == _generation)
                _results[key] = result;
            if (_pending.TryGetValue(pendingKey, out Task<bool>? current) &&
                ReferenceEquals(current, readTask))
                _pending.Remove(pendingKey);
        }
        return result;
    }

    /// <summary>フォルダー／書庫切替時に旧ソースの結果を無効化する。</summary>
    public void Clear()
    {
        CancellationTokenSource previousGeneration;
        lock (_gate)
        {
            _generation++;
            _results.Clear();
            _pending.Clear();
            previousGeneration = _generationCancellation;
            _generationCancellation = new CancellationTokenSource();
        }

        // 古いソースの待機列を解除する。実行中の同期ヘッダー読み取りは完了時に
        // 世代トークンを再確認し、古い結果を新しいソースへ登録しない。
        previousGeneration.Cancel();
        previousGeneration.Dispose();
    }
}

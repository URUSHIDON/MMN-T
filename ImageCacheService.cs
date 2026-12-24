using System.Collections.Concurrent;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext;

public sealed class ImageCacheService : IDisposable
{
    /// <summary>
    /// 同一キーの読み込みを共有しつつ、待機者がいなくなった先読みだけをキャンセルする。
    /// 表示要求など別の待機者が残っている場合は共有読み込みを継続する。
    /// </summary>
    private sealed class InflightLoad
    {
        private readonly object _sync = new();
        private readonly CancellationToken _shutdownToken;
        private readonly Func<CancellationToken, Task<BitmapSource>> _load;
        private readonly Action<InflightLoad> _onCompleted;
        private readonly Lazy<Task<BitmapSource>> _task;
        private CancellationTokenSource? _cancellation;
        private int _waiters;
        private bool _abandoned;

        public InflightLoad(
            CancellationToken shutdownToken,
            Func<CancellationToken, Task<BitmapSource>> load,
            Action<InflightLoad> onCompleted)
        {
            _shutdownToken = shutdownToken;
            _load = load;
            _onCompleted = onCompleted;
            _task = new Lazy<Task<BitmapSource>>(
                Start,
                LazyThreadSafetyMode.ExecutionAndPublication);
        }

        public Task<BitmapSource> CompletionTask => _task.Value;

        public bool TryAcquire(out Task<BitmapSource> task)
        {
            lock (_sync)
            {
                if (_abandoned)
                {
                    task = _task.Value;
                    return false;
                }

                _waiters++;
                try
                {
                    task = _task.Value;
                    return true;
                }
                catch
                {
                    _waiters--;
                    throw;
                }
            }
        }

        public void ReleaseWaiter()
        {
            CancellationTokenSource? cancellation = null;
            lock (_sync)
            {
                if (_waiters > 0)
                    _waiters--;

                if (_waiters == 0 && _task.IsValueCreated && !_task.Value.IsCompleted)
                {
                    _abandoned = true;
                    cancellation = _cancellation;
                }
            }

            if (cancellation is not null)
            {
                try { cancellation.Cancel(); }
                catch (ObjectDisposedException) { }
            }
        }

        private Task<BitmapSource> Start()
        {
            var cancellation = CancellationTokenSource.CreateLinkedTokenSource(_shutdownToken);
            _cancellation = cancellation;
            Task<BitmapSource> task;
            try
            {
                task = _load(cancellation.Token);
            }
            catch
            {
                _onCompleted(this);
                cancellation.Dispose();
                throw;
            }

            _ = ObserveCompletionAsync(task, cancellation);
            return task;
        }

        private async Task ObserveCompletionAsync(
            Task<BitmapSource> task,
            CancellationTokenSource cancellation)
        {
            try { await task.ConfigureAwait(false); }
            catch { /* 呼び出し元が本体タスクの結果・例外を受け取る。 */ }
            finally
            {
                _onCompleted(this);
                cancellation.Dispose();
            }
        }
    }
    private readonly WeightedLruCache<string, BitmapSource> _cache;
    private readonly ConcurrentDictionary<string, InflightLoad> _inflight =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly SemaphoreSlim _decodeSlots = new(2, 2);
    private readonly CancellationTokenSource _shutdown = new();
    // 新規読み込みの受付とDispose開始を同じロックで直列化する。
    private readonly object _lifecycleSync = new();
    private bool _disposed;

    public ImageCacheService(long budgetBytes)
    {
        _cache = new WeightedLruCache<string, BitmapSource>(
            Math.Max(1, budgetBytes), StringComparer.OrdinalIgnoreCase);
    }

    public int CachedCount => _cache.Count;
    public long CurrentBytes => _cache.CurrentWeight;
    public long BudgetBytes => _cache.Capacity;

    public bool IsCached(string path) => IsCachedKey(Path.GetFullPath(path));

    public bool IsCachedKey(string cacheKey) =>
        _cache.TryGet(cacheKey, out _);

    public void SetBudget(long budgetBytes) =>
        _cache.SetCapacity(Math.Max(1, budgetBytes));

    public void SetPinnedPaths(IEnumerable<string> paths) =>
        SetPinnedKeys(paths.Select(NormalizeCacheKey));

    /// <summary>
    /// 通常ファイルは絶対パスへ正規化し、書庫内画像の仮想キーはそのまま保持する。
    /// </summary>
    public static string NormalizeCacheKey(string key)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(key);
        return key.StartsWith("archive://", StringComparison.OrdinalIgnoreCase)
            ? key
            : Path.GetFullPath(key);
    }

    public void SetPinnedKeys(IEnumerable<string> cacheKeys) =>
        _cache.SetPinnedKeys(cacheKeys);

    /// <summary>
    /// 読み込み完了済みの指定キーだけをキャッシュとピン留め対象から除去する。
    /// 呼び出し元は対象キーの進行中読み込みを先に待機すること。
    /// </summary>
    public void RemoveCachedKeys(IEnumerable<string> cacheKeys) =>
        _cache.RemoveKeys(cacheKeys);

    public Task<BitmapSource> GetAsync(
        string path, CancellationToken cancellationToken = default)
    {
        string key = Path.GetFullPath(path);
        return GetAsync(
            key,
            _ => Task.FromResult<Stream>(new FileStream(
                key, FileMode.Open, FileAccess.Read,
                FileShare.ReadWrite | FileShare.Delete,
                bufferSize: 128 * 1024,
                options: FileOptions.SequentialScan)),
            cancellationToken);
    }

    /// <summary>
    /// 任意の画像ソースから読み込む。cacheKeyはソースの寿命中に一意かつ安定している必要がある。
    /// ストリームの生成処理は共有デコードタスク内で一度だけ実行する。
    /// </summary>
    public Task<BitmapSource> GetAsync(
        string cacheKey,
        Func<CancellationToken, Task<Stream>> openStreamAsync,
        CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cacheKey);
        ArgumentNullException.ThrowIfNull(openStreamAsync);
        return GetDecodedAsync(cacheKey, async token =>
        {
            await using Stream stream = await openStreamAsync(token).ConfigureAwait(false);
            return DecodeBitmap(stream);
        }, cancellationToken);
    }

    /// <summary>
    /// 任意のデコーダーで生成したBitmapSourceを、通常画像と同じ共有読み込み・LRUキャッシュへ登録する。
    /// デコーダーはバックグラウンドスレッドで実行され、返却画像はFreeze可能でなければならない。
    /// 呼び出し元のキャンセルはその待機だけを解除し、最後の待機者が離れた場合に共有処理もキャンセルする。
    /// </summary>
    public async Task<BitmapSource> GetDecodedAsync(
        string cacheKey,
        Func<CancellationToken, Task<BitmapSource>> decodeAsync,
        CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cacheKey);
        ArgumentNullException.ThrowIfNull(decodeAsync);
        cancellationToken.ThrowIfCancellationRequested();

        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            InflightLoad operation;
            Task<BitmapSource> sharedTask;
            bool acquired;

            // Disposeとの境界をロックし、破棄開始後にキャッシュヒットを返したり、
            // 新しい共有読み込みを辞書へ登録したりしない。
            lock (_lifecycleSync)
            {
                ObjectDisposedException.ThrowIf(_disposed, this);
                if (_cache.TryGet(cacheKey, out BitmapSource? cached))
                    return cached!;

                operation = _inflight.GetOrAdd(
                    cacheKey,
                    key => new InflightLoad(
                        _shutdown.Token,
                        token => LoadAndCacheAsync(key, decodeAsync, token),
                        completed => RemoveInflight(key, completed)));
                acquired = operation.TryAcquire(out sharedTask!);
            }

            if (!acquired)
            {
                // 直前の先読みが全待機者のキャンセルで終了中なら、その終了を待ってから再要求する。
                // 旧タスクを辞書から先に捨てないことで、書庫破棄側の完了待ちも維持する。
                try
                {
                    await operation.CompletionTask.WaitAsync(cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested) { }
                catch (Exception) { }
                if (operation.CompletionTask.IsCompleted)
                    RemoveInflight(cacheKey, operation);
                continue;
            }

            try
            {
                return await sharedTask.WaitAsync(cancellationToken).ConfigureAwait(false);
            }
            finally
            {
                operation.ReleaseWaiter();
            }
        }
    }

    private async Task<BitmapSource> LoadAndCacheAsync(
        string cacheKey,
        Func<CancellationToken, Task<BitmapSource>> decodeAsync,
        CancellationToken cancellationToken)
    {
        bool slotAcquired = false;
        try
        {
            await _decodeSlots.WaitAsync(cancellationToken).ConfigureAwait(false);
            slotAcquired = true;

            BitmapSource bitmap = await Task.Run(
                () => decodeAsync(cancellationToken), cancellationToken).ConfigureAwait(false);
            if (bitmap.CanFreeze && !bitmap.IsFrozen) bitmap.Freeze();
            if (!bitmap.IsFrozen)
                throw new InvalidOperationException("デコード画像をバックグラウンドスレッドから安全に共有できません。");

            _cache.Add(cacheKey, bitmap, EstimateDecodedBytes(bitmap));
            return bitmap;
        }
        finally
        {
            if (slotAcquired)
                _decodeSlots.Release();
        }
    }

    private void RemoveInflight(string cacheKey, InflightLoad operation)
    {
        // 同じキーで後続の読み込みが始まっていても、完了した旧操作だけを取り除く。
        ((ICollection<KeyValuePair<string, InflightLoad>>)_inflight)
            .Remove(new KeyValuePair<string, InflightLoad>(cacheKey, operation));
    }

    public Task WaitForPendingLoadsAsync() =>
        WaitForPendingLoadsAsync(_inflight.Keys);

    /// <summary>
    /// 指定したキャッシュキーの読み込みだけが完了するまで待機する。
    /// タスク参照を取得することで、登録直後でまだ実行開始していない要求も待機対象に含める。
    /// 待機自体は読み込みのキャンセル可否を変えず、終了処理はキャンセル済みタスクの完了も待つ。
    /// </summary>
    public async Task WaitForPendingLoadsAsync(IEnumerable<string> cacheKeys)
    {
        ArgumentNullException.ThrowIfNull(cacheKeys);

        Task<BitmapSource>[] pending = cacheKeys
            .Where(key => !string.IsNullOrWhiteSpace(key))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .Select(key => _inflight.TryGetValue(key, out InflightLoad? item)
                ? item.CompletionTask
                : null)
            .Where(task => task is not null)
            .Cast<Task<BitmapSource>>()
            .ToArray();
        if (pending.Length == 0) return;

        try { await Task.WhenAll(pending).ConfigureAwait(false); }
        catch { /* 失敗・キャンセル済みの読み込みも完了扱いで待機する。 */ }
    }

    public static async Task<BitmapSource> DecodeFileAsync(
        string path, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        cancellationToken.ThrowIfCancellationRequested();
        await using Stream stream = new FileStream(
            path, FileMode.Open, FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete,
            bufferSize: 128 * 1024,
            options: FileOptions.SequentialScan);
        return DecodeBitmap(stream);
    }

    public static Task<BitmapSource> DecodeMemoryAsync(
        ReadOnlyMemory<byte> imageData,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (imageData.IsEmpty)
            throw new InvalidDataException("画像データが空です。");

        Stream stream;
        if (MemoryMarshal.TryGetArray(imageData, out ArraySegment<byte> segment) &&
            segment.Array is not null)
        {
            stream = new MemoryStream(
                segment.Array, segment.Offset, segment.Count, writable: false);
        }
        else
        {
            stream = new MemoryStream(imageData.ToArray(), writable: false);
        }

        using (stream)
            return Task.FromResult(DecodeBitmap(stream));
    }

    /// <summary>
    /// 呼び出し元が所有するストリームから画像をデコードする。
    /// BitmapCacheOption.OnLoadにより、戻り値はストリームの寿命に依存しない。
    /// </summary>
    public static BitmapSource DecodeStream(
        Stream stream,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(stream);
        cancellationToken.ThrowIfCancellationRequested();

        PrefixReadStream? replayStream = null;
        try
        {
            BitmapDecoder decoder = CreateStreamDecoder(stream, out replayStream);
            BitmapSource bitmap = GetFrozenFrame(decoder);
            cancellationToken.ThrowIfCancellationRequested();
            return bitmap;
        }
        finally
        {
            // PrefixReadStreamは入力ストリームの所有権を持たない。
            replayStream?.Dispose();
        }
    }

    private static BitmapDecoder CreateStreamDecoder(
        Stream stream,
        out PrefixReadStream? replayStream)
    {
        replayStream = null;
        long originalPosition = 0;
        bool canRestorePosition = false;
        try
        {
            if (stream.CanSeek)
            {
                originalPosition = stream.Position;
                canRestorePosition = true;
            }
        }
        catch (NotSupportedException) { }
        catch (IOException) { }

        Span<byte> signature = stackalloc byte[8];
        int signatureLength = 0;
        while (signatureLength < signature.Length)
        {
            int read = stream.Read(signature[signatureLength..]);
            if (read <= 0) break;
            signatureLength += read;
        }

        Stream decoderStream = stream;
        if (canRestorePosition)
        {
            try
            {
                stream.Position = originalPosition;
            }
            catch (NotSupportedException)
            {
                replayStream = new PrefixReadStream(signature[..signatureLength].ToArray(), stream);
                decoderStream = replayStream;
            }
            catch (IOException)
            {
                replayStream = new PrefixReadStream(signature[..signatureLength].ToArray(), stream);
                decoderStream = replayStream;
            }
        }
        else
        {
            replayStream = new PrefixReadStream(signature[..signatureLength].ToArray(), stream);
            decoderStream = replayStream;
        }

        // BitmapDecoder.Createは形式判定のためにストリームを調べるため、
        // 非シーク可能な書庫ストリームでは1x1等の誤ったフレームを返す場合がある。
        // 先頭シグネチャでWPFの形式別デコーダーを選び、圧縮データ全体のMemoryStream化を避ける。
        if (signatureLength >= 8 &&
            signature[..8].SequenceEqual(new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A }))
            return new PngBitmapDecoder(decoderStream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);

        if (signatureLength >= 2 && signature[0] == 0xFF && signature[1] == 0xD8)
            return new JpegBitmapDecoder(decoderStream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);

        if (signatureLength >= 2 && signature[0] == (byte)'B' && signature[1] == (byte)'M')
            return new BmpBitmapDecoder(decoderStream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);

        if (signatureLength >= 6 &&
            (signature[..6].SequenceEqual("GIF87a"u8) || signature[..6].SequenceEqual("GIF89a"u8)))
            return new GifBitmapDecoder(decoderStream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);

        if (signatureLength >= 4 &&
            (signature[..4].SequenceEqual(new byte[] { 0x49, 0x49, 0x2A, 0x00 }) ||
             signature[..4].SequenceEqual(new byte[] { 0x4D, 0x4D, 0x00, 0x2A })))
            return new TiffBitmapDecoder(decoderStream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);

        throw new InvalidDataException("標準デコーダーで対応する画像形式を判定できません。");
    }

    /// <summary>
    /// 先読みした形式シグネチャを元の順序で再生し、その後は元ストリームから読む。
    /// 元ストリームの所有権は呼び出し元に残す。
    /// </summary>
    private sealed class PrefixReadStream : Stream
    {
        private readonly byte[] _prefix;
        private readonly Stream _inner;
        private int _offset;

        public PrefixReadStream(byte[] prefix, Stream inner)
        {
            _prefix = prefix;
            _inner = inner;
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

        public override int Read(byte[] buffer, int offset, int count) =>
            Read(buffer.AsSpan(offset, count));

        public override int Read(Span<byte> buffer)
        {
            int copied = Math.Min(buffer.Length, _prefix.Length - _offset);
            if (copied > 0)
            {
                _prefix.AsSpan(_offset, copied).CopyTo(buffer);
                _offset += copied;
            }

            return copied == buffer.Length
                ? copied
                : copied + _inner.Read(buffer[copied..]);
        }

        public override int ReadByte() =>
            _offset < _prefix.Length ? _prefix[_offset++] : _inner.ReadByte();

        public override async ValueTask<int> ReadAsync(
            Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            int copied = Math.Min(buffer.Length, _prefix.Length - _offset);
            if (copied > 0)
            {
                _prefix.AsMemory(_offset, copied).CopyTo(buffer);
                _offset += copied;
            }

            if (copied == buffer.Length) return copied;
            int read = await _inner.ReadAsync(buffer[copied..], cancellationToken).ConfigureAwait(false);
            return copied + read;
        }

        public override Task<int> ReadAsync(
            byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
            ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            // 入力ストリームは呼び出し元が所有するため、ここでは閉じない。
            base.Dispose(disposing);
        }
    }

    private static BitmapSource DecodeBitmap(Stream stream)
    {
        BitmapDecoder decoder = BitmapDecoder.Create(
            stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        return GetFrozenFrame(decoder);
    }

    private static BitmapSource GetFrozenFrame(BitmapDecoder decoder)
    {
        if (decoder.Frames.Count == 0)
            throw new InvalidDataException("画像フレームがありません。");

        BitmapSource frame = decoder.Frames[0];
        if (frame.CanFreeze)
        {
            frame.Freeze();
            return frame;
        }

        // OnLoadでもFrameがFreeze不可になる形式/プロバイダーはCachedBitmapへ画素を実体化する。
        var cachedFrame = new CachedBitmap(
            frame, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        if (cachedFrame.CanFreeze) cachedFrame.Freeze();
        if (!cachedFrame.IsFrozen)
            throw new InvalidOperationException("デコード画像をバックグラウンドスレッドから安全に共有できません。");
        return cachedFrame;
    }

    private static long EstimateDecodedBytes(BitmapSource bitmap)
    {
        checked
        {
            // 32bpp未満は安全側に32bppとして扱い、高ビット深度画像は実形式に応じて見積もる。
            int bitsPerPixel = Math.Max(32, bitmap.Format.BitsPerPixel);
            long stride = (((long)bitmap.PixelWidth * bitsPerPixel + 31) / 32) * 4;
            return Math.Max(1L, stride * bitmap.PixelHeight);
        }
    }

    public void Dispose()
    {
        lock (_lifecycleSync)
        {
            if (_disposed) return;
            _disposed = true;
        }
        // キャンセル通知はロック外で行い、登録済み処理の後始末からの再入を避ける。
        _shutdown.Cancel();
        // 実行中のデコード処理がCancellationTokenを参照する可能性があるため、
        // CancellationTokenSourceとSemaphoreSlimはタスク完了後のGCに任せる。
    }
}

public sealed class WeightedLruCache<TKey, TValue> where TKey : notnull
{
    private sealed record Entry(TKey Key, TValue Value, long Weight);
    private readonly object _sync = new();
    private readonly Dictionary<TKey, LinkedListNode<Entry>> _entries;
    private readonly LinkedList<Entry> _lru = new();
    private readonly HashSet<TKey> _pinned;
    private long _currentWeight;
    private long _capacity;

    public WeightedLruCache(long capacity, IEqualityComparer<TKey>? comparer = null)
    {
        _capacity = Math.Max(1, capacity);
        _entries = new Dictionary<TKey, LinkedListNode<Entry>>(comparer);
        _pinned = new HashSet<TKey>(comparer);
    }

    public long Capacity { get { lock (_sync) return _capacity; } }
    public long CurrentWeight { get { lock (_sync) return _currentWeight; } }
    public int Count { get { lock (_sync) return _entries.Count; } }

    public bool TryGet(TKey key, out TValue? value)
    {
        lock (_sync)
        {
            if (!_entries.TryGetValue(key, out var node))
            {
                value = default;
                return false;
            }
            _lru.Remove(node);
            _lru.AddFirst(node);
            value = node.Value.Value;
            return true;
        }
    }

    public bool Add(TKey key, TValue value, long weight)
    {
        if (weight <= 0) return false;
        lock (_sync)
        {
            // 容量の変更と同じロック内で判定し、古い容量値による誤った登録拒否を防ぐ。
            if (weight > _capacity) return false;

            if (_entries.TryGetValue(key, out var existing))
            {
                if (_pinned.Contains(key)) return false;
                RemoveNode(existing);
            }
            EvictUntilFits(weight);
            if (_currentWeight + weight > _capacity) return false;

            var node = _lru.AddFirst(new Entry(key, value, weight));
            _entries[key] = node;
            _currentWeight += weight;
            return true;
        }
    }

    public void SetPinnedKeys(IEnumerable<TKey> keys)
    {
        lock (_sync)
        {
            _pinned.Clear();
            foreach (TKey key in keys) _pinned.Add(key);
            EvictUntilFits(0);
        }
    }

    public void SetCapacity(long capacity)
    {
        lock (_sync)
        {
            _capacity = Math.Max(1, capacity);
            EvictUntilFits(0);
        }
    }

    public void Clear()
    {
        lock (_sync)
        {
            _entries.Clear();
            _lru.Clear();
            _pinned.Clear();
            _currentWeight = 0;
        }
    }

    /// <summary>指定キーのキャッシュ項目とピン留めを同じロック内で除去する。</summary>
    public int RemoveKeys(IEnumerable<TKey> keys)
    {
        ArgumentNullException.ThrowIfNull(keys);
        TKey[] requestedKeys = keys.Distinct(_entries.Comparer).ToArray();
        int removed = 0;
        lock (_sync)
        {
            foreach (TKey key in requestedKeys)
            {
                _pinned.Remove(key);
                if (!_entries.TryGetValue(key, out LinkedListNode<Entry>? node))
                    continue;

                RemoveNode(node);
                removed++;
            }
        }

        return removed;
    }

    private void EvictUntilFits(long incomingWeight)
    {
        var node = _lru.Last;
        while (_currentWeight + incomingWeight > _capacity && node != null)
        {
            var previous = node.Previous;
            if (!_pinned.Contains(node.Value.Key)) RemoveNode(node);
            node = previous;
        }
    }

    private void RemoveNode(LinkedListNode<Entry> node)
    {
        _lru.Remove(node);
        _entries.Remove(node.Value.Key);
        _currentWeight -= node.Value.Weight;
    }
}

public static class CacheBudgetCalculator
{
    private const long Megabyte = 1024L * 1024;

    public static long ResolveBytes(AppSettings settings, ulong? physicalMemoryBytes = null)
    {
        ArgumentNullException.ThrowIfNull(settings);
        if (settings.UseFixedCacheLimit)
            return (long)Math.Clamp(settings.CacheLimitMegabytes, 128, 65536) * Megabyte;

        ulong total = physicalMemoryBytes ?? GetTotalPhysicalMemoryBytes();
        if (total == 0) total = 2UL * 1024 * 1024 * 1024;
        double percent = double.IsFinite(settings.CacheMemoryPercent)
            ? Math.Clamp(settings.CacheMemoryPercent, 1.0, 80.0) : 20.0;
        double requested = total * (percent / 100.0);
        return Math.Clamp((long)requested, 128L * Megabyte, 4096L * Megabyte);
    }

    public static ulong GetTotalPhysicalMemoryBytes()
    {
        var status = new MemoryStatusEx { Length = (uint)Marshal.SizeOf<MemoryStatusEx>() };
        return GlobalMemoryStatusEx(ref status)
            ? status.TotalPhysicalMemory
            : (ulong)Math.Max(1L, GC.GetGCMemoryInfo().TotalAvailableMemoryBytes);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    private struct MemoryStatusEx
    {
        public uint Length;
        public uint MemoryLoad;
        public ulong TotalPhysicalMemory;
        public ulong AvailablePhysicalMemory;
        public ulong TotalPageFile;
        public ulong AvailablePageFile;
        public ulong TotalVirtual;
        public ulong AvailableVirtual;
        public ulong AvailableExtendedVirtual;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GlobalMemoryStatusEx(ref MemoryStatusEx buffer);
}

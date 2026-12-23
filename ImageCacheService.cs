using System.Collections.Concurrent;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext;

public sealed class ImageCacheService : IDisposable
{
    private readonly WeightedLruCache<string, BitmapSource> _cache;
    private readonly ConcurrentDictionary<string, Lazy<Task<BitmapSource>>> _inflight =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly SemaphoreSlim _decodeSlots = new(2, 2);
    private readonly CancellationTokenSource _shutdown = new();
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
    /// </summary>
    public async Task<BitmapSource> GetDecodedAsync(
        string cacheKey,
        Func<CancellationToken, Task<BitmapSource>> decodeAsync,
        CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cacheKey);
        ArgumentNullException.ThrowIfNull(decodeAsync);
        ObjectDisposedException.ThrowIf(_disposed, this);
        cancellationToken.ThrowIfCancellationRequested();

        if (_cache.TryGet(cacheKey, out BitmapSource? cached))
            return cached!;

        var lazy = _inflight.GetOrAdd(
            cacheKey,
            key => new Lazy<Task<BitmapSource>>(
                () => LoadAndCacheAsync(key, decodeAsync),
                LazyThreadSafetyMode.ExecutionAndPublication));

        return await lazy.Value.WaitAsync(cancellationToken).ConfigureAwait(false);
    }

    private async Task<BitmapSource> LoadAndCacheAsync(
        string cacheKey,
        Func<CancellationToken, Task<BitmapSource>> decodeAsync)
    {
        try
        {
            await _decodeSlots.WaitAsync(_shutdown.Token).ConfigureAwait(false);
            try
            {
                BitmapSource bitmap = await Task.Run(
                    () => decodeAsync(_shutdown.Token), _shutdown.Token).ConfigureAwait(false);
                if (bitmap.CanFreeze && !bitmap.IsFrozen) bitmap.Freeze();
                if (!bitmap.IsFrozen)
                    throw new InvalidOperationException("デコード画像をバックグラウンドスレッドから安全に共有できません。");

                _cache.Add(cacheKey, bitmap, EstimateDecodedBytes(bitmap));
                return bitmap;
            }
            finally
            {
                _decodeSlots.Release();
            }
        }
        finally
        {
            _inflight.TryRemove(cacheKey, out _);
        }
    }

    public Task WaitForPendingLoadsAsync() =>
        WaitForPendingLoadsAsync(_inflight.Keys);

    /// <summary>
    /// 指定したキャッシュキーの読み込みだけが完了するまで待機する。
    /// LazyのValueを取得することで、登録直後でまだ実行開始していない要求も待機対象に含める。
    /// </summary>
    public async Task WaitForPendingLoadsAsync(IEnumerable<string> cacheKeys)
    {
        ArgumentNullException.ThrowIfNull(cacheKeys);

        Task<BitmapSource>[] pending = cacheKeys
            .Where(key => !string.IsNullOrWhiteSpace(key))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .Select(key => _inflight.TryGetValue(key, out Lazy<Task<BitmapSource>>? item)
                ? item.Value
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

    private static BitmapSource DecodeBitmap(Stream stream)
    {
        BitmapDecoder decoder = BitmapDecoder.Create(
            stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        if (decoder.Frames.Count == 0)
            throw new InvalidDataException("画像フレームがありません。");

        BitmapSource frame = decoder.Frames[0];
        if (frame.CanFreeze) frame.Freeze();
        if (!frame.IsFrozen)
            throw new InvalidOperationException("画像をバックグラウンドスレッドから安全に利用できません。");
        return frame;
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
        if (_disposed) return;
        _disposed = true;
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

    public WeightedLruCache(long capacity, IEqualityComparer<TKey>? comparer = null)
    {
        Capacity = Math.Max(1, capacity);
        _entries = new Dictionary<TKey, LinkedListNode<Entry>>(comparer);
        _pinned = new HashSet<TKey>(comparer);
    }

    public long Capacity { get; private set; }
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
        if (weight <= 0 || weight > Capacity) return false;
        lock (_sync)
        {
            if (_entries.TryGetValue(key, out var existing))
            {
                if (_pinned.Contains(key)) return false;
                RemoveNode(existing);
            }
            EvictUntilFits(weight);
            if (_currentWeight + weight > Capacity) return false;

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
            Capacity = Math.Max(1, capacity);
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

    private void EvictUntilFits(long incomingWeight)
    {
        var node = _lru.Last;
        while (_currentWeight + incomingWeight > Capacity && node != null)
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

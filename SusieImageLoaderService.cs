using System.IO;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext;

/// <summary>Susie IFプラグインを隔離ブリッジ経由で初期化し、画像ファイルをBitmapSourceへ展開する。</summary>
public sealed class SusieImageLoaderService : IAsyncDisposable
{
    private readonly SusieBridgeProcessManager _bridge;
    private sealed class AsyncReaderWriterGate
    {
        private readonly SemaphoreSlim _turnstile = new(1, 1);
        private readonly SemaphoreSlim _roomEmpty = new(1, 1);
        private readonly SemaphoreSlim _readerMutex = new(1, 1);
        private int _readerCount;

        public async ValueTask<IDisposable> EnterReadAsync(CancellationToken cancellationToken)
        {
            await _turnstile.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                await _readerMutex.WaitAsync(cancellationToken).ConfigureAwait(false);
                try
                {
                    _readerCount++;
                    if (_readerCount == 1)
                    {
                        try
                        {
                            await _roomEmpty.WaitAsync(cancellationToken).ConfigureAwait(false);
                        }
                        catch
                        {
                            _readerCount--;
                            throw;
                        }
                    }
                }
                finally { _readerMutex.Release(); }
            }
            finally { _turnstile.Release(); }

            return new GateLease(this, isWriter: false);
        }

        public async ValueTask<IDisposable> EnterWriteAsync(CancellationToken cancellationToken)
        {
            await _turnstile.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                await _roomEmpty.WaitAsync(cancellationToken).ConfigureAwait(false);
            }
            catch
            {
                _turnstile.Release();
                throw;
            }
            _turnstile.Release();
            return new GateLease(this, isWriter: true);
        }

        private void ExitRead()
        {
            _readerMutex.Wait();
            try
            {
                _readerCount--;
                if (_readerCount == 0) _roomEmpty.Release();
            }
            finally { _readerMutex.Release(); }
        }

        private void ExitWrite() => _roomEmpty.Release();

        private sealed class GateLease : IDisposable
        {
            private AsyncReaderWriterGate? _owner;
            private readonly bool _isWriter;

            public GateLease(AsyncReaderWriterGate owner, bool isWriter)
            {
                _owner = owner;
                _isWriter = isWriter;
            }

            public void Dispose()
            {
                AsyncReaderWriterGate? owner = Interlocked.Exchange(ref _owner, null);
                if (owner is null) return;
                if (_isWriter) owner.ExitWrite();
                else owner.ExitRead();
            }
        }
    }

    private SusiePluginEntry[] _plugins;
    private readonly SemaphoreSlim _initializeGate = new(1, 1);
    private readonly AsyncReaderWriterGate _operationGate = new();
    private bool _initialized;
    private bool _disposed;

    public SusieImageLoaderService(
        Func<SusiePluginArchitecture, string> bridgePathResolver,
        IEnumerable<SusiePluginEntry> plugins,
        TimeSpan? startupTimeout = null,
        TimeSpan? requestTimeout = null)
    {
        ArgumentNullException.ThrowIfNull(bridgePathResolver);
        ArgumentNullException.ThrowIfNull(plugins);
        _plugins = plugins
            .Where(plugin => plugin is not null)
            .Select(ClonePlugin)
            .OrderBy(plugin => plugin.Priority)
            .ThenBy(plugin => plugin.FileName, StringComparer.OrdinalIgnoreCase)
            .ToArray();
        _bridge = new SusieBridgeProcessManager(
            bridgePathResolver, startupTimeout, requestTimeout);
        _bridge.PluginAutoDisabled += plugin => PluginAutoDisabled?.Invoke(plugin);
    }

    public event Action<SusiePluginEntry>? PluginAutoDisabled;

    public IReadOnlyList<SusiePluginEntry> Plugins => Volatile.Read(ref _plugins);

    public bool SupportsExtension(string extension)
    {
        string requested = NormalizeExtension(extension);
        if (requested.Length == 0) return false;
        SusiePluginEntry[] snapshot = Volatile.Read(ref _plugins);
        return snapshot.Any(plugin =>
            plugin.IsEnabled && !plugin.IsAutoDisabled && plugin.IsPresent &&
            ParseExtensions(plugin.DefaultExtension).Contains(requested, StringComparer.OrdinalIgnoreCase));
    }

    private static string NormalizeExtension(string? extension)
    {
        string normalized = (extension ?? "").Trim();
        // Susie GetPluginInfo(2)では "*.png" のようなワイルドカード付きで返すプラグインがある。
        if (normalized.StartsWith("*.", StringComparison.Ordinal))
            normalized = normalized[1..];
        return normalized.Trim().TrimStart('.');
    }

    private static IEnumerable<string> ParseExtensions(string? value) =>
        (value ?? "").Split(new[] { ';', ',', '|', ' ', '\t', '\r', '\n' },
            StringSplitOptions.RemoveEmptyEntries)
            .Select(NormalizeExtension)
            .Where(extension => extension.Length > 0);

    /// <summary>有効なプラグインを起動し、GetPluginInfoで画像IF（00IN）として利用可能か検証する。</summary>
    public async Task InitializeAsync(CancellationToken cancellationToken = default)
    {
        using (await _operationGate.EnterReadAsync(cancellationToken).ConfigureAwait(false))
            await InitializeCoreAsync(cancellationToken).ConfigureAwait(false);
    }

    private async Task InitializeCoreAsync(CancellationToken cancellationToken)
    {
        await _initializeGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (_initialized) return;

            SusiePluginEntry[] snapshot = Volatile.Read(ref _plugins);
            foreach (SusiePluginEntry plugin in snapshot)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (!plugin.IsEnabled || plugin.IsAutoDisabled || !plugin.IsPresent ||
                    plugin.Architecture is not (SusiePluginArchitecture.X86 or SusiePluginArchitecture.X64))
                    continue;

                try
                {
                    await _bridge.StartPluginAsync(plugin, cancellationToken).ConfigureAwait(false);
                    SusieBridgeResponse info = await _bridge.SendAsync(
                        plugin, SusieBridgeOperations.GetPluginInfo,
                        cancellationToken: cancellationToken).ConfigureAwait(false);
                    if (!info.Success)
                        throw new InvalidOperationException($"{info.ErrorCode}: {info.ErrorMessage}");
                    if (!string.Equals(info.PluginApiType, "00IN", StringComparison.OrdinalIgnoreCase))
                        throw new NotSupportedException($"画像IF（00IN）ではありません: {info.PluginApiType}");

                    plugin.DefaultExtension = info.DefaultExtension ?? "";
                    plugin.PluginName = info.PluginName ?? "";
                    plugin.PluginFormatName = info.PluginFormatName ?? "";
                    plugin.LastError = "";
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    plugin.LastError = ex.Message;
                    try
                    {
                        await _bridge.StopPluginAsync(plugin).ConfigureAwait(false);
                    }
                    catch (Exception stopError)
                    {
                        plugin.LastError += $" / Bridge停止エラー: {stopError.Message}";
                    }
                }
            }

            _initialized = true;
        }
        finally
        {
            _initializeGate.Release();
        }
    }

    /// <summary>明示的なリロード時に全Bridgeを停止し、現在の有効プラグインを再検証する。</summary>
    public Task ReloadAsync(CancellationToken cancellationToken = default) =>
        ReloadAsync(_plugins, cancellationToken);

    public async Task ReloadAsync(
        IEnumerable<SusiePluginEntry> plugins,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(plugins);
        SusiePluginEntry[] replacement = plugins
            .Where(plugin => plugin is not null)
            .Select(ClonePlugin)
            .OrderBy(plugin => plugin.Priority)
            .ThenBy(plugin => plugin.FileName, StringComparer.OrdinalIgnoreCase)
            .ToArray();

        // 進行中の全読み込みが終わるまで待ち、新しい読み込みはリロード完了まで待機させる。
        using (await _operationGate.EnterWriteAsync(cancellationToken).ConfigureAwait(false))
        {
            await _initializeGate.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                ObjectDisposedException.ThrowIf(_disposed, this);
                SusiePluginEntry[] previous = Volatile.Read(ref _plugins);
                foreach (SusiePluginEntry plugin in previous)
                {
                    try
                    {
                        await _bridge.StopPluginAsync(plugin).ConfigureAwait(false);
                    }
                    catch (Exception ex)
                    {
                        SusiePluginEntry? failedReplacement = replacement.FirstOrDefault(item =>
                            string.Equals(item.Path, plugin.Path, StringComparison.OrdinalIgnoreCase));
                        if (failedReplacement is not null)
                        {
                            failedReplacement.IsEnabled = false;
                            failedReplacement.LastError = $"Bridge停止エラー: {ex.Message}";
                        }
                    }
                    finally
                    {
                        _bridge.ResetFailureHistory(plugin);
                    }
                }

                Volatile.Write(ref _plugins, replacement);
                _initialized = false;
            }
            finally
            {
                _initializeGate.Release();
            }

            await InitializeCoreAsync(cancellationToken).ConfigureAwait(false);
        }
    }

    private static SusiePluginEntry ClonePlugin(SusiePluginEntry source) => new()
    {
        Path = source.Path,
        Architecture = source.Architecture,
        IsEnabled = source.IsEnabled,
        IsAutoDisabled = source.IsAutoDisabled,
        Priority = source.Priority,
        SourceDirectory = source.SourceDirectory,
        LastError = source.LastError,
        DefaultExtension = source.DefaultExtension,
        PluginName = source.PluginName,
        PluginFormatName = source.PluginFormatName,
        IsPresent = source.IsPresent
    };

    public async Task<BitmapSource> LoadImageAsync(
        string filePath,
        Func<CancellationToken, Task<BitmapSource>> standardDecoder,
        SusieLoaderMode mode,
        CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(filePath);
        ArgumentNullException.ThrowIfNull(standardDecoder);
        cancellationToken.ThrowIfCancellationRequested();

        if (mode == SusieLoaderMode.StandardOnly)
            return await standardDecoder(cancellationToken).ConfigureAwait(false);

        using (await _operationGate.EnterReadAsync(cancellationToken).ConfigureAwait(false))
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            await InitializeCoreAsync(cancellationToken).ConfigureAwait(false);

            if (mode == SusieLoaderMode.SusieOnly)
                return await LoadWithSusieAsync(filePath, cancellationToken).ConfigureAwait(false);

            if (mode == SusieLoaderMode.StandardFirst)
            {
                Exception standardError;
                try { return await standardDecoder(cancellationToken).ConfigureAwait(false); }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
                catch (Exception ex) { standardError = ex; }

                try { return await LoadWithSusieAsync(filePath, cancellationToken).ConfigureAwait(false); }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
                catch (Exception susieError)
                {
                    throw new InvalidOperationException(
                        $"標準ローダーとSusieローダーの両方で画像を読み込めませんでした。標準: {standardError.Message} / Susie: {susieError.Message}",
                        new AggregateException(standardError, susieError));
                }
            }

            if (mode == SusieLoaderMode.SusieFirst)
            {
                Exception susieError;
                try { return await LoadWithSusieAsync(filePath, cancellationToken).ConfigureAwait(false); }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
                catch (Exception ex) { susieError = ex; }

                try { return await standardDecoder(cancellationToken).ConfigureAwait(false); }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
                catch (Exception standardError)
                {
                    throw new InvalidOperationException(
                        $"Susieローダーと標準ローダーの両方で画像を読み込めませんでした。Susie: {susieError.Message} / 標準: {standardError.Message}",
                        new AggregateException(susieError, standardError));
                }
            }

            return await standardDecoder(cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// 書庫など、標準デコーダーではストリームを利用し、Susieが必要な場合だけ
    /// メモリ入力を遅延生成する。標準デコード成功時の中間画像バッファ確保を避ける。
    /// </summary>
    public async Task<BitmapSource> LoadImageAsync(
        Func<CancellationToken, Task<BitmapSource>> standardDecoder,
        Func<CancellationToken, Task<ReadOnlyMemory<byte>>> readImageDataAsync,
        string extension,
        SusieLoaderMode mode,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(standardDecoder);
        ArgumentNullException.ThrowIfNull(readImageDataAsync);
        ArgumentException.ThrowIfNullOrWhiteSpace(extension);
        cancellationToken.ThrowIfCancellationRequested();

        if (mode == SusieLoaderMode.StandardOnly)
            return await standardDecoder(cancellationToken).ConfigureAwait(false);

        using (await _operationGate.EnterReadAsync(cancellationToken).ConfigureAwait(false))
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            await InitializeCoreAsync(cancellationToken).ConfigureAwait(false);

            async Task<BitmapSource> DecodeWithSusieAsync()
            {
                ReadOnlyMemory<byte> imageData = await readImageDataAsync(cancellationToken)
                    .ConfigureAwait(false);
                if (imageData.IsEmpty)
                    throw new InvalidDataException("書庫画像データが空です。");
                return await LoadWithSusieAsync(imageData, extension, cancellationToken)
                    .ConfigureAwait(false);
            }

            if (mode == SusieLoaderMode.SusieOnly)
                return await DecodeWithSusieAsync().ConfigureAwait(false);

            if (mode == SusieLoaderMode.StandardFirst)
            {
                Exception standardError;
                try
                {
                    return await standardDecoder(cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    standardError = ex;
                }

                try
                {
                    return await DecodeWithSusieAsync().ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception susieError)
                {
                    throw new InvalidOperationException(
                        $"標準ストリームローダーとSusieローダーの両方で画像を読み込めませんでした。標準: {standardError.Message} / Susie: {susieError.Message}",
                        new AggregateException(standardError, susieError));
                }
            }

            if (mode == SusieLoaderMode.SusieFirst)
            {
                try
                {
                    return await DecodeWithSusieAsync().ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception susieError)
                {
                    try
                    {
                        return await standardDecoder(cancellationToken).ConfigureAwait(false);
                    }
                    catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                    {
                        throw;
                    }
                    catch (Exception standardError)
                    {
                        throw new InvalidOperationException(
                            $"Susieローダーと標準ストリームローダーの両方で画像を読み込めませんでした。Susie: {susieError.Message} / 標準: {standardError.Message}",
                            new AggregateException(susieError, standardError));
                    }
                }
            }

            return await standardDecoder(cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>メモリ上の画像データを標準デコーダー/Susie IFの順序設定に従って展開する。</summary>
    public async Task<BitmapSource> LoadImageAsync(
        ReadOnlyMemory<byte> imageData,
        string extension,
        Func<CancellationToken, Task<BitmapSource>> standardDecoder,
        SusieLoaderMode mode,
        CancellationToken cancellationToken = default)
    {
        if (imageData.IsEmpty)
            throw new ArgumentException("画像データが空です。", nameof(imageData));
        ArgumentException.ThrowIfNullOrWhiteSpace(extension);
        ArgumentNullException.ThrowIfNull(standardDecoder);
        cancellationToken.ThrowIfCancellationRequested();

        if (mode == SusieLoaderMode.StandardOnly)
            return await standardDecoder(cancellationToken).ConfigureAwait(false);

        using (await _operationGate.EnterReadAsync(cancellationToken).ConfigureAwait(false))
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            await InitializeCoreAsync(cancellationToken).ConfigureAwait(false);

            if (mode == SusieLoaderMode.SusieOnly)
                return await LoadWithSusieAsync(imageData, extension, cancellationToken).ConfigureAwait(false);

            if (mode == SusieLoaderMode.StandardFirst)
            {
                Exception standardError;
                try { return await standardDecoder(cancellationToken).ConfigureAwait(false); }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
                catch (Exception ex) { standardError = ex; }

                try
                {
                    return await LoadWithSusieAsync(imageData, extension, cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
                catch (Exception susieError)
                {
                    throw new InvalidOperationException(
                        $"標準ローダーとSusieローダーの両方でメモリ画像を読み込めませんでした。標準: {standardError.Message} / Susie: {susieError.Message}",
                        new AggregateException(standardError, susieError));
                }
            }

            if (mode == SusieLoaderMode.SusieFirst)
            {
                try
                {
                    return await LoadWithSusieAsync(imageData, extension, cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
                catch (Exception susieError)
                {
                    try { return await standardDecoder(cancellationToken).ConfigureAwait(false); }
                    catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
                    catch (Exception standardError)
                    {
                        throw new InvalidOperationException(
                            $"Susieローダーと標準ローダーの両方でメモリ画像を読み込めませんでした。Susie: {susieError.Message} / 標準: {standardError.Message}",
                            new AggregateException(susieError, standardError));
                    }
                }
            }

            return await standardDecoder(cancellationToken).ConfigureAwait(false);
        }
    }

    private async Task<BitmapSource> LoadWithSusieAsync(
        ReadOnlyMemory<byte> imageData,
        string extension,
        CancellationToken cancellationToken)
    {
        string requestedExtension = NormalizeExtension(extension);
        if (requestedExtension.Length == 0)
            throw new NotSupportedException("Susieメモリ入力の画像拡張子を判定できません。");

        var errors = new List<string>();
        SusiePluginEntry[] snapshot = Volatile.Read(ref _plugins);
        foreach (SusiePluginEntry plugin in snapshot)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!plugin.IsEnabled || plugin.IsAutoDisabled || !plugin.IsPresent ||
                !ParseExtensions(plugin.DefaultExtension).Contains(
                    requestedExtension, StringComparer.OrdinalIgnoreCase) ||
                !_bridge.ActivePluginPaths.Contains(
                    Path.GetFullPath(plugin.Path), StringComparer.OrdinalIgnoreCase))
                continue;

            try
            {
                SusiePicturePayload payload = await _bridge.GetPicturePayloadAsync(
                    plugin, imageData, cancellationToken).ConfigureAwait(false);
                BitmapSource bitmap = SusieDibDecoder.Decode(payload);
                plugin.LastError = "";
                return bitmap;
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception ex)
            {
                plugin.LastError = ex.Message;
                errors.Add($"{plugin.FileName}: {ex.Message}");
            }
        }

        string detail = errors.Count == 0
            ? $"拡張子 .{requestedExtension} に対応する有効なSusie画像IFプラグインがありません。"
            : string.Join(" / ", errors);
        throw new NotSupportedException(detail);
    }

    private async Task<BitmapSource> LoadWithSusieAsync(
        string filePath, CancellationToken cancellationToken)
    {
        string fullPath = Path.GetFullPath(filePath);
        if (!File.Exists(fullPath))
            throw new FileNotFoundException("Susieで読み込む画像ファイルがありません。", fullPath);

        var errors = new List<string>();
        SusiePluginEntry[] snapshot = Volatile.Read(ref _plugins);
        foreach (SusiePluginEntry plugin in snapshot)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!plugin.IsEnabled || plugin.IsAutoDisabled || !plugin.IsPresent ||
                !_bridge.ActivePluginPaths.Contains(Path.GetFullPath(plugin.Path), StringComparer.OrdinalIgnoreCase))
                continue;

            try
            {
                SusieBridgeResponse supported = await _bridge.SendAsync(
                    plugin, SusieBridgeOperations.IsSupported, fullPath,
                    cancellationToken: cancellationToken).ConfigureAwait(false);
                if (!supported.Success)
                    throw new InvalidOperationException($"{supported.ErrorCode}: {supported.ErrorMessage}");
                if (supported.FileSupported != true) continue;

                SusiePicturePayload payload = await _bridge.GetPicturePayloadAsync(
                    plugin, fullPath, cancellationToken: cancellationToken).ConfigureAwait(false);
                BitmapSource bitmap = SusieDibDecoder.Decode(payload);
                plugin.LastError = "";
                return bitmap;
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception ex)
            {
                plugin.LastError = ex.Message;
                errors.Add($"{plugin.FileName}: {ex.Message}");
            }
        }

        string detail = errors.Count == 0
            ? "対応する有効なSusie画像IFプラグインがありません。"
            : string.Join(" / ", errors);
        throw new NotSupportedException(detail);
    }

    public async ValueTask DisposeAsync()
    {
        var waitTimer = System.Diagnostics.Stopwatch.StartNew();
        IDisposable operationLease = await _operationGate.EnterWriteAsync(CancellationToken.None).ConfigureAwait(false);
        ShutdownTimingDiagnostics.RecordElapsed("Susie操作ゲート待機", waitTimer);
        using (operationLease)
        {
            waitTimer.Restart();
            await _initializeGate.WaitAsync().ConfigureAwait(false);
            ShutdownTimingDiagnostics.RecordElapsed("Susie初期化ゲート待機", waitTimer);
            try
            {
                if (_disposed) return;
                _disposed = true;
                waitTimer.Restart();
                await _bridge.DisposeAsync().ConfigureAwait(false);
                ShutdownTimingDiagnostics.RecordElapsed("Bridge管理破棄", waitTimer);
            }
            finally
            {
                _initializeGate.Release();
            }
        }
    }
}

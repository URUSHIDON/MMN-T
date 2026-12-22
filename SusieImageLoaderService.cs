using System.IO;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext;

/// <summary>Susie IFプラグインを隔離ブリッジ経由で初期化し、画像ファイルをBitmapSourceへ展開する。</summary>
public sealed class SusieImageLoaderService : IAsyncDisposable
{
    private readonly SusieBridgeProcessManager _bridge;
    private readonly List<SusiePluginEntry> _plugins;
    private readonly SemaphoreSlim _initializeGate = new(1, 1);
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
            .ToList();
        _bridge = new SusieBridgeProcessManager(
            bridgePathResolver, startupTimeout, requestTimeout);
    }

    public IReadOnlyList<SusiePluginEntry> Plugins => _plugins;

    public bool SupportsExtension(string extension)
    {
        string requested = NormalizeExtension(extension);
        if (requested.Length == 0) return false;
        return _plugins.Any(plugin =>
            plugin.IsEnabled && plugin.IsPresent &&
            ParseExtensions(plugin.DefaultExtension).Contains(requested, StringComparer.OrdinalIgnoreCase));
    }

    private static string NormalizeExtension(string? extension) =>
        (extension ?? "").Trim().TrimStart('.');

    private static IEnumerable<string> ParseExtensions(string? value) =>
        (value ?? "").Split(new[] { ';', ',', '|', ' ', '\\t', '\\r', '\\n' },
            StringSplitOptions.RemoveEmptyEntries)
            .Select(NormalizeExtension)
            .Where(extension => extension.Length > 0);

    /// <summary>有効なプラグインを起動し、GetPluginInfoで画像IF（00IN）として利用可能か検証する。</summary>
    public async Task InitializeAsync(CancellationToken cancellationToken = default)
    {
        await _initializeGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (_initialized) return;

            foreach (SusiePluginEntry plugin in _plugins)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (!plugin.IsEnabled || !plugin.IsPresent ||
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
                    await _bridge.StopPluginAsync(plugin).ConfigureAwait(false);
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

        await _initializeGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            foreach (SusiePluginEntry plugin in _plugins)
            {
                await _bridge.StopPluginAsync(plugin).ConfigureAwait(false);
                _bridge.ResetFailureHistory(plugin);
            }
            _plugins.Clear();
            _plugins.AddRange(replacement);
            _initialized = false;
        }
        finally
        {
            _initializeGate.Release();
        }

        await InitializeAsync(cancellationToken).ConfigureAwait(false);
    }

    private static SusiePluginEntry ClonePlugin(SusiePluginEntry source) => new()
    {
        Path = source.Path,
        Architecture = source.Architecture,
        IsEnabled = source.IsEnabled,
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
        ObjectDisposedException.ThrowIf(_disposed, this);
        cancellationToken.ThrowIfCancellationRequested();

        if (mode == SusieLoaderMode.StandardOnly)
            return await standardDecoder(cancellationToken).ConfigureAwait(false);
        await InitializeAsync(cancellationToken).ConfigureAwait(false);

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
            try { return await LoadWithSusieAsync(filePath, cancellationToken).ConfigureAwait(false); }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
            catch { return await standardDecoder(cancellationToken).ConfigureAwait(false); }
        }

        return await standardDecoder(cancellationToken).ConfigureAwait(false);
    }

    private async Task<BitmapSource> LoadWithSusieAsync(
        string filePath, CancellationToken cancellationToken)
    {
        string fullPath = Path.GetFullPath(filePath);
        if (!File.Exists(fullPath))
            throw new FileNotFoundException("Susieで読み込む画像ファイルがありません。", fullPath);

        var errors = new List<string>();
        foreach (SusiePluginEntry plugin in _plugins)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!plugin.IsEnabled || !plugin.IsPresent ||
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
        await _initializeGate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (_disposed) return;
            _disposed = true;
            await _bridge.DisposeAsync().ConfigureAwait(false);
        }
        finally
        {
            _initializeGate.Release();
            _initializeGate.Dispose();
        }
    }
}

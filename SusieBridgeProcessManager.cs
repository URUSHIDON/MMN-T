using System.Collections.Concurrent;
using System.IO;
using System.Diagnostics;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;

namespace MangaMeeyaNext;

public sealed class SusieBridgeFailurePolicy
{
    private readonly int _maximumFailures;
    private readonly TimeSpan _window;
    private readonly object _sync = new();
    private readonly Dictionary<string, Queue<DateTimeOffset>> _failures = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> _disabled = new(StringComparer.OrdinalIgnoreCase);

    public SusieBridgeFailurePolicy(int maximumFailures = 3, TimeSpan? window = null)
    {
        if (maximumFailures < 1) throw new ArgumentOutOfRangeException(nameof(maximumFailures));
        _maximumFailures = maximumFailures;
        _window = window ?? TimeSpan.FromMinutes(1);
        if (_window <= TimeSpan.Zero) throw new ArgumentOutOfRangeException(nameof(window));
    }

    public bool IsDisabled(string pluginPath)
    {
        lock (_sync) return _disabled.Contains(Normalize(pluginPath));
    }

    public bool RecordFailure(string pluginPath, DateTimeOffset? now = null)
    {
        string key = Normalize(pluginPath);
        lock (_sync)
        {
            if (_disabled.Contains(key)) return true;
            DateTimeOffset timestamp = now ?? DateTimeOffset.UtcNow;
            if (!_failures.TryGetValue(key, out Queue<DateTimeOffset>? history))
                _failures[key] = history = new Queue<DateTimeOffset>();
            while (history.Count > 0 && timestamp - history.Peek() > _window)
                history.Dequeue();
            history.Enqueue(timestamp);
            if (history.Count < _maximumFailures) return false;
            _disabled.Add(key);
            return true;
        }
    }

    public bool RecordFailure(SusiePluginEntry plugin, DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(plugin);
        bool disabled = RecordFailure(plugin.Path, now);
        if (disabled) plugin.IsAutoDisabled = true;
        return disabled;
    }

    public bool RecordFailure(SusiePluginEntry plugin, DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(plugin);
        bool disabled = RecordFailure(plugin.Path, now);
        if (disabled) plugin.IsAutoDisabled = true;
        return disabled;
    }

    public void RecordSuccess(string pluginPath)
    {
        lock (_sync) _failures.Remove(Normalize(pluginPath));
    }

    public void Reset(string pluginPath)
    {
        string key = Normalize(pluginPath);
        lock (_sync)
        {
            _failures.Remove(key);
            _disabled.Remove(key);
        }
    }

    private static string Normalize(string path) =>
        Path.GetFullPath(string.IsNullOrWhiteSpace(path)
            ? throw new ArgumentException("プラグインパスが必要です。", nameof(path))
            : path);
}

/// <summary>プラグインごとに独立したブリッジプロセスと名前付きパイプを管理する。</summary>
public sealed class SusieBridgeProcessManager : IAsyncDisposable
{
    private sealed class Worker : IAsyncDisposable
    {
        public required SusiePluginEntry Plugin { get; init; }
        public required Process Process { get; init; }
        public required NamedPipeClientStream Pipe { get; init; }
        public required SemaphoreSlim RequestGate { get; init; }
        private int _disposeStarted;

        public async ValueTask DisposeAsync()
        {
            if (Interlocked.Exchange(ref _disposeStarted, 1) != 0) return;
            var timer = System.Diagnostics.Stopwatch.StartNew();
            await Pipe.DisposeAsync().ConfigureAwait(false);
            ShutdownTimingDiagnostics.RecordElapsed("Bridgeパイプ破棄", timer);
            timer.Restart();
            try
            {
                if (!Process.HasExited)
                {
                    Process.Kill(entireProcessTree: true);
                    await Process.WaitForExitAsync().ConfigureAwait(false);
                }
            }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { }
            finally
            {
                ShutdownTimingDiagnostics.RecordElapsed("Bridgeプロセス終了待機", timer);
            }
            Process.Dispose();
        }
    }

    private readonly ConcurrentDictionary<string, Worker> _workers = new(StringComparer.OrdinalIgnoreCase);
    private readonly SemaphoreSlim _lifecycleGate = new(1, 1);
    private readonly Func<SusiePluginArchitecture, string> _bridgePathResolver;
    private readonly TimeSpan _startupTimeout;
    private readonly TimeSpan _requestTimeout;
    private readonly SusieBridgeFailurePolicy _failurePolicy;
    private readonly Guid _instanceId = Guid.NewGuid();
    private bool _disposed;

    public SusieBridgeProcessManager(
        Func<SusiePluginArchitecture, string> bridgePathResolver,
        TimeSpan? startupTimeout = null,
        TimeSpan? requestTimeout = null,
        SusieBridgeFailurePolicy? failurePolicy = null)
    {
        _bridgePathResolver = bridgePathResolver ?? throw new ArgumentNullException(nameof(bridgePathResolver));
        _startupTimeout = startupTimeout ?? TimeSpan.FromSeconds(5);
        _requestTimeout = requestTimeout ?? TimeSpan.FromSeconds(5);
        _failurePolicy = failurePolicy ?? new SusieBridgeFailurePolicy();
        if (_startupTimeout <= TimeSpan.Zero) throw new ArgumentOutOfRangeException(nameof(startupTimeout));
        if (_requestTimeout <= TimeSpan.Zero) throw new ArgumentOutOfRangeException(nameof(requestTimeout));
    }

    public IReadOnlyCollection<string> ActivePluginPaths => _workers.Keys.ToArray();

    public async Task StartPluginAsync(SusiePluginEntry plugin, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(plugin);
        ThrowIfDisposed();
        string key = Path.GetFullPath(plugin.Path);
        await _lifecycleGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (_workers.TryGetValue(key, out Worker? existing) && !existing.Process.HasExited)
                return;
            if (existing is not null)
            {
                _workers.TryRemove(key, out _);
                await existing.DisposeAsync().ConfigureAwait(false);
            }

            if (!plugin.IsEnabled || !plugin.IsPresent)
                throw new InvalidOperationException("無効または存在しないプラグインは起動できません。");
            if (plugin.IsAutoDisabled || _failurePolicy.IsDisabled(key))
            {
                plugin.IsAutoDisabled = true;
                throw new InvalidOperationException("連続障害の上限に達したため、一時無効化されています。プラグイン管理画面で再有効化してください。");
            }
            if (plugin.Architecture is not (SusiePluginArchitecture.X86 or SusiePluginArchitecture.X64))
                throw new NotSupportedException($"未対応のブリッジbit数です: {plugin.Architecture}");

            string bridgePath = _bridgePathResolver(plugin.Architecture);
            if (!File.Exists(bridgePath))
                throw new FileNotFoundException("対応するSusieブリッジ実行ファイルがありません。", bridgePath);

            string pipeName = CreatePipeName(_instanceId, key);
            var startInfo = new ProcessStartInfo
            {
                FileName = bridgePath,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            startInfo.ArgumentList.Add("--worker-server");
            startInfo.ArgumentList.Add(pipeName);

            Process? process = null;
            NamedPipeClientStream? pipe = null;
            try
            {
                process = Process.Start(startInfo)
                    ?? throw new InvalidOperationException("Susieブリッジプロセスを起動できません。");
                pipe = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                timeout.CancelAfter(_startupTimeout);
                await pipe.ConnectAsync(timeout.Token).ConfigureAwait(false);

                var worker = new Worker
                {
                    Plugin = plugin,
                    Process = process,
                    Pipe = pipe,
                    RequestGate = new SemaphoreSlim(1, 1)
                };
                pipe = null;
                process = null;
                try
                {
                    SusieBridgeResponse pingResponse = await SendCoreAsync(worker, new SusieBridgeRequest
                    {
                        Operation = SusieBridgeOperations.Ping,
                        PluginPath = ""
                    }, _startupTimeout, cancellationToken).ConfigureAwait(false);
                    if (!pingResponse.Success)
                        throw new InvalidOperationException($"Susieブリッジの起動確認に失敗しました: {pingResponse.ErrorCode}: {pingResponse.ErrorMessage}");
                    _workers[key] = worker;
                }
                catch
                {
                    await worker.DisposeAsync().ConfigureAwait(false);
                    throw;
                }
            }
            finally
            {
                if (pipe is not null) await pipe.DisposeAsync().ConfigureAwait(false);
                if (process is not null)
                {
                    try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
                    catch (InvalidOperationException) { }
                    process.Dispose();
                }
            }
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            RecordPluginFailure(plugin);
            plugin.LastError = ex.Message;
            throw;
        }
        finally
        {
            _lifecycleGate.Release();
        }
    }

    public async Task<SusieBridgeResponse> SendAsync(
        SusiePluginEntry plugin, string operation, string? filePath = null,
        long? inputOffset = null, long? inputLength = null, bool inputIsMemory = false,
        CancellationToken cancellationToken = default, ReadOnlyMemory<byte>? memoryInput = null)
    {
        ArgumentNullException.ThrowIfNull(plugin);
        ThrowIfDisposed();
        string key = Path.GetFullPath(plugin.Path);
        if (!_workers.TryGetValue(key, out Worker? worker))
            throw new InvalidOperationException("このプラグインのブリッジは起動していません。");

        var request = new SusieBridgeRequest
        {
            RequestId = Guid.NewGuid().ToString("N"),
            Operation = operation,
            PluginPath = key,
            FilePath = filePath,
            InputOffset = inputOffset,
            InputLength = memoryInput?.Length ?? inputLength,
            InputIsMemory = memoryInput.HasValue || inputIsMemory,
            InputData = memoryInput?.ToArray()
        };
        // ローカル引数の検証はパイプ取得前に行い、不正要求で健全なBridgeを破棄しない。
        SusieBridgeProtocol.ValidateRequest(request);

        await worker.RequestGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            SusieBridgeResponse response = await SendCoreAsync(
                worker, request, _requestTimeout, cancellationToken).ConfigureAwait(false);
            if (response.Success)
            {
                _failurePolicy.RecordSuccess(key);
                plugin.LastError = "";
            }
            return response;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            _workers.TryRemove(key, out _);
            await worker.DisposeAsync().ConfigureAwait(false);
            throw;
        }
        catch (Exception ex)
        {
            _workers.TryRemove(key, out _);
            await worker.DisposeAsync().ConfigureAwait(false);
            RecordPluginFailure(plugin);
            plugin.LastError = ex.Message;
            throw;
        }
        finally
        {
            worker.RequestGate.Release();
        }
    }

    /// <summary>GetPicture要求と画像バイナリ受信を一つの排他トランザクションとして実行する。</summary>
    public Task<SusiePicturePayload> GetPicturePayloadAsync(
        SusiePluginEntry plugin, string filePath, long inputOffset = 0,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(filePath))
            throw new ArgumentException("画像ファイルパスが必要です。", nameof(filePath));
        return GetPicturePayloadCoreAsync(
            plugin, filePath: Path.GetFullPath(filePath), inputOffset: inputOffset,
            memoryInput: null, cancellationToken: cancellationToken);
    }

    public Task<SusiePicturePayload> GetPicturePayloadAsync(
        SusiePluginEntry plugin, ReadOnlyMemory<byte> memoryInput,
        CancellationToken cancellationToken = default)
    {
        if (memoryInput.IsEmpty)
            throw new ArgumentException("Susieメモリ入力データが空です。", nameof(memoryInput));
        if (memoryInput.Length > SusieBridgeProtocol.MaximumPicturePayloadBytes)
            throw new ArgumentOutOfRangeException(nameof(memoryInput), "Susieメモリ入力は512MiB以下にしてください。");
        return GetPicturePayloadCoreAsync(
            plugin, filePath: null, inputOffset: 0,
            memoryInput: memoryInput, cancellationToken: cancellationToken);
    }

    private async Task<SusiePicturePayload> GetPicturePayloadCoreAsync(
        SusiePluginEntry plugin, string? filePath, long inputOffset,
        ReadOnlyMemory<byte>? memoryInput, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(plugin);
        ThrowIfDisposed();

        string key = Path.GetFullPath(plugin.Path);
        if (!_workers.TryGetValue(key, out Worker? worker))
            throw new InvalidOperationException("このプラグインのブリッジは起動していません。");

        var request = new SusieBridgeRequest
        {
            RequestId = Guid.NewGuid().ToString("N"),
            Operation = SusieBridgeOperations.GetPicture,
            PluginPath = key,
            FilePath = filePath,
            InputOffset = inputOffset,
            InputLength = memoryInput?.Length,
            InputIsMemory = memoryInput.HasValue,
            InputData = memoryInput?.ToArray()
        };
        // ローカル入力の検証はパイプ取得前に行い、不正要求で健全なBridgeを破棄しない。
        SusieBridgeProtocol.ValidateRequest(request);

        await worker.RequestGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            timeout.CancelAfter(_requestTimeout);
            await SusieBridgeProtocol.WriteRequestAsync(worker.Pipe, request, timeout.Token)
                .ConfigureAwait(false);
            SusieBridgeResponse response = await SusieBridgeProtocol.ReadResponseAsync(worker.Pipe, timeout.Token)
                .ConfigureAwait(false);
            if (!string.Equals(request.RequestId, response.RequestId, StringComparison.Ordinal))
                throw new InvalidDataException("Susieブリッジの応答IDが要求IDと一致しません。");
            if (!response.Success)
                throw new InvalidOperationException($"{response.ErrorCode}: {response.ErrorMessage}");

            SusiePicturePayload payload = await SusieBridgeProtocol.ReadPicturePayloadAsync(
                worker.Pipe, response, timeout.Token).ConfigureAwait(false);
            _failurePolicy.RecordSuccess(key);
            plugin.LastError = "";
            return payload;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            _workers.TryRemove(key, out _);
            await worker.DisposeAsync().ConfigureAwait(false);
            throw;
        }
        catch (Exception ex)
        {
            _workers.TryRemove(key, out _);
            await worker.DisposeAsync().ConfigureAwait(false);
            RecordPluginFailure(plugin);
            plugin.LastError = ex.Message;
            throw;
        }
        finally
        {
            worker.RequestGate.Release();
        }
    }

    public async Task StopPluginAsync(SusiePluginEntry plugin)
    {
        ArgumentNullException.ThrowIfNull(plugin);
        string key = Path.GetFullPath(plugin.Path);
        await _lifecycleGate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (_workers.TryRemove(key, out Worker? worker))
            {
                await worker.RequestGate.WaitAsync().ConfigureAwait(false);
                try { await worker.DisposeAsync().ConfigureAwait(false); }
                finally { worker.RequestGate.Release(); }
            }
        }
        finally { _lifecycleGate.Release(); }
    }

    public void ResetFailureHistory(SusiePluginEntry plugin)
    {
        ArgumentNullException.ThrowIfNull(plugin);
        _failurePolicy.Reset(plugin.Path);
        plugin.IsAutoDisabled = false;
        plugin.LastError = "";
    }

    public static string CreatePipeName(Guid applicationInstanceId, string pluginPath)
    {
        string normalized = Path.GetFullPath(pluginPath);
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(normalized.ToUpperInvariant()));
        return $"MangaMeeyaNext-{applicationInstanceId:N}-{Convert.ToHexString(hash.AsSpan(0, 8))}";
    }

    private static async Task<SusieBridgeResponse> SendCoreAsync(
        Worker worker, SusieBridgeRequest request, TimeSpan timeout, CancellationToken cancellationToken)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        cts.CancelAfter(timeout);
        await SusieBridgeProtocol.WriteRequestAsync(worker.Pipe, request, cts.Token).ConfigureAwait(false);
        SusieBridgeResponse response = await SusieBridgeProtocol.ReadResponseAsync(worker.Pipe, cts.Token)
            .ConfigureAwait(false);
        if (!string.Equals(request.RequestId, response.RequestId, StringComparison.Ordinal))
            throw new InvalidDataException("Susieブリッジの応答IDが要求IDと一致しません。");
        return response;
    }

    public event Action<SusiePluginEntry>? PluginAutoDisabled;

    private void RecordPluginFailure(SusiePluginEntry plugin)
    {
        bool wasAutoDisabled = plugin.IsAutoDisabled;
        if (_failurePolicy.RecordFailure(plugin) && !wasAutoDisabled)
            PluginAutoDisabled?.Invoke(plugin);
    }

    private void ThrowIfDisposed()
    {
        if (_disposed) throw new ObjectDisposedException(nameof(SusieBridgeProcessManager));
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        var timer = System.Diagnostics.Stopwatch.StartNew();
        await _lifecycleGate.WaitAsync().ConfigureAwait(false);
        ShutdownTimingDiagnostics.RecordElapsed("Bridgeライフサイクルゲート待機", timer);
        try
        {
            if (_disposed) return;
            _disposed = true;
            foreach (var pair in _workers.ToArray())
            {
                if (!_workers.TryRemove(pair.Key, out Worker? worker)) continue;
                timer.Restart();
                await worker.RequestGate.WaitAsync().ConfigureAwait(false);
                ShutdownTimingDiagnostics.RecordElapsed("Bridge要求ゲート待機", timer);
                try { await worker.DisposeAsync().ConfigureAwait(false); }
                finally { worker.RequestGate.Release(); }
            }
        }
        finally { _lifecycleGate.Release(); }
    }
}

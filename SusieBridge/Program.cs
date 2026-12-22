using System.IO.Pipes;
using System.Runtime.InteropServices;
using MangaMeeyaNext;

internal static class Program
{
    private static async Task<int> Main(string[] args)
    {
        try
        {
            if (args.Length == 1 && args[0] == "--probe")
            {
                Console.WriteLine(Environment.Is64BitProcess ? "x64" : "x86");
                return 0;
            }
            if (args.Length == 2 && args[0] == "--pipe-server")
                return await RunSmokeServerAsync(args[1]);
            if (args.Length == 2 && args[0] == "--pipe-client")
                return await RunClientAsync(args[1]);
            if (args.Length == 2 && args[0] == "--worker-server")
                return await RunWorkerServerAsync(args[1]);
            if (args.Length == 3 && args[0] == "--pipe-plugin-info-client")
                return await RunPluginInfoClientAsync(args[1], args[2]);

            Console.Error.WriteLine("使用方法: --probe | --pipe-server <name> | --pipe-client <name> | --worker-server <name> | --pipe-plugin-info-client <name> <pluginPath>");
            return 2;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex);
            return 1;
        }
    }

    private static async Task<int> RunSmokeServerAsync(string pipeName)
    {
        await using var pipe = new NamedPipeServerStream(
            pipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await pipe.WaitForConnectionAsync(timeout.Token);
        SusieBridgeRequest request = await SusieBridgeProtocol.ReadRequestAsync(pipe, timeout.Token);
        var response = new SusieBridgeResponse
        {
            RequestId = request.RequestId,
            Success = request.Operation == SusieBridgeOperations.Ping,
            ErrorCode = request.Operation == SusieBridgeOperations.Ping ? null : "unsupported-operation",
            ErrorMessage = request.Operation == SusieBridgeOperations.Ping ? null : "スモークテストではPingのみ対応します。"
        };
        await SusieBridgeProtocol.WriteResponseAsync(pipe, response, timeout.Token);
        return response.Success ? 0 : 3;
    }

    private static async Task<int> RunWorkerServerAsync(string pipeName)
    {
        await using var pipe = new NamedPipeServerStream(
            pipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
        using var pluginSession = new SusiePluginSession();
        await pipe.WaitForConnectionAsync();
        while (pipe.IsConnected)
        {
            SusieBridgeRequest request;
            try { request = await SusieBridgeProtocol.ReadRequestAsync(pipe); }
            catch (InvalidDataException)
            {
                if (!pipe.IsConnected) return 0;
                throw;
            }

            SusieBridgeResponse response;
            if (request.Operation == SusieBridgeOperations.Ping)
            {
                response = new SusieBridgeResponse { RequestId = request.RequestId, Success = true };
            }
            else if (request.Operation == SusieBridgeOperations.GetPluginInfo)
            {
                try
                {
                    SusiePluginMetadata metadata = pluginSession.GetPluginInfo(request.PluginPath);
                    response = new SusieBridgeResponse
                    {
                        RequestId = request.RequestId,
                        Success = true,
                        PluginApiType = metadata.ApiType,
                        PluginName = metadata.Name,
                        DefaultExtension = metadata.DefaultExtension,
                        PluginFormatName = metadata.FormatName
                    };
                }
                catch (Exception ex)
                {
                    response = new SusieBridgeResponse
                    {
                        RequestId = request.RequestId,
                        Success = false,
                        ErrorCode = GetPluginErrorCode(ex),
                        ErrorMessage = ex.Message
                    };
                }
            }
            else
            {
                response = new SusieBridgeResponse
                {
                    RequestId = request.RequestId,
                    Success = false,
                    ErrorCode = "operation-not-implemented",
                    ErrorMessage = "このSusie API操作はまだ実装されていません。"
                };
            }

            await SusieBridgeProtocol.WriteResponseAsync(pipe, response);
        }
        return 0;
    }

    private static string GetPluginErrorCode(Exception exception) => exception switch
    {
        FileNotFoundException => "plugin-not-found",
        BadImageFormatException => "plugin-architecture-mismatch",
        MissingMethodException => "plugin-api-missing",
        InvalidDataException => "plugin-invalid",
        _ => "plugin-load-failed"
    };

    private static async Task<int> RunPluginInfoClientAsync(string pipeName, string pluginPath)
    {
        await using var pipe = new NamedPipeClientStream(
            ".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
        await pipe.ConnectAsync(5000);
        var request = new SusieBridgeRequest
        {
            Operation = SusieBridgeOperations.GetPluginInfo,
            PluginPath = Path.GetFullPath(pluginPath)
        };
        await SusieBridgeProtocol.WriteRequestAsync(pipe, request);
        SusieBridgeResponse response = await SusieBridgeProtocol.ReadResponseAsync(pipe);
        if (response.RequestId != request.RequestId)
            throw new InvalidDataException("Susieプラグイン情報の応答IDが一致しません。");
        if (!response.Success)
            throw new InvalidOperationException($"{response.ErrorCode}: {response.ErrorMessage}");
        Console.WriteLine($"API={response.PluginApiType};Name={response.PluginName};Extension={response.DefaultExtension};Info={response.PluginFormatName}");
        return 0;
    }

    private static async Task<int> RunClientAsync(string pipeName)
    {
        await using var pipe = new NamedPipeClientStream(
            ".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
        await pipe.ConnectAsync(5000);
        var request = new SusieBridgeRequest
        {
            Operation = SusieBridgeOperations.Ping,
            RequestId = Guid.NewGuid().ToString("N")
        };
        await SusieBridgeProtocol.WriteRequestAsync(pipe, request);
        SusieBridgeResponse response = await SusieBridgeProtocol.ReadResponseAsync(pipe);
        if (!response.Success || response.RequestId != request.RequestId)
            throw new InvalidDataException("Ping応答が要求と一致しません。");
        Console.WriteLine($"成功: {(Environment.Is64BitProcess ? "x64" : "x86")} クライアント");
        return 0;
    }
}

internal sealed class SusiePluginSession : IDisposable
{
    private delegate int GetPluginInfoAnsi(int infoNumber, IntPtr buffer, int bufferLength);
    private delegate int GetPluginInfoUnicode(int infoNumber, IntPtr buffer, int bufferLength);

    private IntPtr _module;
    private string? _loadedPath;
    private SusiePluginMetadata? _metadata;

    public SusiePluginMetadata GetPluginInfo(string pluginPath)
    {
        string fullPath = Path.GetFullPath(pluginPath);
        if (_metadata is not null)
        {
            if (!string.Equals(_loadedPath, fullPath, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("1つのブリッジプロセスで複数のプラグインを読み込むことはできません。");
            return _metadata;
        }
        if (!File.Exists(fullPath))
            throw new FileNotFoundException("Susieプラグインファイルが見つかりません。", fullPath);

        _module = NativeLibrary.Load(fullPath);
        _loadedPath = fullPath;
        try
        {
            string ReadInfo(int infoNumber)
            {
                string? unicodeValue = null;
                if (TryGetExport("GetPluginInfoW", 12, out IntPtr unicodeAddress))
                {
                    var unicode = Marshal.GetDelegateForFunctionPointer<GetPluginInfoUnicode>(unicodeAddress);
                    try { unicodeValue = ReadUnicode(unicode, infoNumber); }
                    catch (InvalidOperationException) when (TryGetExport("GetPluginInfo", 12, out _)) { }
                    if (!string.IsNullOrEmpty(unicodeValue)) return unicodeValue;
                }

                if (TryGetExport("GetPluginInfo", 12, out IntPtr ansiAddress))
                {
                    var ansi = Marshal.GetDelegateForFunctionPointer<GetPluginInfoAnsi>(ansiAddress);
                    string ansiValue = ReadAnsi(ansi, infoNumber);
                    if (!string.IsNullOrEmpty(ansiValue)) return ansiValue;
                }
                if (unicodeValue is not null) return unicodeValue;
                throw new MissingMethodException("必須API GetPluginInfo / GetPluginInfoW がエクスポートされていません。");
            }

            string apiType = ReadInfo(0).Trim();
            if (apiType is not ("00IN" or "00AM"))
                throw new InvalidDataException($"Susie API種別が不正です: {apiType}");
            _metadata = new SusiePluginMetadata(
                apiType,
                ReadInfo(1).Trim(),
                ReadInfo(2).Trim(),
                ReadInfo(3).Trim());
            return _metadata;
        }
        catch
        {
            NativeLibrary.Free(_module);
            _module = IntPtr.Zero;
            _loadedPath = null;
            throw;
        }
    }

    private bool TryGetExport(string name, int stackBytes, out IntPtr address)
    {
        if (NativeLibrary.TryGetExport(_module, name, out address))
            return true;
        if (IntPtr.Size == 4)
        {
            string decorated = $"_{name}@{stackBytes}";
            if (NativeLibrary.TryGetExport(_module, decorated, out address))
                return true;
            decorated = $"{name}@{stackBytes}";
            if (NativeLibrary.TryGetExport(_module, decorated, out address))
                return true;
        }
        address = IntPtr.Zero;
        return false;
    }

    private static string ReadUnicode(GetPluginInfoUnicode function, int infoNumber)
    {
        const int capacity = 512;
        IntPtr buffer = Marshal.AllocHGlobal(capacity * sizeof(char));
        try
        {
            for (int i = 0; i < capacity; i++) Marshal.WriteInt16(buffer, i * sizeof(char), 0);
            int length = function(infoNumber, buffer, capacity);
            if (length < 0 || length > capacity)
                throw new InvalidOperationException($"GetPluginInfoW({infoNumber}) が失敗しました。戻り値: {length}");
            return length == 0 ? "" : (Marshal.PtrToStringUni(buffer, length) ?? "").TrimEnd('\\0');
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static string ReadAnsi(GetPluginInfoAnsi function, int infoNumber)
    {
        const int capacity = 512;
        IntPtr buffer = Marshal.AllocHGlobal(capacity);
        try
        {
            for (int i = 0; i < capacity; i++) Marshal.WriteByte(buffer, i, 0);
            int length = function(infoNumber, buffer, capacity);
            if (length < 0 || length > capacity)
                throw new InvalidOperationException($"GetPluginInfo({infoNumber}) が失敗しました。戻り値: {length}");
            return length == 0 ? "" : (Marshal.PtrToStringAnsi(buffer, length) ?? "").TrimEnd('\\0');
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    public void Dispose()
    {
        if (_module == IntPtr.Zero) return;
        NativeLibrary.Free(_module);
        _module = IntPtr.Zero;
        _loadedPath = null;
        _metadata = null;
    }
}

internal sealed record SusiePluginMetadata(
    string ApiType, string Name, string DefaultExtension, string FormatName);

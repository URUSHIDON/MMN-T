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
            if (args.Length == 4 && args[0] == "--pipe-is-supported-client")
                return await RunIsSupportedClientAsync(args[1], args[2], args[3]);
            if (args.Length == 4 && args[0] == "--pipe-get-picture-info-client")
                return await RunGetPictureInfoClientAsync(args[1], args[2], args[3]);
            if (args.Length == 4 && args[0] == "--pipe-get-picture-client")
                return await RunGetPictureClientAsync(args[1], args[2], args[3]);

            Console.Error.WriteLine("使用方法: --probe | --pipe-server <name> | --pipe-client <name> | --worker-server <name> | --pipe-plugin-info-client <name> <pluginPath> | --pipe-is-supported-client <name> <pluginPath> <filePath> | --pipe-get-picture-info-client <name> <pluginPath> <filePath> | --pipe-get-picture-client <name> <pluginPath> <filePath>");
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
            catch (InvalidDataException ex)
            {
                // クライアントが接続を閉じた際のEOFは正常終了として扱う。
                // IsConnectedは切断直後にtrueのままの場合があるため、InnerExceptionも確認する。
                if (!pipe.IsConnected || ex.InnerException is EndOfStreamException)
                    return 0;
                throw;
            }

            SusieBridgeResponse response;
            SusiePicturePayload? picturePayload = null;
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
            else if (request.Operation == SusieBridgeOperations.IsSupported)
            {
                try
                {
                    bool supported = pluginSession.IsSupported(request.PluginPath, request.FilePath!);
                    response = new SusieBridgeResponse
                    {
                        RequestId = request.RequestId,
                        Success = true,
                        FileSupported = supported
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
            else if (request.Operation == SusieBridgeOperations.GetPictureInfo)
            {
                try
                {
                    SusiePictureInfoResult info = pluginSession.GetPictureInfo(
                        request.PluginPath, request.FilePath!, request.InputOffset ?? 0,
                        request.InputLength, request.InputIsMemory, request.InputData);
                    response = new SusieBridgeResponse
                    {
                        RequestId = request.RequestId, Success = true,
                        PictureLeft = info.Left, PictureTop = info.Top,
                        PictureWidth = info.Width, PictureHeight = info.Height,
                        PictureXDensity = info.XDensity, PictureYDensity = info.YDensity,
                        PictureColorDepth = info.ColorDepth
                    };
                }
                catch (Exception ex)
                {
                    response = new SusieBridgeResponse
                    {
                        RequestId = request.RequestId, Success = false,
                        ErrorCode = GetPluginErrorCode(ex), ErrorMessage = ex.Message
                    };
                }
            }
            else if (request.Operation == SusieBridgeOperations.GetPicture)
            {
                try
                {
                    picturePayload = pluginSession.GetPicture(
                        request.PluginPath, request.FilePath!, request.InputOffset ?? 0,
                        request.InputLength, request.InputIsMemory, request.InputData);
                    response = new SusieBridgeResponse
                    {
                        RequestId = request.RequestId, Success = true,
                        PayloadLength = (long)picturePayload.InfoBlock.Length + picturePayload.Bits.Length,
                        PictureInfoBlockLength = picturePayload.InfoBlock.Length,
                        PictureBitsLength = picturePayload.Bits.Length
                    };
                }
                catch (Exception ex)
                {
                    response = new SusieBridgeResponse
                    {
                        RequestId = request.RequestId, Success = false,
                        ErrorCode = GetPluginErrorCode(ex), ErrorMessage = ex.Message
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
            if (picturePayload is not null)
                await SusieBridgeProtocol.WritePicturePayloadAsync(pipe, picturePayload);
        }
        return 0;
    }

    private static string GetPluginErrorCode(Exception exception) => exception switch
    {
        FileNotFoundException => "plugin-not-found",
        BadImageFormatException => "plugin-architecture-mismatch",
        MissingMethodException => "plugin-api-missing",
        NotSupportedException => "operation-not-supported",
        ArgumentOutOfRangeException => "invalid-input",
        InvalidOperationException => "plugin-api-failed",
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

    private static async Task<int> RunIsSupportedClientAsync(string pipeName, string pluginPath, string filePath)
    {
        await using var pipe = new NamedPipeClientStream(
            ".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
        await pipe.ConnectAsync(5000);
        var request = new SusieBridgeRequest
        {
            Operation = SusieBridgeOperations.IsSupported,
            PluginPath = Path.GetFullPath(pluginPath),
            FilePath = Path.GetFullPath(filePath)
        };
        await SusieBridgeProtocol.WriteRequestAsync(pipe, request);
        SusieBridgeResponse response = await SusieBridgeProtocol.ReadResponseAsync(pipe);
        if (response.RequestId != request.RequestId)
            throw new InvalidDataException("IsSupportedの応答IDが一致しません。");
        if (!response.Success || !response.FileSupported.HasValue)
            throw new InvalidOperationException($"{response.ErrorCode}: {response.ErrorMessage}");
        Console.WriteLine($"Supported={response.FileSupported.Value}");
        return 0;
    }

    private static async Task<int> RunGetPictureInfoClientAsync(string pipeName, string pluginPath, string filePath)
    {
        await using var pipe = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
        await pipe.ConnectAsync(5000);
        var request = new SusieBridgeRequest
        {
            Operation = SusieBridgeOperations.GetPictureInfo,
            PluginPath = Path.GetFullPath(pluginPath),
            FilePath = Path.GetFullPath(filePath)
        };
        await SusieBridgeProtocol.WriteRequestAsync(pipe, request);
        SusieBridgeResponse response = await SusieBridgeProtocol.ReadResponseAsync(pipe);
        if (response.RequestId != request.RequestId)
            throw new InvalidDataException("GetPictureInfoの応答IDが一致しません。");
        if (!response.Success || !response.PictureWidth.HasValue ||
            !response.PictureHeight.HasValue || !response.PictureColorDepth.HasValue)
            throw new InvalidOperationException($"{response.ErrorCode}: {response.ErrorMessage}");
        Console.WriteLine($"Left={response.PictureLeft};Top={response.PictureTop};Width={response.PictureWidth};Height={response.PictureHeight};XDensity={response.PictureXDensity};YDensity={response.PictureYDensity};ColorDepth={response.PictureColorDepth}");
        return 0;
    }

    private static async Task<int> RunGetPictureClientAsync(string pipeName, string pluginPath, string filePath)
    {
        await using var pipe = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
        await pipe.ConnectAsync(5000);
        var request = new SusieBridgeRequest
        {
            Operation = SusieBridgeOperations.GetPicture,
            PluginPath = Path.GetFullPath(pluginPath),
            FilePath = Path.GetFullPath(filePath)
        };
        await SusieBridgeProtocol.WriteRequestAsync(pipe, request);
        SusieBridgeResponse response = await SusieBridgeProtocol.ReadResponseAsync(pipe);
        if (response.RequestId != request.RequestId)
            throw new InvalidDataException("GetPictureの応答IDが一致しません。");
        if (!response.Success)
            throw new InvalidOperationException($"{response.ErrorCode}: {response.ErrorMessage}");
        SusiePicturePayload payload = await SusieBridgeProtocol.ReadPicturePayloadAsync(pipe, response);
        Console.WriteLine($"InfoBytes={payload.InfoBlock.Length};BitsBytes={payload.Bits.Length};InfoHex={Convert.ToHexString(payload.InfoBlock)};BitsHex={Convert.ToHexString(payload.Bits)}");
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
    // Susie IF API contract: IsSupported(filename, first-2KiB-buffer). It has two arguments.
    private delegate int IsSupportedAnsi(IntPtr fileName, IntPtr data);
    private delegate int IsSupportedUnicode(IntPtr fileName, IntPtr data);
    private delegate int GetPictureInfoAnsi(IntPtr buffer, IntPtr lengthOrOffset, uint flags, IntPtr pictureInfo);
    private delegate int GetPictureInfoUnicode(IntPtr buffer, IntPtr lengthOrOffset, uint flags, IntPtr pictureInfo);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int SusieProgressCallback(int numerator, int denominator, IntPtr userData);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int GetPictureAnsi(IntPtr buffer, IntPtr lengthOrOffset, uint flags,
        IntPtr pictureInfoHandle, IntPtr pictureBitsHandle, SusieProgressCallback progress, IntPtr userData);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int GetPictureUnicode(IntPtr buffer, IntPtr lengthOrOffset, uint flags,
        IntPtr pictureInfoHandle, IntPtr pictureBitsHandle, SusieProgressCallback progress, IntPtr userData);
    private static readonly SusieProgressCallback ProgressCallback = static (_, _, _) => 0;
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern UIntPtr LocalSize(IntPtr memory);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LocalLock(IntPtr memory);
    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LocalUnlock(IntPtr memory);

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

    public bool IsSupported(string pluginPath, string filePath)
    {
        SusiePluginMetadata metadata = GetPluginInfo(pluginPath);
        if (metadata.ApiType != "00IN")
            throw new InvalidOperationException("IsSupportedは画像IF（00IN）プラグイン専用です。");

        string fullPath = Path.GetFullPath(filePath);
        if (!File.Exists(fullPath))
            throw new FileNotFoundException("判定対象の画像ファイルが見つかりません。", fullPath);

        // Susie仕様では、ファイル先頭2048バイトを格納したバッファをIsSupportedへ渡す。
        // 短いファイルは残りをゼロ埋めし、全プラグインへ同じ固定長を渡す。
        const int headerLength = 2048;
        byte[] header = new byte[headerLength];
        using (var input = new FileStream(
            fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        {
            int totalRead = 0;
            while (totalRead < header.Length)
            {
                int read = input.Read(header, totalRead, header.Length - totalRead);
                if (read == 0)
                    break;
                totalRead += read;
            }
        }

        IntPtr nativeHeader = Marshal.AllocHGlobal(headerLength);
        try
        {
            Marshal.Copy(header, 0, nativeHeader, headerLength);
            if (TryGetExport("IsSupportedW", 12, out IntPtr unicodeAddress))
            {
                IntPtr nativePath = Marshal.StringToHGlobalUni(fullPath);
                try
                {
                    var function = Marshal.GetDelegateForFunctionPointer<IsSupportedUnicode>(unicodeAddress);
                    return function(nativePath, nativeHeader) != 0;
                }
                finally { Marshal.FreeHGlobal(nativePath); }
            }

            if (TryGetExport("IsSupported", 12, out IntPtr ansiAddress))
            {
                IntPtr nativePath = Marshal.StringToHGlobalAnsi(fullPath);
                try
                {
                    var function = Marshal.GetDelegateForFunctionPointer<IsSupportedAnsi>(ansiAddress);
                    return function(nativePath, nativeHeader) != 0;
                }
                finally { Marshal.FreeHGlobal(nativePath); }
            }

            throw new MissingMethodException("必須API IsSupported / IsSupportedW がエクスポートされていません。");
        }
        finally { Marshal.FreeHGlobal(nativeHeader); }
    }

    public SusiePicturePayload GetPicture(
        string pluginPath, string? filePath, long inputOffset,
        long? inputLength, bool inputIsMemory, byte[]? inputData)
    {
        SusiePluginMetadata metadata = GetPluginInfo(pluginPath);
        if (metadata.ApiType != "00IN")
            throw new InvalidOperationException("GetPictureは画像IF（00IN）プラグイン専用です。");

        IntPtr memoryPointer = IntPtr.Zero;
        string? fullPath = null;
        if (inputIsMemory)
        {
            memoryPointer = AllocateMemoryInput(inputData, inputLength, inputOffset);
        }
        else
        {
            if (inputLength.HasValue || inputData is not null)
                throw new NotSupportedException("ディスク入力でInputLength/InputDataは指定できません。");
            if (inputOffset < 0 || (IntPtr.Size == 4 && inputOffset > int.MaxValue))
                throw new ArgumentOutOfRangeException(nameof(inputOffset), "入力オフセットがこのブリッジの範囲を超えています。");
            if (string.IsNullOrWhiteSpace(filePath))
                throw new ArgumentException("ディスク入力のファイルパスが必要です。", nameof(filePath));
            fullPath = Path.GetFullPath(filePath);
            if (!File.Exists(fullPath))
                throw new FileNotFoundException("画像展開対象ファイルが見つかりません。", fullPath);
        }

        IntPtr infoHandle = IntPtr.Zero;
        IntPtr bitsHandle = IntPtr.Zero;
        IntPtr outputSlots = IntPtr.Zero;
        try
        {
            outputSlots = Marshal.AllocHGlobal(IntPtr.Size * 2);
            Marshal.WriteIntPtr(outputSlots, IntPtr.Zero);
            Marshal.WriteIntPtr(outputSlots, IntPtr.Size, IntPtr.Zero);
            int result;
            if (TryGetExport("GetPictureW", 28, out IntPtr unicodeAddress))
            {
                var function = Marshal.GetDelegateForFunctionPointer<GetPictureUnicode>(unicodeAddress);
                if (inputIsMemory)
                {
                    result = function(memoryPointer, new IntPtr(inputData!.Length), 1,
                        outputSlots, IntPtr.Add(outputSlots, IntPtr.Size), ProgressCallback, IntPtr.Zero);
                }
                else
                {
                    IntPtr path = Marshal.StringToHGlobalUni(fullPath!);
                    try
                    {
                        result = function(path, new IntPtr(inputOffset), 0,
                            outputSlots, IntPtr.Add(outputSlots, IntPtr.Size), ProgressCallback, IntPtr.Zero);
                    }
                    finally { Marshal.FreeHGlobal(path); }
                }
            }
            else if (TryGetExport("GetPicture", 28, out IntPtr ansiAddress))
            {
                var function = Marshal.GetDelegateForFunctionPointer<GetPictureAnsi>(ansiAddress);
                if (inputIsMemory)
                {
                    result = function(memoryPointer, new IntPtr(inputData!.Length), 1,
                        outputSlots, IntPtr.Add(outputSlots, IntPtr.Size), ProgressCallback, IntPtr.Zero);
                }
                else
                {
                    IntPtr path = Marshal.StringToHGlobalAnsi(fullPath!);
                    try
                    {
                        result = function(path, new IntPtr(inputOffset), 0,
                            outputSlots, IntPtr.Add(outputSlots, IntPtr.Size), ProgressCallback, IntPtr.Zero);
                    }
                    finally { Marshal.FreeHGlobal(path); }
                }
            }
            else throw new MissingMethodException("必須API GetPicture / GetPictureW がエクスポートされていません。");

            infoHandle = Marshal.ReadIntPtr(outputSlots);
            bitsHandle = Marshal.ReadIntPtr(outputSlots, IntPtr.Size);
            if (result != 0)
                throw new InvalidOperationException($"Susie GetPictureがエラーコード {result} を返しました。");
            if (infoHandle == IntPtr.Zero || bitsHandle == IntPtr.Zero)
                throw new InvalidDataException("Susie GetPictureが必要なメモリハンドルを返しませんでした。");
            if (infoHandle == bitsHandle)
                throw new InvalidDataException("Susie GetPictureが同一のメモリハンドルを2つ返しました。");

            ulong infoSize = GetLocalMemorySize(infoHandle, "BITMAPINFO");
            ulong bitsSize = GetLocalMemorySize(bitsHandle, "ビットマップ本体");
            if (infoSize + bitsSize > (ulong)SusieBridgeProtocol.MaximumPicturePayloadBytes)
                throw new InvalidDataException("GetPictureの合計メモリサイズが512MiBの上限を超えています。");
            byte[] info = CopyLocalMemory(infoHandle, infoSize, "BITMAPINFO");
            byte[] bits = CopyLocalMemory(bitsHandle, bitsSize, "ビットマップ本体");
            ValidateDib(info, bits);
            return new SusiePicturePayload(info, bits);
        }
        finally
        {
            if (outputSlots != IntPtr.Zero)
            {
                if (infoHandle == IntPtr.Zero) infoHandle = Marshal.ReadIntPtr(outputSlots);
                if (bitsHandle == IntPtr.Zero) bitsHandle = Marshal.ReadIntPtr(outputSlots, IntPtr.Size);
                Marshal.FreeHGlobal(outputSlots);
            }
            if (infoHandle != IntPtr.Zero) LocalFree(infoHandle);
            if (bitsHandle != IntPtr.Zero && bitsHandle != infoHandle) LocalFree(bitsHandle);
            if (memoryPointer != IntPtr.Zero) Marshal.FreeHGlobal(memoryPointer);
        }
    }

    private static ulong GetLocalMemorySize(IntPtr handle, string label)
    {
        ulong size = LocalSize(handle).ToUInt64();
        if (size == 0 || size > (ulong)SusieBridgeProtocol.MaximumPicturePayloadBytes)
            throw new InvalidDataException($"Susieが返した{label}のメモリサイズが不正です: {size}");
        return size;
    }

    private static byte[] CopyLocalMemory(IntPtr handle, ulong size, string label)
    {
        IntPtr pointer = LocalLock(handle);
        if (pointer == IntPtr.Zero)
            throw new InvalidDataException($"Susieが返した{label}をLocalLockできません。");
        try
        {
            byte[] bytes = new byte[checked((int)size)];
            Marshal.Copy(pointer, bytes, 0, bytes.Length);
            return bytes;
        }
        finally { LocalUnlock(handle); }
    }

    private static void ValidateDib(byte[] info, byte[] bits)
    {
        if (info.Length < 40)
            throw new InvalidDataException("SusieのBITMAPINFOがBITMAPINFOHEADERの最小サイズ未満です。");
        uint headerSize = BitConverter.ToUInt32(info, 0);
        int width = BitConverter.ToInt32(info, 4);
        int height = BitConverter.ToInt32(info, 8);
        ushort planes = BitConverter.ToUInt16(info, 12);
        ushort bitCount = BitConverter.ToUInt16(info, 14);
        uint compression = BitConverter.ToUInt32(info, 16);
        uint imageSize = BitConverter.ToUInt32(info, 20);
        if (headerSize < 40 || headerSize > info.Length)
            throw new InvalidDataException("BITMAPINFOHEADERのbiSizeが不正です。");
        if (width <= 0 || height == 0 || height == int.MinValue || planes != 1)
            throw new InvalidDataException("DIBの幅・高さ・プレーン数が不正です。");
        bool standardBitCount = bitCount is 1 or 4 or 8 or 16 or 24 or 32 or 48 or 64;
        bool compressedBitCount = bitCount == 0 && compression is 4 or 5;
        if (!standardBitCount && !compressedBitCount)
            throw new InvalidDataException($"未対応のDIB色深度です: {bitCount}");
        if (bits.Length == 0 || imageSize > bits.Length)
            throw new InvalidDataException("DIBの画素データサイズが不正です。");
        if (compression is 0 or 3 or 6)
        {
            ulong rowBits = checked((ulong)width * bitCount);
            ulong stride = checked(((rowBits + 31) / 32) * 4);
            ulong required = checked(stride * (ulong)Math.Abs((long)height));
            if (required > (ulong)bits.Length || (imageSize != 0 && required > imageSize))
                throw new InvalidDataException("DIBの画素データが幅・高さに対して不足しています。");
        }
    }

    private static IntPtr AllocateMemoryInput(
        byte[]? inputData, long? inputLength, long inputOffset)
    {
        if (inputData is null || !inputLength.HasValue ||
            inputLength.Value != inputData.LongLength || inputData.Length == 0 ||
            inputData.LongLength > SusieBridgeProtocol.MaximumPicturePayloadBytes)
            throw new InvalidDataException("Susieメモリ入力データとInputLengthが一致しないか、許容サイズを超えています。");
        if (inputOffset != 0)
            throw new ArgumentOutOfRangeException(nameof(inputOffset), "メモリ入力ではオフセットを指定できません。");

        IntPtr memory = Marshal.AllocHGlobal(inputData.Length);
        try
        {
            Marshal.Copy(inputData, 0, memory, inputData.Length);
            return memory;
        }
        catch
        {
            Marshal.FreeHGlobal(memory);
            throw;
        }
    }

    public SusiePictureInfoResult GetPictureInfo(
        string pluginPath, string? filePath, long inputOffset,
        long? inputLength, bool inputIsMemory, byte[]? inputData)
    {
        SusiePluginMetadata metadata = GetPluginInfo(pluginPath);
        if (metadata.ApiType != "00IN")
            throw new InvalidOperationException("GetPictureInfoは画像IF（00IN）プラグイン専用です。");

        IntPtr memoryPointer = IntPtr.Zero;
        string? fullPath = null;
        if (inputIsMemory)
        {
            memoryPointer = AllocateMemoryInput(inputData, inputLength, inputOffset);
        }
        else
        {
            if (inputLength.HasValue || inputData is not null)
                throw new NotSupportedException("ディスク入力でInputLength/InputDataは指定できません。");
            if (inputOffset < 0 || (IntPtr.Size == 4 && inputOffset > int.MaxValue))
                throw new ArgumentOutOfRangeException(nameof(inputOffset), "入力オフセットがこのブリッジの範囲を超えています。");
            if (string.IsNullOrWhiteSpace(filePath))
                throw new ArgumentException("ディスク入力のファイルパスが必要です。", nameof(filePath));
            fullPath = Path.GetFullPath(filePath);
            if (!File.Exists(fullPath))
                throw new FileNotFoundException("画像情報の取得対象ファイルが見つかりません。", fullPath);
        }

        int structureSize = IntPtr.Size == 8 ? 32 : 26;
        int handleOffset = IntPtr.Size == 8 ? 24 : 22;
        IntPtr infoBuffer = IntPtr.Zero;
        try
        {
            infoBuffer = Marshal.AllocHGlobal(structureSize);
            for (int i = 0; i < structureSize; i++) Marshal.WriteByte(infoBuffer, i, 0);
            int result;
            if (TryGetExport("GetPictureInfoW", 16, out IntPtr unicodeAddress))
            {
                var function = Marshal.GetDelegateForFunctionPointer<GetPictureInfoUnicode>(unicodeAddress);
                if (inputIsMemory)
                {
                    result = function(memoryPointer, new IntPtr(inputData!.Length), 1, infoBuffer);
                }
                else
                {
                    IntPtr path = Marshal.StringToHGlobalUni(fullPath!);
                    try { result = function(path, new IntPtr(inputOffset), 0, infoBuffer); }
                    finally { Marshal.FreeHGlobal(path); }
                }
            }
            else if (TryGetExport("GetPictureInfo", 16, out IntPtr ansiAddress))
            {
                var function = Marshal.GetDelegateForFunctionPointer<GetPictureInfoAnsi>(ansiAddress);
                if (inputIsMemory)
                {
                    result = function(memoryPointer, new IntPtr(inputData!.Length), 1, infoBuffer);
                }
                else
                {
                    IntPtr path = Marshal.StringToHGlobalAnsi(fullPath!);
                    try { result = function(path, new IntPtr(inputOffset), 0, infoBuffer); }
                    finally { Marshal.FreeHGlobal(path); }
                }
            }
            else throw new MissingMethodException("GetPictureInfo / GetPictureInfoW がエクスポートされていません。");

            if (result != 0)
                throw new InvalidOperationException($"Susie GetPictureInfoがエラーコード {result} を返しました。");
            return new SusiePictureInfoResult(
                Marshal.ReadInt32(infoBuffer, 0), Marshal.ReadInt32(infoBuffer, 4),
                Marshal.ReadInt32(infoBuffer, 8), Marshal.ReadInt32(infoBuffer, 12),
                unchecked((ushort)Marshal.ReadInt16(infoBuffer, 16)),
                unchecked((ushort)Marshal.ReadInt16(infoBuffer, 18)),
                Marshal.ReadInt16(infoBuffer, 20));
        }
        finally
        {
            if (infoBuffer != IntPtr.Zero)
            {
                IntPtr hInfo = Marshal.ReadIntPtr(infoBuffer, handleOffset);
                if (hInfo != IntPtr.Zero) LocalFree(hInfo);
                Marshal.FreeHGlobal(infoBuffer);
            }
            if (memoryPointer != IntPtr.Zero) Marshal.FreeHGlobal(memoryPointer);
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
            return length == 0 ? "" : (Marshal.PtrToStringUni(buffer, length) ?? "").TrimEnd('\0');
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
            return length == 0 ? "" : (Marshal.PtrToStringAnsi(buffer, length) ?? "").TrimEnd('\0');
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
internal sealed record SusiePictureInfoResult(
    int Left, int Top, int Width, int Height, ushort XDensity, ushort YDensity, short ColorDepth);

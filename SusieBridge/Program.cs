using System.IO.Pipes;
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

            Console.Error.WriteLine("使用方法: --probe | --pipe-server <name> | --pipe-client <name> | --worker-server <name>");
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
            bool isPing = request.Operation == SusieBridgeOperations.Ping;
            var response = new SusieBridgeResponse
            {
                RequestId = request.RequestId,
                Success = isPing,
                ErrorCode = isPing ? null : "operation-not-implemented",
                ErrorMessage = isPing ? null : "SPI関数の呼び出しはまだ実装されていません。"
            };
            await SusieBridgeProtocol.WriteResponseAsync(pipe, response);
        }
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

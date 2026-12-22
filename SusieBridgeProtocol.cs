using System;
using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace MangaMeeyaNext;

public static class SusieBridgeOperations
{
    public const string Ping = "ping";
    public const string GetPluginInfo = "get-plugin-info";
    public const string IsSupported = "is-supported";
    public const string GetPictureInfo = "get-picture-info";
    public const string GetPicture = "get-picture";
    public const string GetArchiveInfo = "get-archive-info";
    public const string GetFileInfo = "get-file-info";
    public const string GetFile = "get-file";
}

/// <summary>メインアプリからブリッジへ送る制御要求。</summary>
public sealed class SusieBridgeRequest
{
    public int ProtocolVersion { get; init; } = SusieBridgeProtocol.CurrentVersion;
    public string RequestId { get; init; } = Guid.NewGuid().ToString("N");
    public string Operation { get; init; } = SusieBridgeOperations.Ping;
    public string PluginPath { get; init; } = "";
    public string? FilePath { get; init; }
    public long? InputOffset { get; init; }
    public long? InputLength { get; init; }
    public bool InputIsMemory { get; init; }
    [JsonIgnore]
    public byte[]? InputData { get; set; }
}

/// <summary>ブリッジからメインアプリへ返す制御応答。</summary>
public sealed class SusieBridgeResponse
{
    public int ProtocolVersion { get; init; } = SusieBridgeProtocol.CurrentVersion;
    public string RequestId { get; init; } = "";
    public bool Success { get; init; }
    public string? ErrorCode { get; init; }
    public string? ErrorMessage { get; init; }
    /// <summary>後続して名前付きパイプで転送する画像データ本体（DIB情報ブロック＋画素データ）の合計バイト数。</summary>
    public long PayloadLength { get; init; }
    public int? PictureInfoBlockLength { get; init; }
    public int? PictureBitsLength { get; init; }
    public string? PluginApiType { get; init; }
    public string? PluginName { get; init; }
    public string? DefaultExtension { get; init; }
    public string? PluginFormatName { get; init; }
    /// <summary>IsSupportedの判定結果。falseは正常な「非対応」を表す。</summary>
    public bool? FileSupported { get; init; }
    public int? PictureLeft { get; init; }
    public int? PictureTop { get; init; }
    public int? PictureWidth { get; init; }
    public int? PictureHeight { get; init; }
    public ushort? PictureXDensity { get; init; }
    public ushort? PictureYDensity { get; init; }
    public short? PictureColorDepth { get; init; }
}

/// <summary>
/// 名前付きパイプ等の双方向ストリームで使う、長さ付きJSON制御フレーム。
/// フレーム形式: 4バイトlittle-endian本文長 + UTF-8 JSON本文。
/// </summary>
public static class SusieBridgeProtocol
{
    public const int CurrentVersion = 1;
    public const int MaximumControlMessageBytes = 1024 * 1024;
    public const long MaximumPicturePayloadBytes = 512L * 1024 * 1024;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true
    };

    public static async Task WriteRequestAsync(
        Stream stream, SusieBridgeRequest request, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        ValidateRequest(request);
        await WriteFrameAsync(stream, request, cancellationToken).ConfigureAwait(false);
        if (request.InputIsMemory)
        {
            await stream.WriteAsync(request.InputData!.AsMemory(), cancellationToken).ConfigureAwait(false);
            await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
        }
    }

    public static async Task<SusieBridgeRequest> ReadRequestAsync(
        Stream stream, CancellationToken cancellationToken = default)
    {
        var request = await ReadFrameAsync<SusieBridgeRequest>(stream, cancellationToken).ConfigureAwait(false);
        ValidateRequest(request, requireMemoryData: false);
        if (request.InputIsMemory)
        {
            int length = checked((int)request.InputLength!.Value);
            byte[] inputData = new byte[length];
            try
            {
                await stream.ReadExactlyAsync(inputData.AsMemory(), cancellationToken).ConfigureAwait(false);
            }
            catch (EndOfStreamException ex)
            {
                throw new InvalidDataException("Susieメモリ入力データが途中で終了しました。", ex);
            }
            request.InputData = inputData;
        }
        ValidateRequest(request);
        return request;
    }

    public static async Task WriteResponseAsync(
        Stream stream, SusieBridgeResponse response, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(response);
        ValidateResponse(response);
        await WriteFrameAsync(stream, response, cancellationToken).ConfigureAwait(false);
    }

    public static async Task<SusieBridgeResponse> ReadResponseAsync(
        Stream stream, CancellationToken cancellationToken = default)
    {
        var response = await ReadFrameAsync<SusieBridgeResponse>(stream, cancellationToken).ConfigureAwait(false);
        ValidateResponse(response);
        return response;
    }

    public static async Task WritePicturePayloadAsync(
        Stream stream, SusiePicturePayload payload, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(payload);
        long total = (long)payload.InfoBlock.Length + payload.Bits.Length;
        if (payload.InfoBlock.Length <= 0 || payload.Bits.Length <= 0 || total > MaximumPicturePayloadBytes)
            throw new InvalidDataException("画像ペイロードのサイズが不正です。");
        await stream.WriteAsync(payload.InfoBlock.AsMemory(), cancellationToken).ConfigureAwait(false);
        await stream.WriteAsync(payload.Bits.AsMemory(), cancellationToken).ConfigureAwait(false);
        await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
    }

    public static async Task<SusiePicturePayload> ReadPicturePayloadAsync(
        Stream stream, SusieBridgeResponse response, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(response);
        ValidateResponse(response);
        int infoLength = response.PictureInfoBlockLength
            ?? throw new InvalidDataException("画像情報ブロック長がありません。");
        int bitsLength = response.PictureBitsLength
            ?? throw new InvalidDataException("画像ビットデータ長がありません。");
        if (!response.Success || infoLength <= 0 || bitsLength <= 0 ||
            (long)infoLength + bitsLength != response.PayloadLength ||
            response.PayloadLength > MaximumPicturePayloadBytes)
            throw new InvalidDataException("画像ペイロード長が不正です。");

        byte[] info = new byte[infoLength];
        byte[] bits = new byte[bitsLength];
        try
        {
            await stream.ReadExactlyAsync(info.AsMemory(), cancellationToken).ConfigureAwait(false);
            await stream.ReadExactlyAsync(bits.AsMemory(), cancellationToken).ConfigureAwait(false);
        }
        catch (EndOfStreamException ex)
        {
            throw new InvalidDataException("画像ペイロードが途中で終了しました。", ex);
        }
        return new SusiePicturePayload(info, bits);
    }

    private static async Task WriteFrameAsync<T>(
        Stream stream, T value, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(stream);
        if (!stream.CanWrite)
            throw new ArgumentException("書き込み可能なストリームが必要です。", nameof(stream));

        byte[] payload = JsonSerializer.SerializeToUtf8Bytes(value, JsonOptions);
        if (payload.Length == 0 || payload.Length > MaximumControlMessageBytes)
            throw new InvalidDataException("制御メッセージのサイズが上限を超えています。");

        byte[] header = new byte[sizeof(int)];
        System.Buffers.Binary.BinaryPrimitives.WriteInt32LittleEndian(header, payload.Length);
        await stream.WriteAsync(header.AsMemory(), cancellationToken).ConfigureAwait(false);
        await stream.WriteAsync(payload.AsMemory(), cancellationToken).ConfigureAwait(false);
        await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
    }

    private static async Task<T> ReadFrameAsync<T>(
        Stream stream, CancellationToken cancellationToken) where T : class
    {
        ArgumentNullException.ThrowIfNull(stream);
        if (!stream.CanRead)
            throw new ArgumentException("読み込み可能なストリームが必要です。", nameof(stream));

        byte[] header = new byte[sizeof(int)];
        try
        {
            await stream.ReadExactlyAsync(header.AsMemory(), cancellationToken).ConfigureAwait(false);
        }
        catch (EndOfStreamException ex)
        {
            throw new InvalidDataException("制御フレームのヘッダーが途中で終了しました。", ex);
        }

        int length = System.Buffers.Binary.BinaryPrimitives.ReadInt32LittleEndian(header);
        if (length <= 0 || length > MaximumControlMessageBytes)
            throw new InvalidDataException($"制御フレーム長が不正です: {length}");

        byte[] payload = new byte[length];
        try
        {
            await stream.ReadExactlyAsync(payload.AsMemory(), cancellationToken).ConfigureAwait(false);
        }
        catch (EndOfStreamException ex)
        {
            throw new InvalidDataException("制御フレームの本文が途中で終了しました。", ex);
        }

        try
        {
            return JsonSerializer.Deserialize<T>(payload, JsonOptions)
                ?? throw new InvalidDataException("制御メッセージが空です。");
        }
        catch (JsonException ex)
        {
            throw new InvalidDataException("制御メッセージのJSON形式が不正です。", ex);
        }
    }

    internal static void ValidateRequest(SusieBridgeRequest request) =>
        ValidateRequest(request, requireMemoryData: true);

    private static void ValidateRequest(SusieBridgeRequest request, bool requireMemoryData)
    {
        if (request.ProtocolVersion != CurrentVersion)
            throw new InvalidDataException($"未対応のプロトコルバージョンです: {request.ProtocolVersion}");
        if (string.IsNullOrWhiteSpace(request.RequestId) || request.RequestId.Length > 128)
            throw new InvalidDataException("要求IDが不正です。");
        if (request.Operation is not (
            SusieBridgeOperations.Ping or
            SusieBridgeOperations.GetPluginInfo or
            SusieBridgeOperations.IsSupported or
            SusieBridgeOperations.GetPictureInfo or
            SusieBridgeOperations.GetPicture or
            SusieBridgeOperations.GetArchiveInfo or
            SusieBridgeOperations.GetFileInfo or
            SusieBridgeOperations.GetFile))
            throw new InvalidDataException($"未対応の操作です: {request.Operation}");
        if (request.Operation != SusieBridgeOperations.Ping &&
            string.IsNullOrWhiteSpace(request.PluginPath))
            throw new InvalidDataException("プラグインパスが指定されていません。");
        if ((request.PluginPath?.Length ?? 0) > 32768 || (request.FilePath?.Length ?? 0) > 32768)
            throw new InvalidDataException("パスが長すぎます。");
        if (request.Operation == SusieBridgeOperations.IsSupported &&
            string.IsNullOrWhiteSpace(request.FilePath))
            throw new InvalidDataException("IsSupportedには判定対象ファイルのパスが必要です。");
        bool pictureOperation = request.Operation is
            SusieBridgeOperations.GetPictureInfo or SusieBridgeOperations.GetPicture;
        if (pictureOperation && !request.InputIsMemory &&
            string.IsNullOrWhiteSpace(request.FilePath))
            throw new InvalidDataException("ディスク入力の画像情報取得・画像展開には対象ファイルのパスが必要です。");
        if (request.InputIsMemory)
        {
            if (!pictureOperation)
                throw new InvalidDataException("メモリ入力はGetPictureInfo/GetPictureだけで利用できます。");
            if (!string.IsNullOrWhiteSpace(request.FilePath))
                throw new InvalidDataException("メモリ入力ではファイルパスを指定できません。");
            if (request.InputOffset is > 0)
                throw new InvalidDataException("メモリ入力では入力オフセットを指定できません。");
            if (!request.InputLength.HasValue || request.InputLength.Value <= 0 ||
                request.InputLength.Value > MaximumPicturePayloadBytes)
                throw new InvalidDataException("メモリ入力サイズが許容範囲外です。");
            if (requireMemoryData &&
                (request.InputData is null || request.InputData.LongLength != request.InputLength.Value))
                throw new InvalidDataException("メモリ入力データの長さがInputLengthと一致しません。");
            if (!requireMemoryData && request.InputData is not null)
                throw new InvalidDataException("受信前のメモリ入力データは指定できません。");
        }
        else if (request.InputData is not null)
        {
            throw new InvalidDataException("ディスク入力要求にメモリデータは指定できません。");
        }
        if (request.InputOffset < 0 || request.InputLength < 0)
            throw new InvalidDataException("入力オフセットまたはサイズが負数です。");
    }

    private static void ValidateResponse(SusieBridgeResponse response)
    {
        if (response.ProtocolVersion != CurrentVersion)
            throw new InvalidDataException($"未対応のプロトコルバージョンです: {response.ProtocolVersion}");
        if (string.IsNullOrWhiteSpace(response.RequestId) || response.RequestId.Length > 128)
            throw new InvalidDataException("応答IDが不正です。");
        if (response.PayloadLength < 0 || response.PayloadLength > MaximumPicturePayloadBytes)
            throw new InvalidDataException("応答データ長が許容範囲外です。");
        bool hasPictureLengths = response.PictureInfoBlockLength.HasValue || response.PictureBitsLength.HasValue;
        if (hasPictureLengths && (!response.PictureInfoBlockLength.HasValue ||
            !response.PictureBitsLength.HasValue || response.PictureInfoBlockLength.Value <= 0 ||
            response.PictureBitsLength.Value <= 0 ||
            (long)response.PictureInfoBlockLength.Value + response.PictureBitsLength.Value != response.PayloadLength))
            throw new InvalidDataException("画像ペイロードの各ブロック長が一致しません。");
        if (!hasPictureLengths && response.PayloadLength != 0)
            throw new InvalidDataException("画像ブロック長のない応答にペイロード長が指定されています。");
        if (!response.Success && string.IsNullOrWhiteSpace(response.ErrorCode))
            throw new InvalidDataException("失敗応答にはエラーコードが必要です。");
        if ((response.ErrorCode?.Length ?? 0) > 128 || (response.ErrorMessage?.Length ?? 0) > 4096)
            throw new InvalidDataException("エラー情報が長すぎます。");
        if ((response.PluginApiType?.Length ?? 0) > 16 ||
            (response.PluginName?.Length ?? 0) > 1024 ||
            (response.DefaultExtension?.Length ?? 0) > 256 ||
            (response.PluginFormatName?.Length ?? 0) > 4096)
            throw new InvalidDataException("プラグイン情報が長すぎます。");
        if (response.FileSupported.HasValue && response.Success == false)
            throw new InvalidDataException("失敗応答にIsSupportedの判定結果は設定できません。");
        bool hasInfo = response.PictureLeft.HasValue || response.PictureTop.HasValue ||
            response.PictureWidth.HasValue || response.PictureHeight.HasValue ||
            response.PictureXDensity.HasValue || response.PictureYDensity.HasValue ||
            response.PictureColorDepth.HasValue;
        if (hasInfo && !response.Success)
            throw new InvalidDataException("失敗応答にGetPictureInfoの結果は設定できません。");
        if (response.PictureWidth.HasValue != response.PictureHeight.HasValue ||
            response.PictureWidth.HasValue != response.PictureColorDepth.HasValue)
            throw new InvalidDataException("GetPictureInfoの必須結果項目が揃っていません。");
    }
}


/// <summary>Susie GetPictureが返すBITMAPINFOブロックと画素データ。どちらもBridge側でコピー済み。</summary>
public sealed record SusiePicturePayload(byte[] InfoBlock, byte[] Bits);

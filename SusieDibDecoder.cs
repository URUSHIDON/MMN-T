using System.Buffers.Binary;
using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext;

/// <summary>
/// Susie GetPictureが返すBITMAPINFOとDIB画素データを、スレッドセーフなWPF BitmapSourceへ変換する。
/// 未対応の圧縮形式・不正なヘッダーは推測で解釈せず拒否する。
/// </summary>
public static class SusieDibDecoder
{
    private const uint BiRgb = 0;
    private const uint BiBitfields = 3;
    private const uint BiAlphaBitfields = 6;
    private const long MaximumDecodedPixels = 100_000_000;
    private const long MaximumDecodedBytes = SusieBridgeProtocol.MaximumPicturePayloadBytes;

    public static BitmapSource Decode(SusiePicturePayload payload)
    {
        ArgumentNullException.ThrowIfNull(payload);
        return Decode(payload.InfoBlock, payload.Bits);
    }

    public static BitmapSource Decode(byte[] infoBlock, byte[] bits)
    {
        ArgumentNullException.ThrowIfNull(infoBlock);
        ArgumentNullException.ThrowIfNull(bits);
        if (infoBlock.Length < 40)
            throw new InvalidDataException("BITMAPINFOHEADERが不足しています。");

        int headerSize = ReadInt32(infoBlock, 0);
        if (headerSize < 40 || headerSize > 124 || headerSize > infoBlock.Length)
            throw new InvalidDataException("未対応または不正なDIBヘッダーサイズです。");

        int width = ReadInt32(infoBlock, 4);
        int signedHeight = ReadInt32(infoBlock, 8);
        ushort planes = ReadUInt16(infoBlock, 12);
        ushort bitCount = ReadUInt16(infoBlock, 14);
        uint compression = ReadUInt32(infoBlock, 16);
        uint imageSize = ReadUInt32(infoBlock, 20);
        uint colorsUsed = ReadUInt32(infoBlock, 32);

        if (width <= 0 || signedHeight == 0 || signedHeight == int.MinValue)
            throw new InvalidDataException("DIBの幅または高さが不正です。");
        if (planes != 1)
            throw new InvalidDataException("DIBのplanesは1である必要があります。");

        int height = Math.Abs(signedHeight);
        long pixels = checked((long)width * height);
        if (pixels > MaximumDecodedPixels)
            throw new InvalidDataException("DIBの画素数が上限を超えています。");

        bool bitfields = compression == BiBitfields || compression == BiAlphaBitfields;
        if (compression != BiRgb && compression != BiBitfields && compression != BiAlphaBitfields)
            throw new NotSupportedException($"DIB圧縮方式には対応していません: {compression}");
        if (bitCount is not (1 or 4 or 8 or 16 or 24 or 32))
            throw new NotSupportedException($"DIBの色深度には対応していません: {bitCount}bit");
        if (bitfields && bitCount is not (16 or 32))
            throw new InvalidDataException("BITFIELDSは16bitまたは32bit DIBでのみ使用できます。");
        if (compression == BiAlphaBitfields)
            throw new NotSupportedException("BI_ALPHABITFIELDSには対応していません。");

        int sourceStride = checked((int)((((long)width * bitCount + 31) / 32) * 4));
        long requiredBytes = checked((long)sourceStride * height);
        if (requiredBytes <= 0 || requiredBytes > MaximumDecodedBytes || bits.LongLength < requiredBytes)
            throw new InvalidDataException("DIB画素データが不足しているか、サイズ上限を超えています。");
        if (imageSize != 0 && imageSize < requiredBytes)
            throw new InvalidDataException("biSizeImageが必要な画素データ長より小さくなっています。");

        int paletteOffset = headerSize;
        uint redMask = 0, greenMask = 0, blueMask = 0, alphaMask = 0;
        if (bitfields)
        {
            int maskOffset;
            if (headerSize >= 52)
            {
                maskOffset = 40;
            }
            else
            {
                maskOffset = headerSize;
                paletteOffset = checked(headerSize + 12);
            }
            if (infoBlock.Length < maskOffset + 12)
                throw new InvalidDataException("DIBのカラーマスクが不足しています。");
            redMask = ReadUInt32(infoBlock, maskOffset);
            greenMask = ReadUInt32(infoBlock, maskOffset + 4);
            blueMask = ReadUInt32(infoBlock, maskOffset + 8);
            if (headerSize >= 56)
                alphaMask = ReadUInt32(infoBlock, 52);
            ValidateMasks(redMask, greenMask, blueMask, alphaMask, bitCount);
        }

        BitmapSource bitmap;
        if (bitfields)
        {
            byte[] bgra = ConvertBitfields(bits, width, height, sourceStride, bitCount,
                signedHeight < 0, redMask, greenMask, blueMask, alphaMask);
            bitmap = BitmapSource.Create(width, height, 96, 96, PixelFormats.Bgra32,
                null, bgra, checked(width * 4));
        }
        else
        {
            PixelFormat format;
            BitmapPalette? palette = null;
            switch (bitCount)
            {
                case 1: format = PixelFormats.Indexed1; break;
                case 4: format = PixelFormats.Indexed4; break;
                case 8: format = PixelFormats.Indexed8; break;
                case 16: format = PixelFormats.Bgr555; break;
                case 24: format = PixelFormats.Bgr24; break;
                default: format = PixelFormats.Bgr32; break;
            }

            if (bitCount <= 8)
                palette = ReadPalette(infoBlock, paletteOffset, colorsUsed, bitCount);

            int outputStride = checked((int)((((long)width * bitCount + 31) / 32) * 4));
            byte[] pixelsBuffer = CopyRows(bits, sourceStride, outputStride, height, signedHeight < 0);
            bitmap = BitmapSource.Create(width, height, 96, 96, format,
                palette, pixelsBuffer, outputStride);
        }

        if (bitmap.CanFreeze) bitmap.Freeze();
        if (!bitmap.IsFrozen)
            throw new InvalidOperationException("DIB画像をフリーズできませんでした。");
        return bitmap;
    }

    private static BitmapPalette ReadPalette(byte[] info, int offset, uint colorsUsed, ushort bitCount)
    {
        uint count = colorsUsed == 0 ? 1u << bitCount : colorsUsed;
        if (count == 0 || count > (1u << bitCount) || count > 256)
            throw new InvalidDataException("DIBのパレット数が不正です。");
        int paletteBytes = checked((int)count * 4);
        if (offset < 0 || info.Length - offset < paletteBytes)
            throw new InvalidDataException("DIBのカラーパレットが不足しています.");

        var colors = new List<Color>((int)count);
        for (int i = 0; i < count; i++)
        {
            int p = offset + i * 4;
            colors.Add(Color.FromRgb(info[p + 2], info[p + 1], info[p]));
        }
        return new BitmapPalette(colors);
    }

    private static byte[] CopyRows(byte[] source, int sourceStride, int destinationStride,
        int height, bool topDown)
    {
        byte[] destination = new byte[checked(destinationStride * height)];
        for (int y = 0; y < height; y++)
        {
            int sourceY = topDown ? y : height - 1 - y;
            Buffer.BlockCopy(source, sourceY * sourceStride,
                destination, y * destinationStride, destinationStride);
        }
        return destination;
    }

    private static byte[] ConvertBitfields(byte[] source, int width, int height, int stride,
        ushort bitCount, bool topDown, uint redMask, uint greenMask, uint blueMask, uint alphaMask)
    {
        byte[] result = new byte[checked(width * height * 4)];
        int bytesPerPixel = bitCount / 8;
        for (int y = 0; y < height; y++)
        {
            int sourceY = topDown ? y : height - 1 - y;
            for (int x = 0; x < width; x++)
            {
                int sourceOffset = checked(sourceY * stride + x * bytesPerPixel);
                uint value = bitCount == 16
                    ? BinaryPrimitives.ReadUInt16LittleEndian(source.AsSpan(sourceOffset, 2))
                    : BinaryPrimitives.ReadUInt32LittleEndian(source.AsSpan(sourceOffset, 4));
                int target = checked((y * width + x) * 4);
                result[target] = ExtractChannel(value, blueMask);
                result[target + 1] = ExtractChannel(value, greenMask);
                result[target + 2] = ExtractChannel(value, redMask);
                result[target + 3] = alphaMask == 0 ? (byte)255 : ExtractChannel(value, alphaMask);
            }
        }
        return result;
    }

    private static byte ExtractChannel(uint value, uint mask)
    {
        if (mask == 0) return 0;
        int shift = System.Numerics.BitOperations.TrailingZeroCount(mask);
        uint maximum = mask >> shift;
        uint channel = (value & mask) >> shift;
        return (byte)((channel * 255UL + maximum / 2UL) / maximum);
    }

    private static void ValidateMasks(uint red, uint green, uint blue, uint alpha, ushort bitCount)
    {
        uint allowed = bitCount == 16 ? 0xFFFFu : uint.MaxValue;
        if (red == 0 || green == 0 || blue == 0 ||
            ((red | green | blue | alpha) & ~allowed) != 0 ||
            (red & green) != 0 || (red & blue) != 0 || (green & blue) != 0 ||
            (alpha & (red | green | blue)) != 0)
            throw new InvalidDataException("DIBのカラーマスクが不正または重複しています。");
        ValidateContiguousMask(red);
        ValidateContiguousMask(green);
        ValidateContiguousMask(blue);
        if (alpha != 0) ValidateContiguousMask(alpha);
    }

    private static void ValidateContiguousMask(uint mask)
    {
        uint shifted = mask >> System.Numerics.BitOperations.TrailingZeroCount(mask);
        if ((shifted & (shifted + 1)) != 0)
            throw new InvalidDataException("DIBのカラーマスクが連続したビットではありません。");
    }

    private static ushort ReadUInt16(byte[] bytes, int offset) =>
        BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(offset, 2));
    private static int ReadInt32(byte[] bytes, int offset) =>
        BinaryPrimitives.ReadInt32LittleEndian(bytes.AsSpan(offset, 4));
    private static uint ReadUInt32(byte[] bytes, int offset) =>
        BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4));
}

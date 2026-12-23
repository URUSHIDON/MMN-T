using System.Buffers.Binary;
using System.IO;

namespace MangaMeeyaNext;

public readonly record struct ImageDimensions(int Width, int Height);

/// <summary>
/// 画像の先頭データだけを読み取り、ピクセル寸法を取得する。
/// シーク不可の書庫ストリームにも対応し、画像全体の展開を避ける。
/// </summary>
public static class ImageHeaderReader
{
    private const int MaximumJpegSegments = 4096;
    private const int MaximumTiffEntries = 4096;
    private const long MaximumHeaderScanBytes = 16L * 1024 * 1024;

    public static ImageDimensions? TryReadDimensions(Stream stream)
    {
        ArgumentNullException.ThrowIfNull(stream);
        if (!stream.CanRead) throw new ArgumentException("読み取り可能なストリームが必要です。", nameof(stream));

        Span<byte> signature = stackalloc byte[2];
        if (!ReadExactly(stream, signature)) return null;

        if (signature[0] == 0xFF && signature[1] == 0xD8)
            return ReadJpegDimensions(stream);

        if (signature[0] == (byte)'B' && signature[1] == (byte)'M')
            return ReadBitmapDimensions(stream);

        if (signature[0] == (byte)'G' && signature[1] == (byte)'I')
            return ReadGifDimensions(stream);

        if (signature[0] == 0x89 && signature[1] == 0x50)
            return ReadPngDimensions(stream);

        if ((signature[0] == (byte)'I' && signature[1] == (byte)'I') ||
            (signature[0] == (byte)'M' && signature[1] == (byte)'M'))
            return ReadTiffDimensions(stream, signature[0] == (byte)'I');

        return null;
    }

    private static ImageDimensions? ReadPngDimensions(Stream stream)
    {
        Span<byte> restOfSignature = stackalloc byte[6];
        Span<byte> chunkHeader = stackalloc byte[8];
        Span<byte> dimensions = stackalloc byte[8];
        if (!ReadExactly(stream, restOfSignature) ||
            !restOfSignature.SequenceEqual(new byte[] { 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A }) ||
            !ReadExactly(stream, chunkHeader))
            return null;

        if (BinaryPrimitives.ReadUInt32BigEndian(chunkHeader[..4]) != 13 ||
            !chunkHeader[4..].SequenceEqual("IHDR"u8) ||
            !ReadExactly(stream, dimensions))
            return null;

        return CreateDimensions(
            BinaryPrimitives.ReadUInt32BigEndian(dimensions[..4]),
            BinaryPrimitives.ReadUInt32BigEndian(dimensions[4..]));
    }

    private static ImageDimensions? ReadGifDimensions(Stream stream)
    {
        Span<byte> header = stackalloc byte[8];
        if (!ReadExactly(stream, header) ||
            !(header[..4].SequenceEqual("F89a"u8) || header[..4].SequenceEqual("F87a"u8)))
            return null;

        return CreateDimensions(
            BinaryPrimitives.ReadUInt16LittleEndian(header[4..6]),
            BinaryPrimitives.ReadUInt16LittleEndian(header[6..8]));
    }

    private static ImageDimensions? ReadBitmapDimensions(Stream stream)
    {
        // BMの後ろにはBITMAPFILEHEADERの残り12バイトが続き、その次がDIBヘッダー。
        // ファイルサイズとDIBヘッダーサイズを混同すると、CORE形式の寸法を誤読する。
        Span<byte> fileHeader = stackalloc byte[12];
        Span<byte> dibSizeBytes = stackalloc byte[4];
        if (!ReadExactly(stream, fileHeader) || !ReadExactly(stream, dibSizeBytes))
            return null;

        uint pixelOffset = BinaryPrimitives.ReadUInt32LittleEndian(fileHeader[8..12]);
        uint dibSize = BinaryPrimitives.ReadUInt32LittleEndian(dibSizeBytes);
        if (dibSize == 12)
        {
            Span<byte> coreHeader = stackalloc byte[8];
            if (!ReadExactly(stream, coreHeader) || pixelOffset < 26)
                return null;

            ushort width = BinaryPrimitives.ReadUInt16LittleEndian(coreHeader[..2]);
            ushort height = BinaryPrimitives.ReadUInt16LittleEndian(coreHeader[2..4]);
            ushort planes = BinaryPrimitives.ReadUInt16LittleEndian(coreHeader[4..6]);
            return planes == 1 ? CreateDimensions(width, height) : null;
        }

        if (dibSize < 40 || (ulong)pixelOffset < 14UL + dibSize)
            return null;

        Span<byte> dimensions = stackalloc byte[8];
        if (!ReadExactly(stream, dimensions))
            return null;

        int widthPixels = BinaryPrimitives.ReadInt32LittleEndian(dimensions[..4]);
        int signedHeight = BinaryPrimitives.ReadInt32LittleEndian(dimensions[4..8]);
        long absoluteHeight = Math.Abs((long)signedHeight);
        return widthPixels > 0 && absoluteHeight > 0 && absoluteHeight <= int.MaxValue
            ? new ImageDimensions(widthPixels, (int)absoluteHeight)
            : null;
    }

    private static ImageDimensions? ReadJpegDimensions(Stream stream)
    {
        long scanned = 2; // SOI
        Span<byte> lengthBytes = stackalloc byte[2];
        Span<byte> frame = stackalloc byte[5];

        for (int segment = 0; segment < MaximumJpegSegments; segment++)
        {
            int prefix;
            do
            {
                prefix = stream.ReadByte();
                if (prefix < 0 || ++scanned > MaximumHeaderScanBytes) return null;
            } while (prefix != 0xFF);

            int marker;
            do
            {
                marker = stream.ReadByte();
                if (marker < 0 || ++scanned > MaximumHeaderScanBytes) return null;
            } while (marker == 0xFF);

            if (marker == 0x00) return null;
            if (marker == 0xD9 || marker == 0xDA) return null;
            if (marker == 0xD8 || marker == 0x01 || marker is >= 0xD0 and <= 0xD7)
                continue;

            if (!ReadExactly(stream, lengthBytes)) return null;
            scanned += 2;
            if (scanned > MaximumHeaderScanBytes) return null;
            int length = BinaryPrimitives.ReadUInt16BigEndian(lengthBytes);
            if (length < 2) return null;

            if (IsStartOfFrame(marker))
            {
                if (length < 8 || !ReadExactly(stream, frame)) return null;
                int height = BinaryPrimitives.ReadUInt16BigEndian(frame[1..3]);
                int width = BinaryPrimitives.ReadUInt16BigEndian(frame[3..5]);
                return width > 0 && height > 0 ? new ImageDimensions(width, height) : null;
            }

            int payloadLength = length - 2;
            if (scanned + payloadLength > MaximumHeaderScanBytes ||
                !SkipExactly(stream, payloadLength))
                return null;
            scanned += payloadLength;
        }

        return null;
    }

    private static bool IsStartOfFrame(int marker) =>
        marker is 0xC0 or 0xC1 or 0xC2 or 0xC3 or
            0xC5 or 0xC6 or 0xC7 or 0xC9 or 0xCA or 0xCB or
            0xCD or 0xCE or 0xCF;

    private static ImageDimensions? ReadTiffDimensions(Stream stream, bool littleEndian)
    {
        Span<byte> header = stackalloc byte[6];
        if (!ReadExactly(stream, header)) return null;

        ushort magic = ReadUInt16(header[..2], littleEndian);
        if (magic != 42) return null; // BigTIFFは別形式として後続対応。

        uint ifdOffset = ReadUInt32(header[2..6], littleEndian);
        if (ifdOffset < 8 || ifdOffset > MaximumHeaderScanBytes ||
            !SkipExactly(stream, (long)ifdOffset - 8))
            return null;

        Span<byte> countBytes = stackalloc byte[2];
        if (!ReadExactly(stream, countBytes)) return null;
        int count = ReadUInt16(countBytes, littleEndian);
        if (count > MaximumTiffEntries) return null;

        uint? width = null;
        uint? height = null;
        Span<byte> entry = stackalloc byte[12];
        for (int i = 0; i < count; i++)
        {
            if (!ReadExactly(stream, entry)) return null;
            ushort tag = ReadUInt16(entry[..2], littleEndian);
            if (tag != 256 && tag != 257) continue;

            ushort type = ReadUInt16(entry[2..4], littleEndian);
            uint valueCount = ReadUInt32(entry[4..8], littleEndian);
            if (valueCount != 1) continue;

            uint value = type switch
            {
                3 => ReadUInt16(entry[8..10], littleEndian),
                4 => ReadUInt32(entry[8..12], littleEndian),
                _ => 0
            };
            if (value == 0) continue;
            if (tag == 256) width = value;
            else height = value;
        }

        return width.HasValue && height.HasValue
            ? CreateDimensions(width.Value, height.Value)
            : null;
    }

    private static ushort ReadUInt16(ReadOnlySpan<byte> value, bool littleEndian) =>
        littleEndian
            ? BinaryPrimitives.ReadUInt16LittleEndian(value)
            : BinaryPrimitives.ReadUInt16BigEndian(value);

    private static uint ReadUInt32(ReadOnlySpan<byte> value, bool littleEndian) =>
        littleEndian
            ? BinaryPrimitives.ReadUInt32LittleEndian(value)
            : BinaryPrimitives.ReadUInt32BigEndian(value);

    private static ImageDimensions? CreateDimensions(uint width, uint height) =>
        width is > 0 and <= int.MaxValue && height is > 0 and <= int.MaxValue
            ? new ImageDimensions((int)width, (int)height)
            : null;

    private static bool ReadExactly(Stream stream, Span<byte> buffer)
    {
        int total = 0;
        while (total < buffer.Length)
        {
            int read = stream.Read(buffer[total..]);
            if (read <= 0) return false;
            total += read;
        }
        return true;
    }

    private static bool SkipExactly(Stream stream, long bytes)
    {
        if (bytes < 0) return false;
        Span<byte> buffer = stackalloc byte[4096];
        while (bytes > 0)
        {
            int requested = (int)Math.Min(buffer.Length, bytes);
            int read = stream.Read(buffer[..requested]);
            if (read <= 0) return false;
            bytes -= read;
        }
        return true;
    }
}

using System.Buffers.Binary;
using System.IO;
using System.Text;

namespace MangaMeeyaNext.Tests;

/// <summary>
/// テスト内で最小のRAR5（非圧縮・単一ボリューム）を生成する。
/// 第三者のアーカイブバイナリをリポジトリへ同梱せず、実際のRAR5パーサーと展開経路を検証する。
/// </summary>
internal static class RarTestArchiveBuilder
{
    private static readonly byte[] Signature =
        { 0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00 };

    public static byte[] Create(params (string EntryPath, byte[] Content)[] entries)
    {
        ArgumentNullException.ThrowIfNull(entries);
        if (entries.Length == 0)
            throw new ArgumentException("少なくとも1つのエントリが必要です。", nameof(entries));

        using var archive = new MemoryStream();
        archive.Write(Signature);

        // Main archive header: type=1, common flags=0, archive flags=0.
        WriteBlock(archive, new byte[] { 0x01, 0x00, 0x00 });

        foreach ((string entryPath, byte[] content) in entries)
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(entryPath);
            ArgumentNullException.ThrowIfNull(content);

            byte[] name = Encoding.UTF8.GetBytes(entryPath);
            using var header = new MemoryStream();

            // File header: type=2, HAS_DATA, packed size.
            WriteVInt(header, 2);
            WriteVInt(header, 2);
            WriteVInt(header, (ulong)content.Length);

            // File flags=HAS_CRC32, unpacked size, attributes, data CRC32,
            // compression info=store, host OS=Windows, UTF-8 name.
            WriteVInt(header, 4);
            WriteVInt(header, (ulong)content.Length);
            WriteVInt(header, 0);
            WriteUInt32(header, ComputeCrc32(content));
            WriteVInt(header, 0);
            WriteVInt(header, 0);
            WriteVInt(header, (ulong)name.Length);
            header.Write(name);

            WriteBlock(archive, header.ToArray(), content);
        }

        // End of archive header: type=5, common flags=0, end flags=0.
        WriteBlock(archive, new byte[] { 0x05, 0x00, 0x00 });
        return archive.ToArray();
    }

    private static void WriteBlock(Stream destination, byte[] header, byte[]? data = null)
    {
        byte[] encodedSize = EncodeVInt((ulong)header.Length);
        using var checksumInput = new MemoryStream(encodedSize.Length + header.Length);
        checksumInput.Write(encodedSize);
        checksumInput.Write(header);

        WriteUInt32(destination, ComputeCrc32(checksumInput.ToArray()));
        destination.Write(encodedSize);
        destination.Write(header);
        if (data is not null)
            destination.Write(data);
    }

    private static byte[] EncodeVInt(ulong value)
    {
        using var stream = new MemoryStream();
        WriteVInt(stream, value);
        return stream.ToArray();
    }

    private static void WriteVInt(Stream stream, ulong value)
    {
        while (value >= 0x80)
        {
            stream.WriteByte((byte)((value & 0x7F) | 0x80));
            value >>= 7;
        }
        stream.WriteByte((byte)value);
    }

    private static void WriteUInt32(Stream stream, uint value)
    {
        Span<byte> bytes = stackalloc byte[sizeof(uint)];
        BinaryPrimitives.WriteUInt32LittleEndian(bytes, value);
        stream.Write(bytes);
    }

    private static uint ComputeCrc32(ReadOnlySpan<byte> bytes)
    {
        uint crc = 0xFFFFFFFF;
        foreach (byte value in bytes)
        {
            crc ^= value;
            for (int bit = 0; bit < 8; bit++)
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
        }
        return ~crc;
    }
}

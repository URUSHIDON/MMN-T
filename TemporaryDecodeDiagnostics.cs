using System;
using System.Globalization;
using System.IO;
using System.Text;

namespace MangaMeeyaNext;

/// <summary>
/// 非Seek書庫画像の一時ファイル退避量を、明示的に有効化された場合だけ記録する。
/// 元画像・書庫・エントリ名や保存先パスは記録しない。
/// </summary>
internal static class TemporaryDecodeDiagnostics
{
    private static readonly bool Enabled = string.Equals(
        Environment.GetEnvironmentVariable("MMN_DECODE_TEMP_TRACE"), "1", StringComparison.Ordinal);
    private static readonly string LogPath = Path.Combine(
        Path.GetTempPath(), $"MangaMeeyaNext-decode-temp-{Environment.ProcessId}.tsv");
    private static readonly object Sync = new();

    public static bool IsEnabled => Enabled;
    private static long _totalCopiedBytes;
    private static long _attemptCount;
    private static long _successCount;
    private static long _cancelledCount;
    private static long _failureCount;

    public static void Record(string outcome, long attemptBytes, double elapsedMilliseconds)
    {
        if (!Enabled) return;

        try
        {
            lock (Sync)
            {
                _attemptCount++;
                _totalCopiedBytes += attemptBytes;
                switch (outcome)
                {
                    case "success": _successCount++; break;
                    case "cancelled": _cancelledCount++; break;
                    default: _failureCount++; break;
                }

                bool exists = File.Exists(LogPath);
                using var writer = new StreamWriter(
                    LogPath, append: exists,
                    new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
                if (!exists)
                    writer.WriteLine("utc\toutcome\tattempt_bytes\ttotal_copied_bytes\tattempts\tsuccesses\tcancellations\tfailures\telapsed_ms");
                writer.WriteLine(string.Join('\t', new[]
                {
                    DateTimeOffset.UtcNow.ToString("O", CultureInfo.InvariantCulture),
                    outcome,
                    attemptBytes.ToString(CultureInfo.InvariantCulture),
                    _totalCopiedBytes.ToString(CultureInfo.InvariantCulture),
                    _attemptCount.ToString(CultureInfo.InvariantCulture),
                    _successCount.ToString(CultureInfo.InvariantCulture),
                    _cancelledCount.ToString(CultureInfo.InvariantCulture),
                    _failureCount.ToString(CultureInfo.InvariantCulture),
                    elapsedMilliseconds.ToString("F3", CultureInfo.InvariantCulture)
                }));
                writer.Flush();
            }
        }
        catch
        {
            // 診断出力の失敗で画像デコード・ページ送りへ影響させない。
        }
    }
}

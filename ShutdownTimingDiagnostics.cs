using System;
using System.Diagnostics;
using System.IO;

namespace MangaMeeyaNext;

/// <summary>
/// 環境変数で明示的に有効化された場合だけ、終了処理の計測結果を一時ログへ記録する。
/// </summary>
internal static class ShutdownTimingDiagnostics
{
    private static readonly bool Enabled =
        string.Equals(Environment.GetEnvironmentVariable("MMN_SHUTDOWN_TRACE"), "1", StringComparison.Ordinal);

    private static readonly string LogPath = Path.Combine(
        Path.GetTempPath(), $"MangaMeeyaNext-shutdown-{Environment.ProcessId}.log");

    public static void Record(string stage)
    {
        if (!Enabled) return;
        try
        {
            File.AppendAllText(LogPath,
                $"{DateTimeOffset.Now:O}\t{stage}\t開始{Environment.NewLine}");
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public static void RecordElapsed(string stage, Stopwatch stopwatch)
    {
        if (!Enabled) return;
        try
        {
            File.AppendAllText(LogPath,
                $"{DateTimeOffset.Now:O}\t{stage}\t{stopwatch.Elapsed.TotalMilliseconds:F1} ms{Environment.NewLine}");
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}

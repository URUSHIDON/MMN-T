using System;
using System.Diagnostics;
using System.IO;
using System.Globalization;
using System.Text;

namespace MangaMeeyaNext;

/// <summary>
/// 書庫切替時のメモリ推移を、明示的に有効化された場合だけ一時TSVへ記録する。
/// ファイル名や書庫パスなど、利用者のコンテンツ情報は記録しない。
/// </summary>
internal static class MemoryLifecycleDiagnostics
{
    private static readonly bool Enabled = string.Equals(
        Environment.GetEnvironmentVariable("MMN_MEMORY_TRACE"), "1", StringComparison.Ordinal);
    private static readonly string LogPath = Path.Combine(
        Path.GetTempPath(), $"MangaMeeyaNext-memory-{Environment.ProcessId}.tsv");
    private static readonly object Sync = new();
    private static bool _initialized;

    public static void Record(
        string stage,
        ImageCacheService cache,
        int archiveEntryCount,
        int pendingRetirementCount,
        int pendingLandscapeReadCount)
    {
        if (!Enabled) return;

        try
        {
            using Process process = Process.GetCurrentProcess();
            process.Refresh();
            GCMemoryInfo gc = GC.GetGCMemoryInfo();
            long lohBytes = gc.GenerationInfo.Length > 3
                ? gc.GenerationInfo[3].SizeAfterBytes
                : -1;

            string[] values =
            {
                DateTimeOffset.UtcNow.ToString("O", CultureInfo.InvariantCulture),
                stage.Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' '),
                GC.GetTotalMemory(forceFullCollection: false).ToString(CultureInfo.InvariantCulture),
                gc.HeapSizeBytes.ToString(CultureInfo.InvariantCulture),
                lohBytes.ToString(CultureInfo.InvariantCulture),
                process.PrivateMemorySize64.ToString(CultureInfo.InvariantCulture),
                process.WorkingSet64.ToString(CultureInfo.InvariantCulture),
                cache.CurrentBytes.ToString(CultureInfo.InvariantCulture),
                cache.BudgetBytes.ToString(CultureInfo.InvariantCulture),
                cache.CachedCount.ToString(CultureInfo.InvariantCulture),
                cache.PinnedKeyCount.ToString(CultureInfo.InvariantCulture),
                cache.PinnedImageCount.ToString(CultureInfo.InvariantCulture),
                cache.PinnedBytes.ToString(CultureInfo.InvariantCulture),
                cache.InflightCount.ToString(CultureInfo.InvariantCulture),
                archiveEntryCount.ToString(CultureInfo.InvariantCulture),
                pendingRetirementCount.ToString(CultureInfo.InvariantCulture),
                pendingLandscapeReadCount.ToString(CultureInfo.InvariantCulture)
            };

            lock (Sync)
            {
                using var writer = new StreamWriter(
                    LogPath,
                    append: _initialized,
                    new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
                if (!_initialized)
                    writer.WriteLine("utc\tstage\tmanaged_bytes\theap_after_gc_bytes\tloh_after_gc_bytes\tprivate_bytes\tworking_set_bytes\tcache_bytes\tcache_budget_bytes\tcached_images\tpinned_keys\tpinned_images\tpinned_bytes\tinflight_loads\tarchive_entries\tpending_retirements\tpending_landscape_reads");
                writer.WriteLine(string.Join('\t', values));
                writer.Flush();
                _initialized = true;
            }
        }
        catch
        {
            // 診断ログの失敗で閲覧・書庫解放処理へ影響を与えない。
        }
    }
}

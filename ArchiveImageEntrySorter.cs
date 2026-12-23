using System;
using System.Collections.Generic;
using System.Threading;

namespace MangaMeeyaNext;

/// <summary>
/// 書庫内画像エントリを自然順で安定ソートする。大量エントリの比較中もキャンセル可能。
/// </summary>
internal static class ArchiveImageEntrySorter
{
    public static ArchiveImageEntry[] Sort(
        IReadOnlyList<ArchiveImageEntry> entries,
        IComparer<string> comparer,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(entries);
        ArgumentNullException.ThrowIfNull(comparer);
        cancellationToken.ThrowIfCancellationRequested();

        var indexed = new (ArchiveImageEntry Entry, int OriginalIndex)[entries.Count];
        for (int i = 0; i < entries.Count; i++)
        {
            if ((i & 0xFF) == 0)
                cancellationToken.ThrowIfCancellationRequested();
            indexed[i] = (entries[i], i);
        }

        int comparisons = 0;
        try
        {
            Array.Sort(indexed, (left, right) =>
            {
                if ((++comparisons & 0xFF) == 0)
                    cancellationToken.ThrowIfCancellationRequested();

                int result = comparer.Compare(left.Entry.EntryPath, right.Entry.EntryPath);
                return result != 0 ? result : left.OriginalIndex.CompareTo(right.OriginalIndex);
            });
        }
        catch (InvalidOperationException ex) when (ex.InnerException is OperationCanceledException cancelled)
        {
            // Array.Sortは比較中の例外をInvalidOperationExceptionで包むため、
            // 呼び出し元が通常のキャンセルとして扱えるよう元の例外を返す。
            throw new OperationCanceledException(
                "書庫画像一覧の自然順ソートがキャンセルされました。",
                cancelled,
                cancellationToken);
        }

        cancellationToken.ThrowIfCancellationRequested();
        var sorted = new ArchiveImageEntry[indexed.Length];
        for (int i = 0; i < indexed.Length; i++)
        {
            if ((i & 0xFF) == 0)
                cancellationToken.ThrowIfCancellationRequested();
            sorted[i] = indexed[i].Entry;
        }
        return sorted;
    }
}

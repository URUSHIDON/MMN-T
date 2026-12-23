using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace MangaMeeyaNext;

/// <summary>
/// フォルダー内の画像候補列挙と自然順ソートをUIスレッド外で実行する。
/// </summary>
internal static class FolderImageEnumerator
{
    public static Task<List<string>> EnumerateAsync(
        string folderPath,
        Func<string, bool> isSupportedImage,
        IComparer<string> fileNameComparer,
        CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(folderPath);
        ArgumentNullException.ThrowIfNull(isSupportedImage);
        ArgumentNullException.ThrowIfNull(fileNameComparer);

        return Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            var files = new List<string>();

            foreach (string path in Directory.EnumerateFiles(
                folderPath, "*", SearchOption.TopDirectoryOnly))
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (isSupportedImage(path))
                    files.Add(path);
                cancellationToken.ThrowIfCancellationRequested();
            }

            cancellationToken.ThrowIfCancellationRequested();
            // OrderByは安定ソート。比較処理中も定期的にキャンセルを確認し、
            // 大量ファイルのソート中に古いフォルダー要求がCPUを占有し続けないようにする。
            try
            {
                files = files
                    .OrderBy(
                        path => Path.GetFileName(path),
                        new CancellationAwareComparer(fileNameComparer, cancellationToken))
                    .ToList();
            }
            catch (InvalidOperationException ex) when (ex.InnerException is OperationCanceledException cancelled)
            {
                // LINQ内部のArray.Sortは比較例外をInvalidOperationExceptionで包むため、
                // 呼び出し元が通常のキャンセルとして扱えるよう元の例外を返す。
                throw new OperationCanceledException(
                    "フォルダー画像の自然順ソートがキャンセルされました。",
                    cancelled,
                    cancellationToken);
            }
            cancellationToken.ThrowIfCancellationRequested();
            return files;
        }, cancellationToken);
    }

    private sealed class CancellationAwareComparer : IComparer<string>
    {
        private readonly IComparer<string> _inner;
        private readonly CancellationToken _cancellationToken;
        private int _comparisonCount;

        public CancellationAwareComparer(
            IComparer<string> inner,
            CancellationToken cancellationToken)
        {
            _inner = inner;
            _cancellationToken = cancellationToken;
        }

        public int Compare(string? x, string? y)
        {
            // ソート比較256回ごとに確認し、比較自体のコストをほぼ増やさず中断可能にする。
            if ((++_comparisonCount & 0xFF) == 0)
                _cancellationToken.ThrowIfCancellationRequested();

            return _inner.Compare(x!, y!);
        }
    }
}

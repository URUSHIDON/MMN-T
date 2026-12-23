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
            files = files
                .OrderBy(
                    path => Path.GetFileName(path),
                    new CancellationAwareComparer(fileNameComparer, cancellationToken))
                .ToList();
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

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
            // OrderByは安定ソート。比較結果が同じファイルの元の列挙順を維持する。
            files = files
                .OrderBy(path => Path.GetFileName(path), fileNameComparer)
                .ToList();
            cancellationToken.ThrowIfCancellationRequested();
            return files;
        }, cancellationToken);
    }
}

using System;
using System.IO;

namespace MangaMeeyaNext;

/// <summary>
/// 設定画面で指定された書庫デコード一時フォルダーを正規化し、実際に書き込めることを確認する。
/// </summary>
internal static class DecodeTemporaryDirectoryValidator
{
    public static string NormalizeAndValidate(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
            return string.Empty;

        string directory = Path.GetFullPath(
            Environment.ExpandEnvironmentVariables(value.Trim()));
        Directory.CreateDirectory(directory);

        string probePath = Path.Combine(
            directory, $".mangameeya-next-write-test-{Guid.NewGuid():N}.tmp");
        try
        {
            using (var probe = new FileStream(
                probePath, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None,
                bufferSize: 1, options: FileOptions.DeleteOnClose))
            {
                probe.WriteByte(0);
            }
        }
        finally
        {
            if (File.Exists(probePath))
                File.Delete(probePath);
        }

        return directory;
    }
}

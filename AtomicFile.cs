using System;
using System.IO;
using System.Text;

namespace MangaMeeyaNext;

/// <summary>
/// 設定ファイルを同じディレクトリ内の一時ファイルへ書き込み、完了後に置き換える。
/// 書き込み途中の例外やプロセス終了で既存ファイルが途中まで切り詰められることを防ぐ。
/// </summary>
internal static class AtomicFile
{
    public static void WriteAllText(string path, string contents) =>
        WriteAllText(path, writer => writer.Write(contents));

    internal static void WriteAllText(string path, Action<StreamWriter> writeContent)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        ArgumentNullException.ThrowIfNull(writeContent);

        string fullPath = Path.GetFullPath(path);
        string directory = Path.GetDirectoryName(fullPath)
            ?? throw new ArgumentException("保存先ディレクトリを取得できません。", nameof(path));
        Directory.CreateDirectory(directory);

        string temporaryPath = Path.Combine(
            directory,
            $".{Path.GetFileName(fullPath)}.{Guid.NewGuid():N}.tmp");

        try
        {
            using (var stream = new FileStream(
                temporaryPath, FileMode.CreateNew, FileAccess.Write, FileShare.None,
                bufferSize: 4096, options: FileOptions.WriteThrough))
            using (var writer = new StreamWriter(
                stream, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false)))
            {
                writeContent(writer);
                writer.Flush();
                stream.Flush(flushToDisk: true);
            }

            // 一時ファイルは保存先と同じディレクトリに作成し、同一ボリューム内で置換する。
            File.Move(temporaryPath, fullPath, overwrite: true);
        }
        finally
        {
            try
            {
                if (File.Exists(temporaryPath))
                    File.Delete(temporaryPath);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }
}

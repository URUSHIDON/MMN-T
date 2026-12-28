using System;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

namespace MangaMeeyaNext;

/// <summary>
/// 例外の内部情報を不用意に露出させず、利用者が次に確認すべき内容を示す概要を作る。
/// 詳細表示・コピーでは元の例外情報を保持する。
/// </summary>
public static class UserFacingErrorMessage
{
    public static string GetSummary(Exception exception, string operation)
    {
        ArgumentNullException.ThrowIfNull(exception);
        ArgumentException.ThrowIfNullOrWhiteSpace(operation);

        if (ContainsTemporaryStorageFailure(exception))
        {
            return "画像の一時保存先フォルダーを利用できません。画像読み込み設定で保存先フォルダーと書き込み権限、ドライブの状態を確認してください。";
        }

        if (ContainsAggregateException(exception))
        {
            return $"{operation}で複数の処理が失敗しました。詳しい原因は「詳細を表示」で確認してください。";
        }

        return exception switch
        {
            UnauthorizedAccessException or System.Security.SecurityException =>
                $"{operation}に必要なアクセス権限がありません。対象のファイルやフォルダーのアクセス権限を確認してください。",
            FileNotFoundException =>
                $"{operation}対象のファイルが見つかりません。ファイルが移動・削除されていないか確認してください。",
            DirectoryNotFoundException =>
                $"{operation}対象のフォルダーが見つかりません。フォルダーの場所とドライブの接続状態を確認してください。",
            OutOfMemoryException =>
                $"{operation}に必要なメモリが不足しています。画像サイズや他のアプリのメモリ使用状況を確認してください。",
            ArgumentException =>
                $"{operation}に指定したパスや値を確認してください。入力内容に誤りがないか確認してください。",
            InvalidDataException =>
                GetSafeDomainMessage(exception.Message, $"{operation}対象のデータが破損しているか、形式に対応していません。"),
            NotSupportedException =>
                GetSafeDomainMessage(exception.Message, $"{operation}対象の形式には対応していません。"),
            InvalidOperationException =>
                GetSafeDomainMessage(exception.Message, $"{operation}を実行できませんでした。対象の状態を確認してください。"),
            IOException =>
                $"{operation}中にファイルアクセスで問題が発生しました。他のアプリで使用中でないか、ドライブの空き容量や状態を確認してください。",
            _ =>
                $"{operation}に失敗しました。対象の状態やアクセス権限を確認してください。詳しい原因は「詳細を表示」で確認できます。"
        };
    }

    private static bool ContainsTemporaryStorageFailure(Exception exception)
    {
        if (exception is DecodeTemporaryStorageException)
            return true;
        if (exception is AggregateException aggregate)
            return aggregate.InnerExceptions.Any(ContainsTemporaryStorageFailure);
        return exception.InnerException is not null &&
            ContainsTemporaryStorageFailure(exception.InnerException);
    }

    private static bool ContainsAggregateException(Exception exception)
    {
        if (exception is AggregateException)
            return true;
        return exception.InnerException is not null &&
            ContainsAggregateException(exception.InnerException);
    }

    private static string GetSafeDomainMessage(string message, string fallback)
    {
        if (string.IsNullOrWhiteSpace(message))
            return fallback;

        string safe = Regex.Replace(
            message,
            @"(?i)(['""])(?:[a-z]:\\|\\\\)[^'""]*\1",
            "（パス）");
        safe = Regex.Replace(
            safe,
            @"(?i)(?:[a-z]:\\|\\\\[^\\/\s]+\\)[^\s,;)\]]+",
            "（パス）");
        safe = Regex.Replace(
            safe,
            @"(?<![\w])/(?:Users|home|tmp|var|mnt)/[^\s,;)\]]+",
            "（パス）");
        safe = Regex.Replace(safe, @"[\r\n\t]+", " ").Trim();
        if (safe.Length == 0)
            return fallback;
        return safe.Length <= 240 ? safe : safe[..240] + "…";
    }
}

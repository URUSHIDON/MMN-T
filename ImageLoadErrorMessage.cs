namespace MangaMeeyaNext;

/// <summary>
/// 書庫画像をデコードするための一時保存先へアクセスできなかったことを示す。
/// </summary>
public sealed class DecodeTemporaryStorageException : System.IO.IOException
{
    public DecodeTemporaryStorageException(Exception innerException)
        : base("画像の一時保存先フォルダーを利用できません。", innerException)
    {
    }
}

/// <summary>
/// 画像読み込み例外から、ユーザー向けに優先表示する概要を選ぶ。
/// 詳細情報には元の例外をそのまま保持する。
/// </summary>
public static class ImageLoadErrorMessage
{
    public static string GetSummary(Exception exception)
    {
        ArgumentNullException.ThrowIfNull(exception);

        return ContainsTemporaryStorageFailure(exception)
            ? "画像の一時保存先フォルダーを利用できません。画像読み込み設定で保存先フォルダーと書き込み権限、ドライブの状態を確認してください。"
            : exception.Message;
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
}

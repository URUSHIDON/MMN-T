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
    public static string GetSummary(Exception exception) =>
        UserFacingErrorMessage.GetSummary(exception, "画像の読み込み");
}

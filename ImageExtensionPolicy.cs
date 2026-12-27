using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;

namespace MangaMeeyaNext;

/// <summary>
/// 画像候補の拡張子判定と、画像デコーダーへ渡さない拡張子のポリシーを一元管理する。
/// </summary>
public static class ImageExtensionPolicy
{
    private static readonly HashSet<string> BuiltInImageExtensions =
        new(StringComparer.OrdinalIgnoreCase)
        {
            ".jpg", ".jpeg", ".png", ".bmp", ".gif", ".tif", ".tiff", ".webp"
        };

    private static readonly string[] DefaultSkippedExtensions =
    {
        ".exe", ".com", ".scr", ".msi", ".msp",
        ".bat", ".cmd", ".ps1", ".psm1",
        ".vbs", ".vbe", ".js", ".jse", ".wsf", ".wsh", ".hta",
        ".cpl", ".pif", ".dll", ".sys", ".ocx", ".drv", ".lnk", ".reg"
    };

    private const int MaximumSkippedExtensionCount = 128;
    private const int MaximumExtensionLength = 32;

    public static List<string> CreateDefaultSkippedExtensions() =>
        DefaultSkippedExtensions.ToList();

    public static List<string> NormalizeSkippedExtensions(IEnumerable<string>? extensions)
    {
        IEnumerable<string> source = extensions ?? DefaultSkippedExtensions;
        TryNormalizeSkippedExtensions(source, out List<string> normalized, out _);
        return normalized;
    }

    public static bool TryNormalizeSkippedExtensions(
        IEnumerable<string>? extensions,
        out List<string> normalized,
        out List<string> invalidEntries)
    {
        normalized = new List<string>();
        invalidEntries = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (string? raw in extensions ?? Array.Empty<string>())
        {
            string value = raw?.Trim() ?? "";
            if (value.Length == 0) continue;

            string extension = NormalizeSingleExtension(value);
            if (extension.Length == 0)
            {
                invalidEntries.Add(value);
                continue;
            }

            if (seen.Add(extension))
                normalized.Add(extension);

            if (normalized.Count > MaximumSkippedExtensionCount)
            {
                invalidEntries.Add($"登録上限は{MaximumSkippedExtensionCount}件です");
                normalized.RemoveAt(normalized.Count - 1);
                break;
            }
        }

        return invalidEntries.Count == 0;
    }

    public static bool IsSkipped(string path, IEnumerable<string>? skippedExtensions)
    {
        string extension = NormalizeSingleExtension(Path.GetExtension(path));
        if (extension.Length == 0) return false;

        IEnumerable<string> configured = skippedExtensions ?? DefaultSkippedExtensions;
        return configured.Any(item =>
            string.Equals(NormalizeSingleExtension(item), extension, StringComparison.OrdinalIgnoreCase));
    }

    public static bool IsBuiltInImageExtension(string? extension) =>
        BuiltInImageExtensions.Contains(NormalizeSingleExtension(extension));

    /// <summary>
    /// スキップ判定を最初に行い、対象外拡張子ではSusie対応判定コールバックも呼び出さない。
    /// </summary>
    public static bool IsImageCandidate(
        string path,
        IEnumerable<string>? skippedExtensions,
        Func<string, bool>? susieSupportsExtension)
    {
        if (IsSkipped(path, skippedExtensions))
            return false;

        string extension = NormalizeSingleExtension(Path.GetExtension(path));
        if (extension.Length == 0) return false;

        return BuiltInImageExtensions.Contains(extension) ||
            (susieSupportsExtension?.Invoke(extension) ?? false);
    }

    public static string GetSkippedMessage(string path)
    {
        string extension = Path.GetExtension(path);
        return $"この画像は表示できません。拡張子 {extension} は「読み込みをスキップする拡張子」に設定されています。";
    }

    private static string NormalizeSingleExtension(string? value)
    {
        string text = (value ?? "").Trim().TrimStart('.');
        if (text.Length is 0 or > MaximumExtensionLength)
            return "";

        foreach (char character in text)
        {
            if (!char.IsAsciiLetterOrDigit(character) &&
                character is not '_' and not '-' and not '+')
                return "";
        }

        return "." + text.ToLowerInvariant();
    }
}

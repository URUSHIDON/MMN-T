using System;
using System.IO;
using System.Threading.Tasks;
using System.Windows.Media.Imaging;
using MangaMeeyaNext;

internal static class Program
{
    [STAThread]
    private static async Task<int> Main()
    {
        try
        {
            string fixtureDirectory = RequireEnvironmentPath("MMN_REAL_RAR_FIXTURE_DIR");
            await RunArchitectureAsync(
                SusiePluginArchitecture.X86,
                RequireEnvironmentPath("MMN_SUSIE_BRIDGE_X86"),
                RequireEnvironmentPath("MMN_SUSIE_REAL_IFPNG_X86"),
                fixtureDirectory);
            await RunArchitectureAsync(
                SusiePluginArchitecture.X64,
                RequireEnvironmentPath("MMN_SUSIE_BRIDGE_X64"),
                RequireEnvironmentPath("MMN_SUSIE_REAL_IFPNG_X64"),
                fixtureDirectory);

            Console.WriteLine("実RAR → 実在Susie ifpng → ImageCacheService 統合テスト: 8ケース成功");
            return 0;
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine($"統合テスト失敗: {exception}");
            return 1;
        }
    }

    private static string RequireEnvironmentPath(string name)
    {
        string? value = Environment.GetEnvironmentVariable(name);
        if (string.IsNullOrWhiteSpace(value) || !File.Exists(value) && name != "MMN_REAL_RAR_FIXTURE_DIR")
            throw new InvalidOperationException($"環境変数 {name} に有効なパスが設定されていません。");
        if (name == "MMN_REAL_RAR_FIXTURE_DIR" && !Directory.Exists(value))
            throw new DirectoryNotFoundException("実RARテストデータのディレクトリがありません。");
        return Path.GetFullPath(value);
    }

    private static async Task RunArchitectureAsync(
        SusiePluginArchitecture architecture,
        string bridgePath,
        string pluginPath,
        string fixtureDirectory)
    {
        var plugin = new SusiePluginEntry
        {
            Path = pluginPath,
            Architecture = architecture,
            IsEnabled = true,
            IsPresent = true,
            Priority = 0
        };

        await using var loader = new SusieImageLoaderService(
            requestedArchitecture => requestedArchitecture == architecture
                ? bridgePath
                : throw new NotSupportedException($"未対応のbit数です: {requestedArchitecture}"),
            new[] { plugin },
            startupTimeout: TimeSpan.FromSeconds(15),
            requestTimeout: TimeSpan.FromSeconds(15));

        await loader.InitializeAsync();
        if (!loader.SupportsExtension(".png"))
            throw new InvalidOperationException($"{architecture}: ifpngがPNG拡張子を宣言していません。");

        foreach (string fixtureName in new[]
        {
            "rar3.rar",
            "rar3-solid.rar",
            "rar5.rar",
            "rar5-solid.rar"
        })
        {
            await VerifyArchiveThroughImageCacheAsync(
                loader, architecture, fixtureDirectory, fixtureName);
        }
    }

    private static async Task VerifyArchiveThroughImageCacheAsync(
        SusieImageLoaderService loader,
        SusiePluginArchitecture architecture,
        string fixtureDirectory,
        string fixtureName)
    {
        string archivePath = Path.Combine(fixtureDirectory, fixtureName);
        if (!File.Exists(archivePath))
            throw new FileNotFoundException($"実RARテストデータがありません: {fixtureName}");

        using var archive = ArchiveImageCollection.Open(
            archivePath,
            isSupportedImage: entryPath => Path.GetExtension(entryPath)
                .Equals(".png", StringComparison.OrdinalIgnoreCase));
        if (archive.Images.Count != 1)
            throw new InvalidDataException($"{fixtureName}: PNG画像数が1ではありません（{archive.Images.Count}）。");

        ArchiveImageEntry entry = archive.Images[0];
        using (Stream headerStream = archive.OpenImageStream(entry))
        {
            ImageDimensions? dimensions = ImageHeaderReader.TryReadDimensions(headerStream);
            if (!dimensions.HasValue)
                throw new InvalidDataException($"{fixtureName}: PNGヘッダー寸法を取得できません。");

            using var cache = new ImageCacheService(4 * 1024 * 1024);
            string cacheKey = $"archive://real-rar-susie-cache/{architecture}/{fixtureName}/0";

            BitmapSource bitmap = await cache.GetDecodedAsync(cacheKey, async cancellationToken =>
            {
                using MemoryStream imageStream = await archive.OpenImageAsync(entry, cancellationToken);
                if (!imageStream.TryGetBuffer(out ArraySegment<byte> segment) || segment.Array is null)
                    throw new InvalidDataException("書庫画像データのメモリバッファを取得できません。");

                var imageData = new ReadOnlyMemory<byte>(
                    segment.Array, segment.Offset, checked((int)imageStream.Length));
                return await loader.LoadImageAsync(
                    imageData,
                    Path.GetExtension(entry.EntryPath),
                    _ => throw new InvalidOperationException(
                        "SusieOnlyでは標準デコーダーを呼び出しません。"),
                    SusieLoaderMode.SusieOnly,
                    cancellationToken);
            });

            if (bitmap.PixelWidth != dimensions.Value.Width ||
                bitmap.PixelHeight != dimensions.Value.Height)
                throw new InvalidDataException(
                    $"{fixtureName}/{architecture}: ヘッダー寸法 {dimensions.Value.Width}x{dimensions.Value.Height} と" +
                    $"デコード寸法 {bitmap.PixelWidth}x{bitmap.PixelHeight} が一致しません。");
            if (!bitmap.IsFrozen)
                throw new InvalidOperationException($"{fixtureName}/{architecture}: BitmapSourceがFreezeされていません。");
            if (!cache.IsCachedKey(cacheKey) || cache.CachedCount != 1)
                throw new InvalidOperationException($"{fixtureName}/{architecture}: デコード結果がキャッシュへ正常登録されていません。");

            // 2回目はデコーダーを呼ばず、同じBitmapSourceがキャッシュから返ることを確認する。
            BitmapSource cached = await cache.GetDecodedAsync(
                cacheKey,
                _ => throw new InvalidOperationException("キャッシュヒット時に再デコードされました。"));
            if (!ReferenceEquals(bitmap, cached))
                throw new InvalidOperationException($"{fixtureName}/{architecture}: キャッシュヒットで同じBitmapSourceが返りません。");
        }

        Console.WriteLine($"成功: {fixtureName} / {architecture} / ImageCacheService");
    }
}

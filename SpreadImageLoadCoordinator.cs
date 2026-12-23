using System;
using System.Threading;
using System.Threading.Tasks;

namespace MangaMeeyaNext;

/// <summary>
/// 見開き2ページを独立して読み込み、一方の失敗で他方の表示を失わないようにする。
/// </summary>
public sealed record SpreadImageLoadResult<T>(
    T? FirstImage,
    Exception? FirstError,
    T? SecondImage,
    Exception? SecondError)
    where T : class;

public static class SpreadImageLoadCoordinator
{
    public static async Task<SpreadImageLoadResult<T>> LoadAsync<T>(
        Func<string, CancellationToken, Task<T>> loadAsync,
        string firstPath,
        string? secondPath,
        CancellationToken cancellationToken = default)
        where T : class
    {
        ArgumentNullException.ThrowIfNull(loadAsync);
        ArgumentException.ThrowIfNullOrWhiteSpace(firstPath);
        cancellationToken.ThrowIfCancellationRequested();

        if (secondPath is null)
        {
            (T? firstImage, Exception? firstError) =
                await TryLoadAsync(loadAsync, firstPath, cancellationToken).ConfigureAwait(false);
            cancellationToken.ThrowIfCancellationRequested();
            return new SpreadImageLoadResult<T>(firstImage, firstError, null, null);
        }

        // 両方の読み込みを先に開始し、片側の遅いI/Oやデコードで反対側を待たせない。
        // TryLoadAsyncが個別の失敗を結果へ変換するため、片側の失敗はもう片側を中断しない。
        Task<(T? Image, Exception? Error)> firstTask =
            TryLoadAsync(loadAsync, firstPath, cancellationToken);
        Task<(T? Image, Exception? Error)> secondTask =
            TryLoadAsync(loadAsync, secondPath, cancellationToken);

        (T? Image, Exception? Error)[] results =
            await Task.WhenAll(firstTask, secondTask).ConfigureAwait(false);
        cancellationToken.ThrowIfCancellationRequested();

        return new SpreadImageLoadResult<T>(
            results[0].Image, results[0].Error,
            results[1].Image, results[1].Error);
    }

    private static async Task<(T? Image, Exception? Error)> TryLoadAsync<T>(
        Func<string, CancellationToken, Task<T>> loadAsync,
        string path,
        CancellationToken cancellationToken)
        where T : class
    {
        try
        {
            T image = await loadAsync(path, cancellationToken).ConfigureAwait(false);
            return (image, null);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            return (null, ex);
        }
    }
}

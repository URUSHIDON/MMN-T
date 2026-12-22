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

        (T? firstImage, Exception? firstError) =
            await TryLoadAsync(loadAsync, firstPath, cancellationToken).ConfigureAwait(false);

        if (secondPath is null)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return new SpreadImageLoadResult<T>(firstImage, firstError, null, null);
        }

        cancellationToken.ThrowIfCancellationRequested();
        (T? secondImage, Exception? secondError) =
            await TryLoadAsync(loadAsync, secondPath, cancellationToken).ConfigureAwait(false);

        cancellationToken.ThrowIfCancellationRequested();
        return new SpreadImageLoadResult<T>(
            firstImage, firstError, secondImage, secondError);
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

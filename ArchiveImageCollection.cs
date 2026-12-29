using System.Buffers;
using System.IO;
using SharpCompress.Archives;
using SharpCompress.Readers;

namespace MangaMeeyaNext;

/// <summary>
/// 読み取り専用の書庫画像カタログ。
/// 書庫内画像の一覧化と個別エントリの読み込みを担当し、WPF画像デコードには依存しない。
/// </summary>
public sealed class ArchiveImageCollection : IDisposable
{
    private const long DefaultMaximumImageBytes = 512L * 1024 * 1024;
    private const int CopyBufferSize = 128 * 1024;

    private readonly IArchive _archive;
    private readonly IArchiveEntry[] _imageEntries;
    private readonly int[] _imageEntryPositions;
    // ページ判定用のヘッダー読み取りは、画像本体の展開と別Archive/別ゲートで行う。
    // UIスレッド上の寸法判定が、大きな書庫画像のバックグラウンド展開待ちにならないようにする。
    private readonly IArchive _headerArchive;
    private readonly IArchiveEntry[] _headerImageEntries;
    private readonly int[] _headerImageEntryPositions;
    // Solid RARは辞書を前のエントリから引き継ぐため、Readerを順方向に再利用する。
    // 画像本体とヘッダー判定は独立したReader状態を持ち、各ゲートで直列化する。
    private readonly SolidArchiveEntryReader? _solidArchiveReader;
    private readonly SolidArchiveEntryReader? _solidHeaderArchiveReader;
    private readonly SemaphoreSlim _archiveGate = new(1, 1);
    private readonly SemaphoreSlim _headerArchiveGate = new(1, 1);
    // 読み取り受付停止と新規ストリーム生成を直列化し、退役後の遅延要求を拒否する。
    private readonly object _readLifecycleSync = new();
    private bool _acceptingReads = true;
    private readonly long _maximumImageBytes;
    // Dispose開始直後から新しい読み取りを拒否し、ゲート待機中の新規要求による破棄遅延を防ぐ。
    private readonly TaskCompletionSource _disposeCompletion =
        new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int _disposeState; // 0=使用中、1=破棄中、2=破棄完了

    private ArchiveImageCollection(
        string archivePath, IArchive archive, IArchive headerArchive,
        long maximumImageBytes, Func<string, bool>? isSupportedImage)
    {
        ArchivePath = Path.GetFullPath(archivePath);
        _archive = archive;
        _headerArchive = headerArchive;
        _maximumImageBytes = maximumImageBytes;
        IArchiveEntry[] archiveEntries = archive.Entries.ToArray();
        IArchiveEntry[] headerArchiveEntries = headerArchive.Entries.ToArray();
        _imageEntries = archiveEntries
            .Where(entry => !entry.IsDirectory &&
                !string.IsNullOrWhiteSpace(entry.Key) &&
                (isSupportedImage?.Invoke(entry.Key) ?? IsSupportedImage(entry.Key)))
            .ToArray();
        _headerImageEntries = headerArchiveEntries
            .Where(entry => !entry.IsDirectory &&
                !string.IsNullOrWhiteSpace(entry.Key) &&
                (isSupportedImage?.Invoke(entry.Key) ?? IsSupportedImage(entry.Key)))
            .ToArray();
        _imageEntryPositions = GetArchiveEntryPositions(archiveEntries, _imageEntries);
        _headerImageEntryPositions = GetArchiveEntryPositions(headerArchiveEntries, _headerImageEntries);

        if (archive.IsSolid)
            _solidArchiveReader = new SolidArchiveEntryReader(ArchivePath, archive.ReaderOptions);
        if (headerArchive.IsSolid)
            _solidHeaderArchiveReader = new SolidArchiveEntryReader(ArchivePath, headerArchive.ReaderOptions);

        if (_imageEntries.Length != _headerImageEntries.Length ||
            !_imageEntries.Select(entry => entry.Key)
                .SequenceEqual(_headerImageEntries.Select(entry => entry.Key), StringComparer.Ordinal))
            throw new InvalidDataException("書庫のヘッダー読み取り用カタログが一致しません。");

        Images = Array.AsReadOnly(_imageEntries
            .Select((entry, index) => new ArchiveImageEntry(
                index, entry.Key!, GetDisplayName(entry.Key!), entry.Size,
                entry.IsEncrypted, entry.IsComplete))
            .ToArray());
    }

    public string ArchivePath { get; }
    public IReadOnlyList<ArchiveImageEntry> Images { get; }
    public long MaximumImageBytes => _maximumImageBytes;

    /// <summary>退役開始時に呼び出し、新しいエントリ読み取りの受付を停止する。</summary>
    public void StopAcceptingReads()
    {
        lock (_readLifecycleSync)
            _acceptingReads = false;
    }

    private void ThrowIfReadsStopped()
    {
        lock (_readLifecycleSync)
        {
            if (!_acceptingReads || Volatile.Read(ref _disposeState) != 0)
                throw new ObjectDisposedException(nameof(ArchiveImageCollection));
        }
    }

    private Stream OpenEntryStream(
        IArchive archive,
        IArchiveEntry entry,
        int archiveEntryPosition,
        SolidArchiveEntryReader? solidReader,
        SemaphoreSlim gate,
        long maximumBytes = long.MaxValue)
    {
        lock (_readLifecycleSync)
        {
            if (!_acceptingReads || Volatile.Read(ref _disposeState) != 0)
                throw new ObjectDisposedException(nameof(ArchiveImageCollection));
        }

        // Solid Readerは前のエントリを展開しながら進むため、ライフサイクルロック外で処理する。
        // 既にゲートを取得済みなので、Disposeはこの読み取りの終了までArchive/Readerを破棄しない。
        if (archive.IsSolid)
        {
            if (solidReader is null)
                throw new InvalidOperationException("Solid書庫用の順次読み込みReaderが初期化されていません。");
            return solidReader.OpenEntryStream(
                archiveEntryPosition, entry.Key!, gate, maximumBytes);
        }

        return new ArchiveEntryLeaseStream(entry.OpenEntryStream(), gate, maximumBytes);
    }

    private static int[] GetArchiveEntryPositions(
        IArchiveEntry[] allEntries, IArchiveEntry[] selectedEntries)
    {
        var positions = new int[selectedEntries.Length];
        for (int i = 0; i < selectedEntries.Length; i++)
        {
            positions[i] = Array.FindIndex(
                allEntries, entry => ReferenceEquals(entry, selectedEntries[i]));
            if (positions[i] < 0)
                throw new InvalidDataException("書庫エントリの位置を特定できません。");
        }
        return positions;
    }

    public static bool IsSupportedArchive(string path)
    {
        string extension = Path.GetExtension(path);
        return extension.Equals(".zip", StringComparison.OrdinalIgnoreCase) ||
               extension.Equals(".rar", StringComparison.OrdinalIgnoreCase);
    }

    public static ArchiveImageCollection Open(
        string archivePath,
        long maximumImageBytes = DefaultMaximumImageBytes,
        Func<string, bool>? isSupportedImage = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(archivePath);
        if (!IsSupportedArchive(archivePath))
            throw new NotSupportedException("対応していない書庫形式です。ZIPまたはRARを指定してください。");
        if (maximumImageBytes <= 0 || maximumImageBytes > int.MaxValue)
            throw new ArgumentOutOfRangeException(
                nameof(maximumImageBytes),
                "メモリストリームで扱える範囲（1～2,147,483,647 bytes）を指定してください。");

        IArchive? archive = null;
        IArchive? headerArchive = null;
        try
        {
            string fullPath = Path.GetFullPath(archivePath);
            archive = ArchiveFactory.OpenArchive(fullPath, ReaderOptions.ForFilePath);
            headerArchive = ArchiveFactory.OpenArchive(fullPath, ReaderOptions.ForFilePath);
            return new ArchiveImageCollection(
                fullPath, archive, headerArchive, maximumImageBytes, isSupportedImage);
        }
        catch
        {
            headerArchive?.Dispose();
            archive?.Dispose();
            throw;
        }
    }

    /// <summary>
    /// ヘッダー解析用に書庫エントリのストリームを開く。
    /// 読み取り完了までヘッダー専用ゲートを保持し、呼び出し元がDisposeすると解放する。
    /// </summary>
    public Stream OpenImageStream(
        ArchiveImageEntry image,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(image);
        cancellationToken.ThrowIfCancellationRequested();
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposeState) != 0, this);
        ValidateImageEntry(image);
        IArchiveEntry entry = _headerImageEntries[image.Index];
        ValidateReadableEntry(entry);

        // 画像本体の展開が保持する _archiveGate とは独立しているため、
        // ページ寸法判定が先読み/表示画像の展開完了を同期的に待たない。
        ThrowIfReadsStopped();
        _headerArchiveGate.Wait(cancellationToken);
        try
        {
            cancellationToken.ThrowIfCancellationRequested();
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposeState) != 0, this);
            return OpenEntryStream(
                _headerArchive, entry, _headerImageEntryPositions[image.Index],
                _solidHeaderArchiveReader, _headerArchiveGate);
        }
        catch
        {
            _headerArchiveGate.Release();
            throw;
        }
    }

    /// <summary>
    /// 標準画像デコーダー用に書庫エントリのストリームを開く。
    /// デコードとストリーム破棄が完了するまで画像展開用Archiveのゲートを保持する。
    /// </summary>
    public Stream OpenImageDecodeStream(
        ArchiveImageEntry image,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(image);
        cancellationToken.ThrowIfCancellationRequested();
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposeState) != 0, this);
        ValidateImageEntry(image);
        IArchiveEntry entry = _imageEntries[image.Index];
        ValidateReadableEntry(entry);

        ThrowIfReadsStopped();
        _archiveGate.Wait(cancellationToken);
        try
        {
            cancellationToken.ThrowIfCancellationRequested();
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposeState) != 0, this);
            return OpenEntryStream(
                _archive, entry, _imageEntryPositions[image.Index],
                _solidArchiveReader, _archiveGate, _maximumImageBytes);
        }
        catch
        {
            _archiveGate.Release();
            throw;
        }
    }

    private void ValidateImageEntry(ArchiveImageEntry image)
    {
        if (image.Index < 0 || image.Index >= _imageEntries.Length ||
            !ReferenceEquals(Images[image.Index], image))
            throw new ArgumentException("この書庫に属さない画像エントリです。", nameof(image));
    }

    private void ValidateReadableEntry(IArchiveEntry entry)
    {
        if (entry.Size < 0 || entry.Size > _maximumImageBytes)
            throw new InvalidDataException(
                $"画像エントリの展開サイズが上限を超えています（上限: {_maximumImageBytes:N0} bytes）。");
        if (entry.IsEncrypted)
            throw new InvalidOperationException("この画像エントリは暗号化されています。パスワード対応は後続工程で追加します。");
        if (!entry.IsComplete)
            throw new InvalidDataException("書庫の分割ボリュームが不足しているため、この画像を完全に読み込めません。");
    }

    public async Task<MemoryStream> OpenImageAsync(
        ArchiveImageEntry image,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(image);
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposeState) != 0, this);
        cancellationToken.ThrowIfCancellationRequested();

        ValidateImageEntry(image);
        IArchiveEntry entry = _imageEntries[image.Index];
        ValidateReadableEntry(entry);

        ThrowIfReadsStopped();
        await _archiveGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        bool streamOwnsGate = false;
        try
        {
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposeState) != 0, this);
            await using Stream input = OpenEntryStream(
                _archive, entry, _imageEntryPositions[image.Index],
                _solidArchiveReader, _archiveGate, _maximumImageBytes);
            streamOwnsGate = true;
            var output = new MemoryStream((int)Math.Min(entry.Size, 16L * 1024 * 1024));
            byte[] buffer = ArrayPool<byte>.Shared.Rent(CopyBufferSize);
            try
            {
                long total = 0;
                while (true)
                {
                    int read = await input.ReadAsync(
                        buffer.AsMemory(0, CopyBufferSize), cancellationToken).ConfigureAwait(false);
                    if (read == 0) break;

                    total += read;
                    if (total > _maximumImageBytes)
                        throw new InvalidDataException(
                            $"画像エントリの展開サイズが上限を超えています（上限: {_maximumImageBytes:N0} bytes）。");

                    await output.WriteAsync(
                        buffer.AsMemory(0, read), cancellationToken).ConfigureAwait(false);
                }

                output.Position = 0;
                return output;
            }
            catch
            {
                output.Dispose();
                throw;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }
        finally
        {
            // ストリーム生成前の失敗時だけここで解放する。生成後はLeaseStreamが解放する。
            if (!streamOwnsGate)
                _archiveGate.Release();
        }
    }

    private static bool IsSupportedImage(string entryPath) =>
        ImageExtensionPolicy.IsBuiltInImageExtension(Path.GetExtension(entryPath));

    private static string GetDisplayName(string entryPath)
    {
        int separator = entryPath.LastIndexOfAny(new[] { '/', '\\' });
        return separator >= 0 ? entryPath[(separator + 1)..] : entryPath;
    }

    public void Dispose()
    {
        // 破棄中の同時呼び出しも、最初の破棄が完了するまで待機する。
        if (Interlocked.CompareExchange(ref _disposeState, 1, 0) != 0)
        {
            _disposeCompletion.Task.GetAwaiter().GetResult();
            return;
        }

        lock (_readLifecycleSync)
            _acceptingReads = false;

        try
        {
            // 先に破棄状態を公開した後で既存読み取りの終了を待つ。
            // ゲート取得後にも状態を再確認するため、待機列にいた新規要求はArchiveへ触れない。
            _archiveGate.Wait();
            try
            {
                _headerArchiveGate.Wait();
                try
                {
                    try
                    {
                        _solidArchiveReader?.Dispose();
                    }
                    finally
                    {
                        try
                        {
                            _solidHeaderArchiveReader?.Dispose();
                        }
                        finally
                        {
                            try
                            {
                                _archive.Dispose();
                            }
                            finally
                            {
                                _headerArchive.Dispose();
                            }
                        }
                    }
                }
                finally
                {
                    _headerArchiveGate.Release();
                }
            }
            finally
            {
                _archiveGate.Release();
            }
        }
        finally
        {
            Volatile.Write(ref _disposeState, 2);
            _disposeCompletion.TrySetResult();
        }
    }
}

public sealed record ArchiveImageEntry(
    int Index,
    string EntryPath,
    string DisplayName,
    long UncompressedSize,
    bool IsEncrypted,
    bool IsComplete);


/// <summary>
/// Solid RARの辞書を維持する順次Reader。
/// 前方要求は現在位置から進み、後方・同一位置への再要求はReaderを先頭から作り直す。
/// 呼び出し側のゲートにより同時アクセスされないことを前提とする。
/// </summary>
internal sealed class SolidArchiveEntryReader : IDisposable
{
    private readonly string _archivePath;
    private readonly ReaderOptions _readerOptions;
    private IReader? _reader;
    private int _currentEntryPosition = -1;

    public SolidArchiveEntryReader(string archivePath, ReaderOptions readerOptions)
    {
        _archivePath = archivePath;
        _readerOptions = readerOptions;
    }

    public Stream OpenEntryStream(
        int targetEntryPosition,
        string targetEntryKey,
        SemaphoreSlim gate,
        long maximumBytes)
    {
        if (targetEntryPosition < 0)
            throw new ArgumentOutOfRangeException(nameof(targetEntryPosition));

        try
        {
            if (_reader is null || targetEntryPosition <= _currentEntryPosition)
                ResetReader();

            while (_currentEntryPosition < targetEntryPosition)
            {
                if (!_reader!.MoveToNextEntry())
                    throw new InvalidDataException("Solid書庫の対象エントリまで読み進められません。");
                _currentEntryPosition++;
            }

            if (!StringComparer.Ordinal.Equals(_reader!.Entry.Key, targetEntryKey))
                throw new InvalidDataException("Solid書庫Readerと画像カタログのエントリ順が一致しません。");

            return new ArchiveEntryLeaseStream(
                _reader.OpenEntryStream(), gate, maximumBytes, InvalidateReader);
        }
        catch
        {
            InvalidateReader();
            throw;
        }
    }

    private void ResetReader()
    {
        InvalidateReader();
        _reader = ReaderFactory.OpenReader(_archivePath, _readerOptions);
        _currentEntryPosition = -1;
    }

    private void InvalidateReader()
    {
        IReader? reader = _reader;
        _reader = null;
        _currentEntryPosition = -1;
        try { reader?.Dispose(); }
        catch { /* 元の読み込み例外を保持し、次回要求では新しいReaderを開く。 */ }
    }

    public void Dispose() => InvalidateReader();
}

/// <summary>書庫の読み取りゲートをストリームの寿命中保持するラッパー。</summary>
internal sealed class ArchiveEntryLeaseStream : Stream
{
    private readonly Stream _inner;
    private readonly long _maximumBytes;
    private long _bytesRead;
    private SemaphoreSlim? _gate;
    private readonly Action? _onFailure;
    private bool _failed;

    public ArchiveEntryLeaseStream(
        Stream inner, SemaphoreSlim gate, long maximumBytes = long.MaxValue,
        Action? onFailure = null)
    {
        ArgumentNullException.ThrowIfNull(inner);
        ArgumentNullException.ThrowIfNull(gate);
        if (maximumBytes <= 0) throw new ArgumentOutOfRangeException(nameof(maximumBytes));
        _inner = inner;
        _gate = gate;
        _maximumBytes = maximumBytes;
        _onFailure = onFailure;
    }

    public override bool CanRead => _inner.CanRead;
    public override bool CanSeek => _inner.CanSeek;
    public override bool CanWrite => false;
    public override long Length => _inner.Length;
    public override long Position { get => _inner.Position; set => _inner.Position = value; }
    public override void Flush() => _inner.Flush();

    private int ValidateRead(int read)
    {
        if (read <= 0) return read;

        if (_inner.CanSeek)
        {
            long position = -1;
            try { position = _inner.Position; }
            catch (NotSupportedException) { }
            catch (IOException) { }

            if (position >= 0)
            {
                if (position > _maximumBytes)
                    throw new InvalidDataException(
                        $"画像エントリの展開サイズが上限を超えています（上限: {_maximumBytes:N0} bytes）。");
                return read;
            }
        }

        long total = Interlocked.Add(ref _bytesRead, read);
        if (total > _maximumBytes)
            throw new InvalidDataException(
                $"画像エントリの展開サイズが上限を超えています（上限: {_maximumBytes:N0} bytes）。");
        return read;
    }

    public override int Read(byte[] buffer, int offset, int count)
    {
        try { return ValidateRead(_inner.Read(buffer, offset, count)); }
        catch { _failed = true; throw; }
    }

    public override int Read(Span<byte> buffer)
    {
        try { return ValidateRead(_inner.Read(buffer)); }
        catch { _failed = true; throw; }
    }

    public override async ValueTask<int> ReadAsync(
        Memory<byte> buffer, CancellationToken cancellationToken = default)
    {
        try
        {
            return ValidateRead(await _inner.ReadAsync(buffer, cancellationToken).ConfigureAwait(false));
        }
        catch { _failed = true; throw; }
    }

    public override async Task<int> ReadAsync(
        byte[] buffer, int offset, int count, CancellationToken cancellationToken)
    {
        try
        {
            return ValidateRead(await _inner.ReadAsync(buffer, offset, count, cancellationToken).ConfigureAwait(false));
        }
        catch { _failed = true; throw; }
    }

    public override long Seek(long offset, SeekOrigin origin) => _inner.Seek(offset, origin);
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            try { _inner.Dispose(); }
            catch { _failed = true; throw; }
            finally
            {
                if (_failed) _onFailure?.Invoke();
                Interlocked.Exchange(ref _gate, null)?.Release();
            }
        }
        base.Dispose(disposing);
    }

    public override async ValueTask DisposeAsync()
    {
        try { await _inner.DisposeAsync().ConfigureAwait(false); }
        catch { _failed = true; throw; }
        finally
        {
            if (_failed) _onFailure?.Invoke();
            Interlocked.Exchange(ref _gate, null)?.Release();
        }
        GC.SuppressFinalize(this);
    }
}

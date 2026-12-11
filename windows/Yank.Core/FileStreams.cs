// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Security.Cryptography;

namespace Yank.Core;

/// <summary>A file sealed as it is read: the source is taken in pieces of 4 MiB, each sealed as four chunks, so a file of any size is never held in memory.</summary>
public sealed class SealedFileStream : Stream
{
    /// <summary>How much of the source is read and sealed at a time.</summary>
    public const int PieceBytes = 4 * 1024 * 1024;

    private readonly Stream _source;
    private readonly long _plainLength;
    private readonly byte[] _fileKey;
    private readonly byte[] _aad;
    private readonly long _chunkCount;
    private readonly byte[] _piece = new byte[PieceBytes];
    private byte[] _ready;
    private int _readyOffset;
    private long _chunkIndex;
    private long _consumed;

    /// <param name="source">The file's bytes. The stream closes it.</param>
    /// <param name="plainLength">The exact length of the source.</param>
    public SealedFileStream(Stream source, long plainLength, byte[] fileId, byte[] fileKey, long startChunk = 0)
    {
        if (fileId.Length != SyncCrypto.IdSize || fileKey.Length != SyncCrypto.KeySize)
        {
            throw new ArgumentException("A file id is 16 bytes and a file key is 32 bytes.");
        }

        _source = source;
        _plainLength = plainLength;
        _fileKey = fileKey;
        _aad = SyncCrypto.Frame(SyncCrypto.Label("file-chunk"), fileId);
        _chunkCount = SyncCrypto.FileChunkCount(plainLength);
        if (startChunk < 0 || startChunk >= _chunkCount)
        {
            throw new ArgumentOutOfRangeException(nameof(startChunk), "The chunk to start with is not in the file.");
        }

        _chunkIndex = startChunk;
        _consumed = startChunk * SyncCrypto.FileChunkSize;
        if (startChunk > 0)
        {
            source.Seek(_consumed, SeekOrigin.Begin);
            _ready = [];
        }
        else
        {
            _ready = [SyncCrypto.Version];
        }
    }

    public static SealedFileStream At(Stream source, long plainLength, byte[] fileId, byte[] fileKey, long sealedOffset)
    {
        try
        {
            return new SealedFileStream(source, plainLength, fileId, fileKey, sealedOffset == 0 ? 0 : (sealedOffset - 1) / SyncCrypto.SealedChunkSize);
        }
        catch
        {
            source.Dispose();
            throw;
        }
    }

    /// <summary>The length of the sealed file, which the upload names before it starts.</summary>
    public long SealedLength => SyncCrypto.FileSealedSize(_plainLength);

    public override bool CanRead => true;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length => SealedLength;

    public override long Position
    {
        get => throw new NotSupportedException();
        set => throw new NotSupportedException();
    }

    public override int Read(byte[] buffer, int offset, int count)
    {
        var total = 0;
        while (total < count)
        {
            if (_readyOffset == _ready.Length && !Seal())
            {
                break;
            }

            var take = Math.Min(count - total, _ready.Length - _readyOffset);
            Buffer.BlockCopy(_ready, _readyOffset, buffer, offset + total, take);
            _readyOffset += take;
            total += take;
        }

        return total;
    }

    public override void Flush()
    {
    }

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _source.Dispose();
        }

        base.Dispose(disposing);
    }

    /// <summary>Reads and seals the next piece. False when the whole source has been sealed.</summary>
    private bool Seal()
    {
        if (_chunkIndex >= _chunkCount)
        {
            return false;
        }

        var wanted = (int)Math.Min(PieceBytes, _plainLength - _consumed);
        var read = 0;
        while (read < wanted)
        {
            var got = _source.Read(_piece, read, wanted - read);
            if (got == 0)
            {
                throw new IOException("The file is shorter than it was when Yank measured it.");
            }

            read += got;
        }

        _consumed += read;
        var chunks = Math.Max(1, (read + SyncCrypto.FileChunkSize - 1) / SyncCrypto.FileChunkSize);
        var sealedPiece = new List<byte[]>(chunks);
        for (var chunk = 0; chunk < chunks; chunk++)
        {
            var start = chunk * SyncCrypto.FileChunkSize;
            var length = Math.Min(SyncCrypto.FileChunkSize, read - start);
            sealedPiece.Add(SyncCrypto.GcmSeal(_fileKey, SyncCrypto.ChunkNonce(_chunkIndex, _chunkIndex == _chunkCount - 1), _piece.AsSpan(start, Math.Max(length, 0)), _aad));
            _chunkIndex++;
        }

        _ready = SyncCrypto.Concat([.. sealedPiece]);
        _readyOffset = 0;
        if (_chunkIndex >= _chunkCount)
        {
            if (_consumed != _plainLength || _source.ReadByte() >= 0)
            {
                throw new IOException("The file changed while Yank was sealing it.");
            }
        }

        return true;
    }
}

/// <summary>Opens a sealed file piece by piece into a file on disk, checking every chunk, the length and the hash.</summary>
public static class FileOpener
{
    /// <summary>Opens the sealed file at sealedPath into outputPath. Deletes the output and throws when it does not match the record.</summary>
    public static void OpenToFile(byte[] fileId, byte[] fileKey, string sealedPath, string outputPath, long expectedLength, byte[] expectedSha256)
    {
        var aad = SyncCrypto.Frame(SyncCrypto.Label("file-chunk"), fileId);
        var chunks = SyncCrypto.FileChunkCount(expectedLength);
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        try
        {
            using (var input = new FileStream(sealedPath, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (var output = new FileStream(outputPath, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                if (input.Length != SyncCrypto.FileSealedSize(expectedLength))
                {
                    throw new CryptographicException("The file does not have the size its record names.");
                }

                if (input.ReadByte() != SyncCrypto.Version)
                {
                    throw new CryptographicException("The file version is not recognised.");
                }

                var remaining = expectedLength;
                var buffer = new byte[SyncCrypto.FileChunkSize + SyncCrypto.GcmTagSize];
                for (long index = 0; index < chunks; index++)
                {
                    var plainSize = (int)Math.Min(SyncCrypto.FileChunkSize, remaining);
                    var sealedSize = plainSize + SyncCrypto.GcmTagSize;
                    input.ReadExactly(buffer, 0, sealedSize);
                    var plain = SyncCrypto.GcmOpen(fileKey, SyncCrypto.ChunkNonce(index, index == chunks - 1), buffer.AsSpan(0, sealedSize), aad);
                    hash.AppendData(plain);
                    output.Write(plain);
                    remaining -= plainSize;
                }
            }

            if (!SyncCrypto.FixedTimeEquals(hash.GetHashAndReset(), expectedSha256))
            {
                throw new CryptographicException("The file does not match the record.");
            }
        }
        catch
        {
            File.Delete(outputPath);
            throw;
        }
    }
}

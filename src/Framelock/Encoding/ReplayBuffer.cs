using Framelock.Core;

namespace Framelock.Encoding;

/// <summary>
/// Keeps the last N seconds of encoded packets in memory (no re-encoding) so "Save replay" writes the moment you just played.
/// </summary>
public sealed class ReplayBuffer : IPacketSink, IDisposable
{
    private readonly LinkedList<EncodedPacket> _packets = new();
    private readonly object _lock = new();
    private readonly IReadOnlyList<StreamInfo> _streams;
    private long _bytes;
    private bool _disposed;

    public int Seconds { get; set; }
    public long MemoryBytes { get { lock (_lock) return _bytes; } }

    public double BufferedSeconds
    {
        get
        {
            lock (_lock)
            {
                var first = _packets.FirstOrDefault(p => p.IsVideo);
                var last = _packets.LastOrDefault(p => p.IsVideo);
                return first == null || last == null ? 0 : (last.PtsUs - first.PtsUs) / 1e6;
            }
        }
    }

    public ReplayBuffer(IReadOnlyList<StreamInfo> streams, int seconds)
    {
        _streams = streams;
        Seconds = seconds;
    }

    public void Write(EncodedPacket packet)
    {
        lock (_lock)
        {
            if (_disposed) { packet.Dispose(); return; }
            _packets.AddLast(packet);
            _bytes += packet.Size;
            if (packet.IsVideo && packet.IsKey) Trim(packet.PtsUs);
            // Hard bounds that don't depend on keyframes arriving (encoder stalled, very long GOPs, huge bitrates).
            long oldestAllowed = packet.PtsUs - (Seconds + 10) * 1_000_000L;
            while (_packets.First is { } first && first != _packets.Last && (first.Value.PtsUs < oldestAllowed || _bytes > MaxBytes))
            {
                _packets.RemoveFirst();
                _bytes -= first.Value.Size;
                first.Value.Dispose();
            }
        }
    }

    /// <summary>Memory ceiling: a quarter of the machine's memory, at most 4 GB. Saving starts at the first kept keyframe.</summary>
    private static readonly long MaxBytes = Math.Min(4L << 30, Math.Max(1L << 30, GC.GetGCMemoryInfo().TotalAvailableMemoryBytes / 4));

    /// <summary>Drops everything before the newest keyframe that still leaves at least <see cref="Seconds"/> buffered.</summary>
    private void Trim(long newestUs)
    {
        long keepFrom = newestUs - Seconds * 1_000_000L;
        LinkedListNode<EncodedPacket>? cut = null;
        for (var n = _packets.First; n != null; n = n.Next)
        {
            var p = n.Value;
            if (!p.IsVideo || !p.IsKey) continue;
            if (p.PtsUs <= keepFrom) cut = n;
            else break;
        }
        if (cut == null) return;
        // Keep audio packets with PtsUs >= cut that arrived before the keyframe (due to video encoder lookahead)
        // so rolling trims don't strip the first ~100 ms of audio belonging to cut.
        long cutPts = cut.Value.PtsUs;
        for (var n = _packets.First; n != null && n != cut;)
        {
            var next = n.Next;
            var p = n.Value;
            if (p.IsVideo || p.PtsUs < cutPts)
            {
                _packets.Remove(n);
                _bytes -= p.Size;
                p.Dispose();
            }
            n = next;
        }
    }

    public void EndOfStream() { }

    /// <summary>Writes the buffered moment to <paramref name="path"/> (MP4, fast-start). Snapshot is taken synchronously.</summary>
    public Task<FileSinkResult> SaveAsync(string path)
    {
        List<EncodedPacket> snapshot;
        lock (_lock) snapshot = _packets.Select(p => p.Clone()).ToList();
        RecordingMuxWriter mux;
        try { mux = new RecordingMuxWriter(path, ContainerFormat.Mp4, _streams, faststart: true); }
        catch (Exception ex)
        {
            foreach (var p in snapshot) p.Dispose();
            return Task.FromResult(new FileSinkResult(path, false, 0, 0, Array.Empty<Chapter>(), ex.Message));
        }

        return Task.Run(() =>
        {
            string? error = null;
            try
            {
                long? lastVideoEnd = null;
                foreach (var p in snapshot)
                    if (p.IsVideo && (lastVideoEnd == null || p.PtsUs + p.DurationUs > lastVideoEnd))
                        lastVideoEnd = p.PtsUs + p.DurationUs;
                if (lastVideoEnd is not long end) throw new InvalidOperationException("The replay buffer is still empty.");

                // Prefer a keyframe covered by every buffered audio track (within one 21 ms AAC frame) with at least
                // one writable audio packet before video end, so mid-stream attach doesn't leave a silent start gap
                // and an early save never picks a keyframe ahead of buffered audio.
                long? audioStart = null, audioEnd = null;
                foreach (var g in snapshot.Where(p => !p.IsVideo && p.PtsUs + p.DurationUs <= end).GroupBy(p => p.Track))
                {
                    long trackMin = long.MaxValue, trackMax = long.MinValue;
                    foreach (var p in g)
                    {
                        if (p.PtsUs < trackMin) trackMin = p.PtsUs;
                        if (p.PtsUs > trackMax) trackMax = p.PtsUs;
                    }
                    audioStart = audioStart is long curMin ? Math.Max(curMin, trackMin) : trackMin;
                    audioEnd = audioEnd is long curMax ? Math.Min(curMax, trackMax) : trackMax;
                }
                var start = (audioStart is long aStart && audioEnd is long aEnd
                    ? snapshot.FirstOrDefault(p => p.IsVideo && p.IsKey && p.PtsUs >= aStart - 25_000 && p.PtsUs <= aEnd)
                    : null) ?? snapshot.FirstOrDefault(p => p.IsVideo && p.IsKey);
                if (start == null) throw new InvalidOperationException("The replay buffer is still empty.");
                long offset = start.PtsUs;
                // Encoders hold a few frames of latency: end the audio where the video ends.
                bool begun = false;
                foreach (var p in snapshot)
                {
                    if (p == start) begun = true;
                    bool keep = p.IsVideo ? begun : p.PtsUs >= offset && p.PtsUs + p.DurationUs <= end;
                    if (keep) mux.Write(p, offset);
                    else p.Dispose();
                }
                snapshot.Clear();
                if (!mux.Finish()) throw new InvalidOperationException("Nothing to save.");
            }
            catch (Exception ex)
            {
                error = ex.Message;
                Log.Error("Saving replay failed", ex);
            }
            finally
            {
                foreach (var p in snapshot) p.Dispose();
                mux.Dispose();
                if (error != null)
                {
                    if (!mux.HasVideo)
                    {
                        try
                        {
                            if (System.IO.File.Exists(path)) System.IO.File.Delete(path);
                            if (mux.AudioTracksPath is { } audio && System.IO.File.Exists(audio)) System.IO.File.Delete(audio);
                        }
                        catch (Exception ex) { Log.Warn("Partial replay kept: " + ex.Message); }
                    }
                    if (System.IO.File.Exists(path)) error += $" Partial replay kept: {path}";
                    if (mux.AudioTracksPath is { } partial && System.IO.File.Exists(partial)) error += $" Editing audio kept: {partial}";
                }
            }
            Log.Info($"Replay saved: {path} ({mux.MaxVideoEndUs / 1e6:F1}s)");
            return new FileSinkResult(path, error == null, mux.MaxVideoEndUs, mux.BytesWritten, Array.Empty<Chapter>(), error, AudioTracksPath: mux.AudioTracksPath);
        });
    }

    public void Clear()
    {
        lock (_lock)
        {
            foreach (var p in _packets) p.Dispose();
            _packets.Clear();
            _bytes = 0;
        }
    }

    public void Dispose()
    {
        lock (_lock)
        {
            _disposed = true;
            foreach (var p in _packets) p.Dispose();
            _packets.Clear();
            _bytes = 0;
        }
    }
}

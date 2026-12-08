// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Windows.Foundation;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Media.SpeechSynthesis;

namespace Yank.Windows;

/// <summary>Speaks text one sentence at a time with the voice Windows is set to use. The next sentence is made while this one plays.</summary>
internal static class ReadAloud
{
    /// <summary>
    /// Reads from sentence <paramref name="start"/> to the end. <paramref name="reached"/> is told the number of each sentence as it
    /// starts, and the sentence count once all are read. Stops with an <see cref="OperationCanceledException"/> when cancelled.
    /// </summary>
    public static async Task ReadAsync(IReadOnlyList<string> sentences, int start, Action<int> reached, CancellationToken cancellationToken)
    {
        using var player = new MediaPlayer { AudioCategory = MediaPlayerAudioCategory.Speech };
        using var voice = new SpeechSynthesizer();
        Task<SpeechSynthesisStream>? upcoming = start < sentences.Count ? voice.SynthesizeTextToStreamAsync(sentences[start]).AsTask() : null;
        try
        {
            for (var index = start; index < sentences.Count; index++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                using var stream = await upcoming!.ConfigureAwait(true);
                upcoming = index + 1 < sentences.Count ? voice.SynthesizeTextToStreamAsync(sentences[index + 1]).AsTask() : null;
                reached(index);
                await Play(player, stream, cancellationToken).ConfigureAwait(true);
            }

            reached(sentences.Count);
        }
        finally
        {
            if (upcoming is not null)
            {
                _ = upcoming.ContinueWith(static task => task.Result.Dispose(), CancellationToken.None, TaskContinuationOptions.OnlyOnRanToCompletion, TaskScheduler.Default);
            }
        }
    }

    private static async Task Play(MediaPlayer player, SpeechSynthesisStream stream, CancellationToken cancellationToken)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        TypedEventHandler<MediaPlayer, object> ended = (_, _) => done.TrySetResult();
        TypedEventHandler<MediaPlayer, MediaPlayerFailedEventArgs> failed = (_, args) =>
            done.TrySetException(new InvalidOperationException("The voice could not play (" + args.ErrorMessage + ")."));
        player.MediaEnded += ended;
        player.MediaFailed += failed;
        using var registration = cancellationToken.Register(() =>
        {
            player.Pause();
            done.TrySetCanceled(cancellationToken);
        });
        try
        {
            using var source = MediaSource.CreateFromStream(stream, stream.ContentType);
            player.Source = source;
            player.Play();
            await done.Task.ConfigureAwait(true);
        }
        finally
        {
            player.MediaEnded -= ended;
            player.MediaFailed -= failed;
        }
    }
}

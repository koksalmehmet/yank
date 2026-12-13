// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Windows.Graphics.Imaging;
using Windows.Storage;

namespace Yank.Windows;

internal static class Mark
{
    public const int TraySize = 32;
    private static readonly Dictionary<int, byte[]> Silhouettes = [];

    public static byte[] Alpha(int size)
    {
        if (Silhouettes.TryGetValue(size, out var cached))
        {
            return cached;
        }

        byte[] alpha;
        try
        {
            alpha = Task.Run(() => DecodeAlpha(size)).GetAwaiter().GetResult();
        }
        catch (Exception ex)
        {
            Log.Write("Mark", ex);
            alpha = new byte[size * size];
        }

        Silhouettes[size] = alpha;
        return alpha;
    }

    private static async Task<byte[]> DecodeAlpha(int size)
    {
        var path = Path.Combine(AppContext.BaseDirectory, "Assets", "Mark", $"symbolic-black-{size}.png");
        var file = await StorageFile.GetFileFromPathAsync(path);
        using var stream = await file.OpenReadAsync();
        var decoder = await BitmapDecoder.CreateAsync(stream);
        if (decoder.PixelWidth != size || decoder.PixelHeight != size)
        {
            throw new InvalidOperationException("The mark picture " + path + " is not " + size + " pixels square.");
        }

        var data = await decoder.GetPixelDataAsync(
            BitmapPixelFormat.Bgra8,
            BitmapAlphaMode.Straight,
            new BitmapTransform(),
            ExifOrientationMode.IgnoreExifOrientation,
            ColorManagementMode.DoNotColorManage);
        var bgra = data.DetachPixelData();
        var alpha = new byte[size * size];
        for (var index = 0; index < alpha.Length; index++)
        {
            alpha[index] = bgra[index * 4 + 3];
        }

        return alpha;
    }
}

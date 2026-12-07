// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Windows.Media.Ocr;

namespace Yank.Windows;

internal static class ScreenText
{
    private const int OcrMaxBytes = 40 * 1024 * 1024;
    private const int BytesPerPixel = 4;

    /// <summary>The text in an image of top-down BGRA pixels.</summary>
    public static async Task<string> Read(byte[] bgra, int width, int height)
    {
        if (width <= 0 || height <= 0)
        {
            throw new InvalidOperationException("That area has nothing to read.");
        }

        if ((long)width * height * BytesPerPixel > OcrMaxBytes || width > OcrEngine.MaxImageDimension || height > OcrEngine.MaxImageDimension)
        {
            throw new InvalidOperationException("That area is too large to read.");
        }

        var engine = CreateOcrEngine();
        using var bitmap = ScreenCapture.ToBitmap(bgra, width, height);
        var result = await engine.RecognizeAsync(bitmap);
        return result.Text ?? "";
    }

    private static OcrEngine CreateOcrEngine()
    {
        try
        {
            var engine = OcrEngine.TryCreateFromUserProfileLanguages();
            if (engine is not null)
            {
                return engine;
            }

            foreach (var language in OcrEngine.AvailableRecognizerLanguages)
            {
                var fallback = OcrEngine.TryCreateFromLanguage(language);
                if (fallback is not null)
                {
                    return fallback;
                }
            }
        }
        catch (Exception ex)
        {
            throw new InvalidOperationException("Text recognition is unavailable on this Windows build (" + ex.Message + ").", ex);
        }

        throw new InvalidOperationException("No Windows text recognition language pack is installed.");
    }
}

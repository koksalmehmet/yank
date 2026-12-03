// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using Windows.Storage.Streams;

namespace Yank.Windows;

internal static class ScreenText
{
    private const int OcrMaxBytes = 40 * 1024 * 1024;
    private const uint SrcCopy = 0x00CC0020;

    public static async Task<string> Read(nint hwnd)
    {
        if (hwnd == 0)
        {
            throw new InvalidOperationException("There is no window to read.");
        }

        if (!Native.GetWindowRect(hwnd, out var rect))
        {
            throw new InvalidOperationException("That window could not be measured (" + Marshal.GetLastWin32Error() + ").");
        }

        var width = rect.Right - rect.Left;
        var height = rect.Bottom - rect.Top;
        if (width <= 0 || height <= 0)
        {
            throw new InvalidOperationException("That window has no visible area.");
        }

        if ((long)width * height * 4 > OcrMaxBytes || width > OcrEngine.MaxImageDimension || height > OcrEngine.MaxImageDimension)
        {
            throw new InvalidOperationException("That window is too large to read.");
        }

        var engine = CreateOcrEngine();
        var pixels = Capture(rect.Left, rect.Top, width, height);
        using var bitmap = new SoftwareBitmap(BitmapPixelFormat.Bgra8, width, height, BitmapAlphaMode.Premultiplied);
        using var writer = new DataWriter();
        writer.WriteBytes(pixels);
        bitmap.CopyFromBuffer(writer.DetachBuffer());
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

    private static byte[] Capture(int left, int top, int width, int height)
    {
        var screen = Native.GetDC(0);
        if (screen == 0)
        {
            throw new InvalidOperationException("The screen could not be read.");
        }

        nint memory = 0;
        nint bitmap = 0;
        nint previous = 0;
        var selected = false;
        try
        {
            memory = Native.CreateCompatibleDC(screen);
            var dcError = Marshal.GetLastWin32Error();
            bitmap = Native.CreateCompatibleBitmap(screen, width, height);
            var bitmapError = Marshal.GetLastWin32Error();
            if (memory == 0 || bitmap == 0)
            {
                throw new InvalidOperationException("A capture bitmap could not be created (" + (memory == 0 ? dcError : bitmapError) + ").");
            }

            previous = Native.SelectObject(memory, bitmap);
            selected = true;
            if (!Native.BitBlt(memory, 0, 0, width, height, screen, left, top, SrcCopy))
            {
                throw new InvalidOperationException("The window could not be copied (" + Marshal.GetLastWin32Error() + ").");
            }

            // GetDIBits requires the bitmap not to be selected into a device context.
            Native.SelectObject(memory, previous);
            selected = false;

            var info = new Native.BITMAPINFO
            {
                Header = new Native.BITMAPINFOHEADER
                {
                    biSize = Marshal.SizeOf<Native.BITMAPINFOHEADER>(),
                    biWidth = width,
                    biHeight = -height,
                    biPlanes = 1,
                    biBitCount = 32,
                },
            };
            var pixels = new byte[width * height * 4];
            if (Native.GetDIBits(memory, bitmap, 0, (uint)height, pixels, ref info, 0) == 0)
            {
                throw new InvalidOperationException("The copied window could not be read (" + Marshal.GetLastWin32Error() + ").");
            }

            return pixels;
        }
        finally
        {
            if (selected)
            {
                Native.SelectObject(memory, previous);
            }

            if (bitmap != 0)
            {
                Native.DeleteObject(bitmap);
            }

            if (memory != 0)
            {
                Native.DeleteDC(memory);
            }

            Native.ReleaseDC(0, screen);
        }
    }
}

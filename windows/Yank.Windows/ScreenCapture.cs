// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace Yank.Windows;

/// <summary>Pixels copied off the screen, and what is made from them.</summary>
internal static class ScreenCapture
{
    private const uint SrcCopy = 0x00CC0020;
    private const int BytesPerPixel = 4;
    private const byte OpaqueAlpha = 0xFF;

    public static byte[] Pixels(int left, int top, int width, int height)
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

            // The screen copy leaves the alpha byte empty, which would make an encoded image fully see-through.
            for (var index = BytesPerPixel - 1; index < pixels.Length; index += BytesPerPixel)
            {
                pixels[index] = OpaqueAlpha;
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

    /// <summary>The part of a top-down BGRA image inside a rectangle given in its own pixels.</summary>
    public static byte[] Crop(byte[] bgra, int imageWidth, PixelRect area)
    {
        var width = area.Width;
        var rows = area.Height;
        var cropped = new byte[width * rows * BytesPerPixel];
        for (var row = 0; row < rows; row++)
        {
            System.Buffer.BlockCopy(bgra, ((area.Top + row) * imageWidth + area.Left) * BytesPerPixel, cropped, row * width * BytesPerPixel, width * BytesPerPixel);
        }

        return cropped;
    }

    public static SoftwareBitmap ToBitmap(byte[] bgra, int width, int height)
    {
        var bitmap = new SoftwareBitmap(BitmapPixelFormat.Bgra8, width, height, BitmapAlphaMode.Premultiplied);
        bitmap.CopyFromBuffer(bgra.AsBuffer());
        return bitmap;
    }

    public static async Task<byte[]> EncodePngAsync(byte[] bgra, int width, int height)
    {
        using var bitmap = ToBitmap(bgra, width, height);
        using var output = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, output);
        encoder.SetSoftwareBitmap(bitmap);
        await encoder.FlushAsync();
        var png = new byte[(int)output.Size];
        output.Seek(0);
        await output.ReadAsync(png.AsBuffer(), (uint)png.Length, InputStreamOptions.None);
        return png;
    }
}

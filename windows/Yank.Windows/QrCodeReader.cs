// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using ZXing;
using ZXing.Common;
using ZXing.QrCode;

namespace Yank.Windows;

/// <summary>Reads a QR code out of a picture of part of the screen.</summary>
internal static class QrCodeReader
{
    /// <summary>The text in the QR code found in an image of top-down BGRA pixels, or null when there is none.</summary>
    public static string? Read(byte[] bgra, int width, int height)
    {
        if (width <= 0 || height <= 0)
        {
            throw new InvalidOperationException("That area has nothing to read.");
        }

        var source = new RGBLuminanceSource(bgra, width, height, RGBLuminanceSource.BitmapFormat.BGRA32);
        var hints = new Dictionary<DecodeHintType, object> { [DecodeHintType.TRY_HARDER] = true };
        var found = new QRCodeReader().decode(new BinaryBitmap(new HybridBinarizer(source)), hints);
        return string.IsNullOrEmpty(found?.Text) ? null : found.Text;
    }
}

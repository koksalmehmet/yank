// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Foundation;
using Windows.Graphics;
using Windows.System;
using Windows.UI;

namespace Yank.Windows;

/// <summary>A part of the screen, as top-down BGRA pixels.</summary>
internal sealed record CapturedArea(byte[] Bgra, int Width, int Height);

/// <summary>
/// Freezes the display under the pointer and lets the person drag a rectangle on it. Escape, a right click or
/// leaving the window cancels.
/// </summary>
internal sealed class AreaPicker
{
    private const int MinimumSidePixels = 4;
    private const double OutlineThickness = 2;
    private const byte DimAlpha = 0x99;
    private const string WindowTitle = "Yank capture";
    private const string PickerName = "Select an area of the screen";

    private readonly Window _window = new() { Title = WindowTitle };
    private readonly TaskCompletionSource<CapturedArea?> _result = new();
    private readonly ContentControl _frame;
    private readonly Image _bright;
    private readonly Border _outline;
    private readonly byte[] _pixels;
    private readonly PixelRect _bounds;
    private Point? _start;
    private bool _finished;

    private AreaPicker()
    {
        Native.GetCursorPos(out var cursor);
        _bounds = Displays.At(cursor.X, cursor.Y).Bounds;
        _pixels = ScreenCapture.Pixels(_bounds.Left, _bounds.Top, _bounds.Width, _bounds.Height);
        Chrome.Prepare(_window, WindowRole.Capture);

        var bitmap = new WriteableBitmap(_bounds.Width, _bounds.Height);
        using (var stream = bitmap.PixelBuffer.AsStream())
        {
            stream.Write(_pixels, 0, _pixels.Length);
        }

        bitmap.Invalidate();
        var picture = new Image { Stretch = Stretch.Fill, Source = bitmap };
        var dim = new Border { Background = new SolidColorBrush(Color.FromArgb(DimAlpha, 0, 0, 0)) };
        _bright = new Image { Stretch = Stretch.Fill, Source = bitmap, Visibility = Visibility.Collapsed };
        _outline = new Border
        {
            BorderBrush = Theme.Highlight,
            BorderThickness = new Thickness(OutlineThickness),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Visibility = Visibility.Collapsed,
        };
        var layers = new Grid();
        layers.Children.Add(picture);
        layers.Children.Add(dim);
        layers.Children.Add(_bright);
        layers.Children.Add(_outline);

        _frame = new ContentControl
        {
            Content = layers,
            IsTabStop = true,
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch,
        };
        AutomationProperties.SetName(_frame, PickerName);
        _frame.PointerPressed += OnPointerPressed;
        _frame.PointerMoved += OnPointerMoved;
        _frame.PointerReleased += OnPointerReleased;
        _frame.PreviewKeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Escape)
            {
                args.Handled = true;
                Finish(null);
            }
        };
        _window.Content = _frame;
        _window.Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated)
            {
                Finish(null);
            }
        };
    }

    /// <summary>The area the person drags, or null when they cancel. Call it on the interface thread.</summary>
    public static Task<CapturedArea?> Pick() => new AreaPicker().Run();

    private Task<CapturedArea?> Run()
    {
        _window.AppWindow.MoveAndResize(new RectInt32(_bounds.Left, _bounds.Top, _bounds.Width, _bounds.Height));
        _window.Activate();
        _frame.Focus(FocusState.Programmatic);
        return _result.Task;
    }

    private void OnPointerPressed(object sender, PointerRoutedEventArgs args)
    {
        var point = args.GetCurrentPoint(_frame);
        if (!point.Properties.IsLeftButtonPressed)
        {
            Finish(null);
            return;
        }

        args.Handled = true;
        _start = point.Position;
        _frame.CapturePointer(args.Pointer);
        Show(new Rect(point.Position, new Size(0, 0)));
    }

    private void OnPointerMoved(object sender, PointerRoutedEventArgs args)
    {
        if (_start is { } start)
        {
            Show(Between(start, args.GetCurrentPoint(_frame).Position));
        }
    }

    private void OnPointerReleased(object sender, PointerRoutedEventArgs args)
    {
        if (_start is not { } start)
        {
            return;
        }

        args.Handled = true;
        _frame.ReleasePointerCapture(args.Pointer);
        var scale = _frame.XamlRoot.RasterizationScale;
        var area = Between(start, args.GetCurrentPoint(_frame).Position);
        var left = Math.Clamp((int)Math.Round(area.Left * scale), 0, _bounds.Width);
        var top = Math.Clamp((int)Math.Round(area.Top * scale), 0, _bounds.Height);
        var right = Math.Clamp((int)Math.Round(area.Right * scale), 0, _bounds.Width);
        var bottom = Math.Clamp((int)Math.Round(area.Bottom * scale), 0, _bounds.Height);
        if (right - left < MinimumSidePixels || bottom - top < MinimumSidePixels)
        {
            Finish(null);
            return;
        }

        var selected = new PixelRect(left, top, right, bottom);
        Finish(new CapturedArea(ScreenCapture.Crop(_pixels, _bounds.Width, selected), selected.Width, selected.Height));
    }

    private void Show(Rect area)
    {
        _bright.Clip = new RectangleGeometry { Rect = area };
        _bright.Visibility = Visibility.Visible;
        _outline.Margin = new Thickness(area.Left, area.Top, 0, 0);
        _outline.Width = area.Width;
        _outline.Height = area.Height;
        _outline.Visibility = Visibility.Visible;
    }

    private static Rect Between(Point first, Point second) =>
        new(Math.Min(first.X, second.X), Math.Min(first.Y, second.Y), Math.Abs(first.X - second.X), Math.Abs(first.Y - second.Y));

    private void Finish(CapturedArea? area)
    {
        if (_finished)
        {
            return;
        }

        _finished = true;
        _window.Close();
        _result.SetResult(area);
    }
}

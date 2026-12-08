// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.System;
using QRCoder;
using Windows.UI;
using Yank.Core;

namespace Yank.Windows;

internal static class Space
{
    public const double Hair = 3;
    public const double Xxs = 2;
    public const double Xs = 4;
    public const double Sm = 6;
    public const double Md = 8;
    public const double Lg = 12;
    public const double Xl = 16;
    public const double Xxl = 20;
    public const double Xxxl = 24;
}

internal static class Radius
{
    public const double Xs = 4;
    public const double Sm = 6;
    public const double Md = 9;
    public const double Window = 18;
}

internal static class TypeScale
{
    public const double Micro = 10;
    public const double Caption = 11;
    public const double Control = 12;
    public const double Body = 13;
    public const double Input = 14;
    public const double Field = 17;
    public const double Title = 16;
    public const double Stat = 20;
    public const double Display = 24;
}

internal static class MotionDuration
{
    public const int Instant = 100;
    public const int Quick = 140;
    public const int State = 200;
    public const int Present = 240;
    public const int Navigation = 280;
}

internal readonly record struct AccentSpec(Color Fill, Color LightInk, Color DarkInk, Color OnAccent);

internal static class Accents
{
    public static readonly AccentSpec Amber = new(Rgb(242, 169, 0), Rgb(138, 90, 0), Rgb(242, 181, 51), Rgb(31, 22, 0));

    private static Color Rgb(byte r, byte g, byte b) => Color.FromArgb(255, r, g, b);
}

internal static class Metrics
{
    public const double PanelWidth = 680;
    public const double FieldHeight = 52;
    public const double RowHeight = 40;
    public const double PanelRowHeight = 32;
    public const double PanelSectionHeight = 28;
    public const double PanelNoteHeight = 32;
    public const double PanelInset = 6;
    public const double PanelIconSize = 18;
    public const double PanelRowRadius = 4;
    public const double PanelRadius = 8;
    public const double KeyCapSize = 18;
    public const double MenuInset = 5;
    public const double MenuRowRadius = 5;
    public const double ControlHeight = 32;
    public const double BannerHeight = 36;
    public const double Corner = Radius.Md;
    public const double SettingsWidth = 808;
    public const double SettingsHeight = 500;
    public const double SidebarWidth = 200;
    public const double WelcomeWidth = 648;
    public const double WelcomeHeight = 400;
    public const double PanelTopFraction = 0.22;
    public const double MaxPanelHeight = 560;
    public const double TrayMenuWidth = 252;
    public const double ActionWidth = 248;
    public const double ActionRowHeight = 26;
    public const double ToastWidth = 360;
    public const double IconSize = 24;
    public const int HistoryLimitMax = 100_000;
    public const int MaxImageBytes = Yank.Core.YankDatabase.MaxImageBytes;
    public const long MaxDecodedImageBytes = 256L * 1024 * 1024;
    public const int IconCacheLimit = 512;
    public const int DarkChannelSum = 384;
    public const int ClipboardSuppressMilliseconds = 400;
    public const int DeactivateGraceMilliseconds = 250;
    public const int SyncDelayMilliseconds = 2000;
    public const int SyncPeriodSeconds = 30;
    public const int PairingPollMilliseconds = 1000;
    public const int HudMilliseconds = 4000;
    public const int UndoMilliseconds = 10_000;
    public const int HoldConfirmMilliseconds = 900;
    public const int TrayDipMilliseconds = MotionDuration.Quick;
    public const int TrayDipPixels = 2;
    public const int EmptyRecent = 8;
    public const int EmptySaved = 6;
    public const int GroupCap = 8;
    public const int SequenceCount = 5;
    public const int TitleLimit = 80;
    public const int FileScanCap = 5000;
    public const int FileScanDepth = 4;
    public const uint Windows11Build = 22000;
}

internal static class Theme
{
    public static readonly SolidColorBrush Ink = Make(29, 29, 31);
    public static readonly SolidColorBrush Secondary = Make(107, 107, 112);
    public static readonly SolidColorBrush Amber = new(Accents.Amber.Fill);
    public static readonly SolidColorBrush AccentInk = new(Accents.Amber.LightInk);
    public static readonly SolidColorBrush Arrow = new(Accents.Amber.LightInk);
    public static readonly SolidColorBrush OnAmber = new(Accents.Amber.OnAccent);
    public static readonly SolidColorBrush Danger = Make(194, 55, 31);
    public static readonly SolidColorBrush Success = Make(37, 112, 74);
    public static readonly SolidColorBrush Selection = new(Color.FromArgb(13, 0, 0, 0));
    public static readonly SolidColorBrush Rule = new(Color.FromArgb(23, 0, 0, 0));
    public static readonly SolidColorBrush Surface = Make(245, 245, 247);
    public static readonly SolidColorBrush Panel = Make(249, 249, 249);
    public static readonly SolidColorBrush Group = new(Color.FromArgb(20, 0, 0, 0));
    public static readonly SolidColorBrush KeyFill = new(Color.FromArgb(20, 0, 0, 0));
    public static readonly SolidColorBrush Transparent = new(Color.FromArgb(0, 0, 0, 0));
    public static readonly FontFamily Sans = new("Segoe UI Variable Text");
    public static readonly FontFamily Mono = new("Cascadia Mono, Consolas");
    public static readonly FontFamily Icons = new("Segoe Fluent Icons, Segoe MDL2 Assets");
    public static bool Dark { get; private set; }
    public static AccentSpec Accent { get; } = Accents.Amber;
    public static event Action? Changed;

    public static void Apply(bool dark)
    {
        Dark = dark;
        Ink.Color = dark ? Rgb(242, 242, 244) : Rgb(29, 29, 31);
        Secondary.Color = dark ? Rgb(161, 161, 166) : Rgb(107, 107, 112);
        Amber.Color = Accent.Fill;
        AccentInk.Color = dark ? Accent.DarkInk : Accent.LightInk;
        Arrow.Color = dark ? Accent.DarkInk : Accent.LightInk;
        OnAmber.Color = Accent.OnAccent;
        Danger.Color = dark ? Rgb(255, 107, 90) : Rgb(194, 52, 44);
        Success.Color = dark ? Rgb(72, 187, 120) : Rgb(30, 127, 69);
        Selection.Color = dark ? Color.FromArgb(15, 255, 255, 255) : Color.FromArgb(13, 0, 0, 0);
        Rule.Color = dark ? Color.FromArgb(26, 255, 255, 255) : Color.FromArgb(23, 0, 0, 0);
        Surface.Color = dark ? Rgb(22, 22, 24) : Rgb(245, 245, 247);
        Panel.Color = dark ? Rgb(35, 35, 37) : Rgb(249, 249, 249);
        Group.Color = dark ? Color.FromArgb(26, 255, 255, 255) : Color.FromArgb(20, 0, 0, 0);
        KeyFill.Color = dark ? Color.FromArgb(26, 255, 255, 255) : Color.FromArgb(20, 0, 0, 0);
        Changed?.Invoke();
    }

    private static SolidColorBrush Make(byte r, byte g, byte b) => new(Rgb(r, g, b));
    private static Color Rgb(byte r, byte g, byte b) => Color.FromArgb(255, r, g, b);
}

internal static class Motion
{
    public const double FrameSeconds = 1.0 / 60.0;
    public const double Stiffness = 340;
    public const double Damping = 30;
    public const double Settle = 0.35;
    public const int OpenMilliseconds = MotionDuration.Quick;
    public const int CloseMilliseconds = MotionDuration.Instant;
    public const int RowStaggerMilliseconds = 18;
    public const int StaggeredRows = 12;
    public const double RowOffset = Space.Md;
    public static bool Effects { get; private set; } = true;

    public static void Refresh()
    {
        try
        {
            Effects = new global::Windows.UI.ViewManagement.UISettings().AnimationsEnabled;
        }
        catch (Exception ex)
        {
            Log.Write("Animation", ex);
            Effects = true;
        }
    }
}

internal sealed class Spring
{
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromSeconds(Motion.FrameSeconds) };
    private double _value;
    private double _velocity;
    private double _target;
    private bool _started;

    public Spring(double value)
    {
        _value = value;
        _target = value;
        _timer.Tick += (_, _) => Step();
    }

    public double Value => _value;
    public event Action<double>? Changed;

    public void MoveTo(double target)
    {
        _target = target;
        if (!Motion.Effects)
        {
            _value = target;
            _velocity = 0;
            _timer.Stop();
            Changed?.Invoke(_value);
            return;
        }

        if (!_started || !_timer.IsEnabled)
        {
            _started = true;
            _timer.Start();
        }
    }

    public void Snap()
    {
        _timer.Stop();
        _value = _target;
        _velocity = 0;
        Changed?.Invoke(_value);
    }

    private void Step()
    {
        var displacement = _target - _value;
        var acceleration = Motion.Stiffness * displacement - Motion.Damping * _velocity;
        _velocity += acceleration * Motion.FrameSeconds;
        _value += _velocity * Motion.FrameSeconds;
        if (Math.Abs(displacement) < Motion.Settle && Math.Abs(_velocity) < Motion.Settle)
        {
            _value = _target;
            _velocity = 0;
            _timer.Stop();
        }

        Changed?.Invoke(_value);
    }
}

internal static class Widgets
{
    public static TextBlock Text(string value, double size, bool secondary = false, bool semibold = false)
    {
        return new TextBlock
        {
            Text = value,
            FontFamily = Theme.Sans,
            FontSize = size,
            FontWeight = semibold ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
            Foreground = secondary ? Theme.Secondary : Theme.Ink,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.NoWrap,
        };
    }

    public static Border Cap(string label)
    {
        return new Border
        {
            Child = Text(label, TypeScale.Caption),
            Padding = new Thickness(Space.Xs, 0, Space.Xs, 0),
            MinWidth = Metrics.KeyCapSize,
            Height = Metrics.KeyCapSize,
            CornerRadius = new CornerRadius(Radius.Xs),
            Background = Theme.KeyFill,
            VerticalAlignment = VerticalAlignment.Center,
        };
    }

    public static StackPanel Caps(string gesture)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Xxs, VerticalAlignment = VerticalAlignment.Center };
        foreach (var part in gesture.Split('+', StringSplitOptions.RemoveEmptyEntries))
        {
            row.Children.Add(Cap(part));
        }

        return row;
    }

    public static Button Primary(string label)
    {
        var caption = Text(label, TypeScale.Body, semibold: true);
        caption.Foreground = Theme.OnAmber;
        return new Button
        {
            Content = caption,
            Background = Theme.Amber,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Radius.Xs),
            Padding = new Thickness(Space.Xl, 0, Space.Xl, 0),
            Height = Metrics.ControlHeight,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
    }

    public static Button Quiet(string label)
    {
        return new Button
        {
            Content = Text(label, TypeScale.Body),
            Background = Theme.Group,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Radius.Xs),
            Padding = new Thickness(Space.Xl, 0, Space.Xl, 0),
            Height = Metrics.ControlHeight,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
    }

    public static StackPanel HoldConfirm(string label, Action onConfirmed)
    {
        var fill = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(64, 0, 0, 0)),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Stretch,
            Width = 0,
            IsHitTestVisible = false,
        };
        var caption = Text(label, TypeScale.Input, semibold: true);
        caption.Foreground = Theme.OnAmber;
        caption.HorizontalAlignment = HorizontalAlignment.Center;
        caption.Margin = new Thickness(Space.Xl, Space.Sm, Space.Xl, Space.Sm);

        var inner = new Grid { MinWidth = 128, MinHeight = 36 };
        inner.Children.Add(fill);
        inner.Children.Add(caption);

        var button = new Button
        {
            Content = inner,
            Background = Theme.Amber,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Radius.Md),
            Padding = new Thickness(0),
            HorizontalAlignment = HorizontalAlignment.Left,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch,
        };
        AutomationProperties.SetName(button, label);
        AutomationProperties.SetHelpText(button, "Hold for 0.9 seconds to confirm");

        var hint = Text("Hold", TypeScale.Caption, secondary: true);
        hint.HorizontalAlignment = HorizontalAlignment.Center;

        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(16) };
        long startedAt = 0;
        var holding = false;
        var fired = false;

        void StartHold()
        {
            if (fired || holding)
            {
                return;
            }

            holding = true;
            startedAt = Environment.TickCount64;
            timer.Start();
        }

        void CancelHold()
        {
            if (fired)
            {
                return;
            }

            var wasHolding = holding;
            holding = false;
            timer.Stop();
            fill.Width = 0;
            if (wasHolding)
            {
                hint.Text = "Hold to confirm";
            }
        }

        timer.Tick += (_, _) =>
        {
            var elapsed = Environment.TickCount64 - startedAt;
            var frac = Math.Clamp(elapsed / (double)Metrics.HoldConfirmMilliseconds, 0, 1);
            var fullWidth = inner.ActualWidth > 0 ? inner.ActualWidth : 128;
            fill.Width = Motion.Effects ? fullWidth * frac : (frac >= 1 ? fullWidth : fullWidth * 0.35);
            if (frac >= 1)
            {
                fired = true;
                holding = false;
                timer.Stop();
                button.IsEnabled = false;
                hint.Text = "Saved";
                onConfirmed();
            }
        };

        button.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) => StartHold()), handledEventsToo: true);
        button.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, _) => CancelHold()), handledEventsToo: true);
        button.PointerCanceled += (_, _) => CancelHold();
        button.PointerCaptureLost += (_, _) => CancelHold();
        button.PreviewKeyDown += (_, args) =>
        {
            if (args.Key is VirtualKey.Space or VirtualKey.Enter)
            {
                args.Handled = true;
                StartHold();
            }
        };
        button.PreviewKeyUp += (_, args) =>
        {
            if (args.Key is VirtualKey.Space or VirtualKey.Enter)
            {
                args.Handled = true;
                CancelHold();
            }
        };

        var stack = new StackPanel { Spacing = Space.Xxs, HorizontalAlignment = HorizontalAlignment.Left };
        stack.Children.Add(button);
        stack.Children.Add(hint);
        return stack;
    }

    public static Border QrCode(string payload, double size)
    {
        var canvas = new Canvas { Width = size, Height = size };
        try
        {
            using var generator = new QRCodeGenerator();
            var matrix = generator.CreateQrCode(payload, QRCodeGenerator.ECCLevel.M).ModuleMatrix;
            var modules = matrix.Count;
            var cell = size / modules;
            var ink = new SolidColorBrush(Color.FromArgb(255, 26, 25, 22));
            for (var y = 0; y < modules; y++)
            {
                var x = 0;
                while (x < modules)
                {
                    if (!matrix[y][x])
                    {
                        x++;
                        continue;
                    }

                    var start = x;
                    while (x < modules && matrix[y][x])
                    {
                        x++;
                    }

                    var rect = new Rectangle
                    {
                        Fill = ink,
                        Width = Math.Ceiling((x - start) * cell),
                        Height = Math.Ceiling(cell),
                    };
                    Canvas.SetLeft(rect, start * cell);
                    Canvas.SetTop(rect, y * cell);
                    canvas.Children.Add(rect);
                }
            }
        }
        catch (Exception ex)
        {
            Log.Write("QR", ex);
        }

        var frame = new Border
        {
            Width = size,
            Height = size,
            Background = new SolidColorBrush(Color.FromArgb(255, 255, 255, 255)),
            CornerRadius = new CornerRadius(Radius.Md),
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = canvas,
        };
        AutomationProperties.SetName(frame, "Pairing QR code");
        return frame;
    }

    public static string FormatGroupedCode(string code, int groupsPerLine)
    {
        var groups = code.Split('-', StringSplitOptions.RemoveEmptyEntries);
        if (groups.Length <= groupsPerLine || groupsPerLine <= 0)
        {
            return code;
        }

        var lines = new List<string>();
        for (var i = 0; i < groups.Length; i += groupsPerLine)
        {
            var count = Math.Min(groupsPerLine, groups.Length - i);
            lines.Add(string.Join('-', groups, i, count));
        }

        return string.Join('\n', lines);
    }

    public static (long Remaining, string Formatted) FormatCountdown(long expiresUnix, long nowUnix)
    {
        var remaining = Math.Max(0L, expiresUnix - nowUnix);
        return (remaining, $"{remaining / 60}:{remaining % 60:00}");
    }

    public static FrameworkElement Brand(double size)
    {
        if (File.Exists(Paths.IconFile))
        {
            return new Image
            {
                Width = size,
                Height = size,
                Source = new BitmapImage(new Uri(Paths.IconFile)),
                Stretch = Stretch.Uniform,
            };
        }

        var plate = new Border
        {
            Width = size * 0.72,
            Height = size * 0.72,
            CornerRadius = new CornerRadius(size * 0.14),
            BorderBrush = Theme.Ink,
            BorderThickness = new Thickness(1.4),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(size * 0.04),
        };
        var arrow = new Microsoft.UI.Xaml.Shapes.Path
        {
            Stroke = Theme.Arrow,
            StrokeThickness = 1.6,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(size * 0.18, size * 0.42, 0, 0),
            Data = new LineGeometry { StartPoint = new Point(0, size * 0.28), EndPoint = new Point(size * 0.28, 0) },
        };
        var grid = new Grid { Width = size, Height = size };
        grid.Children.Add(plate);
        grid.Children.Add(arrow);
        return grid;
    }
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Foundation;
using Windows.UI;

namespace Yank.Windows;

internal static class Metrics
{
    public const double LauncherWidth = 680;
    public const double FieldHeight = 52;
    public const double RowHeight = 40;
    public const double FooterHeight = 40;
    public const double SectionHeight = 24;
    public const double Corner = 9;
    public const double ClipboardWidth = 400;
    public const double CaretGapBelow = 6;
    public const double CaretGapLeft = 8;
    public const double SettingsWidth = 740;
    public const double SettingsHeight = 480;
    public const double SidebarWidth = 200;
    public const double WelcomeWidth = 520;
    public const double WelcomeHeight = 392;
    public const double LauncherTopFraction = 0.22;
    public const double MaxLauncherHeight = 560;
    public const double TrayMenuWidth = 252;
    public const double ActionWidth = 280;
    public const double ActionRowHeight = 32;
    public const double ToastWidth = 360;
    public const double IconSize = 24;
    public const int HistoryDefault = Yank.Core.YankDatabase.DefaultHistoryLimit;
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
    public const int TrayDipMilliseconds = 140;
    public const int TrayDipPixels = 2;
    public const int EmptySuggestions = 5;
    public const int EmptyApps = 8;
    public const int GroupCap = 8;
    public const int EmojiCap = 12;
    public const int SequenceCount = 5;
    public const int TitleLimit = 80;
    public const int FileScanCap = 5000;
    public const int FileScanDepth = 4;
    public const int BindIdBase = 10;
    public const uint Windows11Build = 22000;
}

internal static class Theme
{
    public static readonly SolidColorBrush Ink = Make(27, 27, 27);
    public static readonly SolidColorBrush Secondary = Make(83, 83, 83);
    public static readonly SolidColorBrush Amber = Make(251, 191, 36);
    public static readonly SolidColorBrush AccentInk = Make(130, 99, 18);
    public static readonly SolidColorBrush Arrow = Make(130, 99, 18);
    public static readonly SolidColorBrush OnAmber = Make(26, 25, 22);
    public static readonly SolidColorBrush Danger = Make(196, 43, 28);
    public static readonly SolidColorBrush Selection = new(Color.FromArgb(13, 0, 0, 0));
    public static readonly SolidColorBrush Rule = new(Color.FromArgb(26, 0, 0, 0));
    public static readonly SolidColorBrush Panel = new(Color.FromArgb(204, 243, 243, 243));
    public static readonly SolidColorBrush Group = new(Color.FromArgb(16, 0, 0, 0));
    public static readonly SolidColorBrush KeyFill = new(Color.FromArgb(153, 255, 255, 255));
    public static readonly SolidColorBrush KeyBorder = new(Color.FromArgb(36, 0, 0, 0));
    public static readonly SolidColorBrush Transparent = new(Color.FromArgb(0, 0, 0, 0));
    public static readonly FontFamily Sans = new("Segoe UI Variable Text");
    public static readonly FontFamily Serif = new("Georgia");
    public static bool Dark { get; private set; }
    public static event Action? Changed;

    public static void Apply(bool dark)
    {
        Dark = dark;
        Ink.Color = dark ? Rgb(243, 243, 243) : Rgb(27, 27, 27);
        Secondary.Color = dark ? Rgb(196, 196, 196) : Rgb(83, 83, 83);
        AccentInk.Color = dark ? Rgb(251, 191, 36) : Rgb(130, 99, 18);
        Arrow.Color = dark ? Rgb(251, 191, 36) : Rgb(130, 99, 18);
        Danger.Color = dark ? Rgb(255, 107, 90) : Rgb(196, 43, 28);
        Selection.Color = dark ? Color.FromArgb(20, 255, 255, 255) : Color.FromArgb(13, 0, 0, 0);
        Rule.Color = dark ? Color.FromArgb(31, 255, 255, 255) : Color.FromArgb(26, 0, 0, 0);
        Panel.Color = dark ? Color.FromArgb(210, 32, 32, 32) : Color.FromArgb(204, 243, 243, 243);
        Group.Color = dark ? Color.FromArgb(24, 255, 255, 255) : Color.FromArgb(16, 0, 0, 0);
        KeyFill.Color = dark ? Color.FromArgb(40, 255, 255, 255) : Color.FromArgb(153, 255, 255, 255);
        KeyBorder.Color = dark ? Color.FromArgb(48, 255, 255, 255) : Color.FromArgb(36, 0, 0, 0);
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
    public const int OpenMilliseconds = 160;
    public const int CloseMilliseconds = 120;
    public const int RowStaggerMilliseconds = 18;
    public const int StaggeredRows = 12;
    public const double RowOffset = 8;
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
            Child = Text(label, 12, secondary: true),
            Padding = new Thickness(6, 2, 6, 2),
            CornerRadius = new CornerRadius(4),
            BorderBrush = Theme.KeyBorder,
            BorderThickness = new Thickness(1),
            Background = Theme.KeyFill,
            VerticalAlignment = VerticalAlignment.Center,
            RenderTransform = new ScaleTransform { ScaleX = 1, ScaleY = 1 },
            RenderTransformOrigin = new Point(0.5, 0.5),
        };
    }

    public static void Press(Border cap)
    {
        if (!Motion.Effects || cap.RenderTransform is not ScaleTransform scale)
        {
            return;
        }

        scale.ScaleX = 0.94;
        scale.ScaleY = 0.94;
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(90) };
        timer.Tick += (_, _) =>
        {
            scale.ScaleX = 1;
            scale.ScaleY = 1;
            timer.Stop();
        };
        timer.Start();
    }

    public static StackPanel Caps(string gesture)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        foreach (var part in gesture.Split('+', StringSplitOptions.RemoveEmptyEntries))
        {
            row.Children.Add(Cap(part));
        }

        return row;
    }

    public static Button Primary(string label)
    {
        var caption = Text(label, 14);
        caption.Foreground = Theme.OnAmber;
        return new Button
        {
            Content = caption,
            Background = Theme.Amber,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Metrics.Corner),
            Padding = new Thickness(16, 6, 16, 6),
            MinHeight = 32,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
    }

    public static Button Quiet(string label)
    {
        return new Button
        {
            Content = Text(label, 14),
            Background = Theme.Transparent,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Metrics.Corner),
            Padding = new Thickness(8, 6, 8, 6),
            MinHeight = 32,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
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

    public static StackPanel Wordmark(double size)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(new TextBlock
        {
            Text = "Yank",
            FontFamily = Theme.Serif,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            FontSize = size,
            Foreground = Theme.Ink,
        });
        row.Children.Add(new TextBlock
        {
            Text = ".",
            FontFamily = Theme.Serif,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            FontSize = size,
            Foreground = Theme.AccentInk,
        });
        return row;
    }
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using System.Numerics;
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
    public const double Block = 28;
    public const double Identity = 22;
    public const double Card = 18;
    public const double Field = 14;
    public const double Inset = 12;
    public const double Tile = 14;
    public const double Key = 8;
    public const double Swatch = 6;
    public const double Pill = 22;
}

internal static class TypeScale
{
    public const double Small = 13;
    public const double Body = 16;
    public const double Large = 22;
    public const double Heading = 28;
}

internal static class MotionDuration
{
    public const int Instant = 100;
    public const int Quick = 140;
    public const int State = 200;
    public const int Present = 240;
    public const int Navigation = 280;
}

internal static class Metrics
{
    public const double PanelWidth = 680;
    public const double FieldHeight = 64;
    public const double RowHeight = 56;
    public const double PanelRowHeight = 44;
    public const double PanelSectionHeight = 38;
    public const double PanelNoteHeight = 44;
    public const double PanelPadding = 8;
    public const double PanelChrome = FieldHeight + PanelPadding * 2;
    public const double PanelInset = 4;
    public const double PanelIconSize = 18;
    public const double SearchIconSize = 22;
    public const double KeyCapSize = 28;
    public const double EnterKeySize = 24;
    public const double MenuInset = 8;
    public const double ButtonHeight = 44;
    public const double SelectHeight = 36;
    public const double BannerHeight = 56;
    public const double DisabledOpacity = 0.45;
    public const double TileSize = 44;
    public const double TileMarkSize = 28;
    public const double NoticeTileSize = 20;
    public const double MenuBlockInset = 8;
    public const double SettingsWidth = 808;
    public const double SettingsHeight = 500;
    public const double SidebarWidth = 232;
    public const double WelcomeWidth = 648;
    public const double WelcomeHeight = 400;
    public const double PanelTopFraction = 0.22;
    public const double MaxPanelHeight = 640;
    public const double TrayMenuWidth = 252;
    public const double ActionWidth = 248;
    public const double ActionRowHeight = 44;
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
    private const double PlaceholderAlpha = 0.62;
    private const double WashAlpha = 0.10;

    public static readonly SolidColorBrush Canvas = Make(242, 238, 230);
    public static readonly SolidColorBrush Card = Make(255, 255, 255);
    public static readonly SolidColorBrush Ink = Make(20, 17, 15);
    public static readonly SolidColorBrush Secondary = Make(98, 91, 82);
    public static readonly SolidColorBrush Divider = Make(231, 225, 213);
    public static readonly SolidColorBrush Fill = Make(231, 225, 213);
    public static readonly SolidColorBrush ControlBorder = Make(132, 127, 117);
    public static readonly SolidColorBrush Danger = Make(164, 43, 24);
    public static readonly SolidColorBrush Ground = Make(4, 4, 68);
    public static readonly SolidColorBrush Highlight = Make(255, 155, 66);
    public static readonly SolidColorBrush OnHighlight = Make(20, 17, 15);
    public static readonly SolidColorBrush OnGround = Make(242, 238, 230);
    public static readonly SolidColorBrush OnGroundMuted = new(Color.FromArgb(Alpha(PlaceholderAlpha), 242, 238, 230));
    public static readonly SolidColorBrush Wash = new(Color.FromArgb(Alpha(WashAlpha), 255, 255, 255));
    public static readonly SolidColorBrush Transparent = new(Color.FromArgb(0, 0, 0, 0));
    public static readonly FontFamily Sans = new("ms-appx:///Assets/Fonts/DMSans/DMSans-Variable.ttf#DM Sans, Segoe UI Variable Text");
    public static readonly FontFamily Display = new("ms-appx:///Assets/Fonts/Bricolage/BricolageGrotesque-Variable.ttf#Bricolage Grotesque, Segoe UI Variable Display");
    public static readonly FontFamily Mono = new("Cascadia Mono, Consolas");
    public static readonly FontFamily Icons = new("Segoe Fluent Icons, Segoe MDL2 Assets");
    public static bool Dark { get; private set; }
    public static event Action? Changed;

    public static void Apply(bool dark)
    {
        Dark = dark;
        Canvas.Color = dark ? Rgb(27, 24, 21) : Rgb(242, 238, 230);
        Card.Color = dark ? Rgb(38, 34, 30) : Rgb(255, 255, 255);
        Ink.Color = dark ? Rgb(242, 238, 230) : Rgb(20, 17, 15);
        Secondary.Color = dark ? Rgb(168, 159, 147) : Rgb(98, 91, 82);
        Divider.Color = dark ? Color.FromArgb(Alpha(0.10), 242, 238, 230) : Rgb(231, 225, 213);
        Fill.Color = dark ? Color.FromArgb(Alpha(0.08), 242, 238, 230) : Rgb(231, 225, 213);
        ControlBorder.Color = dark ? Rgb(110, 103, 94) : Rgb(132, 127, 117);
        Danger.Color = dark ? Rgb(255, 107, 90) : Rgb(164, 43, 24);
        Changed?.Invoke();
    }

    private static byte Alpha(double opacity) => (byte)Math.Round(opacity * 255);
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

internal sealed class Switch : ToggleButton
{
    private const double TrackWidth = 44;
    private const double TrackHeight = 26;
    private const double KnobSize = 20;
    private const double KnobInset = 2;
    private static readonly string[] BackgroundKeys =
    [
        "ToggleButtonBackground",
        "ToggleButtonBackgroundPointerOver",
        "ToggleButtonBackgroundPressed",
        "ToggleButtonBackgroundDisabled",
        "ToggleButtonBackgroundChecked",
        "ToggleButtonBackgroundCheckedPointerOver",
        "ToggleButtonBackgroundCheckedPressed",
        "ToggleButtonBackgroundCheckedDisabled",
    ];

    private static readonly string[] BorderKeys =
    [
        "ToggleButtonBorderBrush",
        "ToggleButtonBorderBrushPointerOver",
        "ToggleButtonBorderBrushPressed",
        "ToggleButtonBorderBrushDisabled",
        "ToggleButtonBorderBrushChecked",
        "ToggleButtonBorderBrushCheckedPointerOver",
        "ToggleButtonBorderBrushCheckedPressed",
        "ToggleButtonBorderBrushCheckedDisabled",
    ];

    private readonly Border _track;
    private readonly Border _knob;

    public Switch(bool on)
    {
        _knob = new Border
        {
            Width = KnobSize,
            Height = KnobSize,
            CornerRadius = new CornerRadius(KnobSize / 2),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
        };
        _track = new Border
        {
            Width = TrackWidth,
            Height = TrackHeight,
            CornerRadius = new CornerRadius(TrackHeight / 2),
            BorderThickness = new Thickness(1),
            Child = _knob,
        };
        Content = _track;
        Padding = new Thickness(0);
        MinWidth = 0;
        MinHeight = 0;
        BorderThickness = new Thickness(0);
        Background = Theme.Transparent;
        foreach (var key in BackgroundKeys)
        {
            Resources[key] = Theme.Transparent;
        }

        foreach (var key in BorderKeys)
        {
            Resources[key] = Theme.Transparent;
        }

        IsChecked = on;
        Checked += (_, args) =>
        {
            Paint();
            Toggled?.Invoke(this, args);
        };
        Unchecked += (_, args) =>
        {
            Paint();
            Toggled?.Invoke(this, args);
        };
        IsEnabledChanged += (_, _) => Paint();
        Paint();
    }

    public event RoutedEventHandler? Toggled;

    public bool IsOn => IsChecked == true;

    private void Paint()
    {
        var on = IsOn;
        if (on)
        {
            _track.Background = Theme.Dark ? Theme.Highlight : Theme.Ground;
            _track.BorderBrush = Theme.Transparent;
            _knob.Background = Theme.Dark ? Theme.OnHighlight : Theme.Highlight;
        }
        else
        {
            _track.Background = Theme.Fill;
            _track.BorderBrush = Theme.ControlBorder;
            _knob.Background = Theme.Card;
        }

        _knob.Margin = new Thickness(on ? TrackWidth - 2 - KnobSize - KnobInset : KnobInset, 0, 0, 0);
        Opacity = IsEnabled ? 1 : Metrics.DisabledOpacity;
    }
}

internal static class Widgets
{
    private const int SectionSpacing = 80;
    private const int DisplaySpacing = -30;
    private const int HeadingSpacing = -20;
    private const double MutedKeyOpacity = 0.2;
    private const float CardElevation = 8;
    private static readonly string[] ButtonStates = ["", "PointerOver", "Pressed", "Disabled"];
    private static readonly string[] FieldStates = ["", "PointerOver", "Focused", "Disabled"];

    public static readonly ThemeShadow CardShadow = new();

    public static void Elevate(UIElement card)
    {
        card.Shadow = CardShadow;
        card.Translation = new Vector3(0, 0, CardElevation);
    }

    public static TextBlock Text(string value, double size, bool secondary = false, bool strong = false)
    {
        return new TextBlock
        {
            Text = value,
            FontFamily = Theme.Sans,
            FontSize = size,
            FontWeight = strong ? Microsoft.UI.Text.FontWeights.Bold : Microsoft.UI.Text.FontWeights.Normal,
            Foreground = secondary ? Theme.Secondary : Theme.Ink,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.NoWrap,
        };
    }

    public static TextBlock Heading(string value, double size, bool display = false)
    {
        var heading = Text(value, size);
        heading.FontFamily = Theme.Display;
        heading.FontWeight = display ? Microsoft.UI.Text.FontWeights.ExtraBold : Microsoft.UI.Text.FontWeights.Bold;
        heading.CharacterSpacing = display ? DisplaySpacing : HeadingSpacing;
        return heading;
    }

    public static TextBlock Section(string value)
    {
        var label = Text(value.ToUpperInvariant(), TypeScale.Small, secondary: true, strong: true);
        label.CharacterSpacing = SectionSpacing;
        return label;
    }

    public static Border Cap(string label)
    {
        return new Border
        {
            Child = Text(label, TypeScale.Small, strong: true),
            Padding = new Thickness(Space.Lg - Space.Xxs, 0, Space.Lg - Space.Xxs, 0),
            MinWidth = Metrics.KeyCapSize,
            Height = Metrics.KeyCapSize,
            CornerRadius = new CornerRadius(Radius.Key),
            Background = Theme.Fill,
            VerticalAlignment = VerticalAlignment.Center,
        };
    }

    public static Border EnterKey(bool onHighlight)
    {
        var glyph = Text("↵", TypeScale.Small, strong: true);
        glyph.Foreground = onHighlight ? Theme.Highlight : Theme.OnGround;
        glyph.HorizontalAlignment = HorizontalAlignment.Center;
        return new Border
        {
            Child = glyph,
            MinWidth = Metrics.EnterKeySize,
            Height = Metrics.EnterKeySize,
            CornerRadius = new CornerRadius(Radius.Key),
            Background = Theme.OnHighlight,
            VerticalAlignment = VerticalAlignment.Center,
        };
    }

    public static StackPanel Caps(string gesture)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Sm, VerticalAlignment = VerticalAlignment.Center };
        foreach (var part in gesture.Split('+', StringSplitOptions.RemoveEmptyEntries))
        {
            row.Children.Add(Cap(part));
        }

        return row;
    }

    public static Border MutedRule(double height)
    {
        return new Border
        {
            Width = 1,
            Height = height,
            Background = Theme.OnHighlight,
            Opacity = MutedKeyOpacity,
            VerticalAlignment = VerticalAlignment.Center,
        };
    }

    public static void Flatten(Button button, Brush fill, Brush? hover = null)
    {
        var pointer = hover ?? fill;
        foreach (var state in ButtonStates)
        {
            var brush = state is "PointerOver" or "Pressed" ? pointer : fill;
            button.Resources["ButtonBackground" + state] = brush;
            button.Resources["ButtonBorderBrush" + state] = button.BorderBrush ?? Theme.Transparent;
        }
    }

    public static void Bare(TextBox box, Brush foreground, Brush placeholder)
    {
        box.Foreground = foreground;
        box.PlaceholderForeground = placeholder;
        box.Background = Theme.Transparent;
        box.BorderThickness = new Thickness(0);
        foreach (var state in FieldStates)
        {
            box.Resources["TextControlBackground" + state] = Theme.Transparent;
            box.Resources["TextControlBorderBrush" + state] = Theme.Transparent;
            box.Resources["TextControlForeground" + state] = foreground;
            box.Resources["TextControlPlaceholderForeground" + state] = placeholder;
        }
    }

    public static void Boxed(TextBox box)
    {
        box.Background = Theme.Card;
        box.BorderBrush = Theme.ControlBorder;
        box.BorderThickness = new Thickness(1);
        box.CornerRadius = new CornerRadius(Radius.Field);
    }

    public static ComboBox Select(ComboBox box)
    {
        StyleSelect(box);
        return box;
    }

    public static TimePicker Select(TimePicker picker)
    {
        StyleSelect(picker);
        return picker;
    }

    private static void StyleSelect(Control control)
    {
        control.Height = Metrics.SelectHeight;
        control.CornerRadius = new CornerRadius(Metrics.SelectHeight / 2);
        control.Background = Theme.Card;
        control.BorderBrush = Theme.ControlBorder;
        control.BorderThickness = new Thickness(1);
        control.FontFamily = Theme.Sans;
        control.FontSize = TypeScale.Body;
    }

    public static Border Tile(double size)
    {
        var markSize = size * Metrics.TileMarkSize / Metrics.TileSize;
        var tile = new Border
        {
            Width = size,
            Height = size,
            CornerRadius = new CornerRadius(size * Radius.Tile / Metrics.TileSize),
            Background = Theme.Highlight,
            Child = new Image
            {
                Width = markSize,
                Height = markSize,
                Source = Mark.Bitmap(Mark.TileSize, Theme.Ground.Color),
                Stretch = Stretch.Uniform,
            },
        };
        AutomationProperties.SetAccessibilityView(tile, AccessibilityView.Raw);
        return tile;
    }

    public static Button Primary(string label) => Pill(label, Theme.Ink, Theme.Canvas, null);

    public static Button Quiet(string label) => Pill(label, Theme.Card, Theme.Ink, Theme.ControlBorder);

    private static Button Pill(string label, Brush fill, Brush ink, Brush? ring)
    {
        var caption = Text(label, TypeScale.Body, strong: true);
        caption.Foreground = ink;
        var button = new Button
        {
            Content = caption,
            Background = fill,
            BorderBrush = ring ?? Theme.Transparent,
            BorderThickness = new Thickness(ring is null ? 0 : 1),
            CornerRadius = new CornerRadius(Radius.Pill),
            Padding = new Thickness(Space.Xxl, 0, Space.Xxl, 0),
            Height = Metrics.ButtonHeight,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        Flatten(button, fill);
        button.IsEnabledChanged += (_, _) => button.Opacity = button.IsEnabled ? 1 : Metrics.DisabledOpacity;
        return button;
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
        var caption = Text(label, TypeScale.Body, strong: true);
        caption.Foreground = Theme.OnHighlight;
        caption.HorizontalAlignment = HorizontalAlignment.Center;
        caption.Margin = new Thickness(Space.Xl, Space.Sm, Space.Xl, Space.Sm);

        var inner = new Grid { MinWidth = 128, MinHeight = Metrics.ButtonHeight };
        inner.Children.Add(fill);
        inner.Children.Add(caption);

        var button = new Button
        {
            Content = inner,
            Background = Theme.Highlight,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Radius.Pill),
            Padding = new Thickness(0),
            HorizontalAlignment = HorizontalAlignment.Left,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch,
        };
        Flatten(button, Theme.Highlight);
        AutomationProperties.SetName(button, label);
        AutomationProperties.SetHelpText(button, "Hold for 0.9 seconds to confirm");

        var hint = Text("Hold", TypeScale.Small, secondary: true);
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
            CornerRadius = new CornerRadius(Radius.Inset),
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
}

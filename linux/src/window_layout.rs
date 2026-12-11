// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Moving the window that was in front when Yank opened, on X11 only. Wayland has no way to move another app's
//! window, so there the commands are not offered. The geometry follows `LauncherWindowPlacement.swift`.
//!
//! The window is found with `xprop` and moved with `wmctrl`, both run as separate programs.

use gtk4::gdk;
use gtk4::prelude::*;
use std::sync::OnceLock;
use tokio::process::Command;

const XPROP: &str = "xprop";
const WMCTRL: &str = "wmctrl";
const THIRDS_PER_DISPLAY: i32 = 3;
const NO_WINDOW: &str = "0x0";
/// `wmctrl -e` takes a gravity first; 0 means the window's own.
const DEFAULT_GRAVITY: i32 = 0;
pub const NO_WINDOW_TO_MOVE: &str = "There is no window to move";
pub const MOVE_FAILED: &str = "Could not move the window";
pub const NOTHING_TO_RESTORE: &str = "Nothing to restore";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Placement {
    LeftHalf,
    RightHalf,
    TopHalf,
    BottomHalf,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    /// Thirds run along the display's long side. On a display taller than wide, left, centre and right are the
    /// top, middle and bottom.
    LeftThird,
    CentreThird,
    RightThird,
    LeftTwoThirds,
    RightTwoThirds,
    Maximise,
    Centre,
    NextDisplay,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

impl Rect {
    fn max_x(self) -> i32 {
        self.x + self.width
    }

    fn max_y(self) -> i32 {
        self.y + self.height
    }

    fn intersection(self, other: Rect) -> Option<Rect> {
        let x = self.x.max(other.x);
        let y = self.y.max(other.y);
        let width = self.max_x().min(other.max_x()) - x;
        let height = self.max_y().min(other.max_y()) - y;
        (width > 0 && height > 0).then_some(Rect { x, y, width, height })
    }

    fn landscape(self) -> bool {
        self.width >= self.height
    }

    /// The area it shares with `other`, in square pixels.
    fn overlap_area(self, other: Rect) -> i64 {
        self.intersection(other)
            .map_or(0, |shared| i64::from(shared.width) * i64::from(shared.height))
    }

    /// Squared distance from the middle of this rectangle to the nearest point of `other`.
    fn distance_squared_to(self, other: Rect) -> i64 {
        let mid_x = self.x + self.width / 2;
        let mid_y = self.y + self.height / 2;
        let dx = (other.x - mid_x).max(mid_x - other.max_x()).max(0);
        let dy = (other.y - mid_y).max(mid_y - other.max_y()).max(0);
        i64::from(dx) * i64::from(dx) + i64::from(dy) * i64::from(dy)
    }
}

impl Placement {
    /// The command id every platform spells the same way (docs/planning/feature-contracts.md).
    pub fn id(self) -> &'static str {
        match self {
            Self::LeftHalf => "leftHalf",
            Self::RightHalf => "rightHalf",
            Self::TopHalf => "topHalf",
            Self::BottomHalf => "bottomHalf",
            Self::TopLeft => "topLeft",
            Self::TopRight => "topRight",
            Self::BottomLeft => "bottomLeft",
            Self::BottomRight => "bottomRight",
            Self::LeftThird => "leftThird",
            Self::CentreThird => "centerThird",
            Self::RightThird => "rightThird",
            Self::LeftTwoThirds => "leftTwoThirds",
            Self::RightTwoThirds => "rightTwoThirds",
            Self::Maximise => "maximize",
            Self::Centre => "center",
            Self::NextDisplay => "nextDisplay",
        }
    }

    /// Where the window goes, as a rectangle of the screen it is on or, for `NextDisplay`, of the next screen.
    /// `None` when there is no next screen to move to.
    fn target_frame(self, screen: Rect, next_screen: Option<Rect>, window: Rect) -> Option<Rect> {
        if self == Self::NextDisplay {
            let next = next_screen?;
            let size = size_to_fit(window, next);
            return Some(fit(
                next.x + (window.x - screen.x),
                next.y + (window.y - screen.y),
                size,
                next,
            ));
        }
        let region = self.region(screen);
        let (width, height) = if self == Self::Centre {
            size_to_fit(window, screen)
        } else {
            (region.width, region.height)
        };
        let landscape = screen.landscape();
        let x = match self {
            Self::RightHalf | Self::TopRight | Self::BottomRight => region.max_x() - width,
            Self::RightThird | Self::RightTwoThirds if landscape => region.max_x() - width,
            Self::Centre => region.x + region.width / 2 - width / 2,
            _ => region.x,
        };
        let y = match self {
            Self::BottomHalf | Self::BottomLeft | Self::BottomRight => region.max_y() - height,
            Self::RightThird | Self::RightTwoThirds if !landscape => region.max_y() - height,
            Self::Centre => region.y + region.height / 2 - height / 2,
            _ => region.y,
        };
        Some(fit(x, y, (width, height), screen))
    }

    fn region(self, screen: Rect) -> Rect {
        let half_width = screen.width / 2;
        let half_height = screen.height / 2;
        let left = Rect { width: half_width, ..screen };
        let right = Rect {
            x: screen.x + half_width,
            width: screen.width - half_width,
            ..screen
        };
        let top = Rect { height: half_height, ..screen };
        let bottom = Rect {
            y: screen.y + half_height,
            height: screen.height - half_height,
            ..screen
        };
        match self {
            Self::LeftHalf => left,
            Self::RightHalf => right,
            Self::TopHalf => top,
            Self::BottomHalf => bottom,
            Self::TopLeft => shared(left, top),
            Self::TopRight => shared(right, top),
            Self::BottomLeft => shared(left, bottom),
            Self::BottomRight => shared(right, bottom),
            Self::LeftThird => band(0, 1, screen),
            Self::CentreThird => band(1, 1, screen),
            Self::RightThird => band(2, 1, screen),
            Self::LeftTwoThirds => band(0, 2, screen),
            Self::RightTwoThirds => band(1, 2, screen),
            Self::Maximise | Self::Centre | Self::NextDisplay => screen,
        }
    }
}

/// Two regions of one screen always overlap, so this is only a way to say "where both halves meet".
fn shared(first: Rect, second: Rect) -> Rect {
    first.intersection(second).unwrap_or(first)
}

fn band(start_third: i32, count: i32, screen: Rect) -> Rect {
    if screen.landscape() {
        let third = screen.width / THIRDS_PER_DISPLAY;
        Rect {
            x: screen.x + start_third * third,
            width: count * third,
            ..screen
        }
    } else {
        let third = screen.height / THIRDS_PER_DISPLAY;
        Rect {
            y: screen.y + start_third * third,
            height: count * third,
            ..screen
        }
    }
}

fn size_to_fit(window: Rect, screen: Rect) -> (i32, i32) {
    (window.width.min(screen.width), window.height.min(screen.height))
}

fn fit(x: i32, y: i32, (width, height): (i32, i32), screen: Rect) -> Rect {
    Rect {
        x: x.min(screen.max_x() - width).max(screen.x),
        y: y.min(screen.max_y() - height).max(screen.y),
        width,
        height,
    }
}

/// The screen a window is mostly on; a window on none is given to the nearest.
fn screen_index(window: Rect, screens: &[Rect]) -> Option<usize> {
    let mut best: Option<(usize, i64, i64)> = None;
    for (index, screen) in screens.iter().enumerate() {
        let area = window.overlap_area(*screen);
        let distance = window.distance_squared_to(*screen);
        let better = best.is_none_or(|(_, best_area, best_distance)| {
            area > best_area || (area == best_area && distance < best_distance)
        });
        if better {
            best = Some((index, area, distance));
        }
    }
    best.map(|(index, _, _)| index)
}

/// Whether windows can be moved here: the session is X11 and `xprop` and `wmctrl` are installed.
pub fn available() -> bool {
    static AVAILABLE: OnceLock<bool> = OnceLock::new();
    *AVAILABLE.get_or_init(|| {
        let x11 = gdk::Display::default().is_some_and(|display| !display.backend().is_wayland());
        x11 && program_installed(XPROP) && program_installed(WMCTRL)
    })
}

fn program_installed(name: &str) -> bool {
    std::env::var_os("PATH").is_some_and(|paths| std::env::split_paths(&paths).any(|dir| dir.join(name).is_file()))
}

/// The usable area of each display in pixels, as `wmctrl` counts them, in the order the displays are listed.
/// Call on the interface thread. `work_area` keeps panels and docks out of it.
pub fn screens(work_area: Option<Rect>) -> Vec<Rect> {
    let Some(display) = gdk::Display::default() else {
        return Vec::new();
    };
    let monitors = display.monitors();
    (0..monitors.n_items())
        .filter_map(|index| monitors.item(index).and_downcast::<gdk::Monitor>())
        .filter_map(|monitor| {
            let scale = monitor.scale_factor();
            let geometry = monitor.geometry();
            let full = Rect {
                x: geometry.x() * scale,
                y: geometry.y() * scale,
                width: geometry.width() * scale,
                height: geometry.height() * scale,
            };
            match work_area {
                Some(area) => full.intersection(area),
                None => Some(full),
            }
        })
        .collect()
}

/// The window that has the focus, or `None` when no window does. It waits for the answer, so that Yank's own
/// window cannot take the focus first.
pub fn front_window() -> Option<String> {
    let output = match std::process::Command::new(XPROP)
        .args(["-root", "_NET_ACTIVE_WINDOW"])
        .output()
    {
        Ok(output) if output.status.success() => String::from_utf8_lossy(&output.stdout).into_owned(),
        Ok(output) => {
            eprintln!("yank: {XPROP} failed ({})", output.status);
            return None;
        }
        Err(err) => {
            eprintln!("yank: could not run {XPROP}: {err}");
            return None;
        }
    };
    output
        .split_whitespace()
        .rev()
        .find(|token| token.starts_with("0x"))
        .filter(|id| *id != NO_WINDOW)
        .map(str::to_string)
}

/// The area the desktop leaves for windows, from the window manager.
pub async fn work_area() -> Option<Rect> {
    let desktop = run(XPROP, &["-root", "_NET_CURRENT_DESKTOP"])
        .await
        .and_then(|text| numbers_after_equals(&text).first().copied())
        .unwrap_or(0);
    let areas = numbers_after_equals(&run(XPROP, &["-root", "_NET_WORKAREA"]).await?);
    let start = usize::try_from(desktop).ok()?.checked_mul(4)?;
    let values = areas.get(start..start + 4)?;
    Some(Rect {
        x: i32::try_from(values[0]).ok()?,
        y: i32::try_from(values[1]).ok()?,
        width: i32::try_from(values[2]).ok()?,
        height: i32::try_from(values[3]).ok()?,
    })
}

/// Moves `window` to `placement` and returns the frame it had before.
pub async fn place(window: &str, placement: Placement, screens: &[Rect]) -> Result<Rect, String> {
    let current = frame_of(window).await.ok_or_else(|| MOVE_FAILED.to_string())?;
    let index = screen_index(current, screens).ok_or_else(|| MOVE_FAILED.to_string())?;
    let next = (screens.len() > 1).then(|| screens[(index + 1) % screens.len()]);
    let target = placement
        .target_frame(screens[index], next, current)
        .ok_or_else(|| MOVE_FAILED.to_string())?;
    set_frame(window, target).await?;
    Ok(current)
}

/// Puts `window` back to `frame`.
pub async fn restore(window: &str, frame: Rect) -> Result<(), String> {
    set_frame(window, frame).await
}

/// The size of a window's title bar and borders: left, right, top, bottom.
async fn frame_extents(window: &str) -> [i32; 4] {
    let Some(text) = run(XPROP, &["-id", window, "_NET_FRAME_EXTENTS"]).await else {
        return [0; 4];
    };
    let numbers = numbers_after_equals(&text);
    match numbers.as_slice() {
        [left, right, top, bottom] => [*left, *right, *top, *bottom].map(|value| i32::try_from(value).unwrap_or(0)),
        _ => [0; 4],
    }
}

/// The window with its title bar and borders, in pixels from the corner of the desktop.
async fn frame_of(window: &str) -> Option<Rect> {
    let wanted = parse_window_id(window)?;
    let listing = run(WMCTRL, &["-lG"]).await?;
    let client = listing.lines().find_map(|line| {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if parse_window_id(fields.first()?)? != wanted {
            return None;
        }
        Some(Rect {
            x: fields.get(2)?.parse().ok()?,
            y: fields.get(3)?.parse().ok()?,
            width: fields.get(4)?.parse().ok()?,
            height: fields.get(5)?.parse().ok()?,
        })
    })?;
    let [left, right, top, bottom] = frame_extents(window).await;
    Some(Rect {
        x: client.x - left,
        y: client.y - top,
        width: client.width + left + right,
        height: client.height + top + bottom,
    })
}

async fn set_frame(window: &str, frame: Rect) -> Result<(), String> {
    let [left, right, top, bottom] = frame_extents(window).await;
    let spec = format!(
        "{DEFAULT_GRAVITY},{},{},{},{}",
        frame.x,
        frame.y,
        (frame.width - left - right).max(1),
        (frame.height - top - bottom).max(1)
    );
    // A maximised window ignores a new size, so that state goes first.
    run_checked(
        WMCTRL,
        &["-i", "-r", window, "-b", "remove,maximized_vert,maximized_horz"],
    )
    .await?;
    run_checked(WMCTRL, &["-i", "-r", window, "-e", &spec]).await
}

fn parse_window_id(text: &str) -> Option<u64> {
    u64::from_str_radix(text.strip_prefix("0x")?, 16).ok()
}

/// The whole numbers after the `=` of an `xprop` answer, such as `_NET_FRAME_EXTENTS(CARDINAL) = 1, 1, 37, 1`.
fn numbers_after_equals(text: &str) -> Vec<i64> {
    text.split_once('=')
        .map(|(_, values)| values.split(',').filter_map(|value| value.trim().parse().ok()).collect())
        .unwrap_or_default()
}

async fn run(program: &str, args: &[&str]) -> Option<String> {
    match Command::new(program).args(args).output().await {
        Ok(output) if output.status.success() => Some(String::from_utf8_lossy(&output.stdout).into_owned()),
        Ok(output) => {
            eprintln!("yank: {program} failed ({})", output.status);
            None
        }
        Err(err) => {
            eprintln!("yank: could not run {program}: {err}");
            None
        }
    }
}

async fn run_checked(program: &str, args: &[&str]) -> Result<(), String> {
    run(program, args).await.map(|_| ()).ok_or_else(|| MOVE_FAILED.to_string())
}

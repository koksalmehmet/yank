// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Yank.Core;

namespace Yank.Windows;

internal enum EntryKind
{
    Clip,
    File,
    Snippet,
    Application,
    Command,
    Web,
    Calculation,
    Ask,
    AskLibrary,
    Digest,
    Saved,
}

internal enum RowIcon
{
    Shell,
    Link,
    Text,
    Code,
    File,
    Image,
    Swatch,
    Globe,
    Command,
    Voice,
}

internal sealed class Entry
{
    public required string Id { get; init; }
    public required EntryKind Kind { get; init; }
    public required ResultGroup Group { get; init; }
    public required string Title { get; init; }
    public string Detail { get; init; } = "";

    /// <summary>The word beside Enter under the selected row, when it is not the one the kind gives.</summary>
    public string Verb { get; init; } = "";
    public RowIcon Icon { get; init; } = RowIcon.Shell;
    public string Swatch { get; init; } = "";
    public string Keyword { get; init; } = "";
    public string Argument { get; init; } = "";
    public string IconPath { get; init; } = "";
    public bool Directory { get; init; }
    public string Payload { get; init; } = "";
    public bool Pinned { get; init; }
    public IReadOnlyList<string> Keywords { get; init; } = [];
    public double Usage { get; init; }
    public long LastUsed { get; init; }
    public string Section { get; set; } = "";
}

internal sealed class RowAction
{
    public required string Title { get; init; }
    public string Accelerator { get; init; } = "";
    public bool Danger { get; init; }
    public required Action Run { get; init; }
}

internal sealed class IndexedApp
{
    public required string Name { get; init; }
    public required string Path { get; init; }
    public required string IconPath { get; init; }
}

internal sealed class IndexedFile
{
    public required string Name { get; init; }
    public required string Path { get; init; }
    public required string IconPath { get; init; }
    public required string Folder { get; init; }
    public bool Directory { get; init; }
    public long Modified { get; init; }
}

internal sealed record PairedDevice(string Id, string Name, string Platform, bool IsThisDevice);

/// <summary>A device as the server lists it, with when it was last seen and what can be done to it.</summary>
internal sealed record ListedDevice(string Id, string Name, string Platform, bool IsThisDevice, long LastSeenAt, bool CanRemove, bool NeedsPairAgain);

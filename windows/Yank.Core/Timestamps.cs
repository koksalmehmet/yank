// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

/// <summary>Times on the wire are milliseconds since 1970. Another client may still write seconds, and a value below 1e11 is read as seconds.</summary>
public static class Timestamps
{
    private const long MillisecondThreshold = 100_000_000_000;
    private const long MillisecondsPerSecond = 1000;

    public static long ToMilliseconds(long value) => value is > 0 and < MillisecondThreshold ? value * MillisecondsPerSecond : value;

    public static long? ToMilliseconds(long? value) => value is { } time ? ToMilliseconds(time) : null;
}

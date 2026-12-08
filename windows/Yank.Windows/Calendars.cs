// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using Windows.ApplicationModel.Appointments;

namespace Yank.Windows;

internal sealed record CalendarEvent(string Title, DateTimeOffset Start, TimeSpan Length);

/// <summary>The person's calendars, read through the Windows Appointments API. Yank only reads them, and only to name a meeting.</summary>
internal static class Calendars
{
    private const int MaxEvents = 20;

    /// <summary>The events that start within <paramref name="before"/> of now or are still going, nearest start first. Empty when Windows will not show calendars to Yank.</summary>
    public static async Task<IReadOnlyList<CalendarEvent>> AroundAsync(TimeSpan before, TimeSpan after)
    {
        try
        {
            var store = await AppointmentManager.RequestStoreAsync(AppointmentStoreAccessType.AllCalendarsReadOnly);
            if (store is null)
            {
                return [];
            }

            var now = DateTimeOffset.Now;
            var options = new FindAppointmentsOptions { MaxCount = MaxEvents };
            options.FetchProperties.Add(AppointmentProperties.Subject);
            options.FetchProperties.Add(AppointmentProperties.StartTime);
            options.FetchProperties.Add(AppointmentProperties.Duration);
            options.FetchProperties.Add(AppointmentProperties.AllDay);
            var found = await store.FindAppointmentsAsync(now - before, before + after, options);
            return found
                .Where(static appointment => !appointment.AllDay && appointment.Subject.Trim().Length > 0)
                .Select(static appointment => new CalendarEvent(appointment.Subject.Trim(), appointment.StartTime, appointment.Duration))
                .Where(item => item.Start + item.Length > now)
                .OrderBy(item => Math.Abs((item.Start - now).Ticks))
                .ToArray();
        }
        catch (Exception ex) when (ex is COMException or UnauthorizedAccessException or InvalidOperationException)
        {
            Log.Write("Calendar", ex);
            return [];
        }
    }
}

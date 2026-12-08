// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Windows;

/// <summary>The window layout commands: they move the window that had focus before Yank opened.</summary>
internal sealed partial class Host
{
    private readonly WindowLayouts _layouts = new();

    /// <summary>Runs the command when it is a window layout or the restore. Returns false for any other command.</summary>
    private bool TryRunLayout(string commandId)
    {
        if (commandId == CommandCatalog.RestoreWindowId)
        {
            LayoutWindow(placement: null);
            return true;
        }

        if (Enum.TryParse<WindowPlacement>(commandId, ignoreCase: true, out var placement) && Enum.IsDefined(placement))
        {
            LayoutWindow(placement);
            return true;
        }

        return false;
    }

    private void LayoutWindow(WindowPlacement? placement)
    {
        RememberForeground();
        HidePanels();
        try
        {
            if (placement is { } place)
            {
                _layouts.Place(_pasteTarget, place);
            }
            else
            {
                _layouts.Restore(_pasteTarget);
            }
        }
        catch (Exception ex)
        {
            Log.Write("Layout", ex);
            ShowHud(ex.Message, undo: false);
        }
    }
}

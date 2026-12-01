// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace Yank.Windows;

internal static class Secrets
{
    public static string Protect(byte[] plain)
    {
        var incoming = Allocate(plain);
        var outgoing = new Blob();
        try
        {
            if (!CryptProtectData(ref incoming, "Yank", 0, 0, 0, 0, ref outgoing))
            {
                throw new InvalidOperationException("Windows could not protect the account seed (" + Marshal.GetLastWin32Error() + ").");
            }

            var guarded = new byte[outgoing.Size];
            Marshal.Copy(outgoing.Data, guarded, 0, guarded.Length);
            return Convert.ToBase64String(guarded);
        }
        finally
        {
            if (incoming.Data != 0)
            {
                Wipe(incoming);
                Marshal.FreeHGlobal(incoming.Data);
            }

            if (outgoing.Data != 0)
            {
                LocalFree(outgoing.Data);
            }
        }
    }

    public static byte[] Unprotect(string stored)
    {
        var raw = Convert.FromBase64String(stored);
        var incoming = Allocate(raw);
        var outgoing = new Blob();
        try
        {
            if (!CryptUnprotectData(ref incoming, 0, 0, 0, 0, 0, ref outgoing))
            {
                throw new InvalidOperationException("Windows could not read the account seed (" + Marshal.GetLastWin32Error() + ").");
            }

            var plain = new byte[outgoing.Size];
            Marshal.Copy(outgoing.Data, plain, 0, plain.Length);
            return plain;
        }
        finally
        {
            if (incoming.Data != 0)
            {
                Marshal.FreeHGlobal(incoming.Data);
            }

            if (outgoing.Data != 0)
            {
                Wipe(outgoing);
                LocalFree(outgoing.Data);
            }
        }
    }

    private static Blob Allocate(byte[] data)
    {
        var pointer = Marshal.AllocHGlobal(data.Length);
        Marshal.Copy(data, 0, pointer, data.Length);
        return new Blob { Size = data.Length, Data = pointer };
    }

    private static void Wipe(Blob blob)
    {
        if (blob.Data == 0 || blob.Size <= 0)
        {
            return;
        }

        // ZeroMemory is opaque to the JIT, so the copy into the DPAPI buffer cannot be removed.
        var zeros = new byte[blob.Size];
        CryptographicOperations.ZeroMemory(zeros);
        Marshal.Copy(zeros, 0, blob.Data, zeros.Length);
        CryptographicOperations.ZeroMemory(zeros);
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CryptProtectData(ref Blob dataIn, string description, nint entropy, nint reserved, nint prompt, uint flags, ref Blob dataOut);

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CryptUnprotectData(ref Blob dataIn, nint description, nint entropy, nint reserved, nint prompt, uint flags, ref Blob dataOut);

    [DllImport("kernel32.dll")]
    private static extern nint LocalFree(nint memory);

    [StructLayout(LayoutKind.Sequential)]
    private struct Blob
    {
        public int Size;
        public nint Data;
    }
}

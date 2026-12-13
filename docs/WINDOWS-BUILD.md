# Building Yank on Windows

[Yank by Istanoz](https://istanoz.com/open-source/yank/) · [Design system](../docs/DESIGN-SYSTEM.md)

Build the Windows preview from source.

Yank for Windows is a WinUI 3 app in `windows/Yank.Windows`. The sync protocol, records, and search live in `windows/Yank.Core`, a plain .NET library with no Windows dependency. The app is unpackaged (`WindowsPackageType` is `None`) and the window layout is built in C#.

## Requirements

- 64-bit Windows 10 version 1809 or later. Windows 11 provides the Mica and acrylic backdrops.
- The .NET 10 SDK.
- For a framework-dependent build, the [Windows App SDK 1.8 runtime](https://learn.microsoft.com/windows/apps/windows-app-sdk/downloads). A self-contained publish, below, carries that runtime itself.

`windows/Yank.Core` also builds on other systems with the .NET 10 SDK:

```sh
dotnet build windows/Yank.Core/Yank.Core.csproj
```

## Build and run

From the repository root:

```powershell
dotnet build windows\Yank.Windows\Yank.Windows.csproj
dotnet run --project windows\Yank.Windows\Yank.Windows.csproj
```

`EnableWindowsTargeting` is set in the project file. The executable is:

```text
windows\Yank.Windows\bin\Debug\net10.0-windows10.0.22621.0\Yank.exe
```

The app starts in the notification area. History and settings are in `%LOCALAPPDATA%\Yank\yank.db`. The log is `%LOCALAPPDATA%\Yank\yank.log`. A second launch asks the running instance to open the launcher.

Alt+Space opens the launcher. If Windows is already using that shortcut, the first screen says so and offers Ctrl+Alt+Space. Clipboard history is Ctrl+Shift+V. Settings is Ctrl+Comma.

## Package

A framework-dependent build needs the Windows App SDK 1.8 runtime on the machine. To publish a folder that includes the runtime:

```powershell
dotnet publish windows\Yank.Windows\Yank.Windows.csproj -c Release -r win-x64 -p:WindowsAppSDKSelfContained=true
```

Copy this folder:

```text
windows\Yank.Windows\bin\Release\net10.0-windows10.0.22621.0\win-x64\publish
```

Run `Yank.exe` from that folder. Keep the folder intact: the executable loads the Windows App SDK binaries beside it. If Start with Windows is on, leave the executable at the same path.

## Speech engine

Dictation and meetings use transcribe.cpp, pinned at the commit in `docs/transcribe-cpp/README.md`. Build it for Windows x64 as a shared library, then copy `transcribe.dll` and every backend module it needs (the `ggml-*.dll` files) into `windows\Yank.Windows\Native`. The build copies them next to `Yank.exe`. Without them Yank runs, and Settings, Voice says the speech engine was not found. Models are downloaded from the list in `docs/speech-models.json`, which the build embeds.

## First checks on Windows

- Check the packaged navy icon in Explorer, the tray icon on light and dark taskbars and the Yank header in Settings.
- Open the launcher with Alt+Space. It starts as one line, unfolds when you type or press Down, and Escape selects the query, then clears it, then folds, then closes.
- Confirm the groups, the `;` `:` `=` `>` prefixes, Shell icons, and Ctrl+K on a row.
- Copy text, a link, an image, and a file. Open the clipboard panel near the caret, paste with Enter, and paste plain text with Shift+Enter. A password-manager copy that sets an exclusion format must not appear.
- Alt+click the tray icon to pause capture. A new copy dips the icon when animation effects are on.
- Change a toggle or a choice and confirm it applies immediately, without a Save button. Text fields in Sync, such as the web client address, apply when you choose Save web client. Turn Windows animation effects off and confirm the panels snap instead of moving.
- Join a server with an enrolment token, save the recovery key, and confirm a clip from another device arrives. An item someone else posts to the inbox shows up in history. Share a clip as a link, then open that link in the web client.

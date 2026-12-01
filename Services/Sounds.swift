// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

@MainActor
enum Sounds {
    private static var cachedSounds: [SoundResource: NSSound] = [:]

    static func play(_ cue: HapticCue, isEnabled: Bool, choice: SoundEffectChoice) {
        guard isEnabled, let sound = sound(for: cue, choice: choice) else { return }
        play(sound)
    }

    static func playCopy(isEnabled: Bool, choice: SoundEffectChoice) {
        guard isEnabled else { return }
        guard let sound = sound(for: choice.copySound) ?? sound(for: .system("Tink")) else {
            Log.app.warning("Could not load Yank’s copy sound.")
            return
        }
        play(sound)
    }

    private static func play(_ sound: NSSound) {
        sound.stop()
        sound.currentTime = 0
        if !sound.play() { Log.app.warning("Could not play Yank’s feedback sound.") }
    }

    private static func sound(for cue: HapticCue, choice: SoundEffectChoice) -> NSSound? {
        switch cue {
        case .paste: sound(for: choice.pasteSound)
        case .capture, .pin, .delete, .launcherConfirm, .settingsToggle: nil
        }
    }

    private static func sound(for resource: SoundResource) -> NSSound? {
        if let cached = cachedSounds[resource] { return cached }
        guard let sound = load(resource) else { return nil }
        sound.volume = 0.35
        cachedSounds[resource] = sound
        return sound
    }

    private static func load(_ resource: SoundResource) -> NSSound? {
        switch resource {
        case .system(let name):
            return NSSound(named: NSSound.Name(name))
        case .asset(let name):
            guard let data = NSDataAsset(name: name)?.data else { return nil }
            return NSSound(data: data)
        }
    }
}

private enum SoundResource: Hashable {
    case system(String)
    case asset(String)
}

private extension SoundEffectChoice {
    var copySound: SoundResource {
        switch self {
        case .system: .system("Tink")
        case .tick: .asset("YankSoundTickCapture")
        case .click: .asset("YankSoundClickCapture")
        case .select: .asset("YankSoundSelectCapture")
        }
    }

    var pasteSound: SoundResource {
        switch self {
        case .system: .system("Pop")
        case .tick: .asset("YankSoundTickPaste")
        case .click: .asset("YankSoundClickPaste")
        case .select: .asset("YankSoundSelectPaste")
        }
    }
}

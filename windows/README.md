# LemonVox for Windows

Simple dictation from your microphone into the app you’re using. Requires Windows 11;
the x64 app also runs under ARM64 emulation.

## Install

[Download the Windows ZIP](https://github.com/itomek/lemonvox/releases/latest),
extract it, and run `powershell -ExecutionPolicy Bypass -File install.ps1` from the
extracted folder. The installer ZIP includes built-in Lemonade. The standalone EXE
and the WinGet portable build connect to an existing server. SmartScreen may warn
when launching the unsigned LemonVox executable.

The [WinGet submission](https://github.com/microsoft/winget-pkgs/pull/475080) is pending. After acceptance:

```powershell
winget install --id LemonVox.LemonVox --exact --source winget
```

## Use

Allow desktop microphone access in **Settings > Privacy & security > Microphone**.
Open LemonVox Settings from the tray icon and [choose a server and set up models](../docs/model-setup.md).

Press **Alt twice** to start and again to stop. **X** cancels. The result is pasted
wherever your cursor is when processing finishes. Change the dictation shortcut in Settings. You can also record
Alt, Ctrl, or Shift plus Escape to cancel an active dictation. Cancellation by shortcut is off by default.

## Help and development

[Cross-platform design and native screenshot status](../docs/desktop-design.md)


- [Model setup](../docs/model-setup.md) and [cleanup settings](../docs/cleanup.md)
- [Build, test and packaging](DEVELOPMENT.md)
- [Release publishing](DISTRIBUTION.md)

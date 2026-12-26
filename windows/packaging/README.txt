LemonVox for Windows
====================

LemonVox turns speech into text in the app you are using. It sends audio and
the transcript to the server selected in LemonVox Settings.

Requirements
- Windows 11 x64. This is the only tested configuration (see VERSION.txt and
  the repository's windows/README.md); Windows 10 and Arm64 are untested.
- The ZIP includes built-in Lemonade. On first setup, LemonVox reuses a
  compatible server at http://127.0.0.1:13305/v1 when one is running.
  Otherwise it starts the built-in server. Settings shows the selected
  server and lets you switch or enter an existing server address.
- Choose a transcription model and a cleanup model. Use Set up to download
  each missing model on a supported Lemonade server. Allow internet access
  and several GB for downloads. Models managed by another server can be
  downloaded through that server's model manager, then found using Refresh models.

Install / update
  powershell -ExecutionPolicy Bypass -File install.ps1 [-StartAtSignIn]
Installs for the current user only into %LOCALAPPDATA%\Programs\LemonVox.
No administrator rights are needed or used. Re-run to update. Settings and
built-in model downloads are kept.

Uninstall
  Apps & features > LemonVox > Uninstall, or
  powershell -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\Programs\LemonVox\uninstall.ps1" [-RemoveSettings]

Use
- Press Alt twice to start recording, Alt twice again to stop. Choose another
  shortcut in Settings (tray icon > Settings).
- The bar shows recording, transcribing and cleanup progress without taking
  focus. Completed text is pasted once wherever keyboard focus is now; Enter
  is never pressed. You may switch apps or fields while processing.
- No field discovery or target setting is required. With no text field focused,
  the ordinary paste is still attempted. Cancel/X suppresses late paste.
- If Windows cannot dispatch paste (for example to an administrator app),
  LemonVox offers Copy so you can paste manually.
  Do not run LemonVox as administrator to work around this.
- In administrator windows Windows hides key presses from LemonVox, so Alt
  twice does nothing there; use the tray menu's Start dictation or a regular
  shortcut set in Settings.
- Microphone access: Settings > Privacy & security > Microphone > allow
  desktop apps to access your microphone.

Privacy
Audio and transcripts stay in memory and are discarded after each dictation.
The clipboard is used briefly for pasting, excluded from clipboard history and
cloud sync, and restored afterwards. Diagnostics contain no dictated content.

This build is not code-signed; Windows SmartScreen may warn on first launch.

# LemonVox

LemonVox turns speech into text on macOS, Ubuntu and Windows using automatic
speech recognition (ASR). Press a shortcut to record, then stop to transcribe
your speech, clean up punctuation and filler words, and insert the text into
the app you’re using.

If insertion fails, use **Copy Last Transcription** in the LemonVox menu to
[recover your latest dictated text](docs/last-transcription.md).

## Set up dictation

LemonVox can use a running Lemonade server or start its built-in copy.
[Choose a server and download models](docs/model-setup.md).

## Install

### macOS

```sh
brew install --cask itomek/lemonvox/lemonvox
```

[Setup](macos/README.md)

### Ubuntu

[Add the LemonVox APT repository once](ubuntu/README.md#add-the-repository-once), then:

```sh
sudo apt install lemonvox
```

[Repository and desktop setup](ubuntu/README.md)

### Windows

[Download the installer ZIP](windows/README.md#install) to install LemonVox
with built-in Lemonade. The portable WinGet package uses an existing server.

[Issues](https://github.com/itomek/lemonvox/issues) · [License](LICENSE)

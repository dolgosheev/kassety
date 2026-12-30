<div align="center">

# 📼 Tapes

### A Mac app that digitizes VHS tapes<br>Play the tape, press “Record” — get a video file

<a href="https://github.com/dolgosheev/kassety/releases/latest/download/Kassety.dmg"><img src="docs/download-en.svg" width="300" alt="Download for Mac"></a>

<img src="https://img.shields.io/badge/macOS-14_or_newer-1f6feb?logo=apple&logoColor=white" alt="macOS: 14 or newer">
<img src="https://img.shields.io/badge/Mac-Apple_Silicon_and_Intel-8250df" alt="Mac: Apple Silicon and Intel">
<img src="https://img.shields.io/badge/language-English_%C2%B7_%D1%80%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9_%C2%B7_%E4%B8%AD%E6%96%87-2da44e" alt="language: English · русский · 中文">
<img src="https://img.shields.io/github/v/release/dolgosheev/kassety?label=version&color=ffcc33" alt="version">
<a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-d1242f" alt="license: MIT"></a>

[Русский](README.md) · **English**

<img src="docs/en/main.jpg" width="720" alt="Main window">

</div>

## ✨ What it does

- 🔴 Records a tape into a video file with one button
- ⏱ Stops the recording by itself when the set time is up
- ✂️ Cuts out the junk: blue screen, static, the empty end of the tape
- 🧩 Joins several recordings into one
- 🏷 Labels a recording: when it was shot, where, and who is in the frame
- 🔄 Changes the format and shrinks the file
- 🌍 Works in English, Russian and Chinese
- 🆓 Free and open source

## 🧰 What you need

| | What | Details |
|:-:|---|---|
| 💻 | **A Mac** | macOS 14 or newer. Any Mac works: Apple chip (M1 and newer) or Intel |
| 📼 | **A VCR** | Any working one with colored RCA outputs: yellow, white, red |
| 🔌 | **A USB video capture adapter** | A small box: USB on one side, colored sockets on the other. Sold as “USB video capture” or “EasyCap” |
| ⚙️ | **ffmpeg** | A free helper program. You install it once, [see below](#-installing-ffmpeg). Recording works without it |

## 🚀 Install

1. Press the yellow **“Download for Mac”** button at the top of the page
2. Open the downloaded file and drag the app into Applications
3. Launch the app
4. Allow access to the camera and microphone — that is how the Mac names the adapter

> [!IMPORTANT]
> On first launch the Mac will say it cannot verify the app. That is expected: open **System Settings → Privacy & Security**, scroll down and press **“Open Anyway”**

### 🔧 Installing ffmpeg

1. Open the Terminal app: press <kbd>⌘</kbd> + <kbd>Space</kbd>, type “Terminal”, press <kbd>Enter</kbd>
2. Copy this line, paste it into Terminal and press <kbd>Enter</kbd>. It installs Homebrew, a catalog of free programs for the Mac

   ```bash
   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
   ```
3. Paste the second line the same way

   ```bash
   $(ls /opt/homebrew/bin/brew /usr/local/bin/brew 2>/dev/null | head -1) install ffmpeg
   ```

Done. The app notices ffmpeg on its own

## 🎬 How to record a tape

1. Connect the VCR to the adapter: yellow plug into the yellow socket, white into white, red into red. Plug the adapter into the Mac
2. Open the app, insert a tape and press Play on the VCR — the picture appears in the window
3. Type a name for the tape
4. Press the red **“Record”** button
5. When the tape ends, press **“Stop”**

The finished video is in **Movies → Tapes**

> [!TIP]
> Turn on “Auto-stop” and the recording stops by itself after the time you choose. You can walk away

## 🖼 What it looks like

### ✂️ Cut out the junk

Blue screen, static, the empty end of the tape — cut the recording where needed and remove the pieces you do not want. Any piece can be saved as a separate video. The original recording stays intact

<img src="docs/en/trim.jpg" width="720" alt="Trimming a recording">

### 🧩 Join several recordings into one

<img src="docs/en/merge.jpg" width="720" alt="Merging recordings">

### 🏷 Label a recording

When it was shot, where, and who is in the frame. The labels are stored inside the file, so the recording can be found later with Mac search

<img src="docs/en/info.jpg" width="720" alt="Recording details">

### 🔄 Change the format and shrink the file

The app shows in advance how big the new file will be

<img src="docs/en/format.jpg" width="720" alt="Changing the format">

### 🎛 Choose where to record from

If several devices are connected to the Mac, you can pick the picture and the sound by hand

<img src="docs/en/source.jpg" width="720" alt="Choosing the capture device">

### 🌍 Three languages

English, Russian and Chinese. One button at the bottom of the window switches them

## 🆘 If something goes wrong

| What you see | What to do |
|---|---|
| The Mac will not open the app | System Settings → Privacy & Security → “Open Anyway” |
| “Adapter not found” | Check that the adapter is plugged into the Mac. Then press “Capture device” at the bottom of the window and choose it |
| “No signal from the VCR” | Press Play on the VCR and check the yellow cable |
| Picture but no sound | Press “Capture device” and choose the sound of the same adapter. Check the white and red cables |
| An orange bar about ffmpeg | [Install ffmpeg](#-installing-ffmpeg) — you do it once |

> [!NOTE]
> The app has been tested on a Mac with an Apple chip and an adapter the Mac calls “USB2.0 PC CAMERA”. On Intel Macs and with other adapters it should work but has not been tested yet. If something goes wrong, please open an [Issue](../../issues)

## 📄 License

[MIT](LICENSE): you are free to use, change and share the app and its code

<details>
<summary><b>🛠 For developers</b></summary>

<br>

All the code is in one file, `app/Kassety.swift` (SwiftUI + AVFoundation). No Xcode needed, Command Line Tools are enough: `xcode-select --install`

```bash
./app/build.sh                    # builds ~/Applications/Кассеты.app (Apple Silicon + Intel, macOS 14+)
./app/build.sh /path/Кассеты.app  # builds somewhere else
./app/make-dmg.sh                 # installer dist/Kassety.dmg
```

**Translations.** The Russian text in the code is the key: a string is written as `T("Текст")`, translations live in `app/lang/en.json` and `app/lang/zh.json`. After editing, `python3 app/lang/check.py` lists strings without a translation

**Hands-free checks.** `VHS_SELFTEST=<folder with a clip> VHS_SELFTEST_QUIT=<scenario>` runs a scenario: `trim`, `cut`, `zoom`, `leave`, `quit`, `lang`, `source`, `merge`, `info`, `format`, `kinds`, `quality`, `name`, `stop`, `rec`, `mp4`. `VHS_LANG=ru|en|zh` sets the language, `VHS_NOFF=1` shows the app without ffmpeg

**Screenshots on this page** are made by `app/shots.sh` on demo clips

Recording is 640×480 (4:3). ffmpeg is looked up in `/opt/homebrew/bin`, `/usr/local/bin` and `/opt/local/bin`

</details>

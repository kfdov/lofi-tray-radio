# lofi-tray-radio

A small Windows tray player for the Lofi Girl live streams on YouTube. Audio only: no browser tab, and no video download while you listen.

> Unofficial. Not affiliated with or endorsed by Lofi Girl or YouTube.

## Features

- Plays the live stream at the live point, and returns to it after a pause or sleep
- Play/pause from the tray, a hotkey, a media key, headphones or the Windows media panel
- Its own volume control, separate from the system volume
- "What's playing?" reads the song title from the stream picture
- Pick any of the channel's live streams from the menu
- Downloads almost nothing while paused
- Monochrome tray icon that follows the light or dark taskbar

## Install

Needs Windows 10 or 11.

1. Download this repository (**Code > Download ZIP**) and unpack it to a folder you will keep.
2. Double-click `Lofi Radio.vbs`.

The first start downloads mpv and yt-dlp into `bin\` and adds a Start menu shortcut. Starting with Windows is off by default; turn it on in the tray menu.

If the icon isn't visible, look under the **^** arrow in the taskbar.

## Controls

| Action | How |
|---|---|
| Open the panel | Left-click the tray icon |
| Station, options, quit | Right-click the tray icon |
| Play / pause | `Ctrl+Alt+P` or the media key |
| Stream volume | `Ctrl+Alt+Up` / `Ctrl+Alt+Down` |
| What's playing? | `Ctrl+Alt+S` |

## Good to know

- **Data:** listening uses about 60 MB per hour. Each "What's playing?" check downloads a few seconds of 720p video.
- **Song titles** are read with the text recognition built into Windows, so artist names in fancy fonts can come out garbled.
- **Downloads:** `setup.ps1` gets the latest mpv, yt-dlp and 7-Zip over HTTPS. It does not verify checksums.
- **Before sharing logs:** `mpv.log` contains your IP address, and `log.txt` contains your Windows username.
- **YouTube's terms** may not allow playback outside its own player. Using this is your decision.
- So far this has only been used on one Windows 11 PC.

## Uninstall

Turn off **Start with Windows**, choose **Quit**, then delete the folder and the "Lofi Radio" shortcut in the Start menu.

## Licence

[MIT](LICENSE). See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for the icon and the downloaded tools.

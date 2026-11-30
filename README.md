<p align="center"><img src="assets/icon.png" width="160" alt="VolumeKnob icon"></p>

<h1 align="center">VolumeKnob</h1>

<p align="center">Make your keyboard's volume keys and knobs control your external monitor's speakers on Apple Silicon Macs.</p>

---

macOS can't change the volume of audio sent to a monitor over DisplayPort or HDMI: the volume keys just show a crossed-out speaker. VolumeKnob fixes that by sending the volume straight to the monitor over **DDC/CI**, the same channel the monitor's own menu uses.

It's a tiny, single-purpose menu bar app: no settings window, no polling, and it switches itself off whenever the monitor isn't your sound output.

> Want brightness control and much more? Use [MonitorControl](https://github.com/MonitorControl/MonitorControl). VolumeKnob only does volume.

## Features

- Volume up / down / mute keys (and keyboard volume knobs) control the monitor
- Native macOS volume overlay
- Shift + Option + volume key for fine steps, like macOS
- Menu bar icon with a volume slider and adjustable knob step
- Picks the monitor that's actually playing audio when several are connected
- Only listens to keys while a monitor is the sound output; switching to AirPods or the MacBook speakers hands the keys straight back to macOS
- Handles monitor unplug/replug and sleep/wake
- About 7 MB of memory, 0% CPU while idle

## Requirements

- Apple Silicon Mac (M1 or later), macOS 13+
- Xcode Command Line Tools (`xcode-select --install`)
- A monitor with speakers that supports DDC/CI volume (most do; on some it's off by default in the monitor's menu)

## Install

```bash
git clone https://github.com/LazyTitan62/VolumeKnob.git
cd VolumeKnob
./install.sh --login
```

This builds `~/Applications/VolumeKnob.app` and starts it at every login. macOS will ask you to allow VolumeKnob under **System Settings → Privacy & Security → Accessibility**, which it needs to catch the volume keys. It starts working within a few seconds of allowing it.

### Keeping the permission across rebuilds

Without a developer certificate the app is signed ad-hoc, and macOS forgets the Accessibility permission each time you rebuild. If you plan to tinker with the code:

```bash
./install.sh --login --sign-locally
```

This creates a self-signed **"VolumeKnob Local Signing"** certificate in your login keychain (once) and signs with it, so macOS keeps recognising the app. You can delete it later in Keychain Access.

## Usage

Just use your volume keys or knob while sound is playing on your monitor.

The menu bar icon shows the active monitor, a volume slider, and the **Knob Step** (how much each click changes the volume). The icon is dimmed while VolumeKnob is inactive.

From the terminal:

```bash
~/Applications/VolumeKnob.app/Contents/MacOS/VolumeKnob get      # read monitor volume
~/Applications/VolumeKnob.app/Contents/MacOS/VolumeKnob set 30   # set monitor volume
```

## Uninstall

```bash
./install.sh --uninstall
```

## Known limitations

| Limitation | Why |
|---|---|
| Apple Silicon only | Intel Macs use a different DDC API |
| Some docks, hubs and DisplayLink adapters | They don't pass DDC through |
| Built-in HDMI port on some Macs (e.g. M1 Mac mini) | macOS doesn't expose DDC there |
| TVs and AV receivers | Usually no DDC volume control |
| Monitor buttons vs. VolumeKnob | Changes made with the monitor's own buttons are picked up on the next key press, unless the monitor doesn't answer DDC reads (some LG models stop answering intermittently) |

## How it works

1. A Core Graphics event tap catches the system "volume up / down / mute" media key events. It's only enabled while the default output is a DisplayPort/HDMI device, and swallows those events so macOS doesn't show its "can't change volume" overlay.
2. The target monitor is found in the I/O Registry (`DCPAVServiceProxy`) and matched to the sound output by the name in its EDID.
3. The new volume is written with DDC/CI VCP code `0x62` (audio speaker volume) via `IOAVServiceWriteI2C`. Rapid knob turns are coalesced so only the latest value is sent.
4. The system volume overlay is drawn with `OSDManager` from the private `OSD.framework`.

Steps 2–4 use private Apple APIs, so a future macOS update could break them.

Debug logs:

```bash
log stream --level info --predicate 'subsystem == "local.volumeknob"'
```

## Credits

DDC on Apple Silicon was worked out by [MonitorControl](https://github.com/MonitorControl/MonitorControl) and [m1ddc](https://github.com/waydabber/m1ddc). VolumeKnob uses the same approach.

## License

[MIT](LICENSE)

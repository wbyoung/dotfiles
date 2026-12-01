# Fedora

## Initial Setup

Some issues that needed to be addressed after first installing Fedora 42:

- The machine I have required disabling secure boot in the BIOS settings in order to start from the flash drive.
- Another machine I set up when Fedora 45 was available. Overwriting a Fedora 42 USB stick with Fedora 45 failed silently, and I accidentally installed Fedora 42. That required booting with basic graphics and reverting the basic graphics after upgrading the system: `sudo grubby --update-kernel=ALL --remove-args="nomodeset"` & validate that there is no `nomodeset` in `cat /proc/cmdline`.
- Package update was not working in the UI (which could have been network issues), so `dnf` was used to actually update software.
- I couldn't get VIM local and/or remote copy to work exactly how I wanted via focus events and [ended up with a compromise](https://github.com/wbyoung/dotfiles/commit/69bf7f0da4c1eb59b7cc19936dc6b75a22d02462).

## Fingerprint Sensor

I tried to improve the effectiveness of the fingerprint sensor when it wasn't working well. I found drivers from `antiderivative/libfprint-tod-goodix-0.0.9`, and tried to install them via:

```sh
sudo dnf copr enable antiderivative/libfprint-tod-goodix-0.0.9
sudo dnf install libfprint-tod-goodix
sudo systemctl restart fprintd
```

The install failed due to conflicts with existing software. This likely wasn't compatible with my specific sensor anyway as I have a newer sensor (`lsusb` shows a different model number suffix). After removing & re-adding fingerprints, things worked better, so it's possible that something in the install process re-configured.

It's also possible that things started working better on Fedora 43, but just needed to be reset.

## Screen Flashes

Occasional single-frame bright flashes on the built-in screen (plugged in or not) were caused by the display's Panel Replay power saving (PSR & ABM were already off; `DMUB notification skipped … NO_DATA` in `journalctl -k` suggested the same source of the flashes). Disabling on BIOS 1.08 resolved the issue:

```sh
sudo grubby --update-kernel=ALL --args="amdgpu.dcdebugmask=0x400"
# verify after reboot: replay_state should be 0
sudo cat /sys/kernel/debug/dri/1/eDP-1/replay_state
```

Cost: roughly 0.3–0.5 W more at idle, i.e. ~5% less battery life on light use (about 20–30 minutes over a full day); nothing noticeable when plugged in.

When a newer BIOS (`fwupdmgr refresh && fwupdmgr get-updates`, or the manufacturer's support site) or Fedora kernel/`linux-firmware` arrives, try re-enabling it & watch for flashes:

```sh
sudo grubby --update-kernel=ALL --remove-args="amdgpu.dcdebugmask=0x400"
```

## Flatpak

As of Fedora 42, I experienced a few issues with some tools that needed more permissions than were extended via a `flatpak` install.

- mDNS resolution did not work. This resulted in not being able to access other devices on the network that use a `*.local` DNS name. This affected both _Brave_ and _Visual Studio Code_ when accessing local devices. It is possible to workaround by just using IP addresses, i.e. using an IP address for the `HostName` in `~/.ssh/config`, but inconvenient and a source of repeated confusion.
- Accessing the local filesystem was limited which affected the ability to open a HTML file in _Brave_ that would be able to access linked resources via relative paths.
- If `flatpak-spawn` is used for spawning shells inside of other tools (i.e. _Visual Studio Code_), it doesn't seem to allow `^C` to make it through to the running process, so it's not possible to run long running processes like watched tests, servers, etc. inside of such an application.

## Spotify

To fix the ugly window chrome:

```sh
flatpak override --user --unset-env=XDG_SESSION_TYPE --socket=x11 --nosocket=wayland com.spotify.Client
```

## Visual Studio Code

Visual Studio Code doesn't work well via Flatpak for two reasons (see the discussion in the main [Flatpak section](#flatpak)):

- mDNS resolution
- Use of `flatpak-spawn` to run a shell in the terminal

Until these are resolved, following the [standard Fedora install instructions](https://code.visualstudio.com/docs/setup/linux#_rhel-fedora-and-centos-based-distributions) works far better. This is now part of the dotfiles setup.

If it ever works better, the config I used with Flatpak until the issues were too obnoxious included:

```json
{
    "keyboard.dispatch": "keyCode",
    "terminal.integrated.defaultProfile.linux": "zsh",
    "terminal.integrated.profiles.linux": {
        "bash": {
            "path": "/usr/bin/flatpak-spawn",
            "args": ["--host", "--env=TERM=xterm-256color", "bash"],
            "icon": "terminal-bash",
            "overrideName": true
        },
        "zsh": {
            "path": "/usr/bin/flatpak-spawn",
            "args": ["--host", "--env=TERM=xterm-256color", "zsh"],
            "icon": "terminal-bash",
            "overrideName": true
        },
        "fish": {
            "path": "fish"
        },
        "tmux": {
            "path": "tmux",
            "icon": "terminal-tmux"
        },
        "pwsh": {
            "path": "pwsh",
            "icon": "terminal-powershell"
        }
    }
}
```

## Android Studio

To get the emulator working, follow the [instructions here](https://stackoverflow.com/a/78085883/98069) which should result in just executing the following:

```bash
sudo ausearch -c 'RenderThread' --raw | audit2allow -M my-RenderThread
sudo semodule -X 300 -i my-RenderThread.pp
rm my-RenderThread.pp
```


To later deactivate:

```bash
sudo semodule -X 300 -r my-RenderThread
```

# Turbo-WiFi

Find what is slowing down your Wi-Fi, fix only what can be fixed on your computer, and undo it exactly.

One script per platform: `TurboWiFi.cmd` for Windows, `TurboWiFi.command` for macOS and Linux. Nothing to install.

[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)

**[Website](https://abdu1-ahd.github.io/Turbo-Wifi/)**

![A read-only Turbo-Wifi report on a Windows PC](docs/assets/diagnose.png)

## What it does

1. **Measures first.** Pings your router and the internet 20 times each, times your DNS against Cloudflare and Google, and reads your band, channel and signal.
2. **Shows what it found** and what it would change. Nothing changes until you press a key.
3. **Applies, reads each setting back, and measures again.** If the difference is within normal variation, it says "no measurable change".
4. **Undoes exactly** what it changed, including removing settings that did not exist before.

It cannot make your internet plan faster, and it cannot fix a weak signal. When the problem is your router or your distance from it, it says so.

## Run it

[![Download for your device](https://img.shields.io/badge/%E2%AC%87_Download-for_your_device-0969da?style=for-the-badge)](https://abdu1-ahd.github.io/Turbo-Wifi/#download)

The button picks the file for your computer. You can also follow the steps below.

### Windows 10 / 11

Download [`TurboWiFi.cmd`](https://raw.githubusercontent.com/Abdu1-Ahd/Turbo-Wifi/main/TurboWiFi.cmd) and double-click it. Windows asks for administrator permission.

Or in PowerShell (run as administrator to apply changes):

```powershell
irm https://raw.githubusercontent.com/Abdu1-Ahd/Turbo-Wifi/main/TurboWiFi.cmd | iex
```

### macOS and Linux

Download [`TurboWiFi.command`](https://raw.githubusercontent.com/Abdu1-Ahd/Turbo-Wifi/main/TurboWiFi.command), then in the folder where you saved it:

```bash
bash TurboWiFi.command
```

On macOS you can double-click it after `chmod +x TurboWiFi.command`. If Gatekeeper blocks it, right-click it and choose Open.

Or without downloading first:

```bash
curl -fsSL https://raw.githubusercontent.com/Abdu1-Ahd/Turbo-Wifi/main/TurboWiFi.command | sudo bash
```

Running a script from the internet as administrator means trusting it. It is a single readable file: read it first if you want to.

## Options

| Option | Effect | Needs admin |
|---|---|---|
| *(none)* | Diagnose, then choose with a key | for changes |
| `--diagnose` | Report only, changes nothing | no |
| `--apply` | Apply the recommended settings (never DNS) | yes |
| `--undo` (or `--restore`, `-u`) | Put back what Turbo-WiFi changed | yes |
| `--help` | Show usage | no |

Keys: `[A]` apply, `[D]` switch DNS, `[T]` load test, `[U]` undo, `[Esc]` exit.

## What it can change

| Setting | Platform | When |
|---|---|---|
| Wi-Fi power saving, plugged in | Windows | It is on |
| Preferred band to 5 GHz | Windows | It prefers 2.4 GHz, or has no preference on a card without 6 GHz. A 6 GHz preference is left alone |
| Antenna (MIMO) power saving off | Windows | The driver offers a real "off" option |
| Windows Update peer uploads to local network only | Windows | It is set to upload to PCs on the internet |
| Wi-Fi power saving off | Linux | It is on. May reset when you reconnect or reboot |
| DNS | all | Only when you press `[D]` |

On macOS there is no local setting worth changing, so it is diagnosis, advice and optional DNS.

Changing a Windows driver setting restarts the Wi-Fi adapter, so your connection drops for a few seconds.

## DNS and privacy

`[D]` appears only if Cloudflare or Google answers clearly faster than your current DNS, and never on a VPN, a login page, or a network it recognises as a work network (a company-joined Windows PC, or an internal-looking domain name). It cannot recognise every one. Switching means that company sees the names you look up instead of your current provider. If your current DNS blocks ads or adult content, switching loses that. On macOS the change applies to every Wi-Fi network until you undo it.

## The load test

`[T]` downloads about 50 MB while pinging. If latency jumps during a download, your router is queueing too much. Look for **SQM** or **Smart Queue** in its settings. That fixes lag while others stream, which no setting on your computer can.

## Undo

Run it again and press `[U]`, or use `--undo`. Saved values live where only an administrator can write: `HKLM\SOFTWARE\TurboWiFi` (Windows), `/var/db/turbowifi` (macOS), `/var/lib/turbowifi` (Linux).

If you used version 1, press `[L]` to remove its old settings. Version 1 did not save everything, so some are returned to system defaults.

## Phones

A phone cannot run these scripts. To use Cloudflare DNS on a phone:

- **Android:** Settings, Network & internet, Private DNS, *Private DNS provider hostname*, enter `one.one.one.one`. If your device requires an address, use `1.1.1.1`.
- **iPhone / iPad:** install Cloudflare's [1.1.1.1 app](https://one.one.one.one/), or set DNS to manual under your Wi-Fi network's details.

## Development

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests/test_windows.ps1
```

```bash
bash tests/test_unix.sh
```

The tests replace every system tool with a fake, so they do not change your network.

## License

[MIT](LICENSE)

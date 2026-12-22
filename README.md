<p align="center"><img src="Resources/AppIcon.png" width="128" alt="DaikinAC-menubar icon"></p>

# DaikinAC-menubar

A native macOS menu bar app for **Daikin Smart AC (Brazil)** units — the ones set up with the
*Daikin Smart AC* mobile app. Control the AC, see its energy use, health and schedules, from the
menu bar, over your Wi-Fi or through the cloud.

> Unofficial. Not affiliated with, endorsed by or supported by Daikin or IOTA Labs. Use it only
> with your own account and your own devices.

## Screenshots

<p align="center">
  <img src="docs/media/control.png" width="24%" alt="Control tab with the bedroom AC selected, temperature, mode, fan and extras">
  <img src="docs/media/energy.png" width="24%" alt="Energy tab with household totals, usage by AC and a daily chart">
  <img src="docs/media/health.png" width="24%" alt="Health tab with errors, subscription status and firmware for each AC">
  <img src="docs/media/schedules.png" width="24%" alt="Schedules tab with the bedroom AC’s comfort profiles and recent runs">
</p>

## Features

- **Control** — pick an AC in the row below the tabs. Control and Schedules remember the same
  selection. Adjust power, mode (Auto, Dry, Cool, Heat, Fan), target temperature, fan speed,
  and the extras: Econo (energy saving), Powerful, Coanda and swing. The official app's rules apply
  (per-mode temperature ranges, Econo and Powerful exclude each other, and so on).
- **Local network first** — talks to the unit directly on your Wi-Fi (mDNS discovery, encrypted
  local API) and falls back to the cloud when the unit is not on the same network. Local control
  also works **without signing in**, with the Device Key from the Daikin app.
- **Cloud** — sign in with your Daikin Smart AC account (Cognito SRP); live state over the AWS IoT
  device shadow (MQTT on WebSocket).
- **Energy** — see the total for all ACs on the account. Click today's, this week's or this month's
  total to compare each AC's kWh and percentage. With a flat rate per kWh, that percentage also
  estimates its share of the ACs' electricity cost. The daily chart combines all meters. Each AC
  syncs at most every 6 hours, and missing readings are flagged in the breakdown.
  If a meter returns no readings and its firmware is unknown, Energy runs diagnostics without
  sharing diagnostic data. For versions below 1.0.4.2, it [suggests updating](docs/media/energy-partial.png) in Daikin Smart AC.
  This threshold is an estimate. Any available readings take precedence.
- **Health** — see every AC's errors, cloud subscription and expiry warnings together. Check firmware
  and run diagnostics on an individual AC without changing the selection in Control.
- **Schedules** — view the selected AC's comfort profiles and run history (read only).

## Requirements

macOS 14 or later. Building needs the Swift 5.9+ toolchain (Xcode or the Command Line Tools).

## Install

1. Download `DaikinAC-menubar-<version>.zip` from the
   [Releases](../../releases) page and unzip it.
2. Move `DaikinAC-menubar.app` to `/Applications`.
3. The app is not notarized. On first launch, right-click it and choose **Open**, or run
   `xattr -dr com.apple.quarantine /Applications/DaikinAC-menubar.app`.
4. Click the air-conditioner icon in the menu bar → Settings, and either sign in with your Daikin
   Smart AC account or paste the Device Key (Daikin app → Menu → Integrations → Home Assistant).
   macOS asks once for local network access.

## Build from source

```sh
bash scripts/build.sh                                        # → dist/DaikinAC-menubar.app
dist/DaikinAC-menubar.app/Contents/MacOS/DaikinACMenubar --self-check
python3 scripts/privacy-check.py
bash scripts/package-release.sh                              # → dist/DaikinAC-menubar-<version>.zip
```

The only dependency is [attaswift/BigInt](https://github.com/attaswift/BigInt) (MIT), pinned in
`Package.resolved`, for the Cognito SRP math. `scripts/make-icon.sh` redraws the icon.

## Privacy and security

- Your password is never stored. The refresh token, the selected device and, for local control,
  the device key are kept in the macOS Keychain.
- No analytics. The app talks only to Daikin's backend (`dmb.iotalabs.co.in`), AWS Cognito, AWS IoT
  and your AC on the local network.
- It never calls onboarding, reset, firmware-upgrade or account-deletion endpoints. Diagnostics are
  run without sharing diagnostic data.
- The app records the *shape* of each API response, with every value masked, under
  `~/Library/Application Support/DaikinAC-menubar/shapes/`, to help check the API without exposing data.

## Credits

Inspired by [LGwebOS-menubar](https://github.com/gabrielgreco1/LGwebOS-menubar), a native macOS menu
bar remote for LG webOS TVs; its menu bar shell and design primitives are adapted here (MIT). The local
protocol was cross-checked against Daikin Brazil's open-source
[ha-custom-integration](https://github.com/daikin-br/ha-custom-integration) and
[pyiotdevice](https://github.com/daikin-br/pyiotdevice) (MIT). See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

[MIT](LICENSE)

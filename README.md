# personal-input-devices

Firmware and configs for my keyboards, macro pads and Home Assistant inputs.

| Folder | Firmware | Built by |
|---|---|---|
| `config/`, `build.yaml`, `zephyr/` | [ZMK](https://zmk.dev) (nRF52840) | GitHub Actions → download `firmware` artifact, drag `.uf2` onto the board |
| `esphome/` | [ESPHome](https://esphome.io) (ESP32) | locally or from the HA ESPHome add-on, OTA after first flash |
| `driver/` | `personalinputd`, a macOS user-space driver (Swift) | `make -C driver daemon` |
| `app/` | Local web app (Rust + plain JS) to configure, build and flash all of the above | `cargo build --release` |
| `service/` | **PersonalInputService.app** — holds the macOS permissions, runs the web app and `personalinputd` | `make -C service install` |

The ZMK layout in the repo root is what `zmkfirmware/zmk` `build-user-config.yml` expects, so it stays where it is.

## Devices

| Device | Chip | Firmware | Path |
|---|---|---|---|
| Sofle (left + right) | nice!nano v2 (nRF52840) | ZMK | `config/boards/shields/sofle/` |
| Razer Tartarus Pro | closed firmware | `personalinputd` (analog keys, layers, RGB, Home Assistant) | `driver/` |

## PersonalInputService

```sh
make -C service install   # builds everything, installs ~/Applications/PersonalInputService.app + LaunchAgent
```

One app that starts at login, holds **Input Monitoring** and **Accessibility** (grant both once in
System Settings → Privacy & Security), and supervises the services in `service/services.json` as its
children, so they inherit those permissions and are restarted if they crash. Logs: `service/logs/`.
Double-clicking the app opens the web UI.

Rebuilding a service (`make -C service services`) never needs new permissions; rebuilding the app
itself (`make -C service app` + `install`) does.

## Install on another Mac

Apple silicon, macOS 13+. No Xcode or Rust needed: the binaries come from a GitHub Release.

```sh
curl -fsSL https://raw.githubusercontent.com/allchanzi/personal-input-devices/main/scripts/install.sh | bash
```

The repo may be private: then raw.githubusercontent.com needs auth, so use `gh` (after `gh auth login`):

```sh
gh api repos/allchanzi/personal-input-devices/contents/scripts/install.sh -H "Accept: application/vnd.github.raw" | bash
```

The installer clones the repo to `~/personal-input-devices` (asks; ssh key first, https/gh as fallback),
downloads the latest `personal-input-devices-<version>-macos-arm64.tar.gz` release (with `gh`, or `curl`
plus `GITHUB_TOKEN` for a private repo), copies the binaries into the checkout, installs
`~/Applications/PersonalInputService.app` and the LaunchAgent. Then grant **Input Monitoring** and
**Accessibility** in System Settings → Privacy & Security and open http://localhost:7700.
The checkout must be able to push (ssh key or `gh auth setup-git`): the web app commits keymap changes.

Updating is the same command (or `~/personal-input-devices/scripts/install.sh`). It never touches your
git state (run `git pull` yourself), and it replaces the app bundle only when
`Contents/Resources/bundle.sha` (hash of `service/Sources/main.swift`, `Info.plist` and the icon source)
changed. An ad-hoc signed bundle gets a new signature on every build and macOS drops its permissions, so
an unchanged app is kept and only restarted; the installer says when you must grant permissions again.

Options: `--dir DIR`, `--version v0.2.0`, `--from file.tar.gz` (local tarball), `--yes`, `--dry-run`.

## Release a new version

```sh
git tag v0.x.y && git push --tags
```

`.github/workflows/release.yml` builds on a macOS arm64 runner and publishes the tarball as a GitHub
Release (it can also be started by hand from the Actions tab; without a version it only uploads a
workflow artifact). Build the same tarball locally with `make -C service package` (→ `dist/`); both
run `scripts/package.sh`.

## Web app — http://localhost:7700

- **Sofle keymap** — edit layers and encoders on a picture of the board; saves `config/sofle.keymap`
  (only the `bindings`, `sensor-bindings`, `display-name` and the comment of changed layers are rewritten).
- **Build & flash** — commits *only* the keymap, pushes, follows the GitHub Actions run, downloads the
  `.uf2` files and copies each one as soon as the `NICENANO` drive appears (double-tap reset).
- **Tartarus** — layers, actions, analog actuation, lighting, MQTT; validates with `personalinputd --check`,
  reloads the driver, and shows live key depth.
- **ESPHome** — list/create devices, validate, compile and flash OTA (needs the `esphome` CLI).
- **Service** — permissions, enable/disable/restart services, logs.

It listens on 127.0.0.1 only and rejects writes that do not come from its own page. For frontend work,
stop the `web` service and run `cargo run --manifest-path app/Cargo.toml -- --dev`, which serves
`app/web` from disk.

## Hardware on hand

- 5× nRF52840 (nice!nano compatible)
- 5× ESP32-C3 SuperMini
- ESP32-C3 expansion board
- ESP32-S3 with camera
- Waveshare 1.28" round touch LCD module (GC9A01 + CST816S)

## Adding a ZMK device

1. Add a shield under `config/boards/shields/<name>/`.
2. Add a `board` + `shield` entry to `build.yaml`.

## Adding an ESPHome device

1. Once: `cp esphome/secrets.example.yaml esphome/secrets.yaml` and fill it in (git-ignored).
2. Create `esphome/<name>.yaml`:

   ```yaml
   substitutions:
     name: desk-buttons
     friendly_name: Desk Buttons

   packages:
     base: !include common/base.yaml
     board: !include common/boards/esp32-c3-supermini.yaml
   ```

3. `cd esphome && esphome run <name>.yaml` (first flash over USB, later OTA).

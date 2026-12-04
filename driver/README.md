# Razer Tartarus Pro driver (macOS)

`personalinputd` replaces Razer Synapse for the Tartarus Pro (USB `1532:0244`):

- analog mode: depth 0–255 per key, per-key actuation/release points, repeat rate by depth
- layers (hold / toggle), keys, shortcuts, text, macros, media keys, mouse, scroll, shell commands
- RGB backlight (static / breathing / spectrum, brightness, colour per layer)
- Home Assistant over MQTT discovery: a trigger per input, named triggers, depth sensors,
  active-layer sensor, the backlight as a `light`
- read-only live stream on `127.0.0.1:7745/api/live` for the web app

Configure it from the web app (`app/`, Tartarus page) or by editing `config.yaml`
(reference at the top of the file). Protocol notes: [PROTOCOL.md](PROTOCOL.md).

## Install

The driver runs under **PersonalInputService** (`../service`), the one app that holds the
macOS permissions for everything in this repo:

```sh
make -C service install    # from the repo root: builds everything, installs the app + LaunchAgent
```

Then enable PersonalInputService under System Settings → Privacy & Security → **Input Monitoring**
and **Accessibility**, and `make -C service restart`.

MQTT credentials: `cp secrets.example.yaml secrets.yaml` and fill it in (git-ignored).

| Command | |
|---|---|
| `make daemon` | build `build/personalinputd` (then restart it from the web app or `make -C ../service restart`) |
| `make check` | validate `config.yaml` |
| `make reload` | reload the config in the running driver |
| `make listen` | dump raw HID reports for 30 s |

To stop the driver (the keypad returns to stock mode), disable `personalinputd` on the web app's
Service page, or set `"enabled": false` in `../service/services.json` and `make -C ../service reload`.

## Limits

- The D-pad and thumb key share a keyboard interface macOS will not let us capture exclusively:
  their stock keys (arrows, Alt) always reach macOS. They still switch layers and fire HA triggers.
- In analog mode keys 01–20 only work while `personalinputd` runs. It restores stock mode on exit;
  PersonalInputService restarts it after a crash, and unplugging the keypad also restores stock mode.
- Razer Synapse fights over the device; uninstall it (including its system extensions).

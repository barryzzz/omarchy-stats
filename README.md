# Stats for Omarchy

A native Linux system monitor for the [Omarchy](https://omarchy.org/) status bar, inspired by macOS [exelban/stats](https://github.com/exelban/stats).

![Stats for Omarchy Preview](preview.png)

> Evolved from `omarchy-network-speed` (v0.1) into **Stats** (`omarchy-stats` / `io.github.barryzzz.stats`) in v1.0.0 as a full multi-module hardware monitor for the Omarchy Quattro bar.

Monitors **CPU, GPU, RAM, Disk, Network, and Sensors/Fans** directly in the Omarchy Quattro bar with customizable mini visualizations (line charts, bar gauges, multi-core equalizers, stacked speed readouts) and rich detail + settings panels.

## Bar Widget Styles

Right-click any module in the bar to cycle its chart style on the fly, or customize modules, order, and styles in the built-in Settings tab:

![Bar Widget Styles](assets/bar-styles.png)

| Module | Available Bar Styles | Default |
|---|---|---|
| CPU | `Mini` · `Line` · `Bar` · `Cores` | `Line` |
| GPU | `Mini` · `Line` · `Bar` | `Mini` |
| RAM | `Mini` · `Line` · `Bar` | `Bar` |
| Disk | `Mini` · `Speed` (stacked R/W) · `Bar` | `Mini` |
| Network | `Speed` (stacked ↓/↑) · `Chart` (dual sparkline) · `Compact` (alternating ↓/↑) | `Speed` |
| Sensors | `Mini` · `Stack` (CPU + GPU temp / Fan) | `Mini` |

## Detail Dashboards & Settings

Left-click any bar module to open its dedicated dashboard (with live history charts, per-core bars, top processes, mounted volumes, NIC breakdown, hardware sensors, and visual settings):

![Detail Panels and Settings](assets/panels-gallery.png)

## Features

- **6 core hardware modules** displayed side-by-side in the bar (each independently clickable):
  - **CPU**: total/user/system/iowait breakdown, live history chart, per-core load equalizer, frequency, load average, uptime, and top CPU processes.
  - **GPU**: NVIDIA (in-process NVML via `ctypes`, fallback `nvidia-smi`), AMD (`amdgpu` sysfs/hwmon), and Intel (`i915`/`xe` sysfs) — utilization, VRAM, temperature, power, fan, and graphics clock. Automatically hides on machines without GPU telemetry.
  - **RAM**: live history chart, memory pressure indicator (Linux PSI / usage thresholds), segmented Used/Cached/Buffers breakdown, swap usage, and top memory processes.
  - **Disk**: live read/write throughput chart, deduplicated mounted volumes with capacity bars, and per-drive I/O rates.
  - **Network**: live download/upload speed chart, session totals, local IPv4, link speed / Wi-Fi signal, and per-interface table. Defaults to **physical NICs only** (ignoring VPN/proxy TUNs like `mihomo` or WireGuard), with one-click switching to **All** interfaces.
  - **Sensors**: grouped hardware temperatures, fans (RPM / GPU %), power draw (W), and voltages (V) read directly from Linux `hwmon` + NVML.
- **Built-in visual settings + `shell.json` compatibility**:
  - Toggle and reorder modules, change per-module styles, tune refresh interval (`0.5s`–`5s`), `°C`/`°F`, `B/s`/`b/s`, NIC scope, color alerts, and bar icons directly inside the panel (persisted to `~/.config/omarchy/stats.json`).
  - Also exposes a full `barWidget.schema` so inline overrides in `~/.config/omarchy/shell.json` work seamlessly, and supports `allowMultiple: true` if you want separate module groups in different bar sections.
- **Native Omarchy shell craft**:
  - Follows live Omarchy themes, transparent bar contrast, horizontal & vertical bars, shell motion (`Style.duration`), and live i18n (`en`, `zh-CN`).
  - Zero per-tick subprocess storms: one persistent Python 3 collector reads Linux `/proc`, `/sys`, and NVML directly and exits automatically when the shell stops (`PR_SET_PDEATHSIG`).

## Install

```sh
omarchy plugin add https://github.com/barryzzz/omarchy-stats.git --enable
omarchy bar put io.github.barryzzz.stats --section right
```

### Upgrading from `omarchy-network-speed` (v0.1)

Remove the previous single-purpose plugin first (check `omarchy plugin list` if your installed ID was `io.github.lishoulin.network-speed` or `io.github.barryzzz.network-speed`), then install `io.github.barryzzz.stats`:

```sh
omarchy plugin remove io.github.barryzzz.network-speed --yes
# (or: omarchy plugin remove io.github.lishoulin.network-speed --yes)

omarchy plugin add https://github.com/barryzzz/omarchy-stats.git --enable
omarchy bar put io.github.barryzzz.stats --section right
```

## Interactions

- **Left-click a bar module**: open its detail dashboard (clicking the active module again closes it).
- **Right-click a bar module**: cycle its bar visualization style immediately.
- **Middle-click a bar module**: open the Stats Settings tab directly.
- **Keyboard inside panel**:
  - `h` / `l` or `←` / `→`: switch tabs
  - `1`–`6`: jump directly to a module tab
  - `j` / `k` or `↑` / `↓`: scroll long lists (e.g. Sensors / Settings)
  - `s`: toggle Settings tab
  - `r`: refresh telemetry immediately
  - `Tab` / `Shift+Tab`: switch to adjacent Omarchy bar panels
  - `Esc`: close panel

## Configuration

Interactive changes made inside the panel are saved automatically to `~/.config/omarchy/stats.json`.

You can also override any option per bar slot in `~/.config/omarchy/shell.json` (and even place multiple slots with different module subsets):

```json
{
  "id": "io.github.barryzzz.stats",
  "modules": ["cpu", "ram", "gpu", "net"],
  "intervalMs": 1000,
  "tempUnit": "C",
  "networkBits": false,
  "networkMode": "physical",
  "colorAlerts": true,
  "showLabels": true
}
```

## Requirements

Standard on Omarchy / Arch Linux — no extra packages required:

- `python3` (standard library only)
- Linux `/proc` & `/sys` (`hwmon`, `drm`, `net`, `diskstats`)
- Optional: NVIDIA driver (`libnvidia-ml.so.1` or `nvidia-smi`) for NVIDIA GPU telemetry

## Develop & Test

```sh
# Validate manifest & plugin layout
omarchy plugin validate .

# Lint QML against Omarchy shell imports
qmllint -I "$OMARCHY_PATH/shell" BarWidget.qml Panel.qml BarModuleSlot.qml charts/*.qml views/*.qml

# Smoke-test the telemetry collector once
python3 collector.py --once

# Run unit tests
node tests/test_model.js
python3 -m unittest discover -s tests -v

# Preview the bar widget without touching your running bar
omarchy agent look plugin . --set demoMode=true
```

## Remove

```sh
omarchy plugin remove io.github.barryzzz.stats
```

## Acknowledgments

- Huge thanks to **Serhiy Mytrovtsiy** ([@exelban](https://github.com/exelban)) and the open-source **[exelban/stats](https://github.com/exelban/stats)** project (MIT License) for macOS. The modular architecture, compact menu bar chart styles (Mini, Line chart, Bar chart, multi-core equalizer, stacked network/disk speed), and dropdown detail dashboard design in **Stats for Omarchy** are directly inspired by `exelban/stats` and re-implemented natively for Linux and Quickshell.
- Thanks to the **[Omarchy](https://omarchy.org/)** desktop project and its Quickshell plugin kit (`qs.Ui` / `qs.Commons`).

## License

[MIT](LICENSE)

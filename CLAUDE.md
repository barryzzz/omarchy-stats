# CLAUDE.md

This file provides guidance to coding agents when working with this repository.

## What this is

**Stats for Omarchy** (`omarchy-stats`, plugin id `io.github.barryzzz.stats`,
v1.0.0) — a `bar-widget` plugin for the Omarchy Quattro shell inspired by macOS
`exelban/stats` (by Serhiy Mytrovtsiy).
It displays customizable live hardware monitors (**CPU, GPU, RAM, Disk,
Network, Sensors/Fans**) side-by-side in the status bar with a rich tabbed
detail + settings panel.

## Commands

```sh
# Validate manifest + folder layout
omarchy plugin validate .

# Lint all QML files against installed Omarchy shell imports
qmllint -I "$OMARCHY_PATH/shell" BarWidget.qml Panel.qml BarModuleSlot.qml charts/*.qml views/*.qml

# Exercise the collector and tests directly
python3 collector.py --once
node tests/test_model.js
python3 -m unittest discover -s tests -v

# Visually inspect the bar widget (populated demo state)
omarchy agent look plugin . --set demoMode=true

# Reload / summon in a live Omarchy session
omarchy-shell shell rescanPlugins
omarchy-shell shell summon io.github.barryzzz.stats '{}'
omarchy-shell shell hide io.github.barryzzz.stats
```

## Architecture

- `manifest.json` — Plugin id `io.github.barryzzz.stats`, `kinds: ["bar-widget"]`,
  `allowMultiple: true`, with full `barWidget.schema` and `defaults`.
- `collector.c` + `run-collector.sh` + `collector.py` — Native C11 telemetry
  daemon auto-compiled once into `$XDG_CACHE_HOME/omarchy/` (with transparent
  fallback to `collector.py` when no C compiler is present). Uses kept-open FDs
  with `pread()`, module bitmask filtering, active-tab detail routing
  (`detailTab`), 1-file cached CPU temp polling (avoiding NVMe SMART wakeups
  while closed), lazy NVML `dlopen` with util-only fast path (~0.09 ms), and
  zero-CPU `poll()` pause when the bar is hidden/fullscreen/locked. Exits
  cleanly on stdin EOF or parent death (`PR_SET_PDEATHSIG`).
- `Model.js` — Pure JS (Node-testable): config defaults & merging
  (`mergeConfig(fileConfig, shellSettings)`), module/style helpers, 60-sample
  history ring buffers, rate/byte/bit/temp/freq/power/uptime formatters,
  alert thresholds, and `sanitizeTooltip()` to prevent markup injection into
  Omarchy's `AutoText` tooltip sink.
- `BarWidget.qml` — Root `BarWidget` entry point.
  - Persists user settings to `~/.config/omarchy/stats.json` via `FileView`
    (`atomicWrites: true`) and merges inline `shell.json` overrides.
  - Coordinates multi-monitor instances via `bar.moduleWidgets(moduleName)`:
    only the primary instance runs `collector.py` and broadcasts snapshots to
    peers.
  - Lazy-loads `Panel.qml` on first open (`panelRequested`) so idle memory stays
    low and headless bar previews render cleanly.
- `BarModuleSlot.qml` — Clickable per-module bar slot implementing Omarchy's
  `Bar.qml` `clickTarget` contract (`registerClickTarget`, `triggerPress`,
  `heldButtons`, `tooltipHovered`) so clicks, hover tooltips, and bar
  drag-to-reorder work natively. Renders Mini, Line sparkline, Bar meter,
  Multi-core equalizer, Stacked speed, and Vertical-bar modes.
- `charts/LineChart.qml`, `charts/BarMeter.qml` — GPU-batched `QtQuick.Shapes`
  (`PathPolyline`) and pure Scene Graph `Rectangle` charts (zero `Canvas`
  threads or FBO backing buffers) shared between compact bar slots and
  full-width detail panels.
- `Panel.qml` + `views/{Cpu,Gpu,Ram,Disk,Network,Sensors,Settings}View.qml` —
  `Panel` + `KeyboardPanel` + `PanelKeyCatcher` popup dashboard with a single
  lazy active-tab `Loader` (zero views instantiated while closed), module tab
  bar, live history charts, per-core/process/volume/interface/sensor tables,
  and visual Settings UI.
- `i18n/en.json`, `i18n/zh-CN.json` — Live Omarchy `Commons.Translations`
  catalogs.

## Key Invariants

- **Popup text must always use `Color.popups.text`, never `barForeground`.**
  On transparent bars over light wallpapers `barForeground` turns dark and
  becomes invisible on dark popup cards.
- **UI Safety**: Every plugin-owned `Text` sets `textFormat: Text.PlainText`.
  Dynamic strings sent to `bar.showTooltip(...)` pass through
  `Model.sanitizeTooltip(...)`.
- **Motion**: All durations use `Style.duration(ms)` and `Easing.OutCubic` /
  `Style.easeOut`.
- **Network default**: Physical hardware NICs (`/sys/class/net/<iface>/device`
  present + `operstate == up`) are counted by default so proxy TUNs like
  `mihomo` do not mask real NIC traffic; users can switch to `all` in the panel
  or settings.

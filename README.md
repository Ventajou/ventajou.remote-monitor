# ventajou.remote-monitor

A bar widget for [Omarchy](https://omarchy.com) that shows CPU, memory, disk
and temperature of remote machines over SSH.

Each machine appears in the bar as a name plus one icon and vertical bar per
metric, coloured by metric (CPU blue, memory green, disk amber, temperature
red/pink). Hovering shows exact values. Clicking opens a popup with
horizontal bars and history graphs (1 h / 4 h / 24 h / 1 week), drag-to-
reorder, manual refresh, and add/remove.

## Install

```bash
git clone https://github.com/Ventajou/ventajou.remote-monitor.git \
  ~/.config/omarchy/plugins/ventajou.remote-monitor
omarchy bar put ventajou.remote-monitor --section right
```

Reload plugins with `omarchy-shell shell reloadPlugins` if the bar does not
pick it up immediately.

## Requirements

- SSH **key** authentication. No passwords are supported (polls run with
  `BatchMode=yes`, so they never hang on a prompt).
- The target must be reachable as `user@host` or as an alias in
  `~/.ssh/config`. Host keys must already be accepted — the add probe fails
  with an explanation if not; run `ssh <target>` once manually first.
- Linux: nothing extra (`/proc`, `df`, kernel thermal files). `sensors`
  (lm-sensors) is used for temperature when present, otherwise the kernel
  thermal/hwmon files are read.
- macOS: nothing extra for CPU/memory/disk. macOS has no official
  temperature CLI, so temperature is only shown when `osx-cpu-temp` is
  installed; otherwise the temperature metric is hidden.

## How it works

- One `ssh` invocation per machine per poll collects all four metrics with a
  fixed, read-only remote script. No user input is interpolated into any
  shell command.
- Polls run every **30 s** while a machine is reachable and every
  **5 minutes** while it is not; an unreachable machine shows `n/a` in the
  bar instead of stale values.
- History is kept as downsampled aggregates (raw samples for 1 h in memory,
  5-minute buckets for 24 h, hourly buckets for 7 days) in
  `~/.local/state/omarchy/plugins/ventajou.remote-monitor/history.json`.
  Anything older than a week is pruned. Machine configuration is stored in
  the widget's `shell.json` entry.

## Preview without a host

```bash
omarchy agent look plugin ~/.config/omarchy/plugins/ventajou.remote-monitor \
  --set previewDemo=true
```

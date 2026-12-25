# MachTune Design System

## Mode & Read
- Surface mode: **Operate** (native macOS Apple Silicon hardware telemetry and system tuning workstation).
- Dials: `DESIGN_VARIANCE = 4`, `MOTION_INTENSITY = 4`, `VISUAL_DENSITY = 6`.
- Material reference: Anodized aluminum / machined slate instrument inspired by Braun technical equipment and native macOS engineering tools.

## Color Tokens
Dual-mode via `<meta name="color-scheme" content="light dark">` and CSS `light-dark()`. No pure `#000000` or `#ffffff`. Single locked accent across all surfaces.

| Token | Light | Dark | Role |
|---|---|---|---|
| `--bg-canvas` | `#f4f5f7` | `#111316` | Primary workspace canvas |
| `--bg-rail` | `#eaecf0` | `#171a1f` | Sidebar navigation rail and toolbars |
| `--bg-surface` | `#fbfcfd` | `#1c2026` | Elevated panels and tables |
| `--bg-subtle` | `#eef0f3` | `#232830` | Inset rows, inactive pills, track fills |
| `--ink-primary` | `#15181c` | `#edf0f4` | Primary text and metrics (>12:1 contrast) |
| `--ink-secondary` | `#4a525d` | `#9ca5b4` | Secondary labels and descriptions (>5.8:1) |
| `--ink-muted` | `#5f6875` | `#7d8796` | Technical metadata (>=4.5:1) |
| `--border` | `rgba(21, 24, 28, 0.11)` | `rgba(237, 240, 244, 0.11)` | Structural 1px hairlines |
| `--border-strong` | `rgba(21, 24, 28, 0.22)` | `rgba(237, 240, 244, 0.22)` | Focused and hover outlines |
| `--accent` | `#cf431c` | `#f06238` | Primary actions, active nav, switch ON, primary shader trace |
| `--accent-ink` | `#fbfcfd` | `#111316` | High-contrast label on filled accent buttons |
| `--status-ok` | `#16794c` | `#3ec986` | Verified safe state / active optimization |
| `--status-warn` | `#a85d00` | `#ebb038` | Elevated memory pressure / caution |
| `--status-danger` | `#c42838` | `#f05c6b` | High swap/CPU fault / destructive action |

## Typography
Self-hosted offline WOFF2 (Cyrillic + Latin):
- UI sans: `IBM Plex Sans` (400, 500, 600, 700), fixed rem scale (1.15 step ratio).
- Data mono: `IBM Plex Mono` (400, 500, 600) with `font-variant-numeric: tabular-nums` for telemetry, PIDs, sysctl keys, and timings.

## Radius & Z-Index Scale
- Radii: `--radius-panel: 10px`, `--radius-control: 7px`, `--radius-pill: 999px`.
- Z-index tokens: `--z-rail: 10`, `--z-header: 20`, `--z-drawer: 30`, `--z-toast: 40`.

## Motion
- Curves: `--ease-out: cubic-bezier(0.23, 1, 0.32, 1)`, `--ease-in-out: cubic-bezier(0.77, 0, 0.175, 1)`, `--ease-drawer: cubic-bezier(0.32, 0.72, 0, 1)`.
- Durations: 140-220ms UI feedback; `:active { transform: scale(0.97) }`; keyboard tab switches skip animation; WebGL2 telemetry wave pauses automatically on blur, `prefers-reduced-motion`, or explicit pause toggle.

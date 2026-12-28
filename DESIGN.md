---
version: alpha
name: Apple
description: "Flagship iOS 18 safety instrument adapted from VoltAgent/awesome-design-md Apple. Parchment canvas, white 18px hairline utility cards, one Action Blue interactive accent, SF Pro Display/Text, dark radar stage, frosted bottom dock. Safety red/amber appear only for warning states. Missing, paused, or stale data never looks safe."
colors:
  primary: "#0066cc"
  primary-focus: "#0071e3"
  primary-on-dark: "#2997ff"
  ink: "#1d1d1f"
  body: "#1d1d1f"
  body-on-dark: "#ffffff"
  body-muted: "#cccccc"
  ink-muted-80: "#333333"
  ink-muted-48: "#7a7a7a"
  divider-soft: "#f0f0f0"
  hairline: "#e0e0e0"
  canvas: "#ffffff"
  canvas-parchment: "#f5f5f7"
  surface-pearl: "#fafafc"
  surface-tile-1: "#272729"
  surface-tile-2: "#2a2a2c"
  surface-tile-3: "#252527"
  surface-black: "#000000"
  on-primary: "#ffffff"
  on-dark: "#ffffff"
  danger: "#d93025"
  danger-on-dark: "#ff3b30"
  caution: "#b25e00"
  caution-on-dark: "#ff9f0a"
typography:
  hero-display:
    fontFamily: "SF Pro Display, system-ui, -apple-system, sans-serif"
    fontSize: 34px
    fontWeight: 600
    lineHeight: 1.12
    letterSpacing: -0.4px
  display-lg:
    fontFamily: "SF Pro Display, system-ui, -apple-system, sans-serif"
    fontSize: 28px
    fontWeight: 600
    lineHeight: 1.14
    letterSpacing: -0.3px
  body-strong:
    fontFamily: "SF Pro Text, system-ui, -apple-system, sans-serif"
    fontSize: 17px
    fontWeight: 600
    lineHeight: 1.24
    letterSpacing: -0.374px
  body:
    fontFamily: "SF Pro Text, system-ui, -apple-system, sans-serif"
    fontSize: 17px
    fontWeight: 400
    lineHeight: 1.47
    letterSpacing: -0.374px
  caption:
    fontFamily: "SF Pro Text, system-ui, -apple-system, sans-serif"
    fontSize: 14px
    fontWeight: 400
    lineHeight: 1.43
    letterSpacing: -0.224px
  caption-strong:
    fontFamily: "SF Pro Text, system-ui, -apple-system, sans-serif"
    fontSize: 14px
    fontWeight: 600
    lineHeight: 1.29
    letterSpacing: -0.224px
  fine-print:
    fontFamily: "SF Pro Text, system-ui, -apple-system, sans-serif"
    fontSize: 12px
    fontWeight: 400
    lineHeight: 1.3
    letterSpacing: -0.12px
rounded:
  sm: 8px
  md: 11px
  lg: 18px
  pill: 9999px
  full: 9999px
spacing:
  xxs: 4px
  xs: 8px
  sm: 12px
  md: 17px
  lg: 24px
  xl: 32px
components:
  button-primary:
    backgroundColor: "{colors.primary}"
    textColor: "{colors.on-primary}"
    rounded: "{rounded.pill}"
    minHeight: 50px
  button-secondary-pill:
    backgroundColor: "{colors.canvas}"
    textColor: "{colors.ink}"
    rounded: "{rounded.pill}"
    minHeight: 44px
  store-utility-card:
    backgroundColor: "{colors.canvas}"
    rounded: "{rounded.lg}"
    border: "1px {colors.hairline}"
  floating-sticky-bar:
    backgroundColor: "{colors.canvas-parchment}"
    backdropFilter: "saturate(180%) blur(20px)"
  radar-stage:
    backgroundColor: "{colors.surface-tile-1}"
    textColor: "{colors.on-dark}"
    rounded: "{rounded.lg}"
---

# Design System: Apple (走路別撞牆)

Adapted from [VoltAgent/awesome-design-md `design-md/apple/DESIGN.md`](https://github.com/VoltAgent/awesome-design-md/blob/main/design-md/apple/DESIGN.md) for this iOS pedestrian-alert instrument. Tokens apply to native SwiftUI (`App/ContentView.swift`) and `WebUI/` (`index.html`, `style.css`). `tokens.css` is the documented source; `WebUI/style.css` inlines the same values because hot-update CSP only ships the three WebUI files.

All dimensions are iOS points (`1px` = `1pt` in the WebView).

## 1. Visual Theme

This is a walking safety instrument, not a marketing gallery and not a keepsake scrapbook. The canvas is Apple parchment `#f5f5f7`. Content sits on pure white `#ffffff` utility cards with `18px` corners and a `1px` `#e0e0e0` hairline. Cards are flat: no drop shadows, no decorative gradients, no violet wash.

The radar / camera stage is a dark instrument tile `#272729` (true black `#000000` only as the void behind the plot). Type on that tile is `#ffffff` / `#cccccc`.

There is one interactive accent: Action Blue `#0066cc` (focus `#0071e3`, on dark `#2997ff`). Primary CTAs are full pills, white label, minimum `44pt` (`啟動鏡頭` is `≥ 50pt`). Press scales to `0.95`.

Safety colour is semantic only:

- Danger `#d93025` / on dark `#ff3b30`
- Caution `#b25e00` / on dark `#ff9f0a`

**Hard rule:** missing, paused, stale, or degraded cloud/detection data MUST NEVER show green or imply that the path is safe. The display layer never changes warning-engine decisions. Green, if used at all, is reserved for a confirmed-clear walking state with fresh data and an open gate — never for paused, idle, unknown, or stale.

## 2. Color Roles

| Role | Token | Use |
|---|---|---|
| Canvas | `#f5f5f7` | App / WebUI ground, frosted dock base |
| Card | `#ffffff` | Utility cards, settings groups, secondary pills |
| Hairline | `#e0e0e0` | 1px card border, row dividers |
| Ink | `#1d1d1f` | Headlines, primary labels |
| Secondary | `#333333` | Body on light surfaces |
| Muted | `#7a7a7a` | Version chips, captions, metadata |
| Action Blue | `#0066cc` | Primary CTA, toggles, links |
| Focus Blue | `#0071e3` | Keyboard / focus ring |
| Sky Blue | `#2997ff` | Links on the dark radar tile |
| Radar tile | `#272729` | Bird’s-eye / instrument stage |
| Danger | `#d93025` | Obstacle danger only |
| Caution | `#b25e00` | Caution, paused, degraded, unknown |

Do not use muddy purple, iris, mauve wash, or multi-hue decoration.

## 3. Typography

- Family: `SF Pro Display` / `SF Pro Text` via `system-ui, -apple-system, BlinkMacSystemFont, "PingFang TC", sans-serif`.
- Weight ladder: **400** body (17px, line-height 1.47) and **600** display / headings / strong inline. Avoid 700 walls of bold copy.
- Hero status / distance: SF Pro Display 600, tight negative tracking.
- Captions and version metadata: 12–14px, `#7a7a7a`.
- Chinese uses PingFang TC at the same sizes; keep line-height ≥ 1.4.

Primary walking screen copy is glanceable: one headline, one distance, one subtitle. Technical paragraphs live in disclosures or the Settings sheet.

## 4. Layout

### Native paused / standby cover (`App/ContentView.swift`)

Shown when detection is not running, or after returning from background:

1. **Top utility row** (safe-area padded): compact status badge on the left, version chip `vX.XX / UI …` on the right. The version never floats over the title or the Dynamic Island.
2. **Status hero**: icon + `偵測已暫停` / `尚未開始偵測` (Display 600) + one-line subtitle `目前沒有保護，請啟動鏡頭開始偵測`.
3. **White 18px utility card**:
   - Collapsible `降級原因（N 項）` disclosure, collapsed by default.
   - Single-row PiP 背景偵測 toggle, Action Blue tint, one-line status. Long PiP legal copy lives in an info disclosure.
   - Additional native toggles (auto speed, map, Metal, cloud) in a second disclosure.
4. **Frosted bottom dock** above the home indicator:
   - Primary full-pill Action Blue `啟動鏡頭` (≥ 50pt).
   - Two-column secondary row: `警告聲音` + `顯示介面`. Never three identical stacked full-width pills.

### WebUI walking screen

Three glanceable bands, portrait and landscape, zero overlap:

1. Closest obstacle / status card (white, 18px, hairline).
2. Dark radar instrument tile.
3. Frosted bottom action dock: Start/Stop, Sound, Settings.

Settings is an Apple-style sheet: grouped white cards, hairline rows, Action Blue switches.

### Version badge

`v2.16 / UI …` is metadata. It belongs in a structured top row or a compact trailing chip with safe-area top padding. It must not collide with `⚠ 偵測已暫停` or any header title on notch or Dynamic Island devices.

Bundled WebUI identity comes from `WebUI/version.json` (`YYYY.MM.DD-seq`). `Sources/WebUILoader.swift` loads a signed hot-update pack only when it is strictly newer than that marker and passes signature + hash checks; otherwise the bundled trio loads. Display layer still never alters warning decisions.

## 5. Components

**Utility card** — `#ffffff`, `18px` radius, `1px #e0e0e0`, padding 16–24px, no shadow.

**Primary pill** — `#0066cc`, white 17px/600 label, `9999px` radius, min height 50pt, press `scale(0.95)`.

**Secondary pill** — white fill, ink label, hairline, min height 44pt.

**Toggle** — Action Blue on-state. Never green for “on”.

**Disclosure row** — 44pt min, title 17/600, trailing chevron, expands in place.

**Frosted dock** — parchment at ~80% + `backdrop-filter: blur(20px)` / SwiftUI `.ultraThinMaterial`.

**Radar stage** — `#272729`, 18px radius, light chips for tilt / speed / fps.

## 6. Elevation

- Flat cards and buttons.
- Hairline instead of shadow.
- Backdrop blur only on the sticky dock, sub-nav, and sheets.
- No decorative gradients.

## 7. Do / Don't

Do:

- Keep the walking screen to status, radar, and three actions.
- Put verbose degraded reasons and PiP essays in disclosures.
- Honour safe areas on every iPhone size.
- Keep every existing control, sheet, calibration field, and bridge DOM id.

Don't:

- Float the version capsule over titles.
- Stack three giant identical pills.
- Paint paused / stale / missing-cloud states green.
- Let WebUI restyle or override warning-engine outcomes.
- Change `bridge.js` contracts, CSP, or the three-file hot-update trio names.

## 8. Motion

Press: `transform: scale(0.95)`. Disclosure: short ease. Honour `prefers-reduced-motion`.

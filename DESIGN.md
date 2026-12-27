---
version: alpha
name: Iris Keepsake
description: "A soft, personal iOS style: white rounded cards resting on a pearl-grey ground under wide, barely-there violet shadows; round white controls; a periwinkle-to-mauve summary card carrying one oversized white number; soft multi-hue glyphs and gradient discs for content — and a single saturated iris circle floating above everything as the next action."
colors:
  primary: "#5E55D6"
  primary-top: "#6A61E2"
  primary-pale: "#A99CF0"
  wash-top: "#8683BE"
  wash-bottom: "#A183B4"
  halo-pink: "#F9D5E5"
  halo-lilac: "#DCD5FB"
  halo-ice: "#D6E8FB"
  light:
    ground: "#F2F0F5"
    ground-top: "#F8F3F4"
    page: "#FDFCFD"
    card: "#FFFFFF"
    chip: "#ECEAF0"
    hairline: "#E9E7EC"
    ink: "#111114"
    body: "#1F1F24"
    grey: "#8A8A92"
    faint: "#B9B8C0"
    slate: "#47465E"
  dark:
    ground: "#0E0D12"
    card: "#1C1B22"
    ink: "#F4F3F7"
    grey: "#A3A2AC"
typography:
  hero-figure: { fontFamily: SF Pro, fontSize: 58px, fontWeight: 700, lineHeight: 1.0, letterSpacing: -1.5px }
  screen-title: { fontFamily: SF Pro, fontSize: 31px, fontWeight: 700, lineHeight: 1.15, letterSpacing: -0.5px }
  side-figure: { fontFamily: SF Pro, fontSize: 21px, fontWeight: 700, lineHeight: 1.15 }
  card-title: { fontFamily: SF Pro, fontSize: 16.5px, fontWeight: 600, lineHeight: 1.25 }
  body: { fontFamily: SF Pro, fontSize: 15px, fontWeight: 400, lineHeight: 1.35 }
  note: { fontFamily: SF Pro, fontSize: 13px, fontWeight: 400, lineHeight: 1.3 }
rounded: { thumb: 9px, picture: 13px, tile: 18px, card: 20px, suggestion: 22px, sheet: 34px, full: 9999px }
spacing: { side: 16px, card-gap: 12px, card-pad: 14px, control: 38px, float: 56px }
---

# Design System: Iris Keepsake (iOS)

All dimensions are iOS points (the front matter writes them as `px`; 1px = 1pt). Everything here describes the *style*. The example screens it was drawn from are only examples — carry the treatment to whatever the product is.

## 1. Visual Theme & Atmosphere

Iris Keepsake looks like a small box of keepsakes laid out on pearl-grey felt. The ground is a warm, almost colourless pearl (`#F2F0F5`) with a breath of pink at the very top (`#F8F3F4`). Everything the person owns sits on it in **white cards with 20pt continuous corners**, lifted by a shadow so wide and so pale (violet-grey at 7%) that you feel it more than see it. There are no borders on cards, no hard lines, no square corners. Top controls are **38pt white circles and capsules** with the same soft shadow — never bare glyphs, never a filled bar.

Colour is rationed in three tiers. **Tier one is a single saturated iris (`#5E55D6`)**: each screen spends it on at most one round button that says "this is the next action" — a floating circle (add), or a small circle in the top bar (confirm, edit). **Tier two is one washed summary card** — a quiet periwinkle-to-mauve gradient (`#8683BE → #A183B4`) with white type and one oversized white number; it is the only coloured surface. **Tier three is soft content colour**: each list glyph may take its own gentle hue, small gradient discs and squares stand for kinds of things, chart bars run through a pastel spectrum, and pictures bring the rest. Tier three is always small and scattered; it never becomes a fill for buttons or panels.

Type is the plain system grotesk: a bold 31pt near-black screen title, modest 15–16.5pt content, cool mid-grey metadata. A screen reads top to bottom as: bold title → the washed summary card → white cards → the iris circle hovering bottom-right.

One more device is kept for special occasions: a **pastel halo** — blurred pink, lilac and ice-blue light behind a frosted card. It appears only where the app itself offers a thought (a suggestion, a prompt, a tip), never as general decoration.

The mood is gentle, private, a little precious: a personal collection, not a dashboard.

**Key Characteristics:**
- Pearl ground `#F2F0F5` (top fades from `#F8F3F4`); a text-first writing/reading page goes near-white `#FDFCFD`
- White cards, 20pt continuous radius, no border, wide violet-grey shadow at 7% — the default container for everything
- At most one iris `#5E55D6` element per screen, always a circle: floating 56pt, or 38pt in the top bar
- One washed summary card `#8683BE → #A183B4` with white text and a 58pt bold white figure
- Top controls are 38pt white circles / capsules with ink glyphs and a soft shadow
- System grotesk only; bold 31pt titles, semibold 16.5pt card titles, grey `#8A8A92` metadata
- Soft multi-hue content marks: coloured filled glyphs, two-stop gradient discs, pastel capsule chart bars
- Pictures live *inside* cards with 8pt of white around them, 13pt corners, tiled with 3pt gaps
- Cards holding an item end with a hairline and a foot row: pale-iris sparkle · grey timestamp · ellipsis
- Pastel halo (pink / lilac / ice) only behind app-authored suggestion cards, at most one per screen
- Capsule and circle are the only control shapes

## 2. Color Palette & Roles

### Accent
- **Iris** (`#5E55D6`): the floating action circle or the top-bar action circle; drawn as a vertical gradient `#6A61E2 → #5E55D6`. Also allowed as a 2pt ring marking "today / current" on a calendar disc, and as the hue of one category glyph among others. Never text, never a link colour, never a card, tab or header fill.
- **Pale Iris** (`#A99CF0`): the tiny sparkle mark in foot rows, one app-suggested sentence inside body text (semibold), and progress fills on white cards.

### Summary Wash
- **Periwinkle → Mauve** (`#8683BE` top → `#A183B4` bottom): the one summary card. Content on it is white; secondary text is white at 78%.

### Ground & Surfaces
- **Pearl Ground** (`#F2F0F5`): every screen that has cards. Its top half fades down from **Pearl Pink** `#F8F3F4`.
- **Page White** (`#FDFCFD`): ground for a writing/reading page where text sits directly on the page.
- **Card White** (`#FFFFFF`): cards, top controls, sheets, floating bars.
- **Chip Grey** (`#ECEAF0`; on the ground `#E4E2EA`): small quiet controls — a 24–30pt circle behind a plus or ellipsis, progress tracks, chips inside a card.
- **Hairline** (`#E9E7EC`): 1pt rules inside cards. Empty outlines `#DDDAE3`.

### Text
- **Ink** (`#111114`): titles, card titles, row labels, glyphs in white controls.
- **Body** (`#1F1F24`): paragraphs.
- **Grey** (`#8A8A92`): metadata, counts, section labels, timestamps.
- **Faint** (`#B9B8C0`): chevrons, axis labels, weekday letters, inactive page dots.
- **Slate** (`#47465E`): text on suggestion cards.

### Content Hues (tier three)
Glyph hues — one per row, medium-soft, never neon: apricot `#F0A23A`, rose `#EC6F78`, dusty blue `#5C82C0`, iris `#5E55D6`, teal `#3FAFB8`, neutral `#8E8E96`.

Swatch pairs (top → bottom) for gradient discs, row squares and picture-less tiles:

| Name | Top | Bottom | Glyph on it |
|------|-----|--------|-------------|
| Day | `#4A96E2` | `#B5DAF7` | white |
| Dusk | `#7A58B0` | `#FFB45E` | white |
| Sea | `#2F7FB8` | `#9BD0EC` | white |
| Night | `#1B1F5A` | `#7C5FAE` | white |
| Slate | `#39475C` | `#A9B8C4` | white |
| Dawn | `#9FB0E6` | `#FFC9A6` | white, or none |
| Rose | `#F3B6C6` | `#FBE2C6` | Slate `#47465E`, or none |
| Mist | `#C6D4D2` | `#EEEDE6` | Slate `#47465E`, or none |

Chart spectrum, left to right across the x-axis: `#5E55D6` → `#8C78DB` → `#F5A8C2` → `#7DBDF2` → `#F7B061` → `#EB7A94` → `#8C78DB`.

### Halo
Pink `#F9D5E5`, Lilac `#DCD5FB`, Ice `#D6E8FB` as blurred blooms; suggestion-card fill `#EEF3FD → #ECE7FD → #F8E6F2` (top-left to bottom-right).

### Semantic
- No red/green for money or status. Say it with a sign or a word; values stay Ink. A destructive label may be rose `#EC6F78`.
- Done / not-done: a filled disc with a white check vs. a 1.2pt `#DDDAE3` outline circle.
- Dark (derived, not in the reference): ground `#0E0D12`, cards `#1C1B22` without shadows, Ink `#F4F3F7`, Grey `#A3A2AC`; iris and wash unchanged.

## 3. Typography Rules

### Font Family
- **Everything**: `SF Pro` — the iOS system font, default design. No rounded, serif, mono or condensed faces.
- **Chinese**: SF Pro has no Chinese glyphs — set Chinese in `PingFang SC` (Semibold where the table says 600/700, Regular for 400). No negative tracking on Chinese titles; Chinese paragraphs and suggestion text get line height 1.5.
- **Digits**: proportional; tabular where values stack in a right-aligned column.

### Hierarchy

| Role | Size | Weight | Colour | Notes |
|------|------|--------|--------|-------|
| Hero Figure | 58pt | 700 | White | Tracking −1.5pt. Only on the summary wash; one per screen |
| Screen Title | 31pt | 700 | Ink | Tracking −0.5pt. Left-aligned under the top controls |
| Side Figure | 21pt | 700 | White / Ink | Secondary numbers beside the hero figure |
| Suggestion | 19pt | 600 | Slate | Text on a halo suggestion card |
| Group Head | 18pt | 700 | Ink | A bold word on the ground that breaks a long feed (a month, "Earlier") |
| Item Title | 16.5–17pt | 600 | Ink | Title inside an item card; title of a stat card |
| Row Label | 16.5pt | 400 | Ink | List rows |
| Row Value | 16pt | 400 | Grey | Trailing count / value in a list row |
| Reading Body | 16pt | 400 | Body | Text on a writing/reading page, +3pt leading |
| Card Body | 15pt | 400 | Body | Paragraph inside a card, +2.5pt leading |
| Section Label | 15pt | 600 | Grey | On the ground above a card; white when it labels the wash |
| Unit | 15pt 600 / 13pt 500 | — | White; 2nd line 78% | Two short lines beside the hero figure |
| Subtitle | 14pt | 400 | Grey | Under a screen title; 13.5pt 600 when it sits above the title |
| Note | 12.5–13pt | 400 | Grey | Timestamps, notes in card headers, captions |
| Micro | 11–11.5pt | 500–600 | Faint | Axis labels, weekday letters |

### Principles
- **One bold title per screen**, then nothing above 21pt except the hero figure on the wash.
- **Three weights**: 700 titles and figures, 600 card titles and labels, 400 rows and prose.
- **Title Case for section and card names** in English ("Current Streak"); sentence case for content. No ALL CAPS, no letter-spaced eyebrows.
- **Grey means supporting**: counts, dates, units are `#8A8A92`. Never tint text iris to make it important.
- **Left-aligned**; trailing values right-aligned; only weekday letters, bar labels and tab labels are centred.

## 4. Component Stylings

Shadow values are named here and listed in §6.

### Buttons & Controls

**Floating Action Circle**
- 56pt circle, vertical gradient `#6A61E2 → #5E55D6`, 1pt inner keyline white at 22%, *iris float* shadow
- Glyph: `plus` (or the product's one creation glyph), 24pt medium, white
- Position: bottom-trailing, 16–20pt from the edge, 14pt above the safe area; it floats *over* scrolling cards and may overlap one
- **For**: the single most frequent creation action of the product, on overview and feed screens. Not navigation, not a secondary action.

**Top-bar Action Circle** — on a detail, editing or composing screen the iris moves into the control row instead: a 38pt iris circle at the trailing end, white glyph 16pt semibold (`checkmark` to confirm, `pencil` to edit), shadow `rgba(94,85,214,0.35)` 0 3 16. That screen has no floating circle. A screen with no primary action has no iris at all — that is fine.

**Labelled Primary Button (when an action needs words — "Save", "Continue")** — not in the reference; same language: a full-width iris capsule 52pt tall, gradient and shadow as the floating circle, label 17pt 600 white. It is that screen's one iris element.

**White Control Circle / Capsule (top bar)**
- 38pt white circle, *control* shadow; glyph 16pt semibold Ink
- Two related glyphs share one 38pt-tall white capsule (15pt side padding, 16pt between glyphs); a disabled glyph is Faint
- Use for back, share, search, more, undo, profile. Leading: back. Trailing: up to four controls, 10pt apart.
- Secondary labelled button: the same white capsule, 44pt tall, label 16pt 600 Ink.

**Chip Circle** — 24pt (`#E4E2EA`, on the ground) or 30pt (`#ECEAF0`, in a card/sheet) circle with an 11–13pt bold Ink glyph (`plus`, `ellipsis`, `xmark`); on a picture, white at 85%. For small per-section actions.

**Chips / Segments** — not in the reference. On the ground: selected = white capsule 32pt tall with the control shadow, label 14pt 600 Ink; unselected = no fill, 14pt 500 Grey. Inside a white card the selected fill is `#ECEAF0`. Never iris.

**Glyphs** — filled symbol variants, medium weight. With an outline-only icon set, use stroke 2–2.2 and, for content-hue glyphs, also fill the shape with the same hue at ~25%.

### Cards

**Base Card**
- White, 20pt continuous radius, no border, *card* shadow
- Full content width (16pt side margins); 12pt between cards (14pt between item cards in a feed)
- Padding 14pt sides, 13pt top, 10–12pt bottom when led by a title; 8pt all round when led by a picture

**Summary Wash Card (hero)**
- 20pt radius, vertical gradient `#8683BE → #A183B4`, *wash* shadow; 126–146pt tall (to ~160pt with a bottom strip); padding 16pt sides, 14pt top, 8–12pt bottom
- Texture: four 1pt concentric circle outlines in white at 10% → 5%, centred beyond the lower-right corner (radii ≈ 0.6–1.4× card height), plus a faint white glow top-left. Subtle; skip rather than overdo.
- Layout: a white 15pt 600 label top-left; the **hero figure** (58pt 700 white) bottom-left with a two-line unit to its right, the unit's last line sharing the figure's baseline (15pt 600 / 13pt 500 at 78%); on the right, a column of one or two **side stats** — a 14pt glyph + 21pt 700 figure, and under it a 12.5pt 500 label at 78%
- A currency sign goes before the hero figure at half size (28pt 700), on the baseline; or name the currency in the unit
- Optional bottom strip: seven 26pt discs (white at 24% with a white check; the current one solid white with a mauve check) over 11.5pt letters — any 5–7-step recent-progress strip. Or a 6pt capsule progress line (track white at 24%, fill white) with what it measures said in the unit line.
- **Good for**: the one number that sums up the screen — a streak, a balance, what is left of a budget, this week's total — plus up to two supporting figures. If the product has more numbers, the label may carry one qualifier ("Budget · ¥4,000") and the rest go into the next card. **Not for**: lists, long text, buttons. One per screen; not every screen needs one.

**Picture Card** — a card whose whole face is an image (a map, a cover, a photo): 20pt radius, 124–200pt tall, card shadow. A white 15pt 600 label and a 21pt 700 figure sit top-left over a soft blue-grey scrim that fades out within a third of the card. Round 22–40pt gradient discs with a 2–3pt white ring can mark points on it.

**Item Card (feed entry)**
- Base card with 8pt padding (12pt at the bottom)
- Top (optional): pictures. One picture: full card width, ~150pt, 13pt radius. Several: a **mosaic** 168pt tall, clipped to 13pt — one tall tile at 46% width beside a 2×2 grid, 3pt white gaps.
- Title 16.5pt 600 Ink, inset 6pt more, 12pt below the picture
- Body 15pt Body-colour, +2.5pt leading, 8pt below; an optional small thumbnail (74×60pt, 8pt radius) to its left, 10pt gap
- **Foot row**: a 1pt hairline, then 9pt below it a `sparkle` 11pt bold Pale Iris + timestamp 12.5pt Grey, and a trailing `ellipsis` 14pt bold Grey
- Any part may be missing (text-only, picture-and-title-only). **Good for**: one dated thing the person made or received — an entry, a note, an order, a post. **Not for**: settings, dense tables.

**Stat Card** — base card; header row with title 16.5pt 600 Ink left and one 13pt Grey note right ("24 of 26 days", "Mostly at 5 PM"); then one visual (see Data) 10–12pt below. One chart per card.

**Small Stat Tile** — white, **18pt radius**, 10pt padding, card shadow: a 46pt square thumbnail (9pt radius: picture, or a swatch gradient with a glyph) + three lines: 12pt Grey caption, 15pt 600 Ink name, 12.5pt Grey value. Two side by side, 12pt gap. **Good for**: "most / least / latest" call-outs. As a **quick-action tile** (3–4 in a row, 10–12pt gaps, ~72pt tall): a 22pt hue glyph over a 13pt 500 Ink label, centred.

### Lists

**List Card**
- One base card holding all rows; no padding of its own
- Row: 52pt tall (46–56), 14pt side padding; a 19pt medium **filled glyph in its own content hue** centred in a 30pt slot; 12pt gap; label 16.5pt 400 Ink; trailing count 16pt Grey, then `chevron.right` 12pt semibold Faint
- Hairline between rows, 1pt `#E9E7EC`, from the label edge (56pt in) to the card's edge; none after the last row
- **Good for**: collections, categories, settings, navigation into subsets. About six rows per card; split longer lists with a section label.

**Two-line Row (records: transactions, sessions, messages)** — derived from the list row and the stat tile: 62pt tall in a list card; leading 40pt rounded square (10pt radius) — a picture thumbnail, or a swatch gradient with an 18pt glyph; title 16pt 600 Ink over 12.5pt Grey meta; trailing value 16pt 600 Ink (tabular) with an optional 12.5pt Grey line under it; hairline from the text edge (66pt in). No chevron when a value is present.

**Fact Row (label → value)** — a list row without glyph: label 16pt 400 Ink left, value 16pt 400 Grey right, 48pt tall, hairline from 14pt. A 20pt gradient disc may precede a value that names a kind.

**Section Label** — on the ground above a card: 15pt 600 Grey, inset 6pt from the card edge, 18pt above and 8pt below; optional trailing 24pt chip circle or a 13pt Grey "See all". **Group Head**: 18pt 700 Ink, 20pt above, 10pt below — only for breaking a feed by time.

**Status Line** — one quiet line on the ground under the last card: sparkle 11pt Pale Iris + a 13pt Grey sentence ("Last saved yesterday at 4:52 PM").

### Data

**Capsule Bar Chart**
- Bars are capsules, bottoms aligned; no axes, gridlines or value labels on bars
- Many slots (12–31): bars ≤9pt wide, centred in equal slots; 3–4 axis labels below (11pt 500 Faint), left-aligned to their slots
- Few slots (5–7): bars 14–18pt wide, centred in equal slots, tallest bar using the full plot height; one label under every bar, centred (11pt 500 Faint; the current slot's label 600 Ink)
- Colour: one flat colour per bar taken along the chart spectrum from first slot to last. Zero = a 5pt stub at 25% opacity. (The spectrum's iris end is content colour; it does not count as the screen's iris element.)
- Plot height 62–176pt; labels 6pt below. The reading ("Mostly at 5 PM", "avg ¥109") goes in the card header's grey note.

**Disc Calendar / Dot Grid** — 7 equal columns; weekday letters 11pt 600 Faint; rows 26–33pt. A recorded day is a **20pt gradient disc** (swatch pair by kind); a missed day a 7pt `#E2E0E8` dot; a future day a 20pt 1.2pt `#DDDAE3` outline; today gets a 2pt iris ring at 27pt. Good for any history-by-day view; the disc alone works as a category mark elsewhere (legend, pin, fact-row value).

**Progress on white** — 6pt capsule line, track `#ECEAF0`, fill Pale Iris `#A99CF0`. Prefer the line or the disc strip to rings.

### Navigation

**Top Bar** — no bar fill, no centred title. A row of white control circles 4pt below the safe area; the screen title (31pt bold) sits 14pt *below* that row with a 14pt Grey subtitle under it. On a root screen there is no back circle: a 13.5pt 600 Grey line (date or greeting) sits above the title, with one white circle (more, search or profile) trailing on the title's level.

**Tab Bar (when the product has top-level sections)** — the reference navigates from its home screen by list rows and has no tab bar; prefer that for 2–3 destinations. When tabs are needed, draw them as the same white floating controls:
- A white capsule floating 8pt above the safe area, 60pt tall, 16pt from the leading edge, control shadow widened to 0 6 28
- 3–4 equal slots; each a 22pt glyph over a 10.5pt label. Current: Ink glyph, label 600 Ink, on a `#ECEAF0` capsule 48pt tall inside the bar. Others: Grey. No iris in the tabs.
- The **floating action circle sits in the same row to the capsule's right** (12pt gap, 16pt from the trailing edge, vertically centred on the capsule): the bottom reads "white capsule + iris circle". Without a creation action the capsule spans the full width.
- Content scrolls behind; a list card may be cut by the bottom edge. On a short screen (≤852pt) shrink the chart card or show three rows rather than tightening type.

**Bottom Sheet** — white, top corners 34pt, *sheet* shadow, no scrim when it is part of the page. Inside: content, then a 1pt hairline inset 20pt and a 12pt Grey footnote with a trailing 30pt chip circle.

### Distinctive Components

**Halo Suggestion Card**
- 22pt radius, fill `#EEF3FD → #ECE7FD → #F8E6F2` diagonal, 1.2pt white keyline at 90%, *halo* shadow; text 19pt 600 Slate `#47465E` (Chinese 17pt), padding 18/16pt, top-left aligned
- Behind it, the halo: three blurred ellipses (~34pt blur) — pink low-left, lilac high-centre, ice low-right — that spill ~24pt beyond the card's edges and are layered *beneath* neighbouring cards, never over them. Where blur is unavailable, keep the gradient fill and lilac shadow and drop the blooms.
- **As a carousel in a sheet** (the reference): cards 270×140pt, neighbours at 80% opacity peeking in from both edges (14pt gaps); 6.5pt page dots 20pt below — current Ink, others Faint at 70%
- **As a single card in a scrolling page**: full content width like any card, height hugging its text (min 96pt), last in the stack; an optional sparkle + 12.5pt Grey caption line inside, under the text ("Based on this month")
- **Good for**: something the app proposes — a prompt, a tip, an insight, an AI answer. **Not for**: the person's own content, navigation, promos. One halo area per screen.

**Suggested Line in text** — one sentence in Pale Iris `#A99CF0` 600 between the person's own paragraphs: the app's voice inside their writing.

**Pictures** — rounded tiles (8–14pt), inside a card or on the near-white page with 16pt margins; never full-bleed, never with text baked on (except the Picture Card label). Without real imagery, use a swatch gradient or a flat illustration in the soft palette. A reading-page lead picture is 176–280pt tall, 14pt radius, with an optional 24pt white-85% close circle top-right.

## 5. Layout Principles

### Spacing System
- Base unit 2pt; common steps 3, 6, 8, 10, 12, 14, 16, 18, 20
- Screen side margin 16pt for cards; text set directly on a page is inset 24pt
- Between cards 12pt; feed item cards 14pt; title block → first card 14–16pt
- Inside title-led cards 14pt; inside picture-led cards 8pt (text there inset a further 6pt)

### Screen Archetypes
Map a product screen to the nearest one.
1. **Home / overview** (pearl): date line + title → summary wash card → a picture card or stat card → section label → list card → status line; floating circle bottom-right.
2. **Feed** (pearl): control row → title + count subtitle → item cards, broken by group heads; floating circle over the feed.
3. **Insights** (pearl): control row → title + subtitle → wash card with a progress strip → stat cards (calendar, chart) → a pair of small stat tiles. No iris needed.
4. **Write / read** (near-white `#FDFCFD`): control row ending in the iris action circle → lead picture → title 17pt 600 → paragraphs directly on the page (24pt inset) → a bottom sheet with halo suggestions.

### A Typical Home Screen (summary number + small chart + quick actions + recent list + tabs)
Top to bottom on the pearl ground, 16pt margins:
1. **Header**: grey date line, bold 31pt title, one white control circle trailing.
2. **Summary wash card** (≈140pt): label, hero figure with its two-line unit, one or two side stats on the right; if a ratio matters, the white 6pt progress line along the bottom.
3. **Small chart**: a stat card ~130pt tall — title + grey note, a 5–7-bar capsule chart ~64pt high. (Or two small stat tiles when there is no series.)
4. **Quick actions**: a section label, then a row of 3–4 quick-action tiles.
5. **Recent list**: a section label with a trailing "See all", then one list card of two-line rows — 3–5 rows; it may run under the tab bar.
6. **Bottom**: floating white tab capsule + the iris circle to its right.

Keep the order (wash card first, lists last); drop pieces the product does not have rather than inventing filler. Do not add a second wash card or a second iris button to "balance" the page.

### A Record Detail Screen (a transaction, an order, a session)
The reference detail is a writing page; for a read-only record use the pearl ground and cards: control row (white back circle; trailing white share/more circles, ending in the **iris 38pt edit circle** when the record is editable) → the record's name as the 31pt title + grey subtitle → a wash card with the record's key figure, *or* a lead picture card → a list card of fact rows → an item-style card for notes with a foot row → optionally one full-width halo suggestion card if the app has something to say.

### Whitespace Philosophy
- **Cards carry everything**: only titles, section labels, group heads and the status line sit bare on the pearl.
- **Soft, not sparse**: 12pt gaps keep cards reading as one stack; no large empty bands, and no stretching cards to fill the height.
- **Let it float**: the iris circle and tab capsule hover over content instead of reserving a bar.

### Border Radius Scale
8–10pt thumbnails and row squares · 13–14pt pictures · 18pt small tiles · 20pt cards · 22pt suggestion cards · 34pt sheet top · capsule/circle for every control, bar and progress line. Continuous (squircle) corners; nothing square.

## 6. Depth & Elevation

| Level | Shadow (CSS-style: colour, x y blur) | Use |
|-------|-----------|-----|
| Ground | none | Page |
| Card | `rgba(58,46,92,0.07)` 0 6 28 + `rgba(58,46,92,0.03)` 0 1 4 | White cards, tiles, picture cards |
| Control | `rgba(58,46,92,0.10)` 0 3 14 | White circles, capsules, tab capsule |
| Wash | `rgba(161,131,180,0.30)` 0 8 28 | Summary wash card |
| Iris float | `rgba(94,85,214,0.42)` 0 8 28 | Floating action circle, labelled primary |
| Halo | `rgba(140,123,224,0.22)` 0 8 32 + blurred blooms | Suggestion card |
| Sheet | `rgba(90,62,140,0.14)` 0 −6 44 | Bottom sheet |

(SwiftUI `shadow(radius:)` takes half the CSS blur: card = radius 14, control = 7.)

**Shadow philosophy**: always violet-tinted, wide and faint — a whisper. A coloured element casts its own colour. Never neutral black, never tight or dark, never a border in place of a shadow. On the near-white page, pictures and text carry no shadow; only controls and the sheet do.

**Motion**: gentle springs, 250–350ms; cards fade and rise 8pt; the floating circle scales to 0.94 on press with a soft haptic; chart bars grow from the baseline once.

## 7. Do's and Don'ts

### Do
- Paint the ground pearl `#F2F0F5` with the faint `#F8F3F4` top; put content in white 20pt cards with the wide 7% violet shadow
- Spend iris `#5E55D6` on one round action per screen — floating on overviews and feeds, in the top bar on detail and editing screens
- Lead overview screens with one periwinkle-to-mauve wash card and a 58pt white figure
- Make top controls 38pt white circles/capsules with Ink glyphs
- Give list glyphs individual soft hues; use two-stop gradient discs and squares for kinds and days
- Keep pictures inside cards with 8pt white margins, 13pt corners and 3pt mosaic gaps
- Close item cards with hairline + sparkle · timestamp · ellipsis
- Draw charts as pastel capsule bars with faint labels and no gridlines
- Reserve the pastel halo for app-authored suggestions
- When the product needs something not listed, build it from white capsules, chip-grey circles and the soft palette

### Don't
- Don't outline cards or use square or tight (<8pt) corners
- Don't use iris on text, links, tabs, chips or card fills, or on two elements at once
- Don't add a second saturated colour or a second washed card; no full-bleed saturated headers
- Don't use dark, tight or neutral-black shadows
- Don't leave bare glyph buttons on the ground — put them in a white circle
- Don't colour money or status red/green
- Don't set ALL-CAPS or letter-spaced labels; no rounded, serif or mono faces
- Don't spread the halo behind ordinary cards, over neighbouring cards, or use it twice on a screen
- Don't run pictures edge to edge; don't lay white cards on the near-white page
- Don't draw gridlines, axis lines or square-ended bars
- Don't use a system tab bar or a filled navigation bar — navigation floats as white capsules

## 8. Responsive Behavior

| Device | Width | Key Changes |
|--------|-------|-------------|
| iPhone SE / mini | 375pt | Wash card 126pt; chart plot ≥62pt; calendar rows 26pt; mosaic 150pt |
| iPhone 17 / Pro | 393–402pt | Compact reference layout; list rows 48–52pt |
| iPhone Pro Max | 430–440pt | Wash card 146pt; picture card to 200pt; list rows 56pt; chart plot to 176pt |
| iPad | 768pt+ | A single card column, max 560pt, centred on the pearl |

- Flexible pieces absorb height: picture cards, chart plots, calendar rows, lead pictures. Type, radii and control sizes stay fixed.
- Touch: control circles 38pt drawn / 44pt hit; rows ≥46pt; floating circle 56pt.
- Safe areas: the ground runs under the status bar and home indicator; the floating circle and tab capsule sit 8–14pt above the bottom safe area; a sheet extends to the screen bottom.

## 9. Agent Prompt Guide

### Quick Color Reference
- Ground `#F2F0F5` (top `#F8F3F4`) · reading page `#FDFCFD` · card `#FFFFFF`
- Chip grey `#ECEAF0` / `#E4E2EA` · hairline `#E9E7EC` · outline `#DDDAE3`
- Ink `#111114` · body `#1F1F24` · grey `#8A8A92` · faint `#B9B8C0` · slate `#47465E`
- Iris `#5E55D6` (gradient top `#6A61E2`) · pale iris `#A99CF0` · wash `#8683BE → #A183B4`
- Halo `#F9D5E5` / `#DCD5FB` / `#D6E8FB`; suggestion fill `#EEF3FD → #ECE7FD → #F8E6F2`
- Glyph hues `#F0A23A` · `#EC6F78` · `#5C82C0` · `#3FAFB8` · `#8E8E96`

### Example Component Prompts
- "Build an Iris Keepsake home screen. Ground: vertical gradient `#F8F3F4 → #F2F0F5` ending mid-screen. Header: a 13.5pt semibold `#8A8A92` date line over a 31pt bold `#111114` title, with a 38pt white circle (shadow `rgba(58,46,92,0.10)` 0 3 14, 16pt semibold ink ellipsis) trailing. Then a 140pt summary card, 20pt radius, gradient `#8683BE → #A183B4`, shadow `rgba(161,131,180,0.30)` 0 8 28, padding 16: white 15pt semibold label top-left; bottom-left a 58pt bold white figure (tracking −1.5) with a two-line unit to its right (15pt semibold / 13pt medium at 78%); on the right two stacked side stats (14pt glyph + 21pt bold figure, 12.5pt medium label at 78%)."
- "Create an Iris Keepsake item card: white, 20pt radius, 8pt padding. A 168pt mosaic clipped to 13pt radius — one tile 46% wide, then a 2×2 grid, 3pt gaps. Title 16.5pt semibold ink, inset 6pt. Body 15pt `#1F1F24` with 2.5pt extra leading beside a 74×60pt thumbnail (8pt radius). Then a 1pt `#E9E7EC` rule and a foot row: 11pt bold `#A99CF0` sparkle, 12.5pt `#8A8A92` timestamp, trailing 14pt bold grey ellipsis."
- "Add the Iris Keepsake bottom chrome: a white capsule tab bar 60pt tall floating 8pt above the safe area, from 16pt off the leading edge to 12pt before a 56pt circle at the trailing edge. Tabs: 22pt glyph over 10.5pt label, current `#111114` on a `#ECEAF0` capsule, others `#8A8A92`. The circle: gradient `#6A61E2 → #5E55D6`, 1pt white-22% keyline, white 24pt plus, shadow `rgba(94,85,214,0.42)` 0 8 28."

### Iteration Guide
1. Ground is pearl `#F2F0F5`, not white; cards are pure white with 20pt corners and no border
2. Shadows are wide, violet and faint (7%); if you can clearly see a shadow edge, it is too strong
3. Count the iris: at most one round `#5E55D6` element per screen; tabs, links and chips are never iris
4. One washed card `#8683BE → #A183B4` with a 58pt white figure leads an overview; no other coloured surfaces
5. Controls are white 38pt circles/capsules; small in-card actions are chip-grey circles
6. Type: 31pt bold title, 16.5pt semibold card titles, 15–16.5pt regular content, `#8A8A92` metadata; Chinese in PingFang SC
7. Content colour is soft and small: hued filled glyphs, gradient discs, pastel capsule bars
8. Pictures sit inside cards with white margins; item cards end with hairline + sparkle · time · ellipsis
9. Halo only for the app's own suggestions, once per screen, never spilling over other cards
10. Navigation floats: white tab capsule plus the iris circle beside it — no filled bars

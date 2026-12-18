# Kyorux design system (UI)

Guide for building Kyorux interfaces: the admin UI (#4), docs site, status pages
and any web tool around the gateway. The **brand** (logo, palette, typefaces,
clear space) is in [BRAND.md](BRAND.md); this document turns it into rules for
interfaces.

- Tokens (CSS custom properties, light + dark): [`tokens.css`](tokens.css)
- Visual preview (open in a browser): [`design-preview.html`](design-preview.html)
- Contrast check: `python3 tools/brand/check_contrast.py`

## 1. Principles

1. **Teal does the work, orange draws attention.** Teal (`--primary`) is for
   actions, navigation and links. Orange (`--accent`) is rare: highlights,
   badges, illustrations. Never two orange elements competing on one screen.
2. **Data first.** The admin UI is mostly tables, forms and logs: neutral
   surfaces, dense but readable (14px tables, 16px forms), no decoration.
3. **Status is color + text.** Never rely on color alone: a 5xx badge says
   "5xx" or "Error", not just red.
4. **Accessible by default.** Every text/background pair in the tokens meets
   WCAG 2.1 AA (4.5:1 text, 3:1 controls) in both themes. Run the checker
   after changing a color.
5. **Dark mode is first class.** The reference dark background `#141c26` is the
   brand's own; operators often work in dark mode.

## 2. Colors

### Brand palette (fixed)

| Token | HEX | Origin |
|---|---|---|
| `--kyorux-teal-900` to `--kyorux-teal-200` | `#034a53` `#03525c` `#00636b` `#006a6f` `#007574` `#0f867f` `#299785` `#439f88` | Kaiju body, dark to light |
| `--kyorux-mint` | `#b4dccb` | Eye |
| `--kyorux-amber` `--kyorux-orange` `--kyorux-coral` `--kyorux-red` | `#efa23a` `#ea8432` `#e2603c` `#d6404a` | Breath, near to far |
| `--kyorux-brand-orange` | `#e8792f` | "API Gateway" in the logo |
| `--kyorux-ink` | `#141c26` | Reference dark background |

Use the brand palette for illustrations, charts and marketing. In UI code use
the **semantic tokens** below, so both themes work automatically.

### Semantic tokens

| Token | Light | Dark | Use |
|---|---|---|---|
| `--bg` | `#ffffff` | `#141c26` | Page background |
| `--bg-subtle` | `#f4f7f8` | `#10171f` | Behind cards, table stripes, sidebars |
| `--surface` / `--surface-raised` | `#ffffff` | `#1b2531` / `#223040` | Cards, panels / menus, dialogs |
| `--border` | `#d5dde2` | `#2c3a48` | Dividers (decorative) |
| `--border-strong` | `#8796a1` | `#6b7c88` | Inputs, checkboxes, controls |
| `--text` | `#0f1a24` | `#e6edf0` | Body text |
| `--text-muted` | `#4b5b68` | `#a3b1bb` | Secondary text, table headers |
| `--text-subtle` | `#5c6b77` | `#7d8c97` | Hints, placeholders, timestamps |
| `--primary` | `#00636b` | `#439f88` | Primary buttons, active nav, selection |
| `--primary-hover` / `--primary-active` | `#03525c` / `#034a53` | `#5fb8a0` / `#299785` | States |
| `--primary-subtle` | `#e2f1ef` | `#1c4040` | Selected rows, active nav background (text stays `--text`, plus a 3px `--primary` bar) |
| `--on-primary` | `#ffffff` | `#141c26` | Label on primary buttons |
| `--link` | `#00636b` | `#5fb8a0` | Links |
| `--focus-ring` | `#0f867f` | `#5fb8a0` | Keyboard focus outline |
| `--accent` / `--accent-text` / `--on-accent` | `#e8792f` / `#b3541b` / `#141c26` | `#e8792f` / `#f0a05a` / `#141c26` | Highlights, "new" badges |
| `--success` / `--success-subtle` | `#0b6b4f` / `#e3f4ee` | `#4cc39b` / `#143229` | OK, healthy, 2xx |
| `--warning` / `--warning-subtle` | `#8a5a00` / `#fdf1dc` | `#efa23a` / `#3a2c14` | Degraded, 4xx, expiring certificates |
| `--danger` / `--danger-subtle` | `#b3262f` / `#fbe5e6` | `#f07178` / `#3b1d22` | Errors, 5xx, destructive actions |
| `--info` / `--info-subtle` | `#1f5f99` / `#e3eef8` | `#6cb2ea` / `#16283b` | Notices, 1xx |

### HTTP status colors

The kaiju breathes HTTP status codes, so status families have their own tokens:

| Family | Token | Maps to |
|---|---|---|
| 1xx | `--http-1xx` | info |
| 2xx | `--http-2xx` | success |
| 3xx | `--http-3xx` | primary |
| 4xx | `--http-4xx` | warning |
| 5xx | `--http-5xx` | danger |

Use them for status badges, charts of responses by code and log viewers.

### Charts

Categorical series, in this order: `--kyorux-teal-400`, `--kyorux-brand-orange`,
`--kyorux-mint`, `--kyorux-coral`, `--kyorux-teal-700`, `--kyorux-amber`.
Sequential scales: teal 200 to 900. Status charts: the HTTP tokens above.

## 3. Typography

| Role | Font | Size / weight |
|---|---|---|
| Wordmark, hero titles (marketing only) | Archivo Black | 32px and up |
| Page title | Fira Sans | 24px / 600 |
| Section title | Fira Sans | 20px / 600 |
| Body, forms | Fira Sans | 16px / 400 |
| Tables, dense UI | Fira Sans | 14px / 400 (headers 500, `--text-muted`) |
| Captions, timestamps | Fira Sans | 12px / 400 |
| Code, IDs, JSON, routes, tokens | JetBrains Mono | 13-14px / 400 |

All three fonts are under the SIL Open Font License (`tools/brand/fonts/`). For
the UI load Fira Sans 400/500/600 and JetBrains Mono 400; Archivo Black only
where the wordmark appears as text. Line height 1.5 for text, 1.25 for titles.

## 4. Layout and spacing

- 4px grid: `--space-1` (4px) to `--space-12` (48px). Card padding 16-24px,
  form field gap 16px, table cell padding 8px 12px.
- Radius: 4px inputs and badges, 6px buttons and cards, 10px dialogs.
- Shell: left sidebar 240px (collapsible to 64px showing the symbol), top bar
  56px with environment selector and user menu, content max width 1440px.
- Breakpoints: 640 / 1024 / 1440px. The admin UI is desktop first but must
  stay usable at 1024px.

## 5. Components (guidelines)

- **Buttons:** primary (filled `--primary`), secondary (outline
  `--border-strong`, text `--text`), danger (filled `--danger` in light,
  outline in dark), ghost (text only). One primary button per view.
- **Inputs:** border `--border-strong`, 2px `--focus-ring` outline on focus,
  errors in `--danger` with a message below, never only a red border.
- **Navigation and selection:** active item and selected rows use
  `--primary-subtle` background, `--text` color and a 3px `--primary` bar on
  the left (primary-colored text on that background would not reach AA in dark).
- **Tables:** header `--text-muted` 500, zebra `--bg-subtle`, selected row as
  above, monospace for IDs, routes and hashes, copy button on IDs.
- **Badges:** status (HTTP families), environment (`play` info, `work`
  warning, `live` danger), "new" (accent).
- **Alerts:** `*-subtle` background, `*` text and icon, title plus one line.
- **Destructive actions:** a confirmation dialog that names the entity
  ("Delete route `payments-v2`"), typed confirmation for bulk deletes.
- **Secrets:** API keys and tokens hidden by default, reveal on click, copy
  button; new tokens shown only once (as `kong kyorux admin-token` does).
- **Empty states:** the symbol (`svg/kyorux-symbol.svg`) at 48px, one sentence
  and the primary action.
- **Logo in the app:** horizontal logo in the sidebar (light/dark variant),
  the symbol when collapsed, favicon from `svg/kyorux-favicon*.svg`.

## 6. Icons and motion

- Icons: a single outline set, 20px in UI (16px in tables), 1.5px stroke,
  `currentColor`. Lucide (ISC license) fits the style.
- Motion: 120ms for hover and focus, 200ms for panels, easing `--ease`.
  Respect `prefers-reduced-motion`.

## 7. Accessibility checklist

- Contrast: `python3 tools/brand/check_contrast.py` (fails on any pair below
  AA).
- Visible keyboard focus on every interactive element (`--focus-ring`).
- Status never by color alone; icons have accessible names.
- Tables with real `<th>`, forms with `<label>`, dialogs trap focus.
- Both themes tested; respect `prefers-color-scheme` and offer a manual toggle
  (`data-theme`).

## 8. Using the tokens

```html
<link rel="stylesheet" href="tokens.css">
<html data-theme="dark"> <!-- optional: force a theme -->
```

```css
.button-primary {
  background: var(--primary);
  color: var(--on-primary);
  border-radius: var(--radius-md);
  padding: var(--space-2) var(--space-4);
  font: var(--weight-medium) var(--text-sm) / 1 var(--font-ui);
}
.button-primary:hover { background: var(--primary-hover); }
.button-primary:focus-visible { outline: 2px solid var(--focus-ring); outline-offset: 2px; }
```

Tailwind: map the semantic tokens in `theme.extend.colors` (for example
`primary: "var(--primary)"`, `surface: "var(--surface)"`), so dark mode keeps
working through the CSS variables.

## 9. Contrast (generated)

Generated with `python3 tools/brand/check_contrast.py --markdown`:

| Use | Pair | Light | Dark | Min |
|---|---|---|---|---|
| Body text | `text` on `bg` | 17.59 | 14.49 | 4.5 |
| Text on cards | `text` on `surface` | 17.59 | 13.08 | 4.5 |
| Secondary text | `text-muted` on `bg` | 7.01 | 7.81 | 4.5 |
| Secondary text on cards | `text-muted` on `surface` | 7.01 | 7.06 | 4.5 |
| Hints, placeholders | `text-subtle` on `bg` | 5.49 | 4.96 | 4.5 |
| Hints on page background | `text-subtle` on `bg-subtle` | 5.10 | 5.21 | 4.5 |
| Links | `link` on `bg` | 7.01 | 7.23 | 4.5 |
| Primary button label | `on-primary` on `primary` | 7.01 | 5.35 | 4.5 |
| Primary button label (hover) | `on-primary` on `primary-hover` | 8.88 | 7.23 | 4.5 |
| Selected row / active nav text | `text` on `primary-subtle` | 15.13 | 9.55 | 4.5 |
| Accent as text | `accent-text` on `bg` | 5.00 | 8.07 | 4.5 |
| Accent badge label | `on-accent` on `accent` | 5.89 | 5.89 | 4.5 |
| Success text | `success` on `bg` | 6.50 | 7.83 | 4.5 |
| Warning text | `warning` on `bg` | 5.93 | 8.09 | 4.5 |
| Danger text | `danger` on `bg` | 6.49 | 6.00 | 4.5 |
| Info text | `info` on `bg` | 6.66 | 7.51 | 4.5 |
| Success alert | `success` on `success-subtle` | 5.71 | 6.32 | 4.5 |
| Warning alert | `warning` on `warning-subtle` | 5.30 | 6.39 | 4.5 |
| Danger alert | `danger` on `danger-subtle` | 5.39 | 5.30 | 4.5 |
| Info alert | `info` on `info-subtle` | 5.66 | 6.56 | 4.5 |
| Input border (non-text) | `border-strong` on `bg` | 3.04 | 3.97 | 3.0 |
| Input border on cards (non-text) | `border-strong` on `surface` | 3.04 | 3.59 | 3.0 |
| Focus ring (non-text) | `focus-ring` on `bg` | 4.43 | 7.23 | 3.0 |

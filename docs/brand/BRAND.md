# Kyorux brand

**Kyorux** comes from *kyōryū* (恐竜), Japanese for "dinosaur". The symbol is a
low-poly kaiju with dorsal spikes that breathes **HTTP status codes** instead of
fire.

For interfaces (admin UI, docs, status pages) see the **design system**:
[DESIGN.md](DESIGN.md), with UI tokens in [tokens.css](tokens.css) and a
[visual preview](design-preview.html).

## Assets

| Asset | SVG | Use |
|---|---|---|
| Main logo (light) | `svg/kyorux-logo-light.svg` | README, web and documents on light backgrounds |
| Main logo (dark) | `svg/kyorux-logo-dark.svg` | Dark backgrounds, GitHub dark mode |
| Horizontal (light/dark) | `svg/kyorux-horizontal-*.svg` | Headers, signatures, low-height placements |
| Isotype | `svg/kyorux-isotype.svg` | Covers, banners, social media |
| Symbol | `svg/kyorux-symbol.svg` | Avatar, Marketplace icon |
| Monochrome | `svg/kyorux-logo-mono.svg`, `svg/kyorux-symbol-mono.svg` | Single ink: print, stamps, engraving |
| Favicon | `svg/kyorux-favicon.svg` (≥ 64 px), `svg/kyorux-favicon-16-32.svg` (16-48 px) | Browser, apps |

Transparent PNGs are in `png/` (512/1024/2048 px wide; favicon at 16, 32, 48, 64,
180, 192 and 512). All SVG text is converted to outlines, so no fonts need to be
installed.

## Colors

| Use | HEX |
|---|---|
| Kaiju (dark to light) | `#034a53` `#03525c` `#00636b` `#006a6f` `#007574` `#0f867f` `#299785` `#439f88` |
| Eye | `#b4dccb` |
| Breath (near to far) | `#efa23a` `#ea8432` `#e2603c` `#d6404a` |
| "KYORUX" on light | `#0b4a50` |
| "KYORUX" on dark | `#ffffff` |
| "API Gateway" | `#e8792f` |
| Reference dark background | `#141c26` |

## Typefaces

- **KYORUX** (and "API GATEWAY" in the horizontal version): Archivo Black.
- **API Gateway** (main logo): Fira Sans Medium.
- **HTTP codes**: JetBrains Mono ExtraBold.

All three under the SIL Open Font License. Fonts and licenses are in
`tools/brand/fonts/`.

## Rules

- **Clear space**: keep at least the height of the "K" in KYORUX around the logo.
- **Minimum size**: main logo 160 px wide; symbol 24 px; below that, use the
  simplified favicon.
- **Only real HTTP status codes** in the breath (the generator uses a closed list).
- Do not distort, rotate, recolor outside this palette, or add shadows or outlines.
- **Known trademark risk**: the dorsal spikes may evoke a well-known film kaiju.
  Kept by the owners' decision; review with a trademark attorney before
  registering the logo or publishing on AWS Marketplace (#7).
- **Trademark**: the French word mark "Kyoru" (classes 35/42) is pending
  attorney review.

## Regenerate

```bash
make brand
```

Requires `fonttools` (`pip install fonttools`) and Google Chrome (to export the
PNGs). The code is in `tools/brand/`.

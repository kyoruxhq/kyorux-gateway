#!/usr/bin/env python3
"""Check WCAG 2.1 contrast of the UI tokens in docs/brand/tokens.css.

Usage: python3 tools/brand/check_contrast.py [--markdown]
Exit code 1 if any pair is below its required ratio.
"""
import re
import sys
from pathlib import Path

CSS = Path(__file__).resolve().parents[2] / "docs" / "brand" / "tokens.css"

# (foreground, background, minimum ratio, what it is)
PAIRS = [
    ("text", "bg", 4.5, "Body text"),
    ("text", "surface", 4.5, "Text on cards"),
    ("text-muted", "bg", 4.5, "Secondary text"),
    ("text-muted", "surface", 4.5, "Secondary text on cards"),
    ("text-subtle", "bg", 4.5, "Hints, placeholders"),
    ("text-subtle", "bg-subtle", 4.5, "Hints on page background"),
    ("link", "bg", 4.5, "Links"),
    ("on-primary", "primary", 4.5, "Primary button label"),
    ("on-primary", "primary-hover", 4.5, "Primary button label (hover)"),
    ("text", "primary-subtle", 4.5, "Selected row / active nav text"),
    ("accent-text", "bg", 4.5, "Accent as text"),
    ("on-accent", "accent", 4.5, "Accent badge label"),
    ("success", "bg", 4.5, "Success text"),
    ("warning", "bg", 4.5, "Warning text"),
    ("danger", "bg", 4.5, "Danger text"),
    ("info", "bg", 4.5, "Info text"),
    ("success", "success-subtle", 4.5, "Success alert"),
    ("warning", "warning-subtle", 4.5, "Warning alert"),
    ("danger", "danger-subtle", 4.5, "Danger alert"),
    ("info", "info-subtle", 4.5, "Info alert"),
    ("border-strong", "bg", 3.0, "Input border (non-text)"),
    ("border-strong", "surface", 3.0, "Input border on cards (non-text)"),
    ("focus-ring", "bg", 3.0, "Focus ring (non-text)"),
]


def blocks(css):
    light = re.search(r":root\s*\{(.*?)\n\}", css, re.S).group(1)
    dark = re.search(r':root\[data-theme="dark"\]\s*\{(.*?)\n\}', css, re.S).group(1)
    return {"light": light, "dark": dark}


def tokens(block, base=None):
    t = dict(base or {})
    for name, value in re.findall(r"--([a-z0-9-]+):\s*(#[0-9a-fA-F]{6})", block):
        t[name] = value.lower()
    return t


def luminance(hex_color):
    rgb = [int(hex_color[i:i + 2], 16) / 255 for i in (1, 3, 5)]
    lin = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in rgb]
    return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]


def ratio(a, b):
    la, lb = sorted((luminance(a), luminance(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


def main():
    css = CSS.read_text()
    b = blocks(css)
    light = tokens(b["light"])
    themes = {"light": light, "dark": tokens(b["dark"], light)}
    markdown = "--markdown" in sys.argv
    failed = False

    if markdown:
        print("| Use | Pair | Light | Dark | Min |")
        print("|---|---|---|---|---|")

    for fg, bg, minimum, what in PAIRS:
        results = {}
        for name, t in themes.items():
            r = ratio(t[fg], t[bg])
            results[name] = r
            failed |= r < minimum
        if markdown:
            cells = [f"{results[n]:.2f}" + ("" if results[n] >= minimum else " **FAIL**") for n in ("light", "dark")]
            print(f"| {what} | `{fg}` on `{bg}` | {cells[0]} | {cells[1]} | {minimum} |")
        else:
            flag = "OK  " if min(results.values()) >= minimum else "FAIL"
            print(f"{flag} {what:34} light {results['light']:5.2f}  dark {results['dark']:5.2f}  (min {minimum})")

    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()

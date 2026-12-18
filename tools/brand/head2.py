"""Head v2: vector redraw of the reference isotype (with its dorsal spikes).
Coordinates in grid space (x 100..1095, y 70..835)."""

C = dict(d0="#034a53", d1="#03525c", base="#00636b", m1="#006a6f", m2="#007574",
         l1="#0f867f", l2="#299785", l3="#439f88", eye="#b4dccb", pupil="#06343a")

# Silhouette: the mouth is negative space (teeth are part of the outline)
OUTLINE = [
    (560, 133), (750, 73), (870, 122), (1025, 125), (1092, 205),         # skull and snout
    (1062, 298), (1022, 268), (998, 312), (960, 288), (940, 342),         # upper teeth
    (905, 312), (835, 332),                                               # mouth corner
    (840, 396), (872, 410), (918, 384), (936, 428), (980, 404),          # lower teeth
    (1000, 438), (1042, 418), (1052, 452), (1080, 468),                   # jaw tip
    (1020, 552), (845, 555), (770, 612), (740, 665), (795, 832),          # throat and neck
    (440, 832),                                                           # base
    (108, 578), (185, 495), (80, 303), (262, 322), (240, 265),            # dorsal spikes
    (350, 278), (288, 140), (525, 165),                                   # (as in the original)
]

HORNS = []  # no horns: dorsal spikes as in the original

FACETS = [
    # dorsal spikes (darker tone, as in the original)
    ([(108, 578), (185, 495), (80, 303), (262, 322), (240, 265), (350, 278), (288, 140),
      (525, 165), (560, 133), (575, 160), (470, 268), (350, 384), (232, 520), (172, 610)], "d0"),
    # neck and cheek
    ([(172, 610), (232, 520), (360, 470), (440, 832)], "m1"),
    ([(360, 470), (565, 365), (620, 520), (440, 832)], "base"),
    ([(565, 365), (690, 510), (845, 555), (770, 612), (740, 665), (795, 832), (640, 700)], "d0"),
    ([(620, 520), (640, 700), (795, 832), (440, 832)], "m2"),
    ([(470, 268), (575, 160), (690, 175), (780, 272), (690, 345), (565, 365), (360, 470), (350, 384)], "m1"),
    # skull
    ([(560, 133), (750, 73), (870, 122), (750, 138), (690, 175), (575, 160)], "l2"),
    ([(615, 160), (750, 106), (880, 150), (860, 166), (750, 132), (642, 168)], "l3"),
    ([(690, 175), (750, 138), (880, 170), (780, 272)], "d0"),                      # eye socket
    ([(870, 122), (1025, 125), (1092, 205), (1000, 200), (880, 170)], "l2"),        # snout
    ([(880, 170), (1000, 200), (1092, 205), (950, 262), (780, 272)], "l1"),
    ([(985, 156), (1022, 150), (1028, 176)], "d0"),                                # nostril
    ([(935, 166), (982, 160), (996, 186)], "l3"),
    # upper jaw (dark band down to the teeth)
    ([(690, 345), (780, 272), (950, 262), (1092, 205), (1062, 298), (1022, 268), (998, 312),
      (960, 288), (940, 342), (905, 312), (835, 332)], "d1"),
    # lower jaw
    ([(565, 365), (690, 345), (835, 332), (840, 396), (872, 410), (918, 384), (936, 428),
      (980, 404), (1000, 438), (1042, 418), (1052, 452), (1080, 468), (1030, 480), (690, 510)], "l1"),
    ([(600, 396), (1030, 480), (1016, 512), (690, 512)], "l3"),
    ([(690, 512), (1016, 512), (1020, 552), (845, 555)], "d1"),
    # highlights
    ([(540, 220), (656, 218), (238, 622), (196, 636)], "l3"),
    ([(300, 718), (506, 562), (432, 642), (372, 770)], "l3"),
    ([(342, 480), (362, 478), (376, 640), (342, 668)], "l2"),
    ([(456, 430), (500, 385), (506, 436)], "l3"),
    ([(500, 442), (536, 442), (518, 520)], "l2"),
    ([(440, 492), (486, 520), (446, 540)], "l3"),
]

EYE = [(738, 182), (812, 186), (776, 220)]
PUPIL = [(768, 188), (782, 189), (776, 210)]
MOUTH_FRONT = (1085, 370)   # the breath starts here
BBOX = (80, 73, 1092, 832)


def _p(pts):
    return " ".join(f"{x},{y}" for x, y in pts)


def head2_svg(mono=None):
    if mono:
        horns = "".join(f'<polygon points="{_p(pts)}" fill="{mono}"/>' for pts, _ in HORNS)
        return ('<defs><mask id="hm"><rect x="0" y="0" width="1200" height="900" fill="#fff"/>'
                f'<polygon points="{_p(EYE)}" fill="#000"/></mask></defs>'
                f'<g mask="url(#hm)">{horns}<polygon points="{_p(OUTLINE)}" fill="{mono}"/></g>')
    out = [f'<defs><clipPath id="hc"><polygon points="{_p(OUTLINE)}"/></clipPath></defs>']
    for pts, c in HORNS:
        out.append(f'<polygon points="{_p(pts)}" fill="{C[c]}" stroke="{C[c]}" stroke-width="1" stroke-linejoin="round"/>')
    out += [
           f'<polygon points="{_p(OUTLINE)}" fill="{C["base"]}"/>', '<g clip-path="url(#hc)">']
    for pts, c in FACETS:
        out.append(f'<polygon points="{_p(pts)}" fill="{C[c]}" stroke="{C[c]}" stroke-width="1" stroke-linejoin="round"/>')
    out.append("</g>")
    out.append(f'<polygon points="{_p(EYE)}" fill="{C["eye"]}"/>')
    out.append(f'<polygon points="{_p(PUPIL)}" fill="{C["pupil"]}"/>')
    return "".join(out)

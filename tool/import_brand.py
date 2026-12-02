"""Import the author's brand pack as data; Python + Pillow, no network or pack code.

Usage: python -I tool/import_brand.py <repository> [--pack <asset-pack-directory>]
Writes only the selected runtime PNGs, default desktop icons and generated Dart palettes.
"""
import argparse
import json
from pathlib import Path

from PIL import Image, ImageFilter

THEMES = [
    ("blue", "01-IceBlue-Mint"),
    ("green", "02-MintGreen"),
    ("violet", "03-Violet"),
    ("orange", "04-SunsetOrange"),
    ("deepSea", "05-DeepSeaBlue"),
    ("pink", "06-SakuraPink"),
]
ANSI_NAMES = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]
ANSI_NAMES += [f"bright-{name}" for name in ANSI_NAMES[:]]
LIGHT_ANSI = [
    "#1F3A5F", "#B42B40", "#167347", "#806000", "#19559E", "#8340A6", "#087481", "#67778C",
    "#57677C", "#C0364A", "#23804F", "#8A6400", "#285FC2", "#904DB1", "#087E8C", "#758397",
]


def rgb(value):
    return tuple(int(value[i:i + 2], 16) for i in (1, 3, 5))


def blend(a, b, amount):
    return "#" + "".join(f"{round(x + (y - x) * amount):02X}" for x, y in zip(rgb(a), rgb(b)))


def luminance(value):
    parts = [part / 255 for part in rgb(value)]
    linear = [v / 12.92 if v <= .04045 else ((v + .055) / 1.055) ** 2.4 for v in parts]
    return sum(v * w for v, w in zip(linear, (.2126, .7152, .0722)))


def contrast(a, b):
    x, y = sorted((luminance(a), luminance(b)))
    return (y + .05) / (x + .05)


def readable(color, background, ratio):
    for step in range(101):
        candidate = blend(color, "#000000", step / 100)
        if contrast(candidate, background) >= ratio:
            return candidate
    raise ValueError("Unreachable contrast")


def light_tokens(p, theme):
    ink, primary, white, base = (p[k] for k in ("ink", "primary", "white", "surface"))
    # Author's follow-up: the pack's blue, a little softer and toward sky, still carrying white text; artwork unchanged.
    if theme == "blue":
        primary = "#2C71E8"
    selection = blend(white, primary, .12)
    sidebar = blend(base, p["mist"], .45)
    text_base = min((base, sidebar, white), key=luminance)
    return {
        "background": base, "sidebar": sidebar, "surface": white,
        "surface-raised": white, "border-subtle": blend(base, ink, .17),
        "border-control": readable(blend(white, ink, .5), white, 3),
        "text": ink, "text-secondary": readable(blend(white, ink, .7), text_base, 4.5),
        "text-muted": readable(blend(white, ink, .65), text_base, 4.5),
        "primary": primary, "accent": p["accent"], "selection": selection,
        "primary-hover": blend(primary, ink, .1), "primary-active": blend(primary, ink, .2),
        "on-primary": white if contrast(white, primary) >= contrast(ink, primary) else ink,
        "on-selection": ink, "focus-ring": readable(primary, base, 3),
        "success": "#167347", "warning": "#806000", "danger": "#B42B40", "info": "#19559E",
        "terminal-bg": white, "terminal-fg": ink, "terminal-cursor": readable(primary, white, 3),
    }


def dark_tokens(tokens, theme):
    # Author's follow-up: Ice Blue dark reads mostly neutral grey with blue only as the accent (cf. Netcatty dark).
    if theme != "blue":
        return tokens
    return {
        **tokens,
        "background": "#121418", "sidebar": "#181A1F", "surface": "#1C1F25", "surface-raised": "#23262D",
        "border-subtle": "#2E323A", "border-control": "#6B7280",
        "text": "#ECEEF2", "text-secondary": "#A6ABB5", "text-muted": "#8A909B",
        "selection": "#253244", "on-primary": "#0E1116", "on-selection": "#ECEEF2",
        "terminal-bg": "#0F1114", "terminal-fg": "#E6E8EC", "terminal-cursor": tokens["primary"],
    }


def export_png(source, destination, size, crop=False, compact_wind=False):
    image = Image.open(source).convert("RGBA")
    if crop:
        bounds = image.getchannel("A").getbbox()
        if bounds is None:
            raise ValueError(f"Empty image: {source}")
        image = image.crop(bounds)
    if compact_wind:
        # Shorten only the detached leading wind strokes; keep the mascot and terminal intact.
        # The tighter composition makes the subject larger in the shared runtime image frame.
        split, lead = round(image.width * .18), round(image.width * .03)
        compact = Image.new("RGBA", (image.width - split + lead, image.height))
        strokes = image.crop((0, 0, split, image.height)).resize((lead, image.height), Image.Resampling.LANCZOS)
        compact.paste(strokes, (0, 0))
        compact.paste(image.crop((split, 0, image.width, image.height)), (lead, 0))
        image = compact
    image.thumbnail(size, Image.Resampling.LANCZOS)
    image.save(destination, optimize=True)


def mac_icon(source, size):
    """Apple's icon grid: the artwork fills the central 824 of a 1024 canvas over a soft drop shadow."""
    canvas, body = 1024, 824
    art = Image.open(source).convert("RGBA").resize((body, body), Image.Resampling.LANCZOS)
    offset = (canvas - body) // 2
    shadow = Image.new("RGBA", (canvas, canvas))
    alpha = Image.new("L", (canvas, canvas))
    alpha.paste(art.getchannel("A").point(lambda a: a * 77 // 255), (offset, offset + 12))
    shadow.putalpha(alpha.filter(ImageFilter.GaussianBlur(14)))
    shadow.alpha_composite(art, (offset, offset))
    return shadow if size == canvas else shadow.resize((size, size), Image.Resampling.LANCZOS)


def export_mac_icons(root, pack):
    # Installed icon: the official default identity, like every other platform.
    mac = root / "macos/Runner/Assets.xcassets/AppIcon.appiconset"
    default = pack / THEMES[0][1] / "app-icons/app-icon-1024.png"
    for n in (16, 32, 64, 128, 256, 512, 1024):
        mac_icon(default, n).save(mac / f"app_icon_{n}.png", optimize=True)
    # Theme icons switched at run time: the same artwork as Windows' .ico files.
    catalog = root / "macos/Runner/Assets.xcassets"
    for key, folder in THEMES:
        for mode, relative in {"light": "app-icons/app-icon-1024.png", "dark": "dark/app-icons/app-icon-1024.png"}.items():
            name = f"brand-{key}-{mode}"
            output = catalog / f"{name}.imageset"
            output.mkdir(parents=True, exist_ok=True)
            mac_icon(pack / folder / relative, 512).save(output / f"{name}.png", optimize=True)
            contents = {
                "images": [{"idiom": "mac", "filename": f"{name}.png", "scale": "2x"}],
                "info": {"author": "xcode", "version": 1},
            }
            (output / "Contents.json").write_text(json.dumps(contents, indent=2) + "\n", encoding="utf-8")


def dart_color(value):
    if len(value) != 7 or value[0] != "#":
        raise ValueError(f"Invalid sRGB token {value}")
    int(value[1:], 16)
    return f"Color(0xFF{value[1:].upper()})"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repository", type=Path)
    parser.add_argument("--pack", type=Path)
    parser.add_argument("--only-speed", action="store_true", help="Re-export only the six speed pose PNGs")
    parser.add_argument("--only-ai", action="store_true", help="Import only the six AI pose PNGs and their source mapping")
    parser.add_argument("--only-mac-icons", action="store_true", help="Re-export only the macOS installed and theme icons")
    args = parser.parse_args()
    root = args.repository.resolve()
    pack = (args.pack or root / "Sshairy-Brand-Asset-Pack").resolve()
    brand = root / "assets/brand"
    if args.only_mac_icons:
        export_mac_icons(root, pack)
        print("Exported macOS icons on Apple's icon grid.")
        return
    if args.only_ai:
        manifest_path = brand / "sources.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for key, folder in THEMES:
            export_png(pack / folder / "poses/thinking-ai.png", brand / key / "pose-thinking-ai.png",
                       (360, 360), crop=True)
            manifest[key]["assets"]["pose-thinking-ai.png"] = "poses/thinking-ai.png"
        manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print("Imported six AI poses and updated their source mapping.")
        return
    if args.only_speed:
        for key, folder in THEMES:
            export_png(pack / folder / "poses/speed.png", brand / key / "pose-speed.png",
                       (360, 360), crop=True, compact_wind=True)
        print("Imported six speed poses with a tighter wind composition.")
        return
    lines = [
        "// Generated by tool/import_brand.py from the author's asset pack; do not edit.",
        "part of 'brand_palette.dart';", "",
        "const _brandPalettes = <Accent, (BrandPalette, BrandPalette)>{",
    ]
    manifest = {}
    for key, folder in THEMES:
        source = pack / folder
        light = json.loads((source / "palette/palette.json").read_text(encoding="utf-8"))
        dark = json.loads((source / "dark/theme-dark.json").read_text(encoding="utf-8"))
        lines.append(f"  Accent.{key}: (")
        for mode, tokens, ansi in [
            ("light", light_tokens(light["tokens"], key), LIGHT_ANSI),
            ("dark", dark_tokens(dark["tokens"], key), [dark["terminal_ansi"][n] for n in ANSI_NAMES]),
        ]:
            lines.append(f"    BrandPalette(Accent.{key}, Brightness.{mode}, {{")
            lines.extend(f"      '{name}': {dart_color(value)}," for name, value in tokens.items())
            lines.append("    }, [")
            lines.extend(f"      {dart_color(value)}," for value in ansi)
            lines.append("    ]),")
        lines.append("  ),")
        output = brand / key
        output.mkdir(parents=True, exist_ok=True)
        assets = {
            "mark.png": ("mascot/mascot-head.png", (112, 112), True),
            "logo-light.png": ("logos/primary-horizontal.png", (800, 260), True),
            "logo-dark.png": ("dark/logos/primary-horizontal.png", (800, 260), True),
            "breeze-light.png": ("decorations/breeze.png", (256, 256), True),
            "breeze-dark.png": ("dark/decorations/breeze.png", (256, 256), True),
            "cloud-light.png": ("decorations/cloud.png", (160, 160), True),
            "cloud-dark.png": ("dark/decorations/cloud.png", (160, 160), True),
            "sparkle-light.png": ("decorations/sparkle.png", (64, 64), True),
            "sparkle-dark.png": ("dark/decorations/sparkle.png", (64, 64), True),
            "wind-light.png": ("decorations/wind-lines.png", (160, 160), True),
            "wind-dark.png": ("dark/decorations/wind-lines.png", (160, 160), True),
            # Poses are shared by light and dark; the host library uses the same frame for every pose.
            "pose-default.png": ("poses/default.png", (360, 360), True),
            "pose-happy.png": ("poses/happy.png", (360, 360), True),
            "pose-success.png": ("poses/success.png", (360, 360), True),
            "pose-speed.png": ("poses/speed.png", (360, 360), True),
            "pose-sleeping.png": ("poses/sleeping.png", (360, 360), True),
            "pose-thinking-ai.png": ("poses/thinking-ai.png", (360, 360), True),
            "pose-security.png": ("poses/security.png", (240, 240), True),
            "pose-coding-focus.png": ("poses/coding-focus.png", (240, 240), True),
            "pose-ssh-connected.png": ("poses/ssh-connected.png", (240, 240), True),
            "pose-sftp-transfer.png": ("poses/sftp-transfer.png", (240, 240), True),
        }
        for name, (relative, size, crop) in assets.items():
            export_png(source / relative, output / name, size, crop, compact_wind=name == "pose-speed.png")
        icon_output = root / "windows/runner/resources/brand"
        icon_output.mkdir(parents=True, exist_ok=True)
        icon_sources = {"light": "app-icons/app-icon-1024.png", "dark": "dark/app-icons/app-icon-1024.png"}
        for mode, relative in icon_sources.items():
            icon = Image.open(source / relative).convert("RGBA")
            icon.save(icon_output / f"{key}-{mode}.ico", sizes=[(n, n) for n in (16, 24, 32, 48, 64, 128, 256)])
        manifest[key] = {
            "source": folder,
            "assets": {name: spec[0] for name, spec in assets.items()},
            "windowsIcons": icon_sources,
        }
    lines.append("};")
    (root / "lib/design/brand_palette_data.dart").write_text("\n".join(lines) + "\n", encoding="utf-8")
    (brand / "sources.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    # Static install icons retain the official default identity on every platform.
    default = Image.open(pack / THEMES[0][1] / "app-icons/app-icon-1024.png").convert("RGBA")
    default.save(brand / "icon.png", optimize=True)
    default.save(root / "windows/runner/resources/app_icon.ico", sizes=[(n, n) for n in (16, 24, 32, 48, 64, 128, 256)])
    export_mac_icons(root, pack)
    print("Imported six light/dark palettes, selected artwork and default platform icons.")


if __name__ == "__main__":
    main()

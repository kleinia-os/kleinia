#!/bin/bash
# Refresh the brand assets in the BlueBuild files tree from the brand kit.
#
# The files tree is the build input: every asset below is committed there and
# nothing in the tree is generated wholesale, so this script only overwrites the
# paths whose source of truth is the kit and leaves the rest of the tree alone.
#
# KLEINIA_BRAND_KIT must point at the kit directory, the checkout that holds
# logo/, icon/, typography/, wallpapers/ and system/. KLEINIA_FILES_TREE
# overrides the destination tree, which defaults to files/ next to this
# script's parent directory.
# Requires ImageMagick (magick) for the About page wordmarks.
set -euo pipefail

KIT="${KLEINIA_BRAND_KIT:-}"
if [ -z "$KIT" ]; then
    echo "ERROR: KLEINIA_BRAND_KIT is not set; point it at the brand kit directory (the one holding logo/, icon/, typography/)" >&2
    exit 1
fi
if [ ! -d "$KIT" ]; then
    echo "ERROR: KLEINIA_BRAND_KIT=$KIT is not a directory; expected the brand kit checkout" >&2
    exit 1
fi
FILES="${KLEINIA_FILES_TREE:-$(cd "$(dirname "$0")/.." && pwd)/files}"

# --- wallpapers and the GNOME background metadata naming them ---
install -d -m 0755 "$FILES/usr/share/backgrounds/kleinia" "$FILES/usr/share/gnome-background-properties"
install -m 0644 "$KIT"/wallpapers/*-3840x*.png "$FILES/usr/share/backgrounds/kleinia/"
install -m 0644 "$KIT"/wallpapers/gnome/kleinia-backgrounds.xml \
    "$FILES/usr/share/gnome-background-properties/kleinia-backgrounds.xml"

# --- application icon: the kit's hicolor tree, one install per file so that
#     only files the kit actually ships land in the tree ---
while IFS= read -r -d '' src; do
    install -D -m 0644 "$src" "$FILES/usr/share/icons/hicolor/${src#"$KIT"/icon/hicolor/}"
done < <(find "$KIT/icon/hicolor" -type f -print0)

# --- GNOME Initial Setup shows the "fedora-logo-icon" icon on any ID=fedora
#     system: it maps the os-release ID to a fixed icon name and ignores LOGO=,
#     so that icon name has to carry the Kleinia icon as well. fedora-logos
#     ships it as PNGs in these sizes.
for size in 16x16 22x22 24x24 32x32 36x36 48x48 96x96 256x256; do
    src_size="$size"
    # the kit has no 36x36 icon; the icon theme scales the nearest one, 32x32
    [ "$size" = 36x36 ] && src_size=32x32
    install -D -m 0644 "$KIT/icon/hicolor/$src_size/apps/kleinia.png" \
        "$FILES/usr/share/icons/hicolor/$size/apps/fedora-logo-icon.png"
done
install -D -m 0644 "$KIT/icon/hicolor/scalable/apps/kleinia.svg" \
    "$FILES/usr/share/icons/hicolor/scalable/apps/fedora-logo-icon.svg"
# the installer names this icon: icon = "kleinia-app-icon" in /etc/readymade.toml
install -D -m 0644 "$KIT/icon/kleinia-app-icon.svg" \
    "$FILES/usr/share/icons/hicolor/scalable/apps/kleinia-app-icon.svg"

# --- brand fonts (OFL-1.1) and the license text shipped next to them ---
install -d -m 0755 "$FILES/usr/share/fonts/kleinia"
install -m 0644 "$KIT"/typography/fonts/*/*.ttf "$FILES/usr/share/fonts/kleinia/"
# both families are OFL-1.1 and each ships its own license text: the two
# copies differ in the copyright line, so each family keeps the one that
# names its authors
install -D -m 0644 "$KIT/typography/fonts/InterTight/OFL.txt" \
    "$FILES/usr/share/fonts/kleinia/OFL-InterTight.txt"
install -D -m 0644 "$KIT/typography/fonts/JetBrainsMono/OFL.txt" \
    "$FILES/usr/share/fonts/kleinia/OFL-JetBrainsMono.txt"

# --- fastfetch logo and its config ---
install -D -m 0644 "$KIT/system/fastfetch/kleinia.txt" "$FILES/usr/share/fastfetch/logos/kleinia.txt"
install -D -m 0644 "$KIT/system/fastfetch/config.jsonc" "$FILES/etc/xdg/fastfetch/config.jsonc"

# --- plymouth theme: the two-step module draws this single mark above the
#     progress area, centered by the theme's own watermark alignment ---
install -D -m 0644 "$KIT/system/plymouth/kleinia-logo.png" \
    "$FILES/usr/share/plymouth/themes/kleinia/watermark.png"

# --- GRUB theme background ---
install -D -m 0644 "$KIT/system/boot-splash-1920x1080.png" \
    "$FILES/usr/share/grub/themes/kleinia/background.png"

# --- GDM / system logos (fedora-logo reference chain) ---
install -D -m 0644 "$KIT/logo/png/kleinia-mark-white-128.png" "$FILES/usr/share/pixmaps/system-logo-white.png"
install -D -m 0644 "$KIT/logo/png/kleinia-mark-blue-512.png" "$FILES/usr/share/pixmaps/fedora-logo.png"
install -D -m 0644 "$KIT/logo/png/kleinia-mark-blue-128.png" "$FILES/usr/share/pixmaps/fedora-logo-icon.png"

# --- About page wordmark (Settings > About) ---
# gnome-control-center 50 hardcodes the two paths below at build time: the light
# theme loads fedora_logo_med.png, the dark theme loads fedora_whitelogo_med.png.
# They are not theme assets, so both have to carry the wordmark.
# The About page draws the pixmap unscaled, at its natural size, and the widget
# is sized for the 279x80 canvas of the original file: a larger canvas pushes the
# surrounding layout apart, so the canvas must stay exactly 279x80.
# The wordmark is fitted by width (279px), which makes it 75px tall, and the
# centered extent turns the remaining 5px into transparent margins (2px above,
# 3px below).
magick "$KIT"/logo/png/kleinia-wordmark-blue-1024.png \
    -filter Lanczos -resize 279x80 -background none -gravity center -extent 279x80 \
    -strip PNG32:"$FILES/usr/share/pixmaps/fedora_logo_med.png"
magick "$KIT"/logo/png/kleinia-wordmark-white-1024.png \
    -filter Lanczos -resize 279x80 -background none -gravity center -extent 279x80 \
    -strip PNG32:"$FILES/usr/share/pixmaps/fedora_whitelogo_med.png"

#!/bin/sh
# Renders the social card and icons into public/. Needs Chrome and rsvg-convert (macOS).
set -e
cd "$(dirname "$0")"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
"$CHROME" --headless --disable-gpu --hide-scrollbars --force-device-scale-factor=1 \
  --window-size=1200,630 --screenshot="$PWD/../public/og.png" "file://$PWD/card.html"
rsvg-convert -w 180 -h 180 ../public/favicon.svg -o ../public/apple-touch-icon.png

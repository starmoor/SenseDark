#!/bin/bash
# SenseDark 图标全量重出（改 icon.svg 后跑这个）。
# 渲染链：qlmanage（WebKit，渐变/弧线可靠）出 1024 母版，magick 只做缩放——
# ImageMagick 内置 SVG 渲染器会丢渐变（实测整图变灰），别用 magick 直读 SVG。
# 产物：源商店用 1024/256/128；设置行用 icon-120（同步拷入 layout 的 bundle 为 icon.png）。
set -euo pipefail
cd "$(dirname "$0")"

rm -f icon.svg.png
qlmanage -t -s 1024 -o . icon.svg >/dev/null
mv icon.svg.png icon-1024.png

magick icon-1024.png -resize 256x256 icon-256.png
magick icon-1024.png -resize 128x128 icon-128.png
magick icon-1024.png -resize 120x120 icon-120.png
magick icon-1024.png -resize 60x60   icon-60.png

cp icon-120.png ../layout/Library/PreferenceBundles/SenseDarkPrefs.bundle/icon.png
echo done

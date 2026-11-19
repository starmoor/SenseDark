#!/bin/bash
# SenseDark 图标全量重出（改 icon.svg 后跑这个）。
# 渲染链：qlmanage（WebKit，渐变/弧线可靠）出 1024 母版，magick 只做缩放——
# ImageMagick 内置 SVG 渲染器会丢渐变（实测整图变灰），别用 magick 直读 SVG。
# 设置行图标规格（设备上 AppData/Choicy 实测）：entry.icon 写基名 icon.png，
# bundle 内放 icon@2x.png(58) + icon@3x.png(87) 一对，PreferenceLoader 按屏幕倍率取。
set -euo pipefail
cd "$(dirname "$0")"

rm -f icon.svg.png
qlmanage -t -s 1024 -o . icon.svg >/dev/null
mv icon.svg.png icon-1024.png

magick icon-1024.png -resize 256x256 icon-256.png
magick icon-1024.png -resize 128x128 icon-128.png

B=../layout/Library/PreferenceBundles/SenseDarkPrefs.bundle
magick icon-1024.png -resize 58x58   "$B/icon@2x.png"
magick icon-1024.png -resize 87x87   "$B/icon@3x.png"
rm -f "$B/icon.png"
echo done

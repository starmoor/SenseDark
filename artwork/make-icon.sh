#!/bin/bash
# SenseDark 图标全量重出（改 icon.svg 后跑这个）。
# 渲染链两条铁律（都实测踩过）：
#   1. ImageMagick 内置 SVG 渲染器丢渐变（整图变灰）——SVG 只用 qlmanage（WebKit）渲染；
#   2. qlmanage 缩略图把 SVG 透明角落涂白——SVG 出满幅方形，圆角用 magick alpha 蒙版切。
# 设置行图标规格（设备上 AppData/Choicy 实测）：entry.icon 写基名 icon.png，
# bundle 内放 icon@2x.png(58) + icon@3x.png(87) 一对，PreferenceLoader 按屏幕倍率取。
set -euo pipefail
cd "$(dirname "$0")"

rm -f icon.svg.png
qlmanage -t -s 1024 -o . icon.svg >/dev/null
mv icon.svg.png icon-1024.png

magick icon-1024.png \
  \( -size 1024x1024 xc:black -fill white -draw 'roundrectangle 0,0,1023,1023,230,230' \) \
  -alpha off -compose CopyOpacity -composite icon-1024.png

magick icon-1024.png -resize 256x256 icon-256.png
magick icon-1024.png -resize 128x128 icon-128.png

B=../layout/Library/PreferenceBundles/SenseDarkPrefs.bundle
magick icon-1024.png -resize 58x58 "$B/icon@2x.png"
magick icon-1024.png -resize 87x87 "$B/icon@3x.png"
echo done

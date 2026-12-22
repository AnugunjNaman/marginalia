#!/bin/zsh
# Rebuilds App/Shared/AppIcon.icon from the same geometry the in-app logo uses.
# Usage: tools/icon/build.sh [folder for preview images]
set -e
root=${0:A:h:h:h}
work=$(mktemp -d); trap 'rm -rf $work' EXIT
swiftc -o $work/make-icon $root/tools/icon/main.swift $root/Packages/MarginaliaUI/Sources/DesignSystem/LogoGeometry.swift
$work/make-icon $root

if [[ -n $1 ]]; then
  ictool="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
  mkdir -p $1
  for look in Default Dark TintedLight TintedDark ClearLight ClearDark; do
    $ictool $root/App/Shared/AppIcon.icon --export-image --output-file $1/$look.png --platform iOS --rendition $look --width 1024 --height 1024 --scale 1
  done
fi

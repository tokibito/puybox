#!/usr/bin/env bash
# Builds what a release has, in dist/release. install.sh and install.ps1 rely on the names
set -euo pipefail
cd "$(dirname "$0")/.."
rm -rf dist/release
mkdir -p dist/release
for target in linux-x64 linux-arm64; do
  name=puybox-$target
  folder=dist/release/$name
  mkdir "$folder"
  puy build --target "$target" --compress
  cp "dist/$target/puybox" README.md LICENSE demo/compose.yaml "$folder/"
  puy licenses --with-text --include-toolchain --target "$target" > "$folder/LICENSES.txt"
  tar -czf "$folder.tar.gz" --owner=0 --group=0 -C dist/release "$name"
  rm -r "$folder"
done
cd dist/release
sha256sum puybox-* > SHA256SUMS
cat SHA256SUMS

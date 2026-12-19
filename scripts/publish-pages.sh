#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
npm run build

# The public repository contains only the generated site.
destination=$(mktemp -d)
trap 'rm -rf "$destination"' EXIT
git clone git@github.com:bekharsky/tavu-web-pages.git "$destination/site"
git -C "$destination/site" checkout -B main
rsync -a --delete --exclude .git dist/ "$destination/site/"
touch "$destination/site/.nojekyll"
git -C "$destination/site" add -A
if git -C "$destination/site" diff --cached --quiet; then
  echo "The published site is already up to date."
  exit 0
fi
git -C "$destination/site" commit -m "Publish Tavu Web static build"
git -C "$destination/site" push -u origin main

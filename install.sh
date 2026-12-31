#!/bin/sh
# copies subsync.lua to VLC's extensions folder
set -e
here=$(cd "$(dirname "$0")" && pwd)

case "$(uname)" in
  Darwin) target="$HOME/Library/Application Support/org.videolan.vlc/lua/extensions" ;;
  *)      target="${XDG_DATA_HOME:-$HOME/.local/share}/vlc/lua/extensions" ;;
esac

mkdir -p "$target"
cp "$here/subsync.lua" "$target/subsync.lua"
echo "Installed to $target"
echo "Restart VLC, then open VLC > Extensions > SubSync (View menu on Linux)."

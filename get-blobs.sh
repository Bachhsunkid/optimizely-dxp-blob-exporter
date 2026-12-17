#!/usr/bin/env bash
# macOS/Linux launcher for Get-DxpBlobs.ps1. Run: bash get-blobs.sh [options]
# Offers to install PowerShell 7 with Homebrew if it is missing.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! command -v pwsh >/dev/null 2>&1; then
  echo "PowerShell 7 (pwsh) is needed to run this tool."
  if command -v brew >/dev/null 2>&1; then
    read -r -p "Install it now with Homebrew (brew install --cask powershell)? [Y/n] " answer
    if [[ -z "${answer}" || "${answer}" =~ ^[Yy] ]]; then
      brew install --cask powershell
    else
      exit 1
    fi
  else
    echo "Install Homebrew first (https://brew.sh), then run: brew install --cask powershell"
    exit 1
  fi
fi

exec pwsh -NoProfile -File "${DIR}/Get-DxpBlobs.ps1" "$@"

#!/bin/bash
# gera o CowboyRec.xcodeproj. O brew levava até 4 min só pra instalar o xcodegen: aqui vem o binário oficial, versão e sha256 presos
set -e
V=2.49.1; S=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
if curl -fsSL --retry 3 -m 90 -o /tmp/xcodegen.zip "https://github.com/yonaskolb/XcodeGen/releases/download/$V/xcodegen.zip" && echo "$S  /tmp/xcodegen.zip" | shasum -a 256 -c - > /dev/null; then
  rm -rf /tmp/xg && unzip -q /tmp/xcodegen.zip -d /tmp/xg; X=$(find /tmp/xg -type f -path '*bin/xcodegen' | head -1); "$X" generate
else
  brew install xcodegen && xcodegen generate
fi

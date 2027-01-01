#!/bin/bash
# testes do núcleo no Mac do CI: bash tools/testa.sh gravacao | tocar | contas | envio [número do caso…]
set -e
case "$1" in
  gravacao)
    clang -c -fobjc-arc Sources/CowboyObjC.m -o /tmp/objc.o
    swiftc -O -swift-version 5 -parse-as-library -import-objc-header Sources/CowboyObjC.h Sources/SegmentWriter.swift Sources/TakeCore.swift Sources/FileHash.swift Tests/TakeFlowTests.swift /tmp/objc.o -o /tmp/tomada 2>&1 | grep -E "error" -A4 || true
    /tmp/tomada ;;
  tocar)
    clang -c -fobjc-arc Sources/CowboyObjC.m -o /tmp/objc.o
    swiftc -O -swift-version 5 -parse-as-library -import-objc-header Sources/CowboyObjC.h Sources/SegmentWriter.swift Sources/TakeCore.swift Sources/FileHash.swift Sources/PieceServer.swift Tests/PlayTests.swift /tmp/objc.o -o /tmp/tocar 2>&1 | grep -E "error" -A4 || true
    /tmp/tocar ;;
  contas)
    swiftc Sources/CapturePolicy.swift Sources/ColorMath.swift Tests/CapturePolicyTests.swift -o /tmp/politica && /tmp/politica
    swiftc -O Sources/ColorMath.swift Sources/CineMath.swift Tests/CineToolsTests.swift -o /tmp/cine && /tmp/cine ;;
  envio)
    swiftc -O -swift-version 5 -parse-as-library Sources/CloudStream.swift Sources/PartUpload.swift Sources/FileHash.swift Sources/CameraLive.swift Tests/EnvioTests.swift -o /tmp/envio 2>&1 | grep -E "error" -A4 || true
    python3 Tests/servidor_falso.py 8077 & trap "kill $!" EXIT
    shift; /tmp/envio "$@" ;;
esac

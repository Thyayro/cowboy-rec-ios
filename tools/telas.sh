#!/bin/bash
# fotos das telas no simulador (CI): bash tools/telas.sh <UDID> <app>. Cada linha de tools/cenas.txt = cena + segundos até a foto
# (mais de um tempo = mais de uma foto). Sai em telas/<cena>[-n].png, 660 px de largura
UDID=$1; APP=$2; ID=com.cowboy.rec.personal; mkdir -p telas
xcrun simctl bootstatus "$UDID" -b > /dev/null; xcrun simctl install "$UDID" "$APP" || exit 1
ruim=0
while read -r cena tempos; do
  [ -z "$cena" ] && continue
  xcrun simctl terminate "$UDID" $ID 2>/dev/null
  SIMCTL_CHILD_COWBOY_ORIGIN=http://127.0.0.1:9 SIMCTL_CHILD_COWBOY_DEMO="$cena" xcrun simctl launch --stdout="/tmp/$cena.out" --stderr="/tmp/$cena.err" "$UDID" $ID > /tmp/pid.txt || { echo "FALHA nao abriu: $cena"; ruim=1; continue; }
  n=0
  for s in $tempos; do
    sleep "$s"; n=$((n+1)); f="telas/$cena$([ $n -gt 1 ] && echo "-$n").png"
    xcrun simctl io "$UDID" screenshot "$f" 2>/dev/null && sips -Z 1434 "$f" > /dev/null
  done
  pid=$(awk '{print $2}' /tmp/pid.txt)
  if kill -0 "$pid" 2>/dev/null; then echo "OK $cena"; else echo "FALHA o app fechou sozinho: $cena"; tail -5 "/tmp/$cena.err"; ruim=1; fi
done < tools/cenas.txt
for r in ~/Library/Logs/DiagnosticReports/CowboyRec*.ips; do [ -f "$r" ] && cp "$r" telas/; done
exit $ruim

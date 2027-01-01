#!/bin/bash
# diário do aparelho de ponta a ponta no simulador: bash tools/diario.sh <UDID>  (o app já instalado pelo tools/telas.sh)
# 1) servidor recusando: nada se perde; 2) volta: chega tudo, em ordem, sem buraco; 3) app morto à força: a abertura seguinte conta; 4) servidor antigo: cai na rota de antes
UDID=$1; ID=com.cowboy.rec.personal; P=8079; U=http://127.0.0.1:$P
python3 Tests/diario_falso.py $P & trap "kill $!" EXIT; sleep 1
abre() { xcrun simctl terminate "$UDID" $ID 2>/dev/null; SIMCTL_CHILD_COWBOY_ORIGIN=$U SIMCTL_CHILD_COWBOY_DEMO=$1 xcrun simctl launch "$UDID" $ID > /dev/null || { echo "FALHA nao abriu $1"; exit 1; }; }
abre diario-a; sleep 7; curl -s $U/modo/ok > /dev/null; sleep 22
xcrun simctl terminate "$UDID" $ID; curl -s $U/fim > /tmp/d1.json
curl -s $U/modo/ok > /dev/null; abre diario-b; sleep 8; curl -s $U/fim > /tmp/d2.json
curl -s $U/modo/antigo > /dev/null; abre diario-c; sleep 9; curl -s $U/fim > /tmp/d3.json
python3 - <<'PY'
import json
a, b, c = (json.load(open('/tmp/d%d.json' % i)) for i in (1, 2, 3)); ruim = 0
def ok(x, t, d=''):
    global ruim; print(('OK    ' if x else 'FALHA ') + t + ('' if x else '  >> ' + str(d)[:400])); ruim += not x
n = [e[0] for e in a['ev']]; t = [int(e[2]['i']) for e in a['ev'] if e[1] == 'teste']
ok(a['pedidos']['erro'] >= 1, 'o servidor recusou pedidos de verdade', a['pedidos'])
ok(t == list(range(60)), 'os 60 passos chegaram, em ordem, depois da recusa', t)
ok(n == list(range(1, len(n) + 1)), 'numeracao sem buraco', n)
ok(a['pedidos']['ok'] <= 12, 'em lote: poucos pedidos pra muitos passos', a['pedidos'])
ok(a['head'].get('v') == 1 and a['head'].get('dev') and a['head'].get('app'), 'cabecalho completo', a['head'])
s = [e[1] for e in b['ev']][len(n):]; ok('fechou-sem-aviso' in s, 'app morto a forca: a abertura seguinte conta', s)
ok([e[0] for e in b['ev']] == list(range(1, len(b['ev']) + 1)), 'numeracao continua depois de reabrir', [e[0] for e in b['ev']][-5:])
ok(any('fechou-sem-aviso' in (x or '') for x in c['velhos']), 'servidor antigo: cai na rota de antes', c['velhos'])
print('DIARIO OK' if not ruim else 'DIARIO COM FALHA'); raise SystemExit(1 if ruim else 0)
PY

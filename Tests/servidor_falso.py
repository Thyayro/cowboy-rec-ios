# Servidor de mentira do teste de envio (Tests/EnvioTests.swift): fala o protocolo da nuvem do Cowboy Rec e falha de propósito.
# Regras de falha por POST /_ctl (JSON). Nada aqui é o servidor de verdade.
import hashlib, http.server, json, random, socketserver, sys, threading, time, urllib.parse

L = threading.RLock()
S = {}


def zera():
    S.clear()
    S.update(sessions={}, takes={}, cids={}, n=0, hits=0, log=[], falha=0.0, fora=False, cheio=0, estraga=0, some=-1, incompleto=0, antigo=False,
             corta=0, ruim='', proxy404=0, sempre=-1, lento=0, demora=0, login=True, rnd=random.Random(7), simult=0, pico=0)


zera()


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *a):
        pass

    def sai(self, code, obj, tipo='application/json'):
        b = obj if isinstance(obj, bytes) else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('Content-Type', tipo)
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def cai(self):
        self.close_connection = True
        try:
            self.connection.shutdown(2)
        except Exception:
            pass

    def faz(self):
        u = urllib.parse.urlparse(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
        n = int(self.headers.get('Content-Length') or 0)
        if u.path.startswith('/_'):
            d = json.loads(self.rfile.read(n) or b'{}')
            with L:
                if u.path == '/_zera':
                    zera()
                elif u.path == '/_ctl':
                    S.update(d)
                elif u.path == '/_apaga':
                    S['takes'].clear(); S['sessions'].clear(); S['cids'].clear()
                elif u.path == '/_estado':
                    return self.sai(200, dict(hits=S['hits'], pico=S['pico'], takes={k: dict(cid=t['cid'], next=t['next'], status=t['status'], bytes=len(t['data']),
                                    sha=hashlib.sha256(t['data']).hexdigest(), sides={a: len(b) for a, b in t['sides'].items()}, stop=t['stop'], meta=t['meta'], partes=t['npartes']) for k, t in S['takes'].items()}))
            return self.sai(200, {'ok': True})
        with L:
            S['hits'] += 1
            S['simult'] += 1
            S['pico'] = max(S['pico'], S['simult'])
        try:
            self.rota(u, q, n)
        finally:
            with L:
                S['simult'] -= 1

    do_GET = do_PUT = do_POST = do_PATCH = faz

    def rota(self, u, q, n):
        if S['fora']:
            return self.cai()
        if S['corta'] and n > S['corta']:      # o proxy derruba envio demorado
            self.rfile.read(n // 2)
            time.sleep(0.05)
            self.close_connection = True
            return self.sai(502, b'Bad Gateway', 'text/plain')
        b = self.rfile.read(n) if n else b''
        if len(b) < n:
            return self.cai()
        if S['demora'] and u.path == '/api/rec/chunk': time.sleep(S['demora'])   # rede com distância: os envios se sobrepõem de verdade
        if S['lento'] and u.path == '/api/rec/stop':   # a resposta do "terminou" demora
            time.sleep(S['lento'])
        with L:
            if S['proxy404'] > 0:              # servidor reiniciando: quem responde é o proxy
                S['proxy404'] -= 1
                return self.sai(404, b'404 page not found', 'text/plain')
            x = S['rnd'].random()
            if x < S['falha']:
                if x < S['falha'] / 2:
                    return self.cai()
                return self.sai(503, {'error': 'caiu de proposito'})
            if not S['login'] or not self.headers.get('Cookie'):
                return self.sai(401, {'error': 'login'})
            p = u.path
            if p == '/api/rec/session':
                d = json.loads(b); k = 's' + d['cid']
                S['sessions'].setdefault(k, {}); return self.sai(200, {'ok': True, 'session': k})
            if p == '/api/rec/take' and self.command == 'POST':
                d = json.loads(b)
                if d['session'] not in S['sessions']:
                    return self.sai(404, {'error': 'sessão não existe', 'gone': True})
                if d['cid'] in S['cids']:
                    return self.sai(200, {'ok': True, 'take': S['cids'][d['cid']], 'again': True})
                S['n'] += 1; t = 't%d' % S['n']; S['cids'][d['cid']] = t
                S['takes'][t] = dict(cid=d['cid'], next=0, data=bytearray(), held={}, status='recording', sides={}, stop=None, meta=None, partes={}, npartes=0, cortes=[])
                return self.sai(200, {'ok': True, 'take': t})
            d = json.loads(b) if p in ('/api/rec/stop', '/api/rec/take') else {}
            tid = q.get('take') or d.get('take')
            t = S['takes'].get(tid)
            if p == '/api/rec/chunk-part' and S['antigo']:
                return self.sai(404, {'error': 'rota de gravação desconhecida'})
            if not t:
                return self.sai(404, {'error': 'tomada não existe', **({} if S['antigo'] else {'gone': True})})
            if p == '/api/rec/take-status':
                r = {'next': t['next'], 'bytes': len(t['data'])}
                if t['status'] != 'recording' or not S['antigo']:
                    r['status'] = t['status']
                if not S['antigo']:
                    r['have'] = sorted(t['held'])
                return self.sai(200, r)
            if p in ('/api/rec/chunk', '/api/rec/chunk-part'):
                return self.pedaco(t, q, b, p.endswith('part'))
            if p == '/api/rec/side':
                t['sides'][q['kind']] = (t['sides'].get(q['kind'], b'') if q.get('append') else b'') + b
                return self.sai(200, {'ok': True})
            if p == '/api/rec/take':
                t['meta'] = {k: v for k, v in d.items() if k != 'take'}; return self.sai(200, {'ok': True})
            if p == '/api/rec/stop':
                t['stop'] = d; t['meta'] = d.get('meta') or t['meta']
                if S['incompleto'] > 0 and t['next'] > 3:   # o disco da nuvem perdeu os 2 últimos pedaços
                    S['incompleto'] -= 1
                    for _ in range(2):
                        del t['data'][t['cortes'].pop():]; t['next'] -= 1
                    return self.sai(200, {'ok': True, 'status': 'incomplete', 'chunks': t['next'], 'bytes': len(t['data'])})
                if t['next'] < d['chunks']:
                    t['espera'] = d              # o de verdade também: fecha sozinho quando o último pedaço chegar
                    return self.sai(200, {'ok': True, 'status': 'aguardando', 'chunks': t['next'], 'expected': d['chunks']})
                if d.get('bytes') is not None and d['bytes'] != len(t['data']):
                    return self.sai(200, {'ok': True, 'status': 'incomplete', 'chunks': t['next'], 'bytes': len(t['data'])})
                t['status'] = 'done'
                return self.sai(200, {'ok': True, 'status': 'done', 'chunks': t['next'], 'bytes': len(t['data'])})
        return self.sai(404, {'error': 'rota de gravação desconhecida'})

    def pedaco(self, t, q, b, parte):
        seq = int(q['seq'])
        if S['ruim'] and S['ruim'] in t['cid']:
            return self.sai(500, {'error': 'esta tomada sempre falha'})
        if S['cheio'] > 0:
            S['cheio'] -= 1
            return self.sai(507, {'error': 'Limite de gravação da VPS atingido.'})
        if S['estraga'] > 0 and b:
            S['estraga'] -= 1
            b = bytes([b[0] ^ 255]) + b[1:]
        sha = self.headers.get('X-Sha256')
        if parte:
            off, size = int(q['off']), int(q['size'])
            if hashlib.sha256(b).hexdigest() != self.headers.get('X-Part-Sha256'):
                return self.sai(422, {'error': 'sha256 da parte'})
            t['npartes'] += 1
            g = t['partes'].setdefault(seq, {}); g[off] = b
            if sum(map(len, g.values())) < size:
                return self.sai(200, {'ok': True, 'part': True, 'offs': sorted(g)})
            b = b''.join(g[k] for k in sorted(g)); del t['partes'][seq]
        if sha and not S['antigo'] and hashlib.sha256(b).hexdigest() != sha:
            return self.sai(422, {'error': 'sha256', 'inteiro': True})
        fim = {'done': True} if parte else {}
        if t['status'] != 'recording' and seq >= t['next']:
            return self.sai(409, {'error': 'tomada já fechada', 'next': t['next']})
        if seq in (S['some'], S['sempre']):
            S['some'] = -1; S['takes'].clear(); S['sessions'].clear(); S['cids'].clear()
            return self.sai(404, {'error': 'tomada não existe', 'gone': True})
        if seq < t['next']:
            return self.sai(200, {'ok': True, 'dup': True, 'next': t['next'], 'bytes': len(t['data']), **fim})
        if seq > t['next']:
            t['held'][seq] = b
            return self.sai(200, {'ok': True, 'held': True, 'seq': seq, 'next': t['next'], 'bytes': len(t['data']), **fim})
        while True:
            t['cortes'].append(len(t['data'])); t['data'] += b; t['next'] += 1
            b = t['held'].pop(t['next'], None)
            if b is None:
                break
        e = t.get('espera')
        if e and t['next'] >= e['chunks'] and e.get('bytes') in (None, len(t['data'])):
            t['status'] = 'done'
            fim = {**fim, 'fechada': True, 'status': 'done'}
        return self.sai(200, {'ok': True, 'next': t['next'], 'bytes': len(t['data']), **fim})


class T(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    request_queue_size = 64

    def handle_error(self, *a):
        pass


T(('127.0.0.1', int(sys.argv[1]) if len(sys.argv) > 1 else 8077), H).serve_forever()

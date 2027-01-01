#!/usr/bin/env python3
# servidor de mentira do DIARIO DO APARELHO: recusa, aceita, some com a rota nova. GET /modo/<erro|ok|antigo> troca; GET /fim = relatorio
import http.server, json, sys, threading
M = {'modo': 'erro'}; ev = {}; rep = 0; pedidos = {'erro': 0, 'ok': 0, 'antigo': 0}; velhos = []; heads = []; L = threading.Lock()


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass
    def resp(self, c, o):
        b = json.dumps(o).encode(); self.send_response(c); self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if self.path.startswith('/modo/'): M['modo'] = self.path[6:]; return self.resp(200, M)
        if self.path == '/fim': return self.resp(200, {'ev': sorted((n, s, d) for n, (s, d) in ev.items()), 'repetidos': rep, 'pedidos': pedidos, 'velhos': velhos, 'head': heads[-1] if heads else {}})
        self.resp(404, {})
    def do_POST(self):
        global rep
        b = self.rfile.read(int(self.headers.get('Content-Length') or 0)); m = M['modo']
        if self.path == '/api/rec/telemetry':
            with L:
                pedidos[m] = pedidos.get(m, 0) + 1
                if m == 'erro': return self.resp(500, {})
                if m == 'antigo': return self.resp(404, {})
                j = json.loads(b); heads.append({k: v for k, v in j.items() if k != 'events'})
                for e in j['events']:
                    if e['n'] in ev: rep += 1
                    ev[e['n']] = (e['s'], e['d'])
                a = 0
                while a + 1 in ev: a += 1
                return self.resp(200, {'ok': True, 'ack': a, 'now': 0, 'agent': {'msgs': [{'id': 'm1', 'take': None, 'sev': 'info', 'text': 'oi', 't': 0}], 'every': 5}})
        if self.path == '/api/rec-diag':
            with L: velhos.append(json.loads(b).get('step'))
            return self.resp(200, {'ok': True})
        self.resp(404, {})


http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()

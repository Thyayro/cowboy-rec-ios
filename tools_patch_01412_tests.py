import io, sys
p = r"C:\Users\THYAYR~1\AppData\Local\Temp\claude\s\939546873508\scratchpad\rec\Tests\ZoomCalibTests.swift"
s = io.open(p, encoding="utf-8", newline="").read()
def sub(old, new):
    global s
    if s.count(old) != 1: sys.exit("anchor %d: %r" % (s.count(old), old[:80]))
    s = s.replace(old, new)
sub('''      check(lp.holding(at: 0.1) && !lp.holding(at: 0.13), "troca com o zoom parado: segura a velha até \(LiveLock.parkedWait) s")''',
    '''      check(!lp.holding(at: 0.04), "0.14.12: troca parada não congela a tela (janela da medida ≤ 1 quadro)")''')
sub('''      let st = lt.resolve(from: 2, to: 1, g: SwitchGeometry(s: 2.2, tx: -0.03, ty: 0.05, exact: true), at: 10.05, half: half)''',
    '''      let st = lt.resolve(from: 2, to: 1, g: SwitchGeometry(s: 2.2, tx: -0.03, ty: 0.05, exact: true), at: 10.02, half: half)''')
sub('''      let g0 = lt.geometry(sensor: 1, zoomStep: 1, half: half, now: 10.05)''', '''      let g0 = lt.geometry(sensor: 1, zoomStep: 1, half: half, now: 10.02)''')
sub('''        let g = lt.geometry(sensor: 1, zoomStep: 1, half: half, now: 10.05 + Double(i) / 60)''', '''        let g = lt.geometry(sensor: 1, zoomStep: 1, half: half, now: 10.02 + Double(i) / 60)''')
sub('''      check(ll.holding(at: 102.08), "troca esperada: espera a medida até \(LiveLock.expectedWait) s")
      let rs = ll.resolve(from: 11, to: 12, g: gw, at: 102.08, half: half)''', '''      check(!ll.holding(at: 102.04), "0.14.12: troca esperada não congela a tela")
      let rs = ll.resolve(from: 11, to: 12, g: gw, at: 102.02, half: half)''')
sub('''    print("== tela sem atraso: preparo no clique (0.14.8, paralaxe de perto)")''', '''    print("== 0.14.12: sem congelar, enquadramento herdado, cauda pela previsão e aproximação do limite")
    do {
      let half = Float(0.5 / 1.1)
      // tele entra com a medida ocupada (sem resolve): herda o enquadramento da principal (medido 19/12: piscava 1,0855→1→1,0855)
      let lk = LiveLock()
      lk.switched(from: 1, to: 2, at: 0); _ = lk.resolve(from: 1, to: 2, g: SwitchGeometry(s: 1.08, tx: 0.01, ty: -0.01, exact: true), at: 0.01, half: half)
      let hw = lk.geometry(sensor: 2, zoomStep: 1, half: half)
      check(abs(hw.s - 1.08) < 1e-3, String(format: "principal medida a tempo: %.4f", hw.s))
      _ = lk.switched(from: 2, to: 3, at: 0.5, step: 1, prior: 1, speed: 0, half: half)
      let ht = lk.geometry(sensor: 3, zoomStep: 1, half: half)
      check(ht == hw, String(format: "tele sem medida herda o enquadramento da principal: %.4f × %.4f", ht.s, hw.s))
      check(lk.geometry(sensor: 2, zoomStep: 1, half: half) == hw && lk.geometry(sensor: 3, zoomStep: 1, half: half) == hw, "quadro atrasado da principal não pisca a escala")
      // volta da tele (parada em 10) com o aparelho já em 7, descendo 6 log/s: cauda NA HORA pela previsão
      let lc = LiveLock()
      let st = lc.switched(from: 3, to: 2, at: 20, step: 0.85, prior: 10.0 / 7, speed: -6, half: half)
      check(st.hasPrefix("cauda") && lc.tailing, "volta da tele: cauda na hora, sem esperar medida — " + st)
      let c0 = lc.geometry(sensor: 2, zoomStep: 1, half: half, now: 20)
      check(abs(c0.s - Float(10.0 / 7)) < 1e-3, String(format: "principal entra igual à tele parada: %.4f", c0.s))
      let dt = 1.0 / 60
      let c1 = lc.geometry(sensor: 2, zoomStep: 1, half: half, now: 20 + dt)
      let v0 = (log(Double(c1.s)) - log(Double(c0.s))) / dt - 6
      check(v0 > -6 * 0.6 && v0 < 0, String(format: "começa sem arrancada: tela %.2f log/s com o conteúdo a −6", v0))
      check(lc.resolve(from: 3, to: 2, g: SwitchGeometry(s: 1.2, tx: 0.05, ty: 0, exact: true), at: 20.02, half: half).hasPrefix("cauda pela previsão"), "medida que chega não mexe na cauda")
      check(lc.geometry(sensor: 3, zoomStep: 1, half: half, now: 20.05).isIdentity && lc.tailing, "quadro atrasado da tele não derruba a cauda")
      var maxS: Float = 0
      for i in 0...30 {
        let g = lc.geometry(sensor: 2, zoomStep: 1, half: half, now: 20 + Double(i) / 60)
        maxS = max(maxS, g.s)
        check(g.s * 0.5 - max(abs(g.tx), abs(g.ty)) >= half - 1e-4, "cauda da volta sem borda (\(i))")
      }
      check(maxS < 2.0, String(format: "cauda amplia no máximo %.2f×", maxS))
      check(lc.geometry(sensor: 2, zoomStep: 1, half: half, now: 20.5).isIdentity && !lc.tailing, "cauda terminou: lente como ela é")
      // aproximação do limite: volta 5→0,5 na principal (não mostra menos que 2,0), aparelho em velocidade constante
      let la = LiveLock()
      _ = la.plan(sid: 2, z0: 10, z1: 1, half: half, at: 30)
      let n = 120, stepL = log(10.0) / Double(n)
      var prevD = log(10.0), prevV = 0.0, maxDV = 0.0, okMono = true, maxG: Float = 1
      for i in 1...n {
        let z = exp(log(10.0) * (1 - Double(i) / Double(n)))
        let g = la.geometry(sensor: 2, zoomStep: exp(-stepL), half: half, zNow: z, floor: 2)
        let d = log(max(z, 2)) + log(Double(g.s))   // zoom que a tela mostra (conteúdo parado no limite × ampliação)
        let v = d - prevD
        if v > 1e-6 { okMono = false }
        if i > 1 { maxDV = max(maxDV, abs(v - prevV)) }
        prevV = v; prevD = d; maxG = max(maxG, g.s)
      }
      check(okMono, "aproximação: a tela só abre")
      check(maxDV < stepL * 0.25, String(format: "sem parada seca no limite: maior mudança de velocidade %.0f%% do passo (sem: 100%%)", maxDV / stepL * 100))
      check(maxG < 1.2, String(format: "amplia no máximo %.1f%% perto do limite", (maxG - 1) * 100))
      // a ultra entra continuando de onde a tela estava
      let gw2 = la.geometry(sensor: 2, zoomStep: 1, half: half, zNow: 1.6, floor: 2)
      let shown = 2 * Double(gw2.s)
      _ = la.switched(from: 2, to: 1, at: 31, step: 0.95, prior: 2 / 1.6, speed: -2, half: half)
      let gu = la.geometry(sensor: 1, zoomStep: 1, half: half, zNow: 1.6, now: 31)
      check(abs(1.6 * Double(gu.s) / shown - 1) < 0.002, String(format: "ultra entra no mesmo zoom de tela: %.4f × %.4f", 1.6 * Double(gu.s), shown))
      // clique que PARA na principal (5→1): sem aproximação (nada de ampliar parado)
      let lq = LiveLock(); _ = lq.plan(sid: 2, z0: 10, z1: 2, half: half, at: 40)
      check(lq.geometry(sensor: 2, zoomStep: 1, half: half, zNow: 2, floor: 2).isIdentity, "5→1 parado na principal: sem ampliação")
    }
    print("== tela sem atraso: preparo no clique (0.14.8, paralaxe de perto)")''')
io.open(p, "w", encoding="utf-8", newline="").write(s)
print("ok")

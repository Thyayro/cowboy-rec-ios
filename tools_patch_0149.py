# 0.14.9: medida em volta do lembrado com janela maior + espera maior quando a troca é esperada (medido 18/12 17:20, 0.14.8)
import io
def patch(path, reps):
    s = io.open(path, encoding='utf-8').read()
    for a, b in reps:
        assert s.count(a) == 1, (path, s.count(a), a[:90])
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='\n').write(s)
patch('Sources/ZoomKernel.swift', [
("allowEdge: Bool = false, wide: Bool = false) -> (g: SwitchGeometry, conf: Float, gain: Float)? {",
 "allowEdge: Bool = false, wide: Bool = false, aroundR: Int = 3, aroundS: Float = 1.04) -> (g: SwitchGeometry, conf: Float, gain: Float)? {"),
("    if let a = around { sLo = a.s / 1.04; sHi = a.s * 1.04; cx = (a.tx * W).rounded(); cy = (a.ty * H).rounded(); rx = 3; ry = 3 }",
 "    if let a = around { sLo = a.s / aroundS; sHi = a.s * aroundS; cx = (a.tx * W).rounded(); cy = (a.ty * H).rounded(); rx = aroundR; ry = aroundR }"),
# espera maior quando a troca é esperada (preparo ativo ou pulo lembrado)
("  private var pending: (from: Int, to: Int, t0: Double)?\n  private var prep:",
 "  private var pending: (from: Int, to: Int, t0: Double, wait: Double)?\n  static let expectedWait = 0.1   // 0.14.9: troca esperada (preparo/lembrado) — no aparelho a medida chegou tarde pros 35 ms\n  private var prep:"),
("    lock.lock(); pending = (from, to, t); lock.unlock()",
 "    lock.lock(); defer { lock.unlock() }\n    let expected = prep != nil || Self.memory(from: from, to: to, at: t) != nil || (heldSid == from && held.s > 1.001)\n    pending = (from, to, t, expected ? Self.expectedWait : Self.maxWait)"),
("    let late = pending.map { t - $0.t0 > Self.maxWait } ?? true",
 "    let late = pending.map { t - $0.t0 > $0.wait } ?? true"),
("    return t - p.t0 <= Self.maxWait\n",
 "    return t - p.t0 <= p.wait\n"),
])
patch('Sources/PreviewRenderer.swift', [
("        m = ZoomImage.switchGeo(ref, img, around: SwitchGeometry(s: mm.s / Float(step), tx: mm.tx, ty: mm.ty, exact: true), minConf: 0.03)\n",
 "        // 0.14.9: janela ±6 pontos e ±6% (no aparelho o pulo variou 3 pontos de uma troca pra outra e caía na busca larga, lenta)\n"
 "        m = ZoomImage.switchGeo(ref, img, around: SwitchGeometry(s: mm.s / Float(step), tx: mm.tx, ty: mm.ty, exact: true), minConf: 0.03, aroundR: 6, aroundS: 1.06)\n"),
])
p = 'Tests/ZoomCalibTests.swift'
s = io.open(p, encoding='utf-8').read()
a = '      check(ZoomImage.switchGeo(ultra, main, around: gw, minConf: 0.03) != nil, "em volta do lembrado mede de novo (rápido)")\n'
assert s.count(a) == 1
s = s.replace(a, a + '      let off = SwitchGeometry(s: gw.s * 1.03, tx: gw.tx + 4.0 / 96, ty: gw.ty - 3.0 / 54, exact: true)\n'
  '      check(ZoomImage.switchGeo(ultra, main, around: off, minConf: 0.03, aroundR: 6, aroundS: 1.06) != nil, "lembrado 4 pontos e 3% fora: a janela maior ainda mede")\n')
a = '      ll.switched(from: 11, to: 12, at: 102)\n      let rs = ll.resolve(from: 11, to: 12, g: gw, at: 102.01, half: half)\n'
assert s.count(a) == 1
s = s.replace(a, '      ll.switched(from: 11, to: 12, at: 102)\n      check(ll.holding(at: 102.08), "troca esperada: espera a medida até \(LiveLock.expectedWait) s")\n      let rs = ll.resolve(from: 11, to: 12, g: gw, at: 102.08, half: half)\n')
io.open(p, 'w', encoding='utf-8', newline='\n').write(s)
s = io.open('project.yml', encoding='utf-8').read()
assert 'MARKETING_VERSION: "0.14.8"' in s
s = s.replace('MARKETING_VERSION: "0.14.8"', 'MARKETING_VERSION: "0.14.9"').replace('CURRENT_PROJECT_VERSION: "101"', 'CURRENT_PROJECT_VERSION: "102"')
io.open('project.yml', 'w', encoding='utf-8', newline='\n').write(s)
print('ok')

# 0.14.6: clique com VELOCIDADE CONSTANTE + trava da tela sem atraso só no estacionar (medido 18/12, 0.14.5)
import io
def patch(path, reps):
    s = io.open(path, encoding='utf-8').read()
    for a, b in reps:
        assert s.count(a) == 1, (path, s.count(a), a[:90])
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='\n').write(s)

patch('Sources/ZoomKernel.swift', [
("  // zoom (bruto) no tempo t desde o começo do deslizamento\n  func z(at t: Double) -> Double {\n    if t <= 0 { return exp(x0) }\n    if t >= total { return exp(x1) }\n",
 "  // 0.14.6 VELOCIDADE CONSTANTE (18/12, operador: \"velocidade não linear\"; medido 0.14.5: 0,5→5 = 1→5,7× em 160 ms e cauda de\n"
 "  // 380 ms até 10× = corre e freia): mesma duração total (a lente de destino continua tendo tempo de acordar), mas em ritmo\n"
 "  // CONSTANTE no log do zoom, só com rampa curta de saída e chegada (trapézio de velocidade). Ida e volta iguais.\n"
 "  static var constantSpeed = true\n"
 "  static let rampFrac = 0.18\n"
 "  static func trapezoid(_ u: Double) -> Double {\n"
 "    let r = rampFrac, u = min(1, max(0, u))\n"
 "    if u < r { return u * u / (2 * r * (1 - r)) }\n"
 "    if u > 1 - r { return 1 - (1 - u) * (1 - u) / (2 * r * (1 - r)) }\n"
 "    return (u - r / 2) / (1 - r)\n"
 "  }\n"
 "  // zoom (bruto) no tempo t desde o começo do deslizamento\n  func z(at t: Double) -> Double {\n    if t <= 0 { return exp(x0) }\n    if t >= total { return exp(x1) }\n"
 "    if Self.constantSpeed { return exp(x0 + (x1 - x0) * Self.trapezoid(t / total)) }\n"),
# LiveLock: segura no máximo ~2 quadros (30 qps)
("  static let maxWait = 0.22        // s segurando o último quadro da lente velha (medida + até 6 tentativas a 30 qps)",
 "  static let maxWait = 0.07        // s segurando o último quadro da lente velha (0.14.6: era 0,22 = tela congelada visível; ~2 quadros a 30 qps)"),
])

patch('Sources/PreviewRenderer.swift', [
# só troca no estacionar (zoom parado): com o zoom andando a medida falhava (passo de 25%/quadro) e a tela congelava no meio do movimento
("      if (still || (lightPreview && LiveLock.on)) && !switchBusy { switchBusy = true; switchJob = true }",
 "      if still && !switchBusy { switchBusy = true; switchJob = true }   // 0.14.6: andando = o movimento esconde (medir ali congelava a tela e errava 10%)"),
# medida sem previsão falhou: tenta em volta do que este par fez de verdade
("      var m = ZoomImage.switchGeo(ref, ZoomImage.prep(tb))\n      // só o pulo da LENTE",
 "      var m = ZoomImage.switchGeo(ref, ZoomImage.prep(tb))\n"
 "      // 0.14.6: sem previsão não deu (no aparelho 18/12: \"BORDA\" com conf ~0) → busca em volta da escala que este par costuma dar\n"
 "      if m == nil, let gp = LockMemory.pred(from: from, to: to) ?? SwitchMemory.scale(from: from, to: to).map({ SwitchGeometry(s: $0, tx: 0, ty: 0, exact: true) }) {\n"
 "        m = ZoomImage.switchGeo(ref, ZoomImage.prep(tb), around: SwitchGeometry(s: gp.s / Float(step), tx: 0, ty: 0, exact: true), minConf: 0.03)\n"
 "      }\n      // só o pulo da LENTE"),
])

# teste: clique = velocidade constante
p = 'Tests/ZoomCalibTests.swift'
s = io.open(p, encoding='utf-8').read()
a0 = s.index('    print("== clique que cruza lente (cauda até a lente de destino entrar)")')
a1 = s.index('    print("== tela sem atraso: troca enquadrada (0.14.5, LiveLock)")')
NEW = r'''    print("== clique: velocidade constante ida e volta (0.14.6)")
    func glideSim(_ name: String, _ from: Double, _ to: Double, minTotal: Double) {
      let c = GlideCurve(from: from, to: to, dur: 0.16, switches: [2, 10])
      var zs: [Double] = []; var t = 0.0
      while t <= c.total + 1.0 / 60 { zs.append(c.z(at: t)); t += 1.0 / 60 }
      let up = to > from
      var steps: [Double] = []
      for k in 1..<zs.count { steps.append(log(zs[k] / zs[k - 1]) * (up ? 1 : -1)) }
      let moving = steps.filter { $0 > 1e-9 }
      let avg = abs(log(to / from)) / c.total / 60
      let n = steps.count, mid = Array(steps[Int(Double(n) * 0.3)..<max(Int(Double(n) * 0.3) + 1, Int(Double(n) * 0.65))])
      let midVar = (mid.max()! - mid.min()!) / max(1e-9, mid.max()!)
      let txt = String(format: "%@: %.0f ms, passo médio %.2f%%, maior %.2f%% (%.2f× a média), variação no meio %.1f%%", name, c.total * 1000, avg * 100, (moving.max() ?? 0) * 100, (moving.max() ?? 0) / avg, midVar * 100)
      check(abs(zs.first! - from) < 1e-9 && abs(zs.last! - to) < 1e-9, txt + " — começa e termina no lugar")
      check(!steps.contains { $0 < -1e-9 }, txt + " — nunca volta")
      check(midVar < 0.02, txt + " — velocidade constante no meio")
      check((moving.max() ?? 0) <= avg * 1.3, txt + " — sem corrida (pico ≤ 1,3× a média)")
      check(c.total >= minTotal - 1e-6, txt + " — dá tempo da lente de destino acordar")
    }
    glideSim("IN 0,5→5", 1, 10, minTotal: 0.5)
    glideSim("OUT 5→0,5", 10, 1, minTotal: 0.5)
    glideSim("IN 1→5", 2, 10, minTotal: 0.5)
    glideSim("OUT 2→0,5", 4, 1, minTotal: 0.5)
    glideSim("IN 0,5→1", 1, 2, minTotal: 0.15)
    glideSim("OUT 5→1", 10, 2, minTotal: 0.15)
'''
s = s[:a0] + NEW + s[a1:]
io.open(p, 'w', encoding='utf-8', newline='\n').write(s)

s = io.open('project.yml', encoding='utf-8').read()
assert 'MARKETING_VERSION: "0.14.5"' in s
s = s.replace('MARKETING_VERSION: "0.14.5"', 'MARKETING_VERSION: "0.14.6"').replace('CURRENT_PROJECT_VERSION: "98"', 'CURRENT_PROJECT_VERSION: "99"')
io.open('project.yml', 'w', encoding='utf-8', newline='\n').write(s)
print('ok')

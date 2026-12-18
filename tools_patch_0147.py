# 0.14.7: zoom SUAVE (acelera e desacelera) + chegada sem tranco na tela sem atraso (medido 18/12 16:07, 0.14.6)
import io
def patch(path, reps):
    s = io.open(path, encoding='utf-8').read()
    for a, b in reps:
        assert s.count(a) == 1, (path, s.count(a), a[:90])
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='\n').write(s)

patch('Sources/ZoomKernel.swift', [
("    if Self.constantSpeed { return exp(x0 + (x1 - x0) * Self.trapezoid(t / total)) }\n",
 "    // 0.14.7 (18/12 16:07, operador: \"velocidade sem curva — speed crescente e decrescente\"; trecho: +41% a cada 67 ms e parada\n"
 "    // quase seca): curva SUAVE no log do zoom — sai parado, acelera, desacelera e chega parado, sem tranco (smootherstep:\n"
 "    // aceleração zero nas pontas). Mesma duração. Ida e volta iguais.\n"
 "    if Self.constantSpeed { let u = t / total; return exp(x0 + (x1 - x0) * u * u * u * (u * (u * 6 - 15) + 10)) }\n"),
("  static let maxWait = 0.07        // s segurando o último quadro da lente velha (0.14.6: era 0,22 = tela congelada visível; ~2 quadros a 30 qps)",
 "  static let maxWait = 0.035       // s segurando o último quadro da lente velha (0.14.7: ≤1 quadro a 30 qps — no aparelho a tela parava até 150 ms na chegada)"),
])

patch('Sources/PreviewRenderer.swift', [
("  private var liveXfade: (image: CIImage, t0: Double)?\n",
 "  private var liveXfade: (image: CIImage, t0: Double)?\n"
 "  // 0.14.7: lente que a tela acabou de deixar (pisca de volta por 1 quadro logo depois da troca = ignorado)\n"
 "  private var liveLeft: (sid: Int, t: Double)?\n"
 "  static let liveXfadeDur = 0.35   // tela sem atraso: dissolve da troca mais longo e suave (0,18 s era tranco na chegada)\n"
 "  static let flipGuard = 0.4\n"),
("    guard let commandQueue, let drawable = view.currentDrawable, let commandBuffer = commandQueue.makeCommandBuffer() else { return }\n    let target = view.drawableSize\n    guard target.width > 0, target.height > 0 else { return }\n    var raw = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])\n    // troca de lente (com zoom de cobertura)",
 "    // 0.14.7: medido 18/12 16:07 — depois de chegar o iPhone foi principal → ultra (1 quadro) → principal: a tela não volta pra\n"
 "    // lente que acabou de deixar por menos de 0,4 s (fica no último quadro mostrado)\n"
 "    if let lf = liveLeft, sid != 0, sid == lf.sid, now - lf.t < Self.flipGuard { return }\n"
 "    guard let commandQueue, let drawable = view.currentDrawable, let commandBuffer = commandQueue.makeCommandBuffer() else { return }\n    let target = view.drawableSize\n    guard target.width > 0, target.height > 0 else { return }\n    var raw = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])\n    // troca de lente (com zoom de cobertura)"),
("    if let pv = prevLive, pv.sid != 0, sid != 0, pv.sid != sid { liveXfade = (pv.image, now) }\n    let fresh = image\n    if let x = liveXfade {\n      let a = (now - x.t0) / Self.xfadeDur\n      if a >= 1 || a < 0 { liveXfade = nil } else { image = x.image.applyingFilter(\"CIDissolveTransition\", parameters: [kCIInputTargetImageKey: image, kCIInputTimeKey: a * a * (3 - 2 * a)]) }\n    }",
 "    if let pv = prevLive, pv.sid != 0, sid != 0, pv.sid != sid { liveXfade = (pv.image, now); liveLeft = (pv.sid, now) }\n    let fresh = image\n    if let x = liveXfade {\n      let a = (now - x.t0) / Self.liveXfadeDur\n      if a >= 1 || a < 0 { liveXfade = nil } else { image = x.image.applyingFilter(\"CIDissolveTransition\", parameters: [kCIInputTargetImageKey: image, kCIInputTimeKey: a * a * a * (a * (a * 6 - 15) + 10)]) }\n    }"),
("prevLive = nil; liveXfade = nil;", "prevLive = nil; liveXfade = nil; liveLeft = nil;"),
])

# teste: curva suave e LiveLock com espera de 1 quadro
p = 'Tests/ZoomCalibTests.swift'
s = io.open(p, encoding='utf-8').read()
reps = [
('    print("== clique: velocidade constante ida e volta (0.14.6)")', '    print("== clique: curva suave ida e volta (0.14.7)")'),
('      check(midVar < 0.02, txt + " — velocidade constante no meio")\n      check((moving.max() ?? 0) <= avg * 1.3, txt + " — sem corrida (pico ≤ 1,3× a média)")\n',
 '      _ = midVar\n'
 '      // acelera até o meio e desacelera depois (curva de velocidade em sino), sem tranco: começo e fim lentos\n'
 '      let pk = steps.firstIndex(of: steps.max()!)!\n'
 '      var rise = true, fall = true\n'
 '      for k in 1...pk where steps[k] < steps[k - 1] - 1e-9 { rise = false }\n'
 '      for k in (pk + 1)..<steps.count where steps[k] > steps[k - 1] + 1e-9 { fall = false }\n'
 '      check(rise && fall, txt + " — velocidade crescente e depois decrescente")\n'
 '      check(steps.first! < avg * 0.35 && moving.last! < avg * 0.35, txt + " — sai e chega devagar")\n'
 '      check((moving.max() ?? 0) <= avg * 2.0, txt + " — pico ≤ 2× a média")\n'),
('      check(ll.holding(at: 0.05), "segura o último quadro da ultra enquanto mede a principal")\n      let st1 = ll.resolve(from: 1, to: 2, g: g1, at: 0.06, half: half)\n      check(!ll.holding(at: 0.07), ',
 '      check(ll.holding(at: 0.02), "segura o último quadro da ultra enquanto mede a principal")\n      let st1 = ll.resolve(from: 1, to: 2, g: g1, at: 0.03, half: half)\n      check(!ll.holding(at: 0.031), '),
('_ = lb.resolve(from: 1, to: 2, g: g1, at: 0.05, half: half)', '_ = lb.resolve(from: 1, to: 2, g: g1, at: 0.02, half: half)'),
('_ = lb.resolve(from: 2, to: 3, g: g2b, at: 0.55, half: half)', '_ = lb.resolve(from: 2, to: 3, g: g2b, at: 0.52, half: half)'),
('_ = ll.resolve(from: 2, to: 3, g: nil, at: 0.25, half: half)', '_ = ll.resolve(from: 2, to: 3, g: nil, at: 0.22, half: half)'),
('_ = ll.resolve(from: 2, to: 3, g: g2, at: 0.55, half: half)', '_ = ll.resolve(from: 2, to: 3, g: g2, at: 0.52, half: half)'),
('_ = ll.resolve(from: 2, to: 1, g: nil, at: 2.05, half: half)\n      check(ll.geometry(sensor: 1, zoomStep: 1, half: half).isIdentity && !ll.holding(at: 2.06),',
 '_ = ll.resolve(from: 2, to: 1, g: nil, at: 2.02, half: half)\n      check(ll.geometry(sensor: 1, zoomStep: 1, half: half).isIdentity && !ll.holding(at: 2.03),'),
]
for a, b in reps:
    assert s.count(a) == 1, (a[:80], s.count(a))
    s = s.replace(a, b)
io.open(p, 'w', encoding='utf-8', newline='\n').write(s)

s = io.open('project.yml', encoding='utf-8').read()
assert 'MARKETING_VERSION: "0.14.6"' in s
s = s.replace('MARKETING_VERSION: "0.14.6"', 'MARKETING_VERSION: "0.14.7"').replace('CURRENT_PROJECT_VERSION: "99"', 'CURRENT_PROJECT_VERSION: "100"')
io.open('project.yml', 'w', encoding='utf-8', newline='\n').write(s)
print('ok')

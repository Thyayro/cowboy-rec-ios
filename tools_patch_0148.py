# 0.14.8: troca de lente com PREPARO durante o zoom na tela sem atraso (paralaxe de perto: principal ~12% maior e ~5% deslocada)
import io
def patch(path, reps):
    s = io.open(path, encoding='utf-8').read()
    for a, b in reps:
        assert s.count(a) == 1, (path, s.count(a), a[:90])
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='\n').write(s)

LL = r'''final class LiveLock: @unchecked Sendable {
  // 0.14.8 (18/12 16:52, operador: "mudando muito a posição ao estacionar e ao voltar"): medido nos quadros reais (porta do
  // switchGeo): objeto a poucos cm → a principal entra ~12% MAIOR e ~5% deslocada da ultra (paralaxe + foco). A busca antiga
  // (0,86–1,18, ±8×±6 pontos) batia na BORDA = nunca media; e mesmo medindo, a tela só tem ~4,5% de sobra. Agora, como a troca
  // enquadrada da tela estabilizada fazia: o CLIQUE prepara a tela DURANTE o zoom (amplia um pouco além — invisível, o zoom já
  // está aproximando) pelo pulo que este par de lentes deu na troca anterior (memória da sessão: muda com a distância); na troca
  // a lente nova entra medida contra a velha dentro dessa sobra e fica até o próximo zoom. Medida que falha mantém o preparo.
  static var on = true
  static let maxWait = 0.035       // s segurando o último quadro da lente velha (≤1 quadro a 30 qps)
  static let releaseLog = 0.12     // ln do zoom pra soltar tudo
  static let maxPrep: Float = 1.25
  static let memAge = 900.0        // s: pulo lembrado vale 15 min (muda com a distância do objeto)
  private let lock = NSLock()
  private var held = SwitchGeometry(exact: true)
  private var heldSid = 0
  private var pending: (from: Int, to: Int, t0: Double)?
  private var prep: (a: SwitchGeometry, p: Float, z0: Double, z1: Double, sid: Int, done: Bool)?
  func reset() { lock.lock(); held = SwitchGeometry(exact: true); heldSid = 0; pending = nil; prep = nil; lock.unlock() }
  // ---- memória da sessão: pulo da lente (nova → velha, quadro rápido) por par e sentido do zoom
  private static let memLock = NSLock()
  private static var mem: [String: (g: SwitchGeometry, t: Double, up: Bool)] = [:]
  static func remember(from a: Int, to b: Int, g: SwitchGeometry, up: Bool, at t: Double) {
    memLock.lock(); mem["\(a)>\(b)"] = (g, t, up); memLock.unlock()
  }
  static func memory(from a: Int, to b: Int, at t: Double) -> SwitchGeometry? {
    memLock.lock(); defer { memLock.unlock() }
    guard let m = mem["\(a)>\(b)"], t - m.t < memAge else { return nil }
    return m.g
  }
  // pulo esperado saindo da lente `a` neste sentido (a troca mais recente lembrada)
  static func expected(from a: Int, up: Bool, at t: Double) -> (to: Int, g: SwitchGeometry)? {
    memLock.lock(); defer { memLock.unlock() }
    let c = mem.filter { $0.key.hasPrefix("\(a)>") && $0.value.up == up && t - $0.value.t < memAge }.max { $0.value.t < $1.value.t }
    guard let c, let to = Int(c.key.split(separator: ">").last ?? "") else { return nil }
    return (to, c.value.g)
  }
  // ampliação da lente velha que deixa a nova (pulo g) caber sem borda: 0,5·P·s − half ≥ P·(|t|·1,2 + 0,004)
  static func prepFor(_ g: SwitchGeometry, half: Float) -> Float {
    let m = max(abs(g.tx), abs(g.ty)) * 1.2 + 0.004
    let den = 0.5 * g.s - m
    guard den > 0.2 else { return maxPrep }
    return min(maxPrep, max(1, half / den))
  }
  // dentro da sobra: o quadro alinhado cobre (0,5 + t) ± 0,5·s e a tela mostra 0,5 ± half (half = 0,5 / corte)
  static func clamp(_ g: SwitchGeometry, half: Float) -> SwitchGeometry {
    let h = min(0.5, max(0.3, half))
    let s = min(1.4, max(2 * h, g.s))
    let lim = max(0, 0.5 * s - h)
    return SwitchGeometry(s: s, tx: min(lim, max(-lim, g.tx)), ty: min(lim, max(-lim, g.ty)), exact: true)
  }
  // quanto da sobra a geometria segurada usa (a estabilização leve da tela fica com o resto)
  var used: Float { lock.lock(); defer { lock.unlock() }; return max(0, max(abs(held.tx), abs(held.ty)) - max(0, held.s - 1) / 2) + max(0, 1 - held.s) / 2 }
  // clique começando: a lente `sid` vai de z0 a z1; se este par já trocou neste sentido, prepara a sobra durante o movimento
  @discardableResult func plan(sid: Int, z0: Double, z1: Double, half: Float, at t: Double) -> String {
    guard Self.on, sid != 0, z0 > 0, z1 > 0, abs(log(z1 / z0)) > 0.05 else { return "sem preparo" }
    lock.lock(); defer { lock.unlock() }
    guard let e = Self.expected(from: sid, up: z1 > z0, at: t) else { prep = nil; return "sem troca lembrada" }
    let p = Self.prepFor(e.g, half: half)
    let a = heldSid == sid ? held : SwitchGeometry(exact: true)
    prep = (a, p, z0, z1, sid, false)
    return String(format: "preparo %.3f pra %d (lembrado %.4f %+.4f %+.4f)", p, e.to, e.g.s, e.g.tx, e.g.ty)
  }
  // a saída rápida viu a troca e vai medir: a tela segura o último quadro da lente velha
  func switched(from: Int, to: Int, at t: Double) {
    guard Self.on else { return }
    lock.lock(); pending = (from, to, t); lock.unlock()
  }
  // medida da troca (g = lente NOVA → enquadramento da VELHA, no quadro rápido, só o pulo da lente). Devolve o que fez (diag)
  @discardableResult func resolve(from: Int, to: Int, g: SwitchGeometry?, at t: Double, half: Float) -> String {
    guard Self.on else { return "desligada" }
    lock.lock(); defer { lock.unlock() }
    // medida de uma troca anterior chegando depois de outra começar: não mexe na que está em andamento
    if let p = pending, p.from != from || p.to != to { return "troca anterior (ignorada)" }
    let base = heldSid == from ? held : SwitchGeometry(exact: true)
    let late = pending.map { t - $0.t0 > Self.maxWait } ?? true
    pending = nil
    heldSid = to
    if let pr = prep, pr.sid == from { prep = nil }   // o resto do movimento (se houver) solta
    guard let g, !late else {
      // sem medida a tempo: a lente nova fica com o MESMO enquadramento extra da velha (nunca um pulo a mais que o do iPhone)
      held = Self.clamp(SwitchGeometry(s: base.s, tx: 0, ty: 0, exact: true), half: half)
      return (g == nil ? "sem medida" : "medida tarde") + String(format: " (mantém o preparo %.4f)", base.s)
    }
    held = Self.clamp(SwitchPlan.compose(base, g), half: half)
    return String(format: "enquadrada %.4f %+.4f %+.4f (preparo/segurada antes %.4f %+.4f %+.4f)", held.s, held.tx, held.ty, base.s, base.tx, base.ty)
  }
  // segurando o último quadro da lente velha (a tela não desenha a nova ainda)
  func holding(at t: Double) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard let p = pending else { return false }
    return t - p.t0 <= Self.maxWait
  }
  // geometria do quadro rápido da lente `sensor` agora; zoomStep = zoom pedido agora ÷ o do desenho anterior (solta pelo movimento);
  // zNow = zoom pedido agora (progresso do preparo do clique)
  func geometry(sensor: Int, zoomStep: Double, half: Float, zNow: Double = 0) -> SwitchGeometry {
    guard Self.on else { return .identity }
    lock.lock(); defer { lock.unlock() }
    if let pr = prep, pr.sid == sensor, zNow > 0 {
      // preparo pelo PROGRESSO do zoom do clique (suave), saindo do que já estava segurado
      let u = min(1, max(0, log(zNow / pr.z0) / log(pr.z1 / pr.z0)))
      let k = Float(u * u * (3 - 2 * u))
      held = SwitchGeometry(s: pr.a.s + (pr.p - pr.a.s) * k, tx: pr.a.tx * (1 - k), ty: pr.a.ty * (1 - k), exact: true)
      heldSid = sensor
      if u >= 0.999 { prep = (pr.a, pr.p, pr.z0, pr.z1, pr.sid, true) }
      return Self.clamp(held, half: half)
    }
    if let pr = prep, pr.sid != sensor { prep = nil }
    if zoomStep > 0, abs(log(zoomStep)) > 1e-5, !held.isIdentity, !(prep?.done == false) {
      let k = Float(max(0, 1 - abs(log(zoomStep)) / Self.releaseLog))
      held = held.mix(k)
      if held.isIdentity { held = SwitchGeometry(exact: true) }
    }
    guard sensor != 0 else { return .identity }
    // lente mudou sem medida desta peça (troca com a medida ocupada): a geometria era da outra lente — esquece
    if sensor != heldSid { if pending == nil { held = SwitchGeometry(exact: true); heldSid = sensor }; return .identity }
    return Self.clamp(held, half: half)
  }
}
'''
s = io.open('Sources/ZoomKernel.swift', encoding='utf-8').read()
i = s.index('final class LiveLock: @unchecked Sendable {')
s = s[:i] + LL
# busca larga opcional no switchGeo
a = "  static func switchGeo(_ ref: [Float], _ img: [Float], around: SwitchGeometry? = nil, minConf: Float = 0.04, allowEdge: Bool = false) -> (g: SwitchGeometry, conf: Float, gain: Float)? {"
assert s.count(a) == 1
s = s.replace(a, "  static func switchGeo(_ ref: [Float], _ img: [Float], around: SwitchGeometry? = nil, minConf: Float = 0.04, allowEdge: Bool = false, wide: Bool = false) -> (g: SwitchGeometry, conf: Float, gain: Float)? {")
a = "    else { sLo = 0.86; sHi = 1.18; cx = 0; cy = 0; rx = 8; ry = 6 }"
assert s.count(a) == 1
s = s.replace(a, "    else if wide { sLo = 0.72; sHi = 1.3; cx = 0; cy = 0; rx = 16; ry = 12 }   // 0.14.8: paralaxe de perto (12% e 5% medidos)\n    else { sLo = 0.86; sHi = 1.18; cx = 0; cy = 0; rx = 8; ry = 6 }")
io.open('Sources/ZoomKernel.swift', 'w', encoding='utf-8', newline='\n').write(s)

patch('Sources/PreviewRenderer.swift', [
# medida: em volta do lembrado; senão busca larga (lenta: se chegar tarde, ensina a próxima)
("      let guessS: Float = LockMemory.pred(from: from, to: to)?.s ?? SwitchMemory.scale(from: from, to: to) ?? 1\n"
 "      // andando: só em volta do pulo esperado ÷ o passo do zoom (a busca livre não alcança passo de 14–25% por quadro)\n"
 "      var m = still ? ZoomImage.switchGeo(ref, ZoomImage.prep(tb)) : ZoomImage.switchGeo(ref, ZoomImage.prep(tb), around: SwitchGeometry(s: guessS / Float(step), tx: 0, ty: 0, exact: true), minConf: 0.05)\n"
 "      // 0.14.6: sem previsão não deu (no aparelho 18/12: \"BORDA\" com conf ~0) → busca em volta da escala que este par costuma dar\n"
 "      if m == nil && still { m = ZoomImage.switchGeo(ref, ZoomImage.prep(tb), around: SwitchGeometry(s: guessS / Float(step), tx: 0, ty: 0, exact: true), minConf: 0.03) }\n",
 "      let img = ZoomImage.prep(tb), now0 = CACurrentMediaTime()\n"
 "      var m: (g: SwitchGeometry, conf: Float, gain: Float)?\n"
 "      // 0.14.8: 1º em volta do pulo que este par deu na troca anterior (÷ o passo do zoom) — rápido, cabe na espera da tela\n"
 "      if let mm = LiveLock.memory(from: from, to: to, at: now0) {\n"
 "        m = ZoomImage.switchGeo(ref, img, around: SwitchGeometry(s: mm.s / Float(step), tx: mm.tx, ty: mm.ty, exact: true), minConf: 0.03)\n"
 "      }\n"
 "      if m == nil && still { m = ZoomImage.switchGeo(ref, img) }\n"
 "      // busca LARGA (paralaxe de perto: até ~25% e ~16%): lenta — se chegar tarde pra tela, fica lembrada pra próxima troca\n"
 "      if m == nil { m = ZoomImage.switchGeo(ref, img, minConf: 0.05, wide: true) }\n"),
# andando sem novas tentativas já; lembrar a medida e resolver
("    if lightPreview { telaLive = liveLock.resolve(from: from, to: to, g: m?.g, at: CACurrentMediaTime(), half: Float(0.5 / max(1, r.crop))) }",
 "    if let m { LiveLock.remember(from: from, to: to, g: m.g, up: step >= 1 ? (lastClickUp ?? true) : false, at: CACurrentMediaTime()) }\n"
 "    if lightPreview { telaLive = liveLock.resolve(from: from, to: to, g: m?.g, at: CACurrentMediaTime(), half: Float(0.5 / max(1, r.crop))) }"),
# clique: prepara
("  func expectTap(raw: Double) { lock.lock(); tapTarget = (raw, CACurrentMediaTime()); lock.unlock() }",
 "  private var lastClickUp: Bool?\n"
 "  func expectTap(raw: Double) {\n"
 "    lock.lock(); tapTarget = (raw, CACurrentMediaTime()); let sid = fastLens.sid, c = crop, light = lightPreview; lock.unlock()\n"
 "    // 0.14.8: tela sem atraso — se este par já trocou neste sentido, a sobra pro pulo da lente se prepara durante o zoom\n"
 "    let z0 = zoomNow?() ?? 0\n"
 "    if z0 > 0 { lastClickUp = raw > z0 }\n"
 "    if light { let st = liveLock.plan(sid: sid, z0: z0, z1: raw, half: Float(0.5 / max(1, c)), at: CACurrentMediaTime()); onSwitch?([\"etapa\": \"preparo\", \"status\": st]) }\n"
 "  }"),
("      let liveGeo = liveLock.geometry(sensor: liveSid, zoomStep: zStepDraw, half: Float(0.5 / max(1, cropNow)))",
 "      let liveGeo = liveLock.geometry(sensor: liveSid, zoomStep: zStepDraw, half: Float(0.5 / max(1, cropNow)), zNow: zNow ?? 0)"),
])

s = io.open('project.yml', encoding='utf-8').read()
assert 'MARKETING_VERSION: "0.14.7"' in s
s = s.replace('MARKETING_VERSION: "0.14.7"', 'MARKETING_VERSION: "0.14.8"').replace('CURRENT_PROJECT_VERSION: "100"', 'CURRENT_PROJECT_VERSION: "101"')
io.open('project.yml', 'w', encoding='utf-8', newline='\n').write(s)
print('ok')

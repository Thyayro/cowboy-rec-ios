# 0.14.5: troca de lente ENQUADRADA na tela sem atraso (modo mestre) — volta o "estacionar perfeito" da tela estabilizada
import io
def patch(path, reps):
    s = io.open(path, encoding='utf-8').read()
    for a, b in reps:
        assert s.count(a) == 1, (path, s.count(a), a[:90])
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='\n').write(s)

LIVELOCK = r'''
// ---- TROCA DE LENTE ENQUADRADA NA TELA SEM ATRASO (0.14.5) ----
// Até a 0.13.6 a tela era a ESTABILIZADA: a troca enquadrada (FrameLock), a troca esperada e a chegada assentada escondiam as
// trocas de lente e o zoom "estacionava perfeito" ida e volta. O modo mestre (0.13.8) passou a tela pra SEM ATRASO (saída rápida),
// que pulava tudo isso — só sobrou o dissolve de 0,18 s: no 0,5→5 o zoom chega, a principal entra (+4% de escala, 2–6% de
// posição), depois a tele (outro pulo) = "3 ajustes" na chegada e na volta (18/12, operador).
// Aqui não há atraso pra preparar a lente velha, mas também não há atraso pra medir: a tela SEGURA o último quadro da lente velha
// até a medida da nova chegar (≤ maxWait), mostra a nova NO ENQUADRAMENTO DA VELHA (composto com o que já estava segurado: 0,5→5 =
// duas trocas, uma só imagem parada) e só solta durante o PRÓXIMO zoom, pelo progresso dele (o movimento esconde). Troca no meio
// do zoom: entra enquadrada e solta com o próprio movimento, sem degrau. Medida que não deu / tarde = como antes (só o dissolve).
// Sem borda: a geometria fica dentro da sobra do corte da tela (a tela mostra 1/corte do quadro rápido).
final class LiveLock: @unchecked Sendable {
  static var on = true
  static let maxWait = 0.22        // s segurando o último quadro da lente velha (medida + até 6 tentativas a 30 qps)
  static let releaseLog = 0.12     // ln do zoom pra soltar tudo (clique 0,5→5 = ln 10 ≈ 2,3: solta no começo do movimento)
  private let lock = NSLock()
  private var held = SwitchGeometry(exact: true)
  private var heldSid = 0
  private var pending: (from: Int, to: Int, t0: Double)?
  func reset() { lock.lock(); held = SwitchGeometry(exact: true); heldSid = 0; pending = nil; lock.unlock() }
  // dentro da sobra: o quadro alinhado cobre (0,5 + t) ± 0,5·s e a tela mostra 0,5 ± half (half = 0,5 / corte)
  static func clamp(_ g: SwitchGeometry, half: Float) -> SwitchGeometry {
    let h = min(0.5, max(0.3, half))
    let s = min(1.18, max(2 * h, g.s))
    let lim = max(0, 0.5 * s - h)
    return SwitchGeometry(s: s, tx: min(lim, max(-lim, g.tx)), ty: min(lim, max(-lim, g.ty)), exact: true)
  }
  // quanto da sobra a geometria segurada usa (a estabilização leve da tela fica com o resto)
  var used: Float { lock.lock(); defer { lock.unlock() }; return max(abs(held.tx), abs(held.ty)) + max(0, 1 - held.s) / 2 }
  // a saída rápida viu a troca e vai medir: a tela segura o último quadro da lente velha
  func switched(from: Int, to: Int, at t: Double) {
    guard Self.on else { return }
    lock.lock(); pending = (from, to, t); lock.unlock()
  }
  // medida da troca (g = lente NOVA → enquadramento da VELHA, no quadro rápido, só o pulo da lente). Devolve o que fez (diag)
  @discardableResult func resolve(from: Int, to: Int, g: SwitchGeometry?, at t: Double, half: Float) -> String {
    guard Self.on else { return "desligada" }
    lock.lock(); defer { lock.unlock() }
    let base = heldSid == from ? held : SwitchGeometry(exact: true)
    let late = pending.map { t - $0.t0 > Self.maxWait } ?? true
    let mine = pending.map { $0.from == from && $0.to == to } ?? false
    pending = nil
    heldSid = to
    guard let g, mine, !late else {
      held = SwitchGeometry(exact: true)
      return g == nil ? "sem medida (só o dissolve)" : (late ? "medida tarde (só o dissolve)" : "troca trocou (só o dissolve)")
    }
    held = Self.clamp(SwitchPlan.compose(base, g), half: half)
    return String(format: "enquadrada %.4f %+.4f %+.4f (segurada antes %.4f %+.4f %+.4f)", held.s, held.tx, held.ty, base.s, base.tx, base.ty)
  }
  // segurando o último quadro da lente velha (a tela não desenha a nova ainda)
  func holding(at t: Double) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard let p = pending else { return false }
    if t - p.t0 > Self.maxWait { return false }
    return true
  }
  // geometria do quadro rápido da lente `sensor` agora; zoomStep = zoom pedido agora ÷ o do desenho anterior (solta pelo movimento)
  func geometry(sensor: Int, zoomStep: Double, half: Float) -> SwitchGeometry {
    guard Self.on else { return .identity }
    lock.lock(); defer { lock.unlock() }
    if zoomStep > 0, abs(log(zoomStep)) > 1e-5, !held.isIdentity {
      let k = Float(max(0, 1 - abs(log(zoomStep)) / Self.releaseLog))
      held = held.mix(k)
      if held.isIdentity { held = SwitchGeometry(exact: true) }
    }
    guard sensor != 0, sensor == heldSid else { return .identity }
    return Self.clamp(held, half: half)
  }
}
'''

s = io.open('Sources/ZoomKernel.swift', encoding='utf-8').read()
assert 'final class LiveLock' not in s
io.open('Sources/ZoomKernel.swift', 'w', encoding='utf-8', newline='\n').write(s.rstrip('\n') + '\n' + LIVELOCK)

patch('Sources/PreviewRenderer.swift', [
# estado
("  let frameLock = FrameLock()\n",
 "  let frameLock = FrameLock()\n  // TROCA ENQUADRADA NA TELA SEM ATRASO (0.14.5, ver LiveLock): segura a velha até medir a nova, nova no enquadramento da velha,\n  // solta no próximo zoom\n  let liveLock = LiveLock()\n"),
("  private struct FastRetry { let ref: [Float]; let refPTS: Double; let t: Double; let from: Int; let to: Int; let crop: Double; var tries: Int; var acc: [Float] }",
 "  private struct FastRetry { let ref: [Float]; let refPTS: Double; let t: Double; let from: Int; let to: Int; let crop: Double; var tries: Int; var acc: [Float]; var still = true }"),
# margem da estabilização leve menos a usada pela troca segurada
("    lock.lock(); let fr = frozen; eis.margin = max(0.01, min(0.035, (crop - 1) / 2 - 0.006)); lock.unlock()",
 "    let lockUsed = lightPreview ? liveLock.used : 0\n    lock.lock(); let fr = frozen; eis.margin = max(0.005, min(0.035, (crop - 1) / 2 - 0.006) - lockUsed); lock.unlock()"),
# troca na saída rápida: na tela sem atraso mede também com o zoom andando (a tela mostra este quadro já)
("      still = abs(log(switchStep)) < 0.012\n      if still && !switchBusy { switchBusy = true; switchJob = true }\n    }",
 "      still = abs(log(switchStep)) < 0.012\n      if (still || (lightPreview && LiveLock.on)) && !switchBusy { switchBusy = true; switchJob = true }\n    }"),
("      if switchJob { measureFastSwitch(pf.buffer, buffer, pts: pts, from: pf.id, to: sid, crop: cropNow, step: switchStep, refPTS: pf.pts) }\n      else { onSwitch?(",
 "      if switchJob {\n        if lightPreview { liveLock.switched(from: pf.id, to: sid, at: CACurrentMediaTime()) }\n        measureFastSwitch(pf.buffer, buffer, pts: pts, from: pf.id, to: sid, crop: cropNow, step: switchStep, refPTS: pf.pts, still: still)\n      }\n      else { onSwitch?("),
("  private func measureFastSwitch(_ a: CVPixelBuffer, _ b: CVPixelBuffer, pts: Double, from: Int, to: Int, crop: Double, step: Double = 1, refPTS: Double) {\n    switchQueue.async {\n      guard let ta = ZoomImage.thumb(a), let tb = ZoomImage.thumb(b) else {\n        self.finishFastSwitch(nil, FastRetry(ref: [], refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: []), step: step, why: \"sem miniatura\"); return\n      }",
 "  private func measureFastSwitch(_ a: CVPixelBuffer, _ b: CVPixelBuffer, pts: Double, from: Int, to: Int, crop: Double, step: Double = 1, refPTS: Double, still: Bool = true) {\n    switchQueue.async {\n      guard let ta = ZoomImage.thumb(a), let tb = ZoomImage.thumb(b) else {\n        self.finishFastSwitch(nil, FastRetry(ref: [], refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: [], still: still), step: step, why: \"sem miniatura\"); return\n      }"),
("      let r = FastRetry(ref: ref, refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: tb)\n",
 "      let r = FastRetry(ref: ref, refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: tb, still: still)\n"),
# resultado: tela sem atraso recebe a medida; troca com zoom andando não alimenta o caminho estabilizado (era assim antes)
("  private func finishFastSwitch(_ m: (g: SwitchGeometry, conf: Float, gain: Float)?, _ r: FastRetry, step: Double, why: String?, releaseBusy: Bool = true) {\n    let pts = r.t, from = r.from, to = r.to\n",
 "  private func finishFastSwitch(_ m: (g: SwitchGeometry, conf: Float, gain: Float)?, _ r: FastRetry, step: Double, why: String?, releaseBusy: Bool = true) {\n    let pts = r.t, from = r.from, to = r.to\n    var telaLive: String?\n    if lightPreview { telaLive = liveLock.resolve(from: from, to: to, g: m?.g, at: CACurrentMediaTime(), half: Float(0.5 / max(1, r.crop))) }\n    if !r.still {\n      var info: [String: String] = [\"etapa\": \"rapida\", \"de\": \"\\(from)\", \"para\": \"\\(to)\", \"passo\": String(format: \"%.4f\", step), \"tentativas\": \"\\(r.tries)\",\n        \"medido\": m.map { Self.geoText($0.g) + String(format: \" conf %.2f\", $0.conf) } ?? (\"não deu\" + (why.map { \" (\\($0))\" } ?? \"\")), \"enquadrada\": \"zoom andando (só a tela sem atraso)\"]\n      if let telaLive { info[\"tela\"] = telaLive }\n      onSwitch?(info)\n      if releaseBusy { lock.lock(); switchBusy = false; lock.unlock() }\n      return\n    }\n"),
("    if let lpred, m == nil { info[\"memoria\"] = Self.geoText(lpred) }\n    onSwitch?(info)\n",
 "    if let lpred, m == nil { info[\"memoria\"] = Self.geoText(lpred) }\n    if let telaLive { info[\"tela\"] = telaLive }\n    onSwitch?(info)\n"),
# desenho: passo do zoom por desenho (solta a troca segurada pelo movimento)
("    let zoomMovedNow = lastZoomMove == now\n",
 "    let zoomMovedNow = lastZoomMove == now\n    var zStepDraw = 1.0\n    if let a = zoomHistory.dropLast().last, let b = zoomHistory.last, a.1 > 0, b.1 > 0 { zStepDraw = b.1 / a.1 }\n"),
("    if live {\n      guard let liveFrame else { return }\n      drawLive(view, liveFrame, crop: cropNow, cube: cube, size: size, orient: orient, mirror: mirror, match: lensMatch?.correction(at: livePTS ?? now, lens: LensID.name(liveFrame)) ?? .identity,\n        geo: .identity, shake: corrNow, pts: livePTS, sid: liveSid, now: now)   // 0.14.1: sem o alinhador antigo (empurrava ~3% + ampliava na troca)\n      return\n    }",
 "    if live {\n      // 0.14.5: troca enquadrada (LiveLock) — sempre atualizada (solta pelo movimento mesmo sem quadro novo); medindo a lente nova,\n      // a tela fica no último quadro da velha\n      let liveGeo = liveLock.geometry(sensor: liveSid, zoomStep: zStepDraw, half: Float(0.5 / max(1, cropNow)))\n      if liveLock.holding(at: now) { return }\n      guard let liveFrame else { return }\n      drawLive(view, liveFrame, crop: cropNow, cube: cube, size: size, orient: orient, mirror: mirror, match: lensMatch?.correction(at: livePTS ?? now, lens: LensID.name(liveFrame)) ?? .identity,\n        geo: liveGeo, shake: corrNow, pts: livePTS, sid: liveSid, now: now)   // 0.14.1: sem o alinhador antigo; 0.14.5: troca medida contra a velha\n      return\n    }"),
# trechos da tela também na tela sem atraso (medir o que o operador vê)
("    prevLive = (fresh, sid)\n    let destination",
 "    prevLive = (fresh, sid)\n    if tap.active { tap.offer(image, size: target, context: context, at: now, pts: pts ?? 0, k: 1, kOld: 1, g: Double(geo.s), gx: Double(geo.tx), gy: Double(geo.ty), z: zoomNow?() ?? 0, lens: LensID.name(buffer) ?? \"\", focus: focusProbe?() ?? \"\") }\n    let destination"),
("  func freeze() { lock.lock(); frozen = true; pending = nil; prevShown = nil;",
 "  func freeze() { liveLock.reset(); lock.lock(); frozen = true; pending = nil; prevShown = nil;"),
])

patch('Sources/NativeCamera.swift', [
("        self.renderer.tap.allowed = { [weak self] in guard let self else { return false }; return !self.recording && !self.renderer.lightPreview }",
 "        self.renderer.tap.allowed = { [weak self] in guard let self else { return false }; return !self.recording }   // 0.14.5: também na tela sem atraso"),
])

s = io.open('project.yml', encoding='utf-8').read()
assert 'MARKETING_VERSION: "0.14.4"' in s and 'CURRENT_PROJECT_VERSION: "97"' in s
s = s.replace('MARKETING_VERSION: "0.14.4"', 'MARKETING_VERSION: "0.14.5"').replace('CURRENT_PROJECT_VERSION: "97"', 'CURRENT_PROJECT_VERSION: "98"')
io.open('project.yml', 'w', encoding='utf-8', newline='\n').write(s)
print('ok')

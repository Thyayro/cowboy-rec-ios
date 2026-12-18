# 0.14.11: troca de lente medida pelo Vision + cauda do zoom-out (tela sem atraso)
import io, sys
def sub(path, old, new, count=1):
    s = io.open(path, encoding='utf-8').read()
    n = s.count(old)
    if n != count:
        sys.exit("ANCORA %s (%d x): %s" % (path, n, old[:90]))
    s = s.replace(old, new)
    io.open(path, 'w', encoding='utf-8', newline='\n').write(s)

K = 'Sources/ZoomKernel.swift'
P = 'Sources/PreviewRenderer.swift'
N = 'Sources/NativeCamera.swift'
T = 'Tests/ZoomCalibTests.swift'

# ---------------- ZoomKernel: VisionGeo + LiveLock (espera parada, cauda) ----------------
sub(K, """  static let memAge = 900.0        // s: pulo lembrado vale 15 min (muda com a distância do objeto)
""", """  static let memAge = 900.0        // s: pulo lembrado vale 15 min (muda com a distância do objeto)
  // 0.14.11 (18/12 21:11, trecho medido): troca com o zoom PARADO (chegada/fim da volta) — a tela segura a velha até 0,12 s pra
  // medida (Vision) chegar; parado, segurar 3 quadros não aparece. No meio do zoom continua ≤ 35 ms (segurar = engasgo).
  static let parkedWait = 0.12
  // 0.14.11 CAUDA DO ZOOM-OUT: medido 21:11 — no 5→0,5 a principal fica parada em ~2,4× (não mostra menos que a troca 2,0) e a
  // ultra entra em 1× com DISSOLVE: a escala pulava ~2,4× num fade ("comendo escala no zoom out"). Lente nova que precisa ser
  // AMPLIADA além de 1,25× pra ficar igual à velha = a tela estava atrás do fim do clique: entra igual à velha e termina o zoom
  // até 1× em 0,45 s (smootherstep), em movimento.
  static let tailMin: Float = 1.25
  static let tailDur = 0.45
  private var tail: (a: SwitchGeometry, t0: Double, sid: Int)?
  static func clampTail(_ g: SwitchGeometry, half: Float) -> SwitchGeometry {
    let h = min(0.5, max(0.3, half))
    let s = min(4, max(2 * h, g.s))
    let lim = max(0, 0.5 * s - h)
    return SwitchGeometry(s: s, tx: min(lim, max(-lim, g.tx)), ty: min(lim, max(-lim, g.ty)), exact: true)
  }
  var tailing: Bool { lock.lock(); defer { lock.unlock() }; return tail != nil }
""")
sub(K, """  func reset() { lock.lock(); held = SwitchGeometry(exact: true); heldSid = 0; pending = nil; prep = nil; lock.unlock() }""",
       """  func reset() { lock.lock(); held = SwitchGeometry(exact: true); heldSid = 0; pending = nil; prep = nil; tail = nil; lock.unlock() }""")
sub(K, """  func switched(from: Int, to: Int, at t: Double) {
    guard Self.on else { return }
    lock.lock(); defer { lock.unlock() }
    let expected = prep != nil || Self.memory(from: from, to: to, at: t) != nil || (heldSid == from && held.s > 1.001)
    pending = (from, to, t, expected ? Self.expectedWait : Self.maxWait)
  }""", """  func switched(from: Int, to: Int, at t: Double, step: Double = 0) {
    guard Self.on else { return }
    lock.lock(); defer { lock.unlock() }
    let expected = prep != nil || Self.memory(from: from, to: to, at: t) != nil || (heldSid == from && held.s > 1.001)
    let parked = step > 0 && abs(log(step)) < 0.1
    pending = (from, to, t, parked ? Self.parkedWait : (expected ? Self.expectedWait : Self.maxWait))
  }""")
sub(K, """    held = Self.clamp(SwitchPlan.compose(base, g), half: half)
    // troca no meio do clique""", """    let full = SwitchPlan.compose(base, g)
    if full.s > Self.tailMin {
      tail = (Self.clampTail(full, half: half), t, to); held = SwitchGeometry(exact: true); prep = nil
      return String(format: "cauda %.4f %+.4f %+.4f (termina o zoom em %.2f s)", full.s, full.tx, full.ty, Self.tailDur)
    }
    held = Self.clamp(full, half: half)
    // troca no meio do clique""")
sub(K, """  func geometry(sensor: Int, zoomStep: Double, half: Float, zNow: Double = 0) -> SwitchGeometry {
    guard Self.on else { return .identity }
    lock.lock(); defer { lock.unlock() }
""", """  func geometry(sensor: Int, zoomStep: Double, half: Float, zNow: Double = 0, now: Double = 0) -> SwitchGeometry {
    guard Self.on else { return .identity }
    lock.lock(); defer { lock.unlock() }
    if let tl = tail {
      if sensor != 0 && sensor != tl.sid { tail = nil }
      else {
        let u = min(1, max(0, (now - tl.t0) / Self.tailDur))
        if u >= 1 { tail = nil; held = SwitchGeometry(exact: true); heldSid = tl.sid; return .identity }
        let k = Float(1 - u * u * u * (u * (u * 6 - 15) + 10))
        let a = tl.a
        return Self.clampTail(SwitchGeometry(s: exp(log(a.s) * k), tx: a.tx * k, ty: a.ty * k, exact: true), half: half)
      }
    }
""")
# VisionGeo (puro, testável no CI) no fim do arquivo
s = io.open(K, encoding='utf-8').read().rstrip('\n') + '\n'
s += """
// 0.14.11 LEITURA DO warpTransform DO VISION (VNHomographicImageRegistrationRequest). A documentação não deixa claro o sentido
// (alvo→referência ou o contrário), a origem do y nem a unidade (pixel × normalizada): as 8 leituras são calculadas e a certa é
// APRENDIDA no aparelho com um quadro deslocado de propósito (`mode`). Geometria no padrão da troca: lente NOVA → enquadramento da
// VELHA, escala s no centro + deslocamento t em fração do quadro, y pra baixo.
enum VisionGeo {
  // m = 3×3 em colunas: [c0.x c0.y c0.z  c1.x c1.y c1.z  c2.x c2.y c2.z]
  static func invert(_ m: [Float]) -> [Float]? {
    guard m.count == 9 else { return nil }
    let a = m[0], b = m[3], c = m[6], d = m[1], e = m[4], f = m[7], g = m[2], h = m[5], i = m[8]   // linhas
    let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g
    let det = a * A + b * B + c * C
    guard abs(det) > 1e-9 else { return nil }
    let r: [Float] = [A, -(b * i - c * h), b * f - c * e, B, a * i - c * g, -(a * f - c * d), C, -(a * h - b * g), a * e - b * d]   // linhas da inversa × det
    // de volta pra colunas
    return [r[0] / det, r[3] / det, r[6] / det, r[1] / det, r[4] / det, r[7] / det, r[2] / det, r[5] / det, r[8] / det]
  }
  static func candidates(_ m: [Float], w: Float, h: Float) -> [SwitchGeometry] {
    guard m.count == 9, w > 0, h > 0 else { return [] }
    var out: [SwitchGeometry] = []
    for mm in [m, invert(m) ?? []] {
      for (W, H) in [(w, h), (Float(1), Float(1))] {
        for flip in [false, true] {
          guard mm.count == 9, abs(mm[8]) > 1e-6 else { out.append(SwitchGeometry(s: -1)); continue }
          let z = mm[8], a = mm[0] / z, b = mm[1] / z, c = mm[3] / z, d = mm[4] / z, e = mm[6] / z, f = mm[7] / z
          let det = a * d - c * b
          guard det > 1e-6 else { out.append(SwitchGeometry(s: -1)); continue }
          let cx = W / 2, cy = H / 2
          let tx = a * cx + c * cy + e - cx
          var ty = b * cx + d * cy + f - cy
          if flip { ty = -ty }
          out.append(SwitchGeometry(s: det.squareRoot(), tx: tx / W, ty: ty / H, exact: true))
        }
      }
    }
    return out
  }
  // índice da leitura que devolve a verdade conhecida (−1 = nenhuma bate)
  static func mode(_ c: [SwitchGeometry], truth: SwitchGeometry) -> Int {
    var best = -1, bestErr: Float = 0.02
    for (i, g) in c.enumerated() where g.s > 0 {
      let err = abs(g.s - truth.s) + abs(g.tx - truth.tx) + abs(g.ty - truth.ty)
      if err < bestErr { bestErr = err; best = i }
    }
    return best
  }
}
"""
io.open(K, 'w', encoding='utf-8', newline='\n').write(s)

# ---------------- PreviewRenderer ----------------
sub(P, "  private var liveXfade: (image: CIImage, t0: Double)?", "  private var liveXfade: (image: CIImage, t0: Double, dur: Double)?")
sub(P, "  static let liveXfadeDur = 0.35   // tela sem atraso: dissolve da troca mais longo e suave (0,18 s era tranco na chegada)\n",
       "  static let liveXfadeDur = 0.35   // tela sem atraso: dissolve da troca mais longo e suave (0,18 s era tranco na chegada)\n"
       "  static let liveXfadeMatched = 0.12   // 0.14.11: lente nova entrou medida (mesmo enquadramento): dissolve curto, sem fantasma\n")
sub(P, "  var teleSwitchRaw: Double = 0\n", "  var teleSwitchRaw: Double = 0\n  var wideSwitchRaw: Double = 0   // 0.14.11: 1ª troca (ultra↔principal): a principal não mostra menos que isso\n")
sub(P, "  private struct FastRetry { let ref: [Float]; let refPTS: Double; let t: Double; let from: Int; let to: Int; let crop: Double; var tries: Int; var acc: [Float]; var still = true }",
       "  private struct FastRetry { let ref: [Float]; let refPTS: Double; let t: Double; let from: Int; let to: Int; let crop: Double; var tries: Int; var acc: [Float]; var still = true; var prior = 1.0; var via = \"\" }")
sub(P, "    var switchJob = false, still = false, switchStep = 1.0\n", "    var switchJob = false, still = false, switchStep = 1.0, switchPrior = 1.0\n")
sub(P, """      switchStep = zHistFast > 0 && zPrev > 0 ? zHistFast / zPrev : 1
""", """      switchStep = zHistFast > 0 && zPrev > 0 ? zHistFast / zPrev : 1
      // 0.14.11: zoom do CONTEÚDO da lente velha — descendo pra ultra, a principal não mostra menos que a 1ª troca (medido 21:11:
      // parada em ~2,4× com o zoom pedido já em 1,3)
      let zOldC = zHistFast < zPrev && wideSwitchRaw > 0 ? max(zPrev, wideSwitchRaw) : zPrev
      switchPrior = zHistFast > 0 && zOldC > 0 ? zOldC / zHistFast : 1
""")
sub(P, """        if lightPreview { liveLock.switched(from: pf.id, to: sid, at: CACurrentMediaTime()) }
        measureFastSwitch(pf.buffer, buffer, pts: pts, from: pf.id, to: sid, crop: cropNow, step: switchStep, refPTS: pf.pts, still: still)""",
"""        if lightPreview { liveLock.switched(from: pf.id, to: sid, at: CACurrentMediaTime(), step: switchStep) }
        measureFastSwitch(pf.buffer, buffer, pts: pts, from: pf.id, to: sid, crop: cropNow, step: switchStep, refPTS: pf.pts, still: still, prior: switchPrior)""")
# aprende a convenção do Vision no 1º quadro rápido da tela sem atraso
sub(P, """    let corr = lightPreview ? eis.process(buffer, t: pts, hold: zooming, sensor: sid) : (0, 0)
""", """    let corr = lightPreview ? eis.process(buffer, t: pts, hold: zooming, sensor: sid) : (0, 0)
    if lightPreview && Self.visionMode == -1 {
      Self.visionMode = -2
      switchQueue.async {
        let md = self.gray480(buffer, zoom: 1).map { self.learnVision($0) } ?? -1
        Self.visionMode = md < 0 ? -3 : md
        Diag.step("vision-convencao", ["modo": md])
      }
    }
""")
sub(P, """  private func measureFastSwitch(_ a: CVPixelBuffer, _ b: CVPixelBuffer, pts: Double, from: Int, to: Int, crop: Double, step: Double = 1, refPTS: Double, still: Bool = true) {
    switchQueue.async {
      guard let ta = ZoomImage.thumb(a), let tb = ZoomImage.thumb(b) else {
        self.finishFastSwitch(nil, FastRetry(ref: [], refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: [], still: still), step: step, why: "sem miniatura"); return
      }
      let ref = ZoomImage.prep(ta)
      let img = ZoomImage.prep(tb), now0 = CACurrentMediaTime()
      var m: (g: SwitchGeometry, conf: Float, gain: Float)?
      // 0.14.8: 1º em volta do pulo que este par deu na troca anterior (÷ o passo do zoom) — rápido, cabe na espera da tela
      if let mm = LiveLock.memory(from: from, to: to, at: now0) {""",
"""  private func measureFastSwitch(_ a: CVPixelBuffer, _ b: CVPixelBuffer, pts: Double, from: Int, to: Int, crop: Double, step: Double = 1, refPTS: Double, still: Bool = true, prior: Double = 1) {
    switchQueue.async {
      guard let ta = ZoomImage.thumb(a), let tb = ZoomImage.thumb(b) else {
        self.finishFastSwitch(nil, FastRetry(ref: [], refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: [], still: still, prior: prior), step: step, why: "sem miniatura"); return
      }
      let ref = ZoomImage.prep(ta)
      let img = ZoomImage.prep(tb), now0 = CACurrentMediaTime()
      var m: (g: SwitchGeometry, conf: Float, gain: Float)?
      var via = "miniatura"
      // 0.14.11: 1º o Vision (registro por imagem do iOS) — mede a paralaxe de perto e o pulo de ~2,4× do zoom-out
      if self.lightPreview, let gv = self.visionSwitch(old: a, new: b, prior: prior, ref: ref, img: img) { m = (gv, 0.5, 1); via = "vision" }
      // 0.14.8: em volta do pulo que este par deu na troca anterior (÷ o passo do zoom) — rápido, cabe na espera da tela
      if m == nil, let mm = LiveLock.memory(from: from, to: to, at: now0) {""")
sub(P, """      let r = FastRetry(ref: ref, refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: tb, still: still)""",
       """      let r = FastRetry(ref: ref, refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: tb, still: still, prior: prior, via: m == nil ? "" : via + String(format: " %.0f ms", (CACurrentMediaTime() - now0) * 1000))""")
sub(P, """    if let m { LiveLock.remember(from: from, to: to, g: m.g, up: lastClickUp ?? (step >= 1), at: CACurrentMediaTime()) }
    if lightPreview { telaLive = liveLock.resolve(from: from, to: to, g: m?.g, at: CACurrentMediaTime(), half: Float(0.5 / max(1, r.crop))) }""",
"""    // (pulo de cauda — zoom-out que a tela não acompanhou — não vira preparo do próximo clique)
    let st = Float(max(0.2, step))
    if let m, m.g.s / st <= LiveLock.tailMin { LiveLock.remember(from: from, to: to, g: m.g, up: lastClickUp ?? (step >= 1), at: CACurrentMediaTime()) }
    // 0.14.11 cauda: a tela usa o CONTEÚDO inteiro (o "passo" do zoom entre os dois quadros era falso: a principal estava parada) =
    // a ultra entra idêntica ao último quadro da principal. Sem medida: pelo zoom previsto, sem deslocamento.
    var gLive = m?.g
    if let g = gLive, g.s / st > LiveLock.tailMin { gLive = SwitchGeometry(s: g.s / st, tx: g.tx, ty: g.ty, exact: true) }
    if gLive == nil && Float(r.prior) > LiveLock.tailMin { gLive = SwitchGeometry(s: Float(r.prior), tx: 0, ty: 0, exact: true) }
    if lightPreview { telaLive = liveLock.resolve(from: from, to: to, g: gLive, at: CACurrentMediaTime(), half: Float(0.5 / max(1, r.crop))) }""")
sub(P, """      if let telaLive { info["tela"] = telaLive }
      onSwitch?(info)
      if releaseBusy { lock.lock(); switchBusy = false; lock.unlock() }
      return""", """      if let telaLive { info["tela"] = telaLive }
      if !r.via.isEmpty { info["metodo"] = r.via }
      info["previsto"] = String(format: "%.4f", r.prior)
      onSwitch?(info)
      if releaseBusy { lock.lock(); switchBusy = false; lock.unlock() }
      return""")
# Vision
sub(P, """  // mesma hora de captura nas duas saídas -> homografia entre o quadro estabilizado e o cru -> escala = corte do estabilizador""",
"""  // 0.14.11 MEDIDA DA TROCA PELO VISION (18/12 21:11, nos quadros da tela): de perto a busca das miniaturas 96×54 ACHAVA a troca
  // da chegada (0,83 / +8,6%, igual em 3 quadros) mas com "confiança" 0,02–0,03 = descartada; no zoom-out (principal parada em
  // ~2,4× → ultra em 1×) nem achava (0,001, borda). O registro por imagem do iOS (o mesmo que já mede o corte) recebe as duas
  // imagens na MESMA escala (a mais aberta recortada pelo zoom previsto) e mede o resto. A leitura do warpTransform é aprendida
  // no aparelho (quadro deslocado de propósito); a medida só vale se não deixar as miniaturas piores que não fazer nada.
  static var visionMode = -1   // −1 não aprendeu, −2 aprendendo, −3 falhou, ≥0 leitura certa
  private func gray480(_ buffer: CVPixelBuffer, zoom: Double) -> CGImage? {
    var img = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    let e = img.extent
    if zoom > 1.0005 { let w = e.width / zoom, h = e.height / zoom; img = img.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h)) }
    let s = 480 / max(1, img.extent.width)
    img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
    img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    let out = CGRect(x: 0, y: 0, width: 480, height: (480 * e.height / max(1, e.width)).rounded())
    return context.createCGImage(img, from: out, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
  }
  private static func warp(_ ref: CGImage, _ target: CGImage) -> [Float]? {
    let request = VNHomographicImageRegistrationRequest(targetedCGImage: target, options: [:])
    guard (try? VNImageRequestHandler(cgImage: ref, options: [:]).perform([request])) != nil,
      let obs = request.results?.first as? VNImageHomographicAlignmentObservation else { return nil }
    let m = obs.warpTransform
    return [m.columns.0.x, m.columns.0.y, m.columns.0.z, m.columns.1.x, m.columns.1.y, m.columns.1.z, m.columns.2.x, m.columns.2.y, m.columns.2.z]
  }
  private func learnVision(_ ref: CGImage) -> Int {
    let ci = CIImage(cgImage: ref), e = ci.extent
    let k: CGFloat = 1.1, fx: CGFloat = 0.04, fy: CGFloat = 0.03
    var t = CGAffineTransform(translationX: -e.midX, y: -e.midY)
    t = t.concatenating(CGAffineTransform(scaleX: k, y: k))
    t = t.concatenating(CGAffineTransform(translationX: e.midX + fx * e.width, y: e.midY - fy * e.height))   // CI y pra cima: conteúdo desce
    let moved = ci.clampedToExtent().transformed(by: t).cropped(to: e)
    guard let f = context.createCGImage(moved, from: e, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()), let m = Self.warp(ref, f) else { return -1 }
    // conteúdo da "nova" (deslocada) em p_n = c + k(p − c) + d → velha: s = 1/k, t = −d/k
    let truth = SwitchGeometry(s: Float(1 / k), tx: Float(-fx / k), ty: Float(-fy / k), exact: true)
    return VisionGeo.mode(VisionGeo.candidates(m, w: Float(e.width), h: Float(e.height)), truth: truth)
  }
  // geometria do CONTEÚDO (nova → velha); prior = zoom do conteúdo velho ÷ novo
  private func visionSwitch(old a: CVPixelBuffer, new b: CVPixelBuffer, prior s0: Double, ref: [Float], img: [Float]) -> SwitchGeometry? {
    let mode = Self.visionMode
    guard mode >= 0, s0 > 0.3, s0 < 4 else { return nil }
    let big = s0 >= 1
    guard let ia = gray480(a, zoom: big ? 1 : 1 / s0), let ib = gray480(b, zoom: big ? s0 : 1), let m = Self.warp(ia, ib) else { return nil }
    let c = VisionGeo.candidates(m, w: Float(ia.width), h: Float(ia.height))
    guard mode < c.count, c[mode].s > 0 else { return nil }
    let r = c[mode], f = Float(s0)
    let g = big ? SwitchGeometry(s: r.s * f, tx: r.tx, ty: r.ty, exact: true) : SwitchGeometry(s: r.s * f, tx: r.tx * f, ty: r.ty * f, exact: true)
    let rel = g.s / f
    guard rel > 0.75, rel < 1.33, abs(g.tx) < 0.3, abs(g.ty) < 0.3 else { return nil }
    if !ref.isEmpty && !img.isEmpty {
      let c1 = ZoomImage.cost(ref, img, g.s, g.tx, g.ty, step: 2), c0 = ZoomImage.cost(ref, img, f, 0, 0, step: 2)
      guard c1.isFinite, c1 <= c0 * 1.05 else { return nil }
    }
    return g
  }
  // mesma hora de captura nas duas saídas -> homografia entre o quadro estabilizado e o cru -> escala = corte do estabilizador""")
sub(P, "      let liveGeo = liveLock.geometry(sensor: liveSid, zoomStep: zStepDraw, half: Float(0.5 / max(1, cropNow)), zNow: zNow ?? 0)",
       "      let liveGeo = liveLock.geometry(sensor: liveSid, zoomStep: zStepDraw, half: Float(0.5 / max(1, cropNow)), zNow: zNow ?? 0, now: now)")
sub(P, "    if let pv = prevLive, pv.sid != 0, sid != 0, pv.sid != sid { liveXfade = (pv.image, now); liveLeft = (pv.sid, now) }",
       "    if let pv = prevLive, pv.sid != 0, sid != 0, pv.sid != sid { liveXfade = (pv.image, now, geo.isIdentity ? Self.liveXfadeDur : Self.liveXfadeMatched); liveLeft = (pv.sid, now) }")
sub(P, "      let a = (now - x.t0) / Self.liveXfadeDur\n      if a >= 1 || a < 0 { liveXfade = nil }",
       "      let a = (now - x.t0) / x.dur\n      if a >= 1 || a < 0 { liveXfade = nil }")

# ---------------- NativeCamera ----------------
sub(N, "      renderer.teleSwitchRaw = cam.isVirtualDevice && switches.count >= 2 ? (switches.last ?? 0) : 0\n",
       "      renderer.teleSwitchRaw = cam.isVirtualDevice && switches.count >= 2 ? (switches.last ?? 0) : 0\n"
       "      renderer.wideSwitchRaw = cam.isVirtualDevice ? (switches.first ?? 0) : 0\n")

# ---------------- testes ----------------
sub(T, """    print("== tela sem atraso: preparo no clique (0.14.8, paralaxe de perto)")""",
"""    print("== 0.14.11: leitura do Vision, espera parada e cauda do zoom-out")
    do {
      let w: Float = 480, h: Float = 270
      let truth = SwitchGeometry(s: 1 / 1.1, tx: -0.04 / 1.1, ty: -0.03 / 1.1, exact: true)
      // homografia nova→velha em pixel, y pra baixo: x' = s x + e
      let e = w / 2 * (1 - truth.s) + truth.tx * w, f = h / 2 * (1 - truth.s) + truth.ty * h
      let direct: [Float] = [truth.s, 0, 0, 0, truth.s, 0, e, f, 1]
      let c0 = VisionGeo.candidates(direct, w: w, h: h)
      check(VisionGeo.mode(c0, truth: truth) == 0, "leitura direta em pixel reconhecida")
      if let inv = VisionGeo.invert(direct) {
        let ci = VisionGeo.candidates(inv, w: w, h: h), md = VisionGeo.mode(ci, truth: truth)
        check(md == 4, "leitura inversa reconhecida (modo \\(md))")
        let g = ci[md]
        check(abs(g.s - truth.s) < 1e-4 && abs(g.tx - truth.tx) < 1e-4 && abs(g.ty - truth.ty) < 1e-4, "inversa devolve a mesma geometria")
      }
      // y pra cima (origem embaixo): y_up' = s y_up + (h(1−s) − f)
      let up: [Float] = [truth.s, 0, 0, 0, truth.s, 0, e, h * (1 - truth.s) - f, 1]
      check(VisionGeo.mode(VisionGeo.candidates(up, w: w, h: h), truth: truth) == 1, "leitura com y pra cima reconhecida")
      // normalizada (0–1)
      let en = 0.5 * (1 - truth.s) + truth.tx, fn = 0.5 * (1 - truth.s) + truth.ty
      check(VisionGeo.mode(VisionGeo.candidates([truth.s, 0, 0, 0, truth.s, 0, en, fn, 1], w: w, h: h), truth: truth) == 2, "leitura normalizada reconhecida")
      check(VisionGeo.mode(VisionGeo.candidates([1, 0, 0, 0, 1, 0, 0, 0, 1], w: w, h: h), truth: truth) == -1, "nada bate: não usa o Vision")
      let half = Float(0.5 / 1.1)
      let lp = LiveLock()
      lp.switched(from: 1, to: 2, at: 0, step: 1.06)
      check(lp.holding(at: 0.1) && !lp.holding(at: 0.13), "troca com o zoom parado: segura a velha até \\(LiveLock.parkedWait) s")
      lp.reset(); lp.switched(from: 1, to: 2, at: 0, step: 1.5)
      check(!lp.holding(at: 0.05), "troca no meio do zoom: não segura além de \\(LiveLock.maxWait) s")
      // zoom-out: principal parada em 2,4×, ultra em 1× → a ultra entra ampliada igual e termina o zoom em movimento
      let lt = LiveLock()
      lt.switched(from: 2, to: 1, at: 10, step: 0.92)
      let st = lt.resolve(from: 2, to: 1, g: SwitchGeometry(s: 2.2, tx: -0.03, ty: 0.05, exact: true), at: 10.05, half: half)
      check(st.hasPrefix("cauda") && lt.tailing, "zoom-out com pulo grande vira cauda: " + st)
      let g0 = lt.geometry(sensor: 1, zoomStep: 1, half: half, now: 10.05)
      check(abs(g0.s - 2.2) < 1e-3 && abs(g0.tx + 0.03) < 1e-3 && abs(g0.ty - 0.05) < 1e-3, String(format: "ultra entra igual à principal: %.4f %+.4f %+.4f", g0.s, g0.tx, g0.ty))
      var prev = g0.s, mono = true, maxStep: Float = 0
      for i in 1...27 {   // 60 qps durante 0,45 s
        let g = lt.geometry(sensor: 1, zoomStep: 1, half: half, now: 10.05 + Double(i) / 60)
        if g.s > prev + 1e-5 { mono = false }
        maxStep = max(maxStep, abs(log(g.s / prev))); prev = g.s
        check(g.s * 0.5 - max(abs(g.tx), abs(g.ty)) >= half - 1e-4, "cauda sem borda (quadro \\(i))")
      }
      check(mono && prev < 1.0005, String(format: "cauda só abre, até 1× (fim %.4f)", prev))
      check(maxStep < 0.085, String(format: "cauda suave: maior passo %.1f%% por desenho (0,45 s smootherstep de 2,2×)", maxStep * 100))
      check(lt.geometry(sensor: 1, zoomStep: 1, half: half, now: 10.6).isIdentity && !lt.tailing, "terminou: lente como ela é")
      // pulo pequeno (paralaxe da chegada) continua segurado até o próximo zoom, nunca cauda
      let lh = LiveLock(); lh.switched(from: 1, to: 2, at: 0, step: 1.06)
      check(!lh.resolve(from: 1, to: 2, g: SwitchGeometry(s: 0.95, tx: 0.01, ty: 0.01, exact: true), at: 0.05, half: half).hasPrefix("cauda") && !lh.tailing, "paralaxe da chegada: segura, sem cauda")
    }
    print("== tela sem atraso: preparo no clique (0.14.8, paralaxe de perto)")""")
print("ok")

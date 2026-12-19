import re, sys, io
R = r"C:\Users\THYAYR~1\AppData\Local\Temp\claude\s\939546873508\scratchpad\rec"
def rd(p): return io.open(R + "\\" + p, encoding="utf-8", newline="").read()
def wr(p, s): io.open(R + "\\" + p, "w", encoding="utf-8", newline="").write(s)
def sub(s, old, new, n=1):
    c = s.count(old)
    if c != n: sys.exit("anchor %d != %d: %r" % (c, n, old[:90]))
    return s.replace(old, new)

# ---------------- ZoomKernel.swift (LiveLock)
p = "Sources/ZoomKernel.swift"; s = rd(p)
s = sub(s, """  static let parkedWait = 0.12
""", """  // 0.14.12 (19/12 03:23, trechos medidos): a espera virou CONGELAMENTO — 200 ms parado em TODA troca (5 por clique de ida e
  // volta), inclusive no meio da volta (9,8→3,4 com a tela parada) e a medida chegava em ~130 ms = "tarde" mesmo assim. A tela
  // NUNCA segura quadro: a lente nova entra na hora no enquadramento que a tela mostrava (herdado). A janela só decide se uma
  // medida chega a tempo de valer (≤1 quadro).
  static let parkedWait = 0.035
""")
s = sub(s, """  static let tailMin: Float = 1.25
  static let tailDur = 0.45
  private var tail: (a: SwitchGeometry, t0: Double, sid: Int)?
""", """  static let tailMin: Float = 1.25
  static let tailDur = 0.45
  // 0.14.12: a cauda nasce NA TROCA pela previsão (zoom do conteúdo da velha ÷ o da nova — tele parada em 10, principal em 2),
  // sem esperar medida; e começa continuando a velocidade da tela (a lente velha estava PARADA no limite dela enquanto o zoom do
  // aparelho andava): parte da velocidade do conteúdo é cancelada no começo (Hermite), sem arrancada.
  static let tailEase: Float = 0.6
  private var tail: (a: SwitchGeometry, m0: Float, t0: Double, sid: Int, from: Int, base: SwitchGeometry)?
  // 0.14.12 APROXIMAÇÃO DO LIMITE (volta cruzando a principal): a principal não mostra menos que a troca (2,0) — o conteúdo
  // batia nela correndo e PARAVA seco até a ultra entrar. A tela desacelera antes (amplia até ~19% perto do limite, softplus no
  // log do zoom), sem parada seca; a ultra entra continuando dali (cauda).
  static let govWidth = 0.25
  private var click: (z0: Double, z1: Double)?
  private var gov: Float = 1
  private var prevSid = 0
  private func tailAt(_ tl: (a: SwitchGeometry, m0: Float, t0: Double, sid: Int, from: Int, base: SwitchGeometry), now: Double) -> SwitchGeometry? {
    let u = Float(min(1, max(0, (now - tl.t0) / Self.tailDur)))
    if u >= 1 { return nil }
    let h = 2 * u * u * u - 3 * u * u + 1, g = u * u * u - 2 * u * u + u
    return SwitchGeometry(s: exp(log(tl.a.s) * h + tl.m0 * g), tx: tl.a.tx * h, ty: tl.a.ty * h, exact: true)
  }
  static func govScale(zNow: Double, floor: Double) -> Float {
    guard zNow > 0, floor > 0 else { return 1 }
    let w = govWidth, x = (log(zNow) - log(floor)) / w
    let d = log(floor) + (x > 20 ? w * x : w * log1p(exp(x)))
    return Float(exp(d - max(log(zNow), log(floor))))
  }
""")
s = sub(s, """  func reset() { lock.lock(); held = SwitchGeometry(exact: true); heldSid = 0; pending = nil; prep = nil; tail = nil; lock.unlock() }""",
"""  func reset() { lock.lock(); held = SwitchGeometry(exact: true); heldSid = 0; prevSid = 0; pending = nil; prep = nil; tail = nil; click = nil; gov = 1; lock.unlock() }""")
# plan: lembra o clique
s = sub(s, """    lock.lock(); defer { lock.unlock() }
    let a = heldSid == sid ? held : SwitchGeometry(exact: true)
    guard let e = Self.expected(from: sid, up: z1 > z0, at: t) else {""", """    lock.lock(); defer { lock.unlock() }
    click = (z0, z1)
    let a = heldSid == sid ? held : SwitchGeometry(exact: true)
    guard let e = Self.expected(from: sid, up: z1 > z0, at: t) else {""")
# switched: herda enquadramento + cauda pela previsão
s = sub(s, """  func switched(from: Int, to: Int, at t: Double, step: Double = 0) {
    guard Self.on else { return }
    lock.lock(); defer { lock.unlock() }
    let expected = prep != nil || Self.memory(from: from, to: to, at: t) != nil || (heldSid == from && held.s > 1.001)
    let parked = step > 0 && abs(log(step)) < 0.1
    pending = (from, to, t, parked ? Self.parkedWait : (expected ? Self.expectedWait : Self.maxWait))
  }""", """  // 0.14.12: chamada em TODA troca vista na saída rápida (medindo ou não). prior = zoom do conteúdo da velha ÷ o da nova;
  // speed = velocidade (log/s) do zoom do aparelho na troca. Devolve o que a tela fez (diag).
  @discardableResult func switched(from: Int, to: Int, at t: Double, step: Double = 0, prior: Double = 1, speed: Double = 0, half: Float = 0.45) -> String {
    guard Self.on else { return "desligada" }
    lock.lock(); defer { lock.unlock() }
    let expected = prep != nil || Self.memory(from: from, to: to, at: t) != nil || (heldSid == from && held.s > 1.001)
    let parked = step > 0 && abs(log(step)) < 0.1
    pending = (from, to, t, parked ? Self.parkedWait : (expected ? Self.expectedWait : Self.maxWait))
    // enquadramento que a tela mostrava na lente velha AGORA (cauda em andamento, segurado/preparo, aproximação do limite)
    var base = SwitchGeometry(exact: true)
    if let tl = tail, tl.sid == from { base = tailAt(tl, now: t) ?? SwitchGeometry(exact: true) }
    else if heldSid == from || heldSid == 0 { base = held }
    tail = nil
    if gov > 1.0001 { base = SwitchPlan.compose(SwitchGeometry(s: gov, tx: 0, ty: 0, exact: true), base) }
    gov = 1
    prevSid = from
    let full = SwitchPlan.compose(base, SwitchGeometry(s: Float(max(0.2, prior)), tx: 0, ty: 0, exact: true))
    if Float(prior) > 1.0001 && full.s > Self.tailMin {
      let m0 = speed < 0 ? Float(-speed * Self.tailDur) * Self.tailEase : 0
      tail = (Self.clampTail(full, half: half), m0, t, to, from, Self.clamp(base, half: half))
      held = SwitchGeometry(exact: true); heldSid = to; prep = nil
      return String(format: "cauda %.4f (velocidade %.2f/s, termina em %.2f s)", full.s, speed, Self.tailDur)
    }
    held = Self.clamp(base, half: half); heldSid = to
    if let pr = prep, pr.sid == from { prep = (held, pr.t, pr.z0, pr.z1, to, pr.k, pr.k) }
    return String(format: "herdado %.4f %+.4f %+.4f (sem segurar quadro)", held.s, held.tx, held.ty)
  }""")
# resolve: base também quando já herdado; cauda em andamento não é mexida
s = sub(s, """    if let p = pending, p.from != from || p.to != to { return "troca anterior (ignorada)" }
    let base = heldSid == from ? held : SwitchGeometry(exact: true)""", """    if let p = pending, p.from != from || p.to != to { return "troca anterior (ignorada)" }
    if let tl = tail, tl.sid == to { pending = nil; return "cauda pela previsão (medida não mexe)" }
    let base = heldSid == from || heldSid == to ? held : SwitchGeometry(exact: true)""")
s = sub(s, """      held = Self.clamp(base, half: half)
      if let pr = prep, pr.sid == from { prep = (held, pr.t, pr.z0, pr.z1, to, pr.k, pr.k) }
      return (g == nil ? "sem medida" : "medida tarde")""", """      held = Self.clamp(base, half: half)
      if let pr = prep, pr.sid == from { prep = (held, pr.t, pr.z0, pr.z1, to, pr.k, pr.k) }
      return (g == nil ? "sem medida" : "medida tarde")""")
s = sub(s, """      tail = (Self.clampTail(full, half: half), t, to); held = SwitchGeometry(exact: true); prep = nil""",
"""      tail = (Self.clampTail(full, half: half), 0, t, to, from, Self.clamp(base, half: half)); held = SwitchGeometry(exact: true); prep = nil""")
s = sub(s, """    held = Self.clamp(full, half: half)
    // troca no meio do clique: o resto do movimento continua levando (agora a lente nova) até o alvo, de onde está
    if let pr = prep, pr.sid == from { prep = (held, pr.t, pr.z0, pr.z1, to, pr.k, pr.k) }""", """    held = Self.clamp(full, half: half)
    // troca no meio do clique: o resto do movimento continua levando (agora a lente nova) até o alvo, de onde está
    if let pr = prep, pr.sid == from || pr.sid == to { prep = (held, pr.t, pr.z0, pr.z1, to, pr.k, pr.k) }""")
# geometry: floor + cauda Hermite + herda + aproximação
old_geo_start = s.index("  func geometry(sensor: Int, zoomStep: Double, half: Float, zNow: Double = 0, now: Double = 0) -> SwitchGeometry {")
old_geo_end = s.index("// 0.14.11 LEITURA DO warpTransform DO VISION")
new_geo = '''  func geometry(sensor: Int, zoomStep: Double, half: Float, zNow: Double = 0, now: Double = 0, floor: Double = 0) -> SwitchGeometry {
    guard Self.on else { return .identity }
    lock.lock(); defer { lock.unlock() }
    // aproximação do limite da lente (só na volta que cruza a troca de baixo, com a lente velha ainda no ar)
    var gv: Float = 1
    if floor > 0, let c = click, c.z0 > floor * 1.3, c.z1 < floor * 0.98, zNow > 0, sensor != 0 { gv = Self.govScale(zNow: zNow, floor: floor) }
    let gvGeo = SwitchGeometry(s: gv, tx: 0, ty: 0, exact: true)
    if let tl = tail {
      if sensor == tl.from && sensor != 0 { gov = 1; return tl.base }   // quadro atrasado da lente velha: como ela estava
      if sensor != 0 && sensor != tl.sid { tail = nil }
      else if let g = tailAt(tl, now: now) {
        gov = gv
        return Self.clampTail(gv > 1.0001 ? SwitchPlan.compose(gvGeo, g) : g, half: half)
      } else { tail = nil; held = SwitchGeometry(exact: true); heldSid = tl.sid }
    }
    gov = gv
    let out = baseGeometry(sensor: sensor, zoomStep: zoomStep, half: half, zNow: zNow)
    return gv > 1.0001 ? Self.clamp(SwitchPlan.compose(gvGeo, out), half: half) : out
  }
  private func baseGeometry(sensor: Int, zoomStep: Double, half: Float, zNow: Double) -> SwitchGeometry {
    if let pr = prep, pr.sid == sensor, zNow > 0 {
      // pelo PROGRESSO do zoom do clique (suave), de onde estava até o alvo
      let u = min(1, max(0, log(zNow / pr.z0) / log(pr.z1 / pr.z0)))
      let k = Float(u * u * (3 - 2 * u))
      let kk = pr.k0 >= 0.999 ? 1 : min(1, max(0, (k - pr.k0) / (1 - pr.k0)))
      held = SwitchGeometry(s: pr.a.s + (pr.t.s - pr.a.s) * kk, tx: pr.a.tx + (pr.t.tx - pr.a.tx) * kk, ty: pr.a.ty + (pr.t.ty - pr.a.ty) * kk, exact: true)
      heldSid = sensor
      prep = u >= 0.999 ? nil : (pr.a, pr.t, pr.z0, pr.z1, pr.sid, pr.k0, max(pr.k, k))
      if held.isIdentity { held = SwitchGeometry(exact: true) }
      return Self.clamp(held, half: half)
    }
    if let pr = prep, pr.sid != sensor, sensor != prevSid, pending == nil { prep = nil }   // (quadro atrasado da velha não derruba o plano)
    if zoomStep > 0, abs(log(zoomStep)) > 1e-5, !held.isIdentity, prep == nil {
      let k = Float(max(0, 1 - abs(log(zoomStep)) / Self.releaseLog))
      held = held.mix(k)
      if held.isIdentity { held = SwitchGeometry(exact: true) }
    }
    guard sensor != 0 else { return .identity }
    // 0.14.12: lente mudou sem passar por `switched` (ou quadro atrasado da velha): HERDA o enquadramento (antes zerava = a escala
    // piscava 1,0855 → 1 → 1,0855 na entrada da tele, medido 19/12)
    if sensor != heldSid { if sensor != prevSid { prevSid = heldSid; heldSid = sensor } }
    return Self.clamp(held, half: half)
  }
}

'''
s = s[:old_geo_start] + new_geo + s[old_geo_end:]
wr(p, s)

# ---------------- PreviewRenderer.swift
p = "Sources/PreviewRenderer.swift"; s = rd(p)
s = sub(s, "  static let flipGuard = 0.3\n", "  static let flipGuard = 0.1   // 0.14.12: 0,3 s congelava a volta tele→principal (iPhone desiste da tele de perto)\n")
s = sub(s, "    var switchJob = false, still = false, switchStep = 1.0, switchPrior = 1.0\n",
           "    var switchJob = false, still = false, switchStep = 1.0, switchPrior = 1.0, switchSpeed = 0.0\n")
s = sub(s, """      let zOldC = zHistFast < zPrev && wideSwitchRaw > 0 ? max(zPrev, wideSwitchRaw) : zPrev
      switchPrior = zHistFast > 0 && zOldC > 0 ? zOldC / zHistFast : 1""", """      // 0.14.12: também a TELE (parada em 10 enquanto a volta já descia: 9,8→3,4 medido 19/12)
      let oldName = LensID.name(pf.buffer)
      let floorOld = oldName == "tele" ? teleSwitchRaw : (oldName == "wide" ? wideSwitchRaw : 0)
      let zOldC = zHistFast < zPrev && floorOld > 0 ? max(zPrev, floorOld) : zPrev
      switchPrior = zHistFast > 0 && zOldC > 0 ? zOldC / zHistFast : 1
      switchSpeed = log(max(1e-3, switchStep)) / max(0.008, pts - pf.pts)""")
s = sub(s, """      lensColorSwitch(pf.buffer, buffer, pts: pts)   // cor/luz: em TODA troca (parado ou andando)
      if switchJob {
        if lightPreview { liveLock.switched(from: pf.id, to: sid, at: CACurrentMediaTime(), step: switchStep) }
        measureFastSwitch(""", """      lensColorSwitch(pf.buffer, buffer, pts: pts)   // cor/luz: em TODA troca (parado ou andando)
      // 0.14.12: a tela decide NA HORA (herda o enquadramento ou começa a cauda pela previsão), medindo ou não — sem segurar quadro
      if lightPreview {
        let st = liveLock.switched(from: pf.id, to: sid, at: CACurrentMediaTime(), step: switchStep, prior: switchPrior, speed: switchSpeed, half: Float(0.5 / max(1, cropNow)))
        onSwitch?(["etapa": "tela", "de": "\\(pf.id)", "para": "\\(sid)", "status": st, "previsto": String(format: "%.4f", switchPrior), "velocidade": String(format: "%.2f", switchSpeed)])
      }
      if switchJob {
        measureFastSwitch(""")
s = sub(s, """    if let m, m.g.s / st <= LiveLock.tailMin { LiveLock.remember(""", """    if let m, m.g.s / st <= LiveLock.tailMin, m.g.s / st >= 0.8 { LiveLock.remember(""")
s = sub(s, """    let zoomMovedNow = lastZoomMove == now
""", """    let zoomMovedNow = lastZoomMove == now
    let parkedLive = now - lastZoomMove > 0.15
""")
s = sub(s, """    let livePTS = fastPTS, liveSid = fastSid
""", """    let livePTS = fastPTS, liveSid = fastSid
    let liveName = fastLens.sid == fastSid ? fastLens.name : nil
""")
s = sub(s, """      let liveGeo = liveLock.geometry(sensor: liveSid, zoomStep: zStepDraw, half: Float(0.5 / max(1, cropNow)), zNow: zNow ?? 0, now: now)
      if liveLock.holding(at: now) { return }
      guard let liveFrame else { return }""", """      let floorLive = liveName == "tele" ? teleSwitchRaw : (liveName == "wide" ? wideSwitchRaw : 0)
      let liveGeo = liveLock.geometry(sensor: liveSid, zoomStep: zStepDraw, half: Float(0.5 / max(1, cropNow)), zNow: zNow ?? 0, now: now, floor: floorLive)
      guard let liveFrame else { return }   // 0.14.12: nunca segura quadro na troca""")
s = sub(s, """        geo: liveGeo, shake: corrNow, pts: livePTS, sid: liveSid, now: now)""", """        geo: liveGeo, shake: corrNow, pts: livePTS, sid: liveSid, now: now, parked: parkedLive)""")
s = sub(s, """geo: SwitchGeometry, shake: (Double, Double) = (0, 0), pts: Double? = nil, sid: Int = 0, now: Double = CACurrentMediaTime()) {""",
           """geo: SwitchGeometry, shake: (Double, Double) = (0, 0), pts: Double? = nil, sid: Int = 0, now: Double = CACurrentMediaTime(), parked: Bool = false) {""")
s = sub(s, """liveXfade = (pv.image, now, geo.isIdentity ? Self.liveXfadeDur : Self.liveXfadeMatched); liveLeft = (pv.sid, now) }""",
           """liveXfade = (pv.image, now, geo.isIdentity ? Self.liveXfadeDur : (parked ? Self.liveXfadeParked : Self.liveXfadeMatched)); liveLeft = (pv.sid, now) }""")
s = sub(s, """  static let liveXfadeMatched = 0.12""", """  static let liveXfadeParked = 0.25    // 0.14.12: troca depois de parar (tele chega ~0,4 s depois), mesmo enquadramento: nitidez/cor passam devagar
  static let liveXfadeMatched = 0.12""")
wr(p, s)

# ---------------- project.yml
p = "project.yml"; s = rd(p)
s2 = re.sub(r'(MARKETING_VERSION:\s*")?0\.14\.11', lambda m: m.group(0).replace("0.14.11", "0.14.12"), s)
s2 = re.sub(r'(CURRENT_PROJECT_VERSION:\s*"?)104', r'\g<1>105', s2)
if s2 == s: sys.exit("versão não mudou")
wr(p, s2)
print("ok")

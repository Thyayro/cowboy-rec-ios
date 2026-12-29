import Foundation

// CLIQUE DE ZOOM NA TELA SEM ATRASO (0.15.0) — medido 29/12 (0.14.15, trechos 18-37-35/43/51 UTC, iPhone 16 Pro Max):
//  - o iPhone põe a principal no ar ~0,30 s DEPOIS de o zoom cruzar 1× = na chegada do 5×, e de perto ela entra deslocada até 25%
//    da altura da tela (paralaxe: as lentes ficam em pontos diferentes). O desvio cresce na proporção do zoom (5% no 1×). O app não
//    corrigia nada (deslocamento 0 em todas as trocas: a medida só alcançava 16% e chegava 130 ms tarde);
//  - o conteúdo do quadro é sempre o do passo de zoom ANTERIOR (~1 quadro): a conta sai do pts do quadro, não da hora de desenhar.
// Aqui a TELA tem a própria curva (ClickZoom.screen) e o quadro da câmera é ampliado até ela; na subida o aparelho cruza 1× junto e
// chega um pouco depois (= sobra pra andar a posição), na descida ele vai na frente (= a ultra entra antes de a tela precisar dela).
//  1. a posição da lente nova é aplicada na VELHA ao longo do movimento (paralaxe lembrada × zoom);
//  2. na troca a nova é medida NA HORA contra a velha e entra no mesmo enquadramento; a sobra some devagar (sem degrau);
//  (sem fusão entre as lentes: de perto o fundo ficaria dobrado — lição da 0.14.13)
//  3. o que faltar de imagem na borda durante essa sobra é o último quadro da velha, no mesmo enquadramento.

// curva do clique com speed ramp: arranca rápido, freia longo, chega parado (x = progresso no log do zoom)
struct ClickZoom {
  let z0: Double, z1: Double, screenT: Double, deviceT: Double
  let tc: Double, vc: Double        // subida cruzando a ultra→principal: hora e velocidade (ln/s) no cruzamento
  let sw: Double
  let upCross: Bool, downCross: Bool
  var up: Bool { z1 > z0 }
  var total: Double { max(screenT, deviceT) }
  static let refTotal = 0.54        // duração do "Rápido" até a 0.14.15
  static let inScreen = 0.46, inDevice = 0.56, outScreen = 0.58, outDevice = 0.42
  // dur = duração antiga do clique (s); wideSwitch = zoom da troca ultra→principal (0 = sem); lead = a tela tem curva própria
  init(from: Double, to: Double, dur: Double, wideSwitch s: Double, lead: Bool) {
    z0 = from; z1 = to; sw = s
    let f = dur / Self.refTotal
    let uc = lead && s > 0 && from < s * 0.999 && to > s * 1.3, dc = lead && s > 0 && from > s * 1.3 && to < s * 0.999
    upCross = uc; downCross = dc
    if uc { screenT = Self.inScreen * f; deviceT = Self.inDevice * f }
    else if dc { screenT = Self.outScreen * f; deviceT = Self.outDevice * f }
    else { screenT = dur * 0.88; deviceT = dur * 0.88 }
    var t = 0.0, v = 0.0
    if uc {
      let x = log(s / from) / log(to / from)
      let u = pow(1 - pow(1 - x, 1 / Self.b), 1 / Self.a)
      t = u * screenT
      let h = 1e-4
      v = log(to / from) * (Self.ramp(u + h) - Self.ramp(u - h)) / (2 * h) / screenT
      v = min(v, 1.6 * log(to / s) / (deviceT - t))   // o aparelho fica um pouco atrás da tela: é a sobra que deixa andar a posição
    }
    tc = t; vc = v
  }
  static let a = 1.6, b = 3.2
  static func ramp(_ u: Double) -> Double { let c = min(1, max(0, u)); return 1 - pow(1 - pow(c, a), b) }
  func screen(_ t: Double) -> Double { t <= 0 ? z0 : (t >= screenT ? z1 : exp(log(z0) + log(z1 / z0) * Self.ramp(t / screenT))) }
  func device(_ t: Double) -> Double {
    if t <= 0 { return z0 }
    if t >= deviceT { return z1 }
    guard upCross else { return exp(log(z0) + log(z1 / z0) * Self.ramp(t / deviceT)) }
    if t <= tc { return screen(t) }
    let T = deviceT - tc, s = (t - tc) / T, d = log(z1 / sw)
    let x = d * (3 * s * s - 2 * s * s * s) + vc * T * (s * s * s - 2 * s * s + s)
    return min(screen(t), sw * exp(x))
  }
}

// medida do pulo da lente: imagem NOVA → enquadramento da VELHA (convenção da SwitchGeometry), miniaturas 96×54 com passa-alta,
// correlação normalizada em escala × deslocamento (alcança ±33%). Conferida nos quadros reais dos trechos de 29/12.
enum LensJump {
  static let w = SwitchAligner.w, h = SwitchAligner.h
  struct Result { let g: SwitchGeometry; let ncc: Float; let margin: Float }
  private struct Cand { var p: Float; var c: Float; var k: Int; var dx: Int; var dy: Int }
  // img ampliada por s em volta do centro (−1000 = fora da imagem)
  private static func scaled(_ b: [Float], _ s: Float) -> [Float] {
    var out = [Float](repeating: -1000, count: w * h)
    let mx = Float(w - 1) / 2, my = Float(h - 1) / 2
    for y in 0..<h {
      let fy = (Float(y) - my) / s + my; guard fy >= 0, fy <= Float(h - 1) else { continue }
      let iy = min(h - 2, Int(fy)); let ay = fy - Float(iy)
      for x in 0..<w {
        let fx = (Float(x) - mx) / s + mx; guard fx >= 0, fx <= Float(w - 1) else { continue }
        let ix = min(w - 2, Int(fx)); let ax = fx - Float(ix), i = iy * w + ix
        out[y * w + x] = (b[i] * (1 - ax) + b[i + 1] * ax) * (1 - ay) + (b[i + w] * (1 - ax) + b[i + w + 1] * ax) * ay
      }
    }
    return out
  }
  private static func ncc(_ a: UnsafeBufferPointer<Float>, _ r: UnsafeBufferPointer<Float>, _ dx: Int, _ dy: Int) -> Float? {
    var n: Float = 0, sa: Float = 0, sb: Float = 0, aa: Float = 0, bb: Float = 0, ab: Float = 0
    var y = max(0, dy); y += y & 1
    let y1 = min(h, h + dy), x1 = min(w, w + dx)
    var x0 = max(0, dx); x0 += x0 & 1
    while y < y1 {
      let ra = y * w, rb = (y - dy) * w - dx
      var x = x0
      while x < x1 {
        let v = r[rb + x]
        if v > -999 { let u = a[ra + x]; n += 1; sa += u; sb += v; aa += u * u; bb += v * v; ab += u * v }
        x += 2
      }
      y += 2
    }
    guard n >= 260 else { return nil }
    let va = aa - sa * sa / n, vb = bb - sb * sb / n
    guard va > 1e-3, vb > 1e-3 else { return nil }
    return (ab - sa * sb / n) / (va * vb).squareRoot()
  }
  // ref/img = miniaturas CRUAS; guess = palpite (zoom conhecido + paralaxe lembrada); known = o palpite tem paralaxe lembrada
  static func measure(ref: [Float], img: [Float], guess g0: SwitchGeometry, known: Bool) -> Result? {
    guard ref.count == w * h, img.count == w * h, g0.s > 0.2, g0.s < 5 else { return nil }
    let A = ZoomImage.prep(ref), B = ZoomImage.prep(img)
    var cache: [Int: [Float]] = [:]
    let gx = g0.tx * Float(w), gy = g0.ty * Float(h)
    func score(_ k: Int, _ xs: StrideThrough<Int>, _ ys: StrideThrough<Int>, _ hit: (Cand) -> Void) {
      let R = cache[k] ?? scaled(B, g0.s * exp(Float(k) * 0.01)); cache[k] = R
      A.withUnsafeBufferPointer { pa in R.withUnsafeBufferPointer { pr in
        for dy in ys { for dx in xs {
          guard abs(dx) < w / 2, abs(dy) < h / 2, let c = ncc(pa, pr, dx, dy) else { continue }
          let ex = (Float(dx) - gx) / 32, ey = (Float(dy) - gy) / 18
          hit(Cand(p: c - (known ? 0.12 : 0.06) * (ex * ex + ey * ey), c: c, k: k, dx: dx, dy: dy))
        } }
      } }
    }
    func search(_ rx: Int, _ ry: Int) -> [Cand] {
      let cx = Int(gx.rounded()), cy = Int(gy.rounded())
      var all: [Cand] = []
      for k in [-6, -3, 0, 3, 6] { score(k, stride(from: cx - rx, through: cx + rx, by: 2), stride(from: cy - ry, through: cy + ry, by: 2)) { all.append($0) } }
      all.sort { $0.p > $1.p }
      var top: [Cand] = []
      for o in all where top.allSatisfy({ abs($0.dx - o.dx) > 4 || abs($0.dy - o.dy) > 4 }) { top.append(o); if top.count == 4 { break } }
      var fin: [Cand] = []
      for o in top {
        var b = o
        for k in (o.k - 2)...(o.k + 2) { score(k, stride(from: o.dx - 1, through: o.dx + 1, by: 1), stride(from: o.dy - 1, through: o.dy + 1, by: 1)) { if $0.p > b.p { b = $0 } } }
        fin.append(b)
      }
      return fin.sorted { $0.p > $1.p }
    }
    let fin = search(32, 18)
    guard let b = fin.first else { return nil }
    // fração de ponto: parábola nos vizinhos
    func sub(_ m: Float?, _ c: Float, _ p: Float?) -> Float { guard let m, let p else { return 0 }; let d = m - 2 * c + p; return d < -1e-6 ? max(-0.5, min(0.5, 0.5 * (m - p) / d)) : 0 }
    let R = cache[b.k] ?? scaled(B, g0.s * exp(Float(b.k) * 0.01))
    let (fx, fy): (Float, Float) = A.withUnsafeBufferPointer { pa in R.withUnsafeBufferPointer { pr in
      (sub(ncc(pa, pr, b.dx - 1, b.dy), b.c, ncc(pa, pr, b.dx + 1, b.dy)), sub(ncc(pa, pr, b.dx, b.dy - 1), b.c, ncc(pa, pr, b.dx, b.dy + 1)))
    } }
    let g = SwitchGeometry(s: g0.s * exp(Float(b.k) * 0.01), tx: (Float(b.dx) + fx) / Float(w), ty: (Float(b.dy) + fy) / Float(h), exact: true)
    return Result(g: g, ncc: b.c, margin: fin.count > 1 ? b.p - fin[1].p : 1)
  }
  static func good(_ r: Result, up: Bool) -> Bool { r.ncc >= 0.75 && r.margin >= (up ? 0.04 : 0.10) }
}

final class ZoomLead: @unchecked Sendable {
  static var on = true
  static let contentLag = 0.02     // s: zoom do quadro captado em p = último passo posto até p + isto (medido: ~1 passo de atraso)
  static let lensJump: Float = 1.0296   // a principal entra 2,96% maior que a ultra no mesmo zoom
  static let settle = 0.24         // s: tempo mínimo da sobra depois da troca
  static let memAge = 900.0
  struct Out { var g = SwitchGeometry(exact: true); var under: SwitchGeometry?; var speed: Double = 0; var note: String? }
  private let lock = NSLock()
  private var plan: ClickZoom?, t0: Double?
  private var last: (t: Double, sid: Int, zc: Double, g: SwitchGeometry, want: Double)?
  private var held = SwitchGeometry(exact: true), heldStart = SwitchGeometry(exact: true)
  private var rest: (r: SwitchGeometry, t: Double, dur: Double)?
  private var old: (g: SwitchGeometry, zc: Double)?   // nova → velha no instante da troca (zoom da nova = zc)
  private var par: (x: Float, y: Float, t: Double)?   // paralaxe ultra→principal: deslocamento ÷ zoom bruto
  private var stuck = false        // o último clique chegou sem a principal entrar: não adianta a posição
  private var crossed = false
  // ARQUIVO (FileLead): nada fica deslocado depois da troca (keeps = false) e a sobra de uma troca com o zoom parado some em `calm` s
  var keeps = true
  var calm = 0.0
  func reset() { lock.lock(); plan = nil; t0 = nil; last = nil; held = SwitchGeometry(exact: true); heldStart = held; rest = nil; old = nil; stuck = false; lock.unlock() }
  // clique/pinça no meio de outro clique: o que está na tela vira sobra que some suave (sem degrau)
  private func interrupt() {
    guard plan != nil, let l = last else { return }
    rest = (l.g, l.t, Self.settle); held = SwitchGeometry(exact: true)
  }
  func begin(_ p: ClickZoom) { lock.lock(); interrupt(); plan = p; t0 = nil; heldStart = held; crossed = false; lock.unlock() }
  func started(at t: Double) { lock.lock(); if plan != nil { t0 = t }; lock.unlock() }
  func cancel() { lock.lock(); interrupt(); plan = nil; t0 = nil; lock.unlock() }
  // paralaxe medida em outro lugar (a saída rápida vê a troca antes de o quadro do arquivo chegar)
  func learn(x: Float, y: Float, t: Double) { lock.lock(); if par == nil || t > par!.t { par = (x, y, t) }; lock.unlock() }
  var learned: (x: Float, y: Float, t: Double)? { lock.lock(); defer { lock.unlock() }; return par }
  var parallax: (x: Float, y: Float)? { lock.lock(); defer { lock.unlock() }; return par.map { ($0.x, $0.y) } }
  var used: Float { lock.lock(); defer { lock.unlock() }; guard let g = last?.g else { return 0 }; return max(0, max(abs(g.tx), abs(g.ty)) - max(0, g.s - 1) / 2) }
  static func inverse(_ g: SwitchGeometry) -> SwitchGeometry { SwitchGeometry(s: 1 / g.s, tx: -g.tx / g.s, ty: -g.ty / g.s, exact: true) }
  static func scale(_ s: Double) -> SwitchGeometry { SwitchGeometry(s: Float(s), tx: 0, ty: 0, exact: true) }
  static func covers(_ g: SwitchGeometry, half: Float) -> Bool { 0.5 * g.s - half >= max(abs(g.tx), abs(g.ty)) - 1e-4 }
  static func fit(_ g: SwitchGeometry, half: Float) -> SwitchGeometry {
    let s = max(2 * half, g.s), m = max(0, 0.5 * s - half)
    return SwitchGeometry(s: s, tx: min(m, max(-m, g.tx)), ty: min(m, max(-m, g.ty)), exact: true)
  }
  private static func smooth(_ x: Double) -> Double { let c = min(1, max(0, x)); return c * c * (3 - 2 * c) }
  private static func smoother(_ x: Double) -> Double { let c = min(1, max(0, x)); return c * c * c * (c * (c * 6 - 15) + 10) }

  // um quadro da saída rápida: t = hora do conteúdo (pts + contentLag, mesmo relógio de started); zoom = zoom do aparelho nesse quadro;
  // rank = 0 ultra, 1 principal, 2 tele (nil = não se sabe); floor = menor zoom que esta lente mostra; half = metade visível do quadro
  func frame(t: Double, sid: Int, rank: Int?, prevRank: Int?, zoom: Double, floor: Double, half: Float, measure: (SwitchGeometry, Bool) -> LensJump.Result?) -> Out {
    lock.lock(); defer { lock.unlock() }
    let zc = max(zoom, floor)
    guard zc > 0 else { return Out() }
    var out = Out()
    // zoom que a tela quer mostrar neste quadro
    var want = zc, w = 1.0, active = false
    if let p = plan {
      let u = t0.map { t - $0 } ?? 0
      want = keeps || p.upCross || p.downCross ? p.screen(u) : zc; active = u < p.total + 0.05   // arquivo: só mexe em clique que troca de lente
      w = Self.smooth(log(want / p.z0) / log(p.z1 / p.z0))
      if !active {
        let late = p.upCross && !crossed && rank == 0
        if late { stuck = true }
        plan = nil; t0 = nil; want = zc
        if late && !keeps && rest == nil, let l = last, !l.g.isIdentity { rest = (l.g, l.t, max(Self.settle, calm)) }
        held = keeps && late && rest == nil ? (last?.g ?? SwitchGeometry(exact: true)) : SwitchGeometry(exact: true); heldStart = held
      }
    }
    // descendo: antes do limite da lente a tela freia (sem parada seca) até a ultra entrar
    if active, let p = plan, p.downCross, floor > 0 {
      let gw = 0.22, x = log(want / floor) / gw
      want = floor * exp(gw * (x > 30 ? x : log1p(exp(x))))
    }
    if active { held = heldStart.mix(Float(1 - w)); held.exact = true }
    else if let l = last, l.sid == sid, !held.isIdentity { held = held.mix(Float(max(0, 1 - abs(log(zc / l.zc)) / 0.35))); held.exact = true }
    // enquadramento-alvo da lente que está no ar
    func target() -> SwitchGeometry {
      var g = SwitchPlan.compose(held, Self.scale(max(1, want / zc)))
      if active, let p = plan, p.upCross, rank == 0, !stuck, let q = par, t - q.t < Self.memAge {
        // a velha caminha até o lugar onde a principal vai estar neste zoom
        let k = Float(w), j = 1 + (Self.lensJump - 1) * k
        g = SwitchPlan.compose(g, SwitchGeometry(s: j, tx: 0, ty: 0, exact: true))
        g.tx -= q.x * Float(want) * j * k; g.ty -= q.y * Float(want) * j * k
      }
      return g
    }
    var stepAtSwitch: Double?
    if let l = last, l.sid != sid, sid != 0, l.sid != 0 {
      let up = (rank ?? 0) > (prevRank ?? 0), uw = Set([rank ?? -1, prevRank ?? -1]) == Set([0, 1])
      if uw && up { crossed = true; stuck = false }
      let j: Float = uw ? (up ? 1 / Self.lensJump : Self.lensJump) : 1
      var guess = SwitchGeometry(s: Float(l.zc / zc) * j, tx: 0, ty: 0, exact: true), known = false
      if uw, let q = par, t - q.t < Self.memAge { let d: Float = up ? 1 : -1; guess.tx = d * q.x * Float(l.zc); guess.ty = d * q.y * Float(l.zc); known = true }
      let m = measure(guess, known)
      let ok = m.map { LensJump.good($0, up: up) } ?? false
      let g = ok ? m!.g : guess
      if uw && up && ok && l.zc > 2.5 { par = (g.tx / Float(l.zc), g.ty / Float(l.zc), t) }
      // a nova entra exatamente no enquadramento que a tela mostrava na velha (seguindo o zoom deste quadro)
      let seen = SwitchPlan.compose(l.g, g)
      // (descendo, a velha estava freada no limite dela: a nova parte dali, parada)
      let step = active && plan?.downCross != true ? want / max(1e-6, l.want) : 1
      stepAtSwitch = step
      let now = SwitchPlan.compose(Self.scale(step), seen)
      if keeps && !active && Self.covers(now, half: half) && abs(log(now.s)) < 0.12 { held = now; heldStart = now; rest = nil }
      else {
        if !active { held = SwitchGeometry(exact: true); heldStart = held }
        let r = SwitchPlan.compose(now, Self.inverse(target()))
        let left = plan.flatMap { p in t0.map { p.screenT - (t - $0) } } ?? 0
        rest = (r, t, max(active ? Self.settle : max(Self.settle, calm), left))
      }
      old = (g, zc)
      out.note = String(format: "%@ %.3f %+.3f %+.3f ncc %.2f margem %.2f | palpite %.3f %+.3f %+.3f | zoom %.2f tela %.2f | sobra %.3f %+.3f %+.3f",
        ok ? "medida" : (known ? "lembrada" : "sem medida"), g.s, g.tx, g.ty, m?.ncc ?? 0, m?.margin ?? 0, guess.s, guess.tx, guess.ty, zc, want, rest?.r.s ?? 1, rest?.r.tx ?? 0, rest?.r.ty ?? 0)
    }
    var g = target()
    // a velha só anda até onde tem imagem; a nova usa a velha por baixo enquanto a sobra some
    if rest == nil { g = Self.fit(g, half: half) }
    if let r = rest {
      let e = Float(1 - Self.smoother((t - r.t) / r.dur))
      if e <= 0 { rest = nil; old = nil; g = Self.fit(g, half: half) }
      else { g = SwitchPlan.compose(SwitchGeometry(s: exp(log(r.r.s) * e), tx: r.r.tx * e, ty: r.r.ty * e, exact: true), g); if old == nil { g = Self.fit(g, half: half) } }
    }
    if let o = old {
      // velha → tela: pela nova; o zoom que a nova andou desde a troca não mexe na velha
      let toNew = Self.inverse(SwitchGeometry(s: o.g.s * Float(o.zc / zc), tx: o.g.tx, ty: o.g.ty, exact: true))
      if !Self.covers(g, half: half) { out.under = SwitchPlan.compose(g, toNew) }
      else if rest == nil { old = nil }
    }
    if let l = last, t > l.t + 0.004 { out.speed = log(Double(g.s) * zc / (Double(l.g.s) * l.zc)) / (t - l.t); if let s = stepAtSwitch { out.speed = log(s) / (t - l.t) } }
    last = (t, sid, zc, g, want)
    out.g = g
    return out
  }
}

import CoreVideo
import Foundation

// ZOOM DA PRÉVIA ESTABILIZADA, CALIBRADO NO APARELHO (0.7.5).
// A prévia estabilizada ("Prévia sem atraso" desligada) mostra o quadro do arquivo, que chega ~0,5–1 s atrasado; a tela o
// amplia pro zoom de agora: k = zoom agora ÷ zoom do CONTEÚDO do quadro. Tomar o conteúdo como "o zoom lido na hora de
// desenhar, no instante do quadro" errava (vai-e-volta no freio do zoom in); aprender um atraso contínuo sobre esse
// histórico (0.7.4) pulou de −190 a +90 ms entre gestos e piorou. Agora todo zoom é posto POR QUADRO pelo ZoomDriver com a
// HORA EXATA de cada valor; o quadro captado em p carrega o último valor posto até p − trava. A trava sai de uma
// CALIBRAÇÃO no aparelho (ZoomCalibration): degraus + cliques + pinça com o celular parado, razão de escala entre quadros
// estabilizados VIZINHOS medida na imagem, melhor trava por mínimos quadrados; depois a calibração VERIFICA (clique e pinça
// com a trava ligada, tela nova × antiga nos MESMOS quadros) e só liga se a nova provar. Senão fica a conta antiga.
// trava (quanto antes do quadro o valor precisa ter sido posto) + suavização (o estabilizador pode alisar o zoom: média
// exponencial dos valores postos pra trás, constante τ). τ = 0: o quadro carrega exatamente o último valor.
struct ZoomFit: Equatable { var lag: Double; var tau: Double
  var text: String { String(format: "trava %+.0fms%@", lag * 1000, tau > 0.001 ? String(format: " suaviza %.0fms", tau * 1000) : "") } }
enum ZoomLag {
  static func load() -> ZoomFit? {
    let u = UserDefaults.standard
    return u.bool(forKey: "zoomLagOn") ? ZoomFit(lag: u.double(forKey: "zoomLag"), tau: u.double(forKey: "zoomTau")) : nil
  }
  static func save(_ v: ZoomFit?) {
    let u = UserDefaults.standard
    if let v { u.set(v.lag, forKey: "zoomLag"); u.set(v.tau, forKey: "zoomTau"); u.set(true, forKey: "zoomLagOn") } else { u.set(false, forKey: "zoomLagOn") }
  }
  // zoom que o quadro captado em p carrega, pelo registro de valores postos
  static func model(_ sets: [(Double, Double)], _ p: Double, _ f: ZoomFit) -> Double? {
    if f.tau < 0.001 { return at(sets, p - f.lag) }
    let step = 0.004   // passo fino: com suavização o quadro depende continuamente do tempo (passo grosso enviesa ~3 ms)
    var acc = 0.0, ws = 0.0, u = 0.0
    while u < 5 * f.tau {
      guard let z = at(sets, p - f.lag - u), z > 0 else { break }
      let w = exp(-u / f.tau); acc += w * Foundation.log(z); ws += w; u += step
    }
    return ws > 0 ? exp(acc / ws) : at(sets, p - f.lag)
  }
  // valor do registro (hora, zoom) vigente em t
  static func at(_ log: [(Double, Double)], _ t: Double) -> Double? {
    guard let first = log.first, t >= first.0 else { return nil }
    var lo = 0, hi = log.count - 1
    if log[hi].0 <= t { return log[hi].1 }
    while hi - lo > 1 { let mid = (lo + hi) / 2; if log[mid].0 <= t { lo = mid } else { hi = mid } }
    return log[lo].1
  }
  // histórico lido na tela (conta antiga): interpolado
  static func hist(_ h: [(Double, Double)], _ t: Double) -> Double? {
    guard let first = h.first, let last = h.last else { return nil }
    if t <= first.0 { return first.1 }
    if t >= last.0 { return last.1 }
    var lo = 0, hi = h.count - 1
    while hi - lo > 1 { let mid = (lo + hi) / 2; if h[mid].0 <= t { lo = mid } else { hi = mid } }
    let a = h[lo], b = h[hi]
    return a.1 + (b.1 - a.1) * (t - a.0) / max(1e-4, b.0 - a.0)
  }
}

// ---- imagem (miniatura 96×54 do plano de luz e medida de escala contra uma referência)
enum ZoomImage {
  static let w = SwitchAligner.w, h = SwitchAligner.h
  static let sub = 8
  // média de 8×8 amostras por ponto (sem serrilhado, pouco ruído), 8 ou 10 bits; ≈0,5 ms em 4K
  static func thumb(_ buffer: CVPixelBuffer) -> [Float]? {
    guard CVPixelBufferGetPlaneCount(buffer) >= 1 else { return nil }
    CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
    let W = CVPixelBufferGetWidthOfPlane(buffer, 0), H = CVPixelBufferGetHeightOfPlane(buffer, 0), row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let sub = min(Self.sub, W / w, H / h)   // quadro pequeno (saída em tamanho de tela): menos amostras por ponto
    guard sub >= 2 else { return nil }
    let sixteen = LutBaker.tenBit.contains(CVPixelBufferGetPixelFormatType(buffer))
    let bpp = sixteen ? 2 : 1
    var xs = [Int](repeating: 0, count: w * sub), ys = [Int](repeating: 0, count: h * sub)
    let fw = Double(W) / Double(w * sub), fh = Double(H) / Double(h * sub)
    for i in 0..<(w * sub) { let px: Int = Int((Double(i) + 0.5) * fw); xs[i] = min(W - 1, px) * bpp }
    for i in 0..<(h * sub) { let py: Int = Int((Double(i) + 0.5) * fh); ys[i] = min(H - 1, py) * row }
    let scale: Float = (sixteen ? 1 / 65535 : 1 / 255) / Float(sub * sub)
    var out = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
      for x in 0..<w {
        var acc: UInt32 = 0
        for sy in 0..<sub {
          let ro = ys[y * sub + sy]
          for sx in 0..<sub {
            let o = ro + xs[x * sub + sx]
            if sixteen { acc &+= UInt32(base.load(fromByteOffset: o, as: UInt16.self)) } else { acc &+= UInt32(base.load(fromByteOffset: o, as: UInt8.self)) }
          }
        }
        out[y * w + x] = Float(acc) * scale
      }
    }
    return out
  }
  // nitidez (energia do Laplaciano ÷ brilho²) de uma miniatura 96×54 0–1 — só pra comparar o mesmo quadro no tempo
  static func sharpness(_ a: [Float]) -> Float {
    guard a.count == w * h else { return 0 }
    var s: Float = 0, m: Float = 0
    for y in 1..<(h - 1) { for x in 1..<(w - 1) {
      let i = y * w + x
      let l = 4 * a[i] - a[i - 1] - a[i + 1] - a[i - w] - a[i + w]
      s += l * l; m += a[i]
    } }
    let n = Float((w - 2) * (h - 2)); m /= n
    return s / n / max(1e-4, m * m) * 1000
  }
  // desfoque leve [1 2 1]/4 (sem ele o ruído puxa a medida: a interpolação "alisa" ruído fora do ponto certo e o custo
  // cai ali — 0,78% de erro em quadros PARADOS no teste; com ele, 0,11%) + passa-alta (tira vinheta e sombreamento, que
  // não mudam com o zoom) + normaliza
  static func prep(_ src: [Float]) -> [Float] {
    var t0 = [Float](repeating: 0, count: w * h), a = [Float](repeating: 0, count: w * h)
    for y in 0..<h { for x in 0..<w {
      let l = src[y * w + max(0, x - 1)], c = src[y * w + x], rr = src[y * w + min(w - 1, x + 1)]
      t0[y * w + x] = 0.25 * l + 0.5 * c + 0.25 * rr
    } }
    for y in 0..<h { for x in 0..<w {
      let u = t0[max(0, y - 1) * w + x], c = t0[y * w + x], d = t0[min(h - 1, y + 1) * w + x]
      a[y * w + x] = 0.25 * u + 0.5 * c + 0.25 * d
    } }
    let r = 4
    var tmp = [Float](repeating: 0, count: w * h), blur = [Float](repeating: 0, count: w * h)
    for y in 0..<h { for x in 0..<w {
      var s: Float = 0
      for k in -r...r { s += a[y * w + min(w - 1, max(0, x + k))] }
      tmp[y * w + x] = s / Float(2 * r + 1)
    } }
    for y in 0..<h { for x in 0..<w {
      var s: Float = 0
      for k in -r...r { s += tmp[min(h - 1, max(0, y + k)) * w + x] }
      blur[y * w + x] = s / Float(2 * r + 1)
    } }
    var hp = [Float](repeating: 0, count: w * h)
    for i in 0..<(w * h) { hp[i] = a[i] - blur[i] }
    let n = Float(w * h), m = hp.reduce(0, +) / n
    let sd = max(1e-4, (hp.reduce(0) { $0 + ($1 - m) * ($1 - m) } / n).squareRoot())
    return hp.map { ($0 - m) / sd }
  }
  // diferença média entre a e b transformada (convenção do SwitchAligner.cost), amostrando 1 de cada `step` pontos
  static func cost(_ a: [Float], _ b: [Float], _ s: Float, _ tx: Float, _ ty: Float, step: Int) -> Float {
    let W = Float(w), H = Float(h); var sum: Float = 0; var n: Float = 0
    let x0 = Int(W * 0.12), x1 = w - x0, y0 = Int(H * 0.12), y1 = h - y0
    var y = y0
    while y < y1 {
      let v = ((Float(y) + 0.5) / H - 0.5 - ty) / s + 0.5
      let fy = v * H - 0.5; let iy = Int(fy.rounded(.down)); let ay = fy - Float(iy)
      if iy >= 0 && iy < h - 1 {
        var x = x0
        while x < x1 {
          let u = ((Float(x) + 0.5) / W - 0.5 - tx) / s + 0.5
          let fx = u * W - 0.5; let ix = Int(fx.rounded(.down)); let ax = fx - Float(ix)
          if ix >= 0 && ix < w - 1 {
            let i = iy * w + ix
            let bv = (b[i] * (1 - ax) + b[i + 1] * ax) * (1 - ay) + (b[i + w] * (1 - ax) + b[i + w + 1] * ax) * ay
            let d = a[y * w + x] - bv; sum += d * d; n += 1
          }
          x += step
        }
      }
      y += step
    }
    return n > 60 ? sum / n : .infinity
  }
  // zoom de img relativo a ref (>1 = img mais perto) entre lo e hi, + confiança (quanto o custo sobe errando 0,6%)
  static func vsRef(_ ref: [Float], _ img: [Float], lo: Double = 0.72, hi: Double = 1.40, shift: Int = 2) -> (z: Double, conf: Float) {
    let r = vsRefFull(ref, img, lo: lo, hi: hi, shift: shift); return (r.z, r.conf)
  }
  static func vsRefFull(_ ref: [Float], _ img: [Float], lo: Double = 0.72, hi: Double = 1.40, shift: Int = 2) -> (z: Double, conf: Float, resid: Float) {
    var best = (s: Float(1), dx: Float(0), dy: Float(0), e: Float.infinity)
    func t1(_ s: Float, _ dx: Float, _ dy: Float, _ step: Int) {
      let e = cost(ref, img, s, dx / Float(w), dy / Float(h), step: step); if e < best.e { best = (s, dx, dy, e) }
    }
    let n = Int((log(hi / lo) / log(1.01)).rounded(.up))
    for i in 0...n { t1(Float(1 / (lo * pow(1.01, Double(i)))), 0, 0, 2) }
    var c = best
    for dy in -shift...shift { for dx in -shift...shift { t1(c.s, Float(dx), Float(dy), 2) } }
    c = best; best.e = cost(ref, img, c.s, c.dx / Float(w), c.dy / Float(h), step: 1)
    for si in -5...5 { for dy in -1...1 { for dx in -1...1 { t1(c.s * (1 + Float(si) * 0.002), c.dx + Float(dx) * 0.5, c.dy + Float(dy) * 0.5, 1) } } }
    c = best
    for si in -5...5 { for dy in -1...1 { for dx in -1...1 { t1(c.s * (1 + Float(si) * 0.0004), c.dx + Float(dx) * 0.25, c.dy + Float(dy) * 0.25, 1) } } }
    let e = best.e
    let ep = cost(ref, img, best.s * 1.006, best.dx / Float(w), best.dy / Float(h), step: 1)
    let em = cost(ref, img, best.s / 1.006, best.dx / Float(w), best.dy / Float(h), step: 1)
    let conf = e.isFinite && e > 0 ? ((ep + em) / 2 - e) / e : 0
    return (1 / Double(best.s), conf.isFinite ? conf : 0, e)
  }
}

// gravação das miniaturas durante a calibração (só nas janelas de medida)
final class ZoomCalibRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var on = false
  private var withFast = true
  private var fast: [(Double, [Float])] = []
  private var stab: [(Double, [Float])] = []
  var active: Bool { lock.lock(); defer { lock.unlock() }; return on }
  func begin(fast f: Bool = true) { lock.lock(); on = true; withFast = f; fast = []; stab = []; lock.unlock() }
  func end() -> (fast: [(Double, [Float])], stab: [(Double, [Float])]) { lock.lock(); defer { lock.unlock() }; on = false; let r = (fast, stab); fast = []; stab = []; return r }
  func feed(_ buffer: CVPixelBuffer, pts: Double, stabilized: Bool) {
    lock.lock(); let want = on && (stabilized || withFast); lock.unlock()
    guard want, let t = ZoomImage.thumb(buffer) else { return }
    lock.lock(); if on { if stabilized { stab.append((pts, t)) } else { fast.append((pts, t)) } }; lock.unlock()
  }
}

// ---- matemática da calibração (separada do app pra rodar no teste do build)
struct CalibWindow {
  let name: String; let stab: [(Double, [Float])]; let fast: [(Double, [Float])]; let setLog: [(Double, Double)]; let hist: [(Double, Double)]
  let shown: [(pts: Double, k: Double, kOld: Double, at: Double)]; let tFirst: Double; let tLast: Double
}
struct PairMeas { let a: Double; let b: Double; let r: Double; let conf: Float }
enum ZoomCalibMath {
  // razões medidas entre quadros vizinhos (só no trecho em que o zoom pode mudar)
  static func neighborRatios(_ frames: [(Double, [Float])], from: Double, to: Double) -> [PairMeas] {
    var out: [PairMeas] = []
    var prev: (Double, [Float])?
    for f in frames {
      defer { prev = (f.0, ZoomImage.prep(f.1)) }
      guard let p = prev, f.0 > p.0, f.0 - p.0 < 0.03, f.0 >= from, f.0 <= to else { continue }
      let m = ZoomImage.vsRef(p.1, ZoomImage.prep(f.1), lo: 0.75, hi: 1.35)
      out.append(PairMeas(a: p.0, b: f.0, r: m.z, conf: m.conf))
    }
    return out
  }
  // "tela quieta": 99% dos erros no nível do ruído da medida e nenhum do tamanho de um quadro trocado (≈1,4% num clique);
  // com centenas de pares o MAIOR erro de puro ruído já passa de 3σ, por isso o máximo tem folga maior
  static func quiet(_ res: [Double], _ floor: Double) -> Bool {
    guard !res.isEmpty else { return false }
    let a = res.map { abs($0) }.sorted()
    let p99 = a[min(a.count - 1, Int(Double(a.count) * 0.99))]
    return p99 <= max(3 * floor, 0.004) && a.last! <= max(6 * floor, 0.008)
  }
  static func huber(_ x: Double) -> Double { let a = abs(x); return a < 0.01 ? a * a : 0.01 * (2 * a - 0.01) }
  // erro médio das razões medidas × previstas (modelo = registro exato; nil = conta antiga pelo histórico da tela)
  static func lagError(_ pairs: [(PairMeas, CalibWindow)], _ fit: ZoomFit?) -> (Double, Int) {
    var e = 0.0, n = 0
    for (m, w) in pairs {
      let za: Double?, zb: Double?
      if let fit { za = ZoomLag.model(w.setLog, m.a, fit); zb = ZoomLag.model(w.setLog, m.b, fit) } else { za = ZoomLag.hist(w.hist, m.a); zb = ZoomLag.hist(w.hist, m.b) }
      guard let za, let zb, za > 0, zb > 0 else { continue }
      e += huber(log(m.r) - log(zb / za)); n += 1
    }
    return (n > 0 ? e / Double(n) : .infinity, n)
  }
  static func bestFit(_ pairs: [(PairMeas, CalibWindow)]) -> (ZoomFit, Double, Int)? { search { lagError(pairs, $0) } }
  // busca: 1) só trava (τ = 0), meio da faixa equivalente; 2) com suavização perto dela — só fica com suavização se ela
  // explica as medidas CLARAMENTE melhor (≥10%), pra não inventar suavização com ruído; 3) refino
  static func search(_ errAt: (ZoomFit) -> (Double, Int)) -> (ZoomFit, Double, Int)? {
    var c0: [(Double, Double, Int)] = []
    var lag = -0.10
    while lag <= 0.1201 { let r = errAt(ZoomFit(lag: lag, tau: 0)); if r.1 > 0 { c0.append((lag, r.0, r.1)) }; lag += 0.002 }
    guard let b0 = plateauCenter(c0) else { return nil }
    var best = (ZoomFit(lag: b0.0, tau: 0), b0.1, b0.2)
    for tau in [0.015, 0.03, 0.045, 0.06, 0.09] {
      var c: [(Double, Double, Int)] = []
      var l = b0.0 - 0.07
      while l <= b0.0 + 0.0201 { let r = errAt(ZoomFit(lag: l, tau: tau)); if r.1 > 0 { c.append((l, r.0, r.1)) }; l += 0.004 }
      // com suavização o erro varia contínuo com a trava (sem faixa equivalente): vale o mínimo
      if let m = c.min(by: { $0.1 < $1.1 }), m.1 < best.1 * (best.0.tau > 0 ? 1 : 0.9) { best = (ZoomFit(lag: m.0, tau: tau), m.1, m.2) }
    }
    if best.0.tau > 0 {
      for dl in stride(from: -0.006, through: 0.0061, by: 0.001) { for dt in [-0.01, -0.005, 0, 0.005, 0.01] {
        let f = ZoomFit(lag: best.0.lag + dl, tau: max(0.005, best.0.tau + dt)); let r = errAt(f)
        if r.1 > 0 && r.0 < best.1 { best = (f, r.0, r.1) }
      } }
    }
    return best
  }
  // várias travas dão EXATAMENTE os mesmos quadros (o valor posto só entra no próximo quadro que a trava alcança): erro
  // igual numa faixa. Escolhe o MEIO da faixa do mínimo — o mais longe das bordas, onde o jitter de entrega troca o quadro.
  static func plateauCenter(_ curve: [(Double, Double, Int)]) -> (Double, Double, Int)? {
    guard let best = curve.min(by: { $0.1 < $1.1 }), let i = curve.firstIndex(where: { $0.0 == best.0 }) else { return nil }
    let tol = best.1 * 1.02 + 1e-9
    var lo = i, hi = i
    while lo > 0 && curve[lo - 1].1 <= tol { lo -= 1 }
    while hi < curve.count - 1 && curve[hi + 1].1 <= tol { hi += 1 }
    let mid = curve[(lo + hi) / 2]
    return (mid.0, mid.1, mid.2)
  }
  // VERIFICAÇÃO em janelas que NÃO entraram no ajuste: nos pares de quadros estabilizados vizinhos, quanto a razão medida
  // na imagem foge da prevista pela trava (nova) e pela conta antiga. Parados (nenhuma prevê mudança) = ruído da medida.
  // Liga só se a nova erra bem menos que a antiga e o maior erro dela fica no nível do ruído (sem salto na tela).
  static func verify(_ ws: [CalibWindow], fit: ZoomFit) -> (ok: Bool, eNew: Double, eOld: Double, maxNew: Double, maxOld: Double, floor: Double, n: Int) {
    var rn: [Double] = [], ro: [Double] = [], still: [Double] = []
    for w in ws {
      for m in neighborRatios(w.stab, from: w.tFirst - 0.3, to: w.tLast + 0.9) where m.conf >= 0.04 {
        guard let na = ZoomLag.model(w.setLog, m.a, fit), let nb = ZoomLag.model(w.setLog, m.b, fit), let oa = ZoomLag.hist(w.hist, m.a), let ob = ZoomLag.hist(w.hist, m.b),
          na > 0, nb > 0, oa > 0, ob > 0 else { continue }
        let pn = log(nb / na), po = log(ob / oa), mr = log(m.r)
        if abs(pn) < 1e-6 && abs(po) < 1e-6 { still.append(mr) } else { rn.append(mr - pn); ro.append(mr - po) }
      }
    }
    func ms(_ v: [Double]) -> Double { v.isEmpty ? .infinity : v.reduce(0) { $0 + $1 * $1 } / Double(v.count) }
    let floor = still.count >= 5 ? ms(still).squareRoot() : 0.002
    let eN = ms(rn), eO = ms(ro)
    let mN = rn.map { abs($0) }.max() ?? .infinity, mO = ro.map { abs($0) }.max() ?? .infinity
    let ok = rn.count >= 20 && eN <= 0.7 * eO && quiet(rn, floor)
    return (ok, eN, eO, mN, mO, floor, rn.count)
  }

  // ---- APRENDIZADO NO USO NORMAL (0.7.6): cada zoom do filmmaker vira uma amostra só com as medidas (sem imagens)
  static func sample(stab: [(Double, [Float])], setLog: [(Double, Double)], hist: [(Double, Double)], tFirst: Double, tLast: Double,
                     lensAt: (Double) -> String, boundaries: [Double]) -> GestureSample {
    // fora: perto de troca de lente (o iPhone troca ~0,6 s depois e alisa a troca por ~0,8 s) e de fronteira de modo do sensor
    var changes: [Double] = []
    var prevLens: String?
    for f in stab { let l = lensAt(f.0); if let p = prevLens, p != l { changes.append(f.0) }; prevLens = l }
    func near(_ t: Double) -> Bool {
      if changes.contains(where: { t >= $0 - 0.05 && t <= $0 + 0.8 }) { return true }
      let vals = setLog.filter { $0.0 >= t - 0.7 && $0.0 <= t + 0.1 }.map { $0.1 } + [ZoomLag.at(setLog, t - 0.7) ?? 0].filter { $0 > 0 }
      guard let lo = vals.min(), let hi = vals.max() else { return false }
      return boundaries.contains { $0 > lo * 0.999 && $0 < hi * 1.001 }
    }
    let pairs = neighborRatios(stab, from: tFirst - 0.3, to: tLast + 0.9).filter { $0.conf >= 0.04 && !near($0.a) && !near($0.b) }
    let a = tFirst - 1.0, b = tLast + 1.5
    var sl = setLog.filter { $0.0 >= a - 2 && $0.0 <= b }
    if let before = setLog.last(where: { $0.0 < a - 2 }) { sl.insert(before, at: 0) }   // valor vigente antes do recorte
    return GestureSample(pairs: pairs, setLog: sl, hist: hist.filter { $0.0 >= a && $0.0 <= b }, tFirst: tFirst, tLast: tLast)
  }
  // resíduos (medido − previsto) com a trava e com a conta antiga; parados = nenhum dos dois prevê mudança
  static func residuals(_ g: GestureSample, fit: ZoomFit) -> (new: [Double], old: [Double], still: [Double]) {
    var rn: [Double] = [], ro: [Double] = [], st: [Double] = []
    for m in g.pairs {
      guard let na = ZoomLag.model(g.setLog, m.a, fit), let nb = ZoomLag.model(g.setLog, m.b, fit), let oa = ZoomLag.hist(g.hist, m.a), let ob = ZoomLag.hist(g.hist, m.b),
        na > 0, nb > 0, oa > 0, ob > 0 else { continue }
      let pn = log(nb / na), po = log(ob / oa), mr = log(m.r)
      if abs(pn) < 1e-6 && abs(po) < 1e-6 { st.append(mr) } else { rn.append(mr - pn); ro.append(mr - po) }
    }
    return (rn, ro, st)
  }
  static func bestFit(_ gs: [GestureSample]) -> (ZoomFit, Double, Int)? {
    search { f in
      var e = 0.0, n = 0
      for g in gs { for m in g.pairs {
        guard let za = ZoomLag.model(g.setLog, m.a, f), let zb = ZoomLag.model(g.setLog, m.b, f), za > 0, zb > 0 else { continue }
        e += huber(log(m.r) - log(zb / za)); n += 1
      } }
      return (n > 0 ? e / Double(n) : .infinity, n)
    }
  }
  static func moving(_ g: GestureSample) -> Int { residuals(g, fit: ZoomFit(lag: 0.02, tau: 0)).new.count }
  // decisão: validação cruzada (deixa um gesto de fora, ajusta nos outros, mede no de fora); liga só se a nova erra bem
  // menos que a antiga nos gestos de fora, o maior erro dela fica no nível do ruído e a trava é a mesma em todos
  static func decide(_ gs0: [GestureSample]) -> (fit: ZoomFit?, txt: String) {
    let gs = Array(gs0.filter { moving($0) >= 6 }.suffix(6))
    guard gs.count >= 3 else { return (nil, "gestos úteis \(gs.count)/3") }
    var rn: [Double] = [], ro: [Double] = [], st: [Double] = [], lags: [Double] = []
    for i in 0..<gs.count {
      var rest = gs; rest.remove(at: i)
      guard let f = bestFit(rest) else { continue }
      lags.append(f.0.lag + f.0.tau)   // atraso efetivo (trava + suavização) tem que bater entre as dobras
      let r = residuals(gs[i], fit: f.0); rn += r.new; ro += r.old; st += r.still
    }
    func ms(_ v: [Double]) -> Double { v.isEmpty ? .infinity : v.reduce(0) { $0 + $1 * $1 } / Double(v.count) }
    let floor = st.count >= 5 ? ms(st).squareRoot() : 0.002
    let eN = ms(rn), eO = ms(ro), mN = rn.map { abs($0) }.max() ?? .infinity, mO = ro.map { abs($0) }.max() ?? .infinity
    let spread = (lags.max() ?? 0) - (lags.min() ?? 0)
    guard let g = bestFit(gs) else { return (nil, "sem ajuste") }
    let ok = rn.count >= 30 && eN <= 0.7 * eO && quiet(rn, floor) && spread <= 0.012
    let txt = String(format: "gestos %d pares %d | %@ (dobras %+.0f…%+.0f) | erro nova %.2e antiga %.2e | maior nova %.2f%% antiga %.2f%% | ruído %.2f%%",
                     gs.count, rn.count, g.0.text, (lags.min() ?? 0) * 1000, (lags.max() ?? 0) * 1000, eN, eO, mN * 100, mO * 100, floor * 100)
    return (ok ? g.0 : nil, (ok ? "LIGA " : "ainda não ") + txt)
  }
  // vigia depois de ligada: nos gestos recentes, a trava ainda erra menos que a conta antiga?
  static func stillGood(_ gs: [GestureSample], fit: ZoomFit) -> (ok: Bool, n: Int, eNew: Double, eOld: Double) {
    var rn: [Double] = [], ro: [Double] = []
    for g in gs { let r = residuals(g, fit: fit); rn += r.new; ro += r.old }
    func ms(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0) { $0 + $1 * $1 } / Double(v.count) }
    let eN = ms(rn), eO = ms(ro)
    return (rn.count < 30 || eN <= eO, rn.count, eN, eO)
  }
}
struct GestureSample {
  let pairs: [PairMeas]
  let setLog: [(Double, Double)]
  let hist: [(Double, Double)]
  let tFirst: Double
  let tLast: Double
}

// ZOOM REAL DE CADA QUADRO MEDIDO NA SAÍDA RÁPIDA (0.7.9). Descoberta do filmmaker (08/10): com o estabilizador DESLIGADO o
// zoom para perfeito — o quadro chega na hora e a tela não precisa adivinhar nada. Com a Extrema o quadro estabilizado chega
// ~0,5 s depois e a tela amplia ele pro zoom de agora; a ampliação adivinhava o zoom de cada quadro pelo zoom REGISTRADO, que
// anda 0–35 ms fora do aplicado (varia por gesto) -> passava do ponto 7–12% (medido na tela). Aqui não se adivinha: a saída
// rápida (sem estabilização, mesmo instante de captura de cada quadro estabilizado, chega em ~40 ms) é medida NA IMAGEM
// enquanto o zoom anda (quadro contra o anterior), e o zoom real de cada instante vira uma curva. Quando o quadro
// estabilizado daquele instante chega na tela: ampliação = zoom real do quadro rápido mais novo ÷ zoom real do quadro
// mostrado — a tela anda como a câmera sem estabilizador, com a imagem estabilizada. Fora do zoom não mede nada (calor).
// Cena sem textura (noite): a medida não convence e entra o zoom registrado com o adiantamento médio (conta da 0.7.8).
final class FastZoomTracker: @unchecked Sendable {
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "cowboy.zoomtrack", qos: .userInitiated)
  private var prev: (pts: Double, z: Double)?
  // quadro de REFERÊNCIA: cada quadro novo é medido contra ele (não contra o vizinho) — o erro de medida (~0,2%) não se soma
  // quadro a quadro (44 passos num clique davam 1,2%), só a cada troca de referência (~8% de zoom: 3–5 passos num zoom)
  private var key: (pts: Double, img: [Float], acc: Double, predAcc: Double)?
  private var chain: [(Double, Double)] = []   // (pts, log do zoom real acumulado)
  private var acc = 0.0, predAcc = 0.0
  private var seg: (acc: Double, pred: Double, pts: Double)?   // início do zoom em andamento (pra ancorar no fim)
  var useKey = true   // medir contra quadro de referência (true) ou contra o vizinho (false)
  private(set) var measured = 0, guessed = 0
  private(set) var confs: [Float] = []
  private(set) var resids: [Float] = []
  func reset() { queue.async { self.prev = nil; self.key = nil; self.seg = nil; self.lock.lock(); self.chain.removeAll(); self.acc = 0; self.predAcc = 0; self.lock.unlock() } }
  var newestPTS: Double? { lock.lock(); defer { lock.unlock() }; return chain.last?.0 }
  // fila da saída rápida: só enfileira (a medida roda na fila própria, em ordem)
  func feed(pts: Double, zHist: Double, thumb: [Float]?, moving: Bool, sensor: Int = 0) { queue.async { self.step(pts: pts, zHist: zHist, thumb: thumb, moving: moving, sensor: sensor) } }
  private var keySensor = 0
  // zHist = zoom registrado previsto pro instante do quadro (com o adiantamento médio); moving = o zoom pode estar mudando
  func step(pts: Double, zHist: Double, thumb: [Float]?, moving: Bool, sensor: Int = 0) {
    // lente trocou (0.8.2): não mede entre quadros de lentes diferentes (a troca é do LensSwitchHider; medir por cima dela
    // dava ampliação errada = "volta estranha" na pinça que cruza lente)
    if sensor != keySensor { key = nil; keySensor = sensor }
    if moving && seg == nil { seg = (acc, predAcc, pts) }
    var pred = 1.0
    if let pv = prev, pts > pv.pts, zHist > 0, pv.z > 0 { pred = zHist / pv.z }
    prev = (pts, zHist)
    predAcc += log(pred)
    var next = acc + log(pred)   // sem medida: segue o registrado
    if moving, let thumb {
      let img = ZoomImage.prep(thumb)
      if let k = key, pts - k.pts < 0.45 {
        let expect = exp(predAcc - k.predAcc)                      // razão prevista contra a referência
        let lo = min(1, expect, exp(acc - k.acc)) / 1.06, hi = max(1, expect, exp(acc - k.acc)) * 1.06
        let m = ZoomImage.vsRefFull(k.img, img, lo: lo, hi: hi, shift: 4)
        confs.append(m.conf); resids.append(m.resid); if confs.count > 400 { confs.removeFirst(); resids.removeFirst() }
        if m.conf >= 0.04 && m.z > lo * 1.004 && m.z < hi / 1.004 {
          next = k.acc + log(m.z); measured += 1
          if abs(log(pred)) < 1e-6 && abs(next - acc) < 0.002 { next = acc }   // parado e dentro do ruído: parado
        } else { guessed += 1 }
        if !useKey || abs(next - k.acc) > log(1.08) || pts - k.pts > 0.3 { key = (pts, img, next, predAcc) }
      } else { key = (pts, img, next, predAcc) }
    } else if !moving { key = nil }
    acc = next
    if !moving, let sg = seg {
      seg = nil
      // FIM DO ZOOM (0.9.0): parado, o zoom real é o pedido. A medida encadeada que derivou (1–2% num zoom longo) é
      // redistribuída ao longo do zoom, proporcional ao caminho — sem isso a tela "voltava" quando o quadro parado chegava
      let meas = acc - sg.acc, d = meas - (predAcc - sg.pred)
      if abs(meas) > 0.01, abs(d) > 1e-4, abs(d) < log(1.15) {
        lock.lock()
        for i in chain.indices where chain[i].0 >= sg.pts { chain[i].1 -= d * min(1, max(0, (chain[i].1 - sg.acc) / meas)) }
        lock.unlock()
        acc -= d
      }
    }
    lock.lock(); chain.append((pts, acc)); if chain.count > 600 { chain.removeFirst(chain.count - 600) }; lock.unlock()
  }
  // zoom real do quadro rápido mais novo ÷ zoom real do quadro de horário t (nil = horário fora da curva)
  func ratio(newestOver t: Double) -> Double? {
    lock.lock(); defer { lock.unlock() }
    guard let first = chain.first, let last = chain.last, t >= first.0 - 0.02, t <= last.0 + 0.02 else { return nil }
    if t <= first.0 { return exp(last.1 - first.1) }
    if t >= last.0 { return 1 }
    var lo = 0, hi = chain.count - 1
    while hi - lo > 1 { let mid = (lo + hi) / 2; if chain[mid].0 <= t { lo = mid } else { hi = mid } }
    let a = chain[lo], b = chain[hi]
    let v = a.1 + (b.1 - a.1) * (t - a.0) / max(1e-4, b.0 - a.0)
    return exp(last.1 - v)
  }
  var counts: (Int, Int) { (measured, guessed) }
}

// ---- TROCA DE LENTE SEM PULO NA TELA E NO ARQUIVO (0.8.0) ----
// Medido na tela do aparelho (trechos da 0.7.7/0.7.8, SIFT): parado no 1× (bruto 2,0) o iPhone troca ultra→principal
// 0,5–1,4 s DEPOIS do zoom parar e o quadro estabilizado pula 2,9–5,0% de tamanho (+ um pouco de posição); na tele (5×) é a
// mesma coisa, com mais paralaxe. Perto de objeto próximo a lente chegou a ir e voltar em 133 ms (pulso de 6%). O pulo está
// no quadro do próprio iPhone (a saída rápida também pula), não na conta do zoom.
// Cada quadro traz o sensor que o fez (anexo MetadataDictionary.SensorID, nas DUAS saídas) -> a troca é marcada no quadro
// exato. A saída rápida vê a troca ~0,45 s antes de o quadro estabilizado chegar na tela/arquivo: mede o pulo ali e a
// tela/arquivo se PREPARAM, só ampliando (nunca borda): lente nova mais fechada -> os últimos 0,35 s da velha fecham devagar
// até o enquadramento da nova; mais aberta -> a nova entra no enquadramento da velha e abre devagar em 0,6 s. No primeiro
// quadro estabilizado da nova o pulo é medido de novo (é o que a tela e o arquivo mostram) e a sobra sai devagar.
// Ida-e-volta em ≤0,2 s: a tela segura o último quadro bom. Só troca com o zoom PARADO (no meio do zoom o movimento esconde).
enum LensID {
  // sensor que fez o quadro; 0 = o iPhone não disse (aí nada é corrigido)
  static func of(_ pb: CVPixelBuffer) -> Int {
    guard let md = CVBufferCopyAttachment(pb, "MetadataDictionary" as CFString, nil) as? NSDictionary else { return 0 }
    if let n = md["SensorID"] as? NSNumber, n.intValue != 0 { return n.intValue }
    switch md["PortType"] as? String {
    case "PortTypeBackSuperWide"?: return 1
    case "PortTypeBack"?: return 2
    case "PortTypeBackTelephoto"?: return 3
    case .some: return 9
    case nil: return 0
    }
  }
  // nome da lente do quadro ("ultra"/"wide"/"tele", como no LensMatch); nil = o quadro não disse (aí vale o horário)
  static func name(_ pb: CVPixelBuffer) -> String? {
    guard let md = CVBufferCopyAttachment(pb, "MetadataDictionary" as CFString, nil) as? NSDictionary else { return nil }
    switch md["PortType"] as? String {
    case "PortTypeBackSuperWide"?: return "ultra"
    case "PortTypeBack"?: return "wide"
    case "PortTypeBackTelephoto"?: return "tele"
    default: return nil
    }
  }
}

extension ZoomImage {
  // geometria da troca entre miniaturas preparadas: imagem NOVA -> enquadramento da VELHA (convenção do SwitchGeometry,
  // do aligned da tela e do shader do arquivo). Sem previsão: escala 0,86–1,18 e deslocamento ±8 × ±6 pontos; com previsão:
  // ±4% e ±3 pontos em volta dela (rápido: roda no quadro estabilizado antes de ele ir pra tela/arquivo).
  // nil = cena sem textura, resposta na borda da busca ou confiança baixa — aí não se corrige nada (nunca piora).
  // por que a medida da troca não deu (diag 0.11.7: no aparelho a rápida dizia só "não deu"): melhor ponto, confiança e se encostou na borda
  static func switchWhy(_ ref: [Float], _ img: [Float]) -> String {
    guard let r = switchGeo(ref, img, minConf: -.infinity, allowEdge: true) else { return "sem textura" }
    return String(format: "melhor %.4f %+.4f %+.4f conf %.3f%@", r.g.s, r.g.tx, r.g.ty, r.conf, switchGeo(ref, img, minConf: -.infinity) == nil ? " BORDA" : "")
  }
  static func switchGeo(_ ref: [Float], _ img: [Float], around: SwitchGeometry? = nil, minConf: Float = 0.04, allowEdge: Bool = false, wide: Bool = false, aroundR: Int = 3, aroundS: Float = 1.04) -> (g: SwitchGeometry, conf: Float, gain: Float)? {
    let W = Float(w), H = Float(h)
    var best = (s: Float(1), dx: Float(0), dy: Float(0), e: Float.infinity)
    func t1(_ s: Float, _ dx: Float, _ dy: Float, _ step: Int) {
      let e = cost(ref, img, s, dx / W, dy / H, step: step); if e < best.e { best = (s, dx, dy, e) }
    }
    let sLo: Float, sHi: Float, cx: Float, cy: Float, rx: Int, ry: Int
    if let a = around { sLo = a.s / aroundS; sHi = a.s * aroundS; cx = (a.tx * W).rounded(); cy = (a.ty * H).rounded(); rx = aroundR; ry = aroundR }
    else if wide { sLo = 0.72; sHi = 1.3; cx = 0; cy = 0; rx = 16; ry = 12 }   // 0.14.8: paralaxe de perto (12% e 5% medidos)
    else { sLo = 0.86; sHi = 1.18; cx = 0; cy = 0; rx = 8; ry = 6 }
    var s = sLo
    while s <= sHi * 1.0001 {
      for dy in -ry...ry { for dx in -rx...rx { t1(s, cx + Float(dx), cy + Float(dy), 2) } }
      s *= 1.008
    }
    var c = best; best.e = cost(ref, img, c.s, c.dx / W, c.dy / H, step: 1)
    for k in -5...5 { for dy in -2...2 { for dx in -2...2 { t1(c.s * (1 + Float(k) * 0.0016), c.dx + Float(dx) * 0.5, c.dy + Float(dy) * 0.5, 1) } } }
    c = best
    for k in -4...4 { for dy in -2...2 { for dx in -2...2 { t1(c.s * (1 + Float(k) * 0.0004), c.dx + Float(dx) * 0.125, c.dy + Float(dy) * 0.125, 1) } } }
    let e = best.e, e0 = cost(ref, img, 1, 0, 0, step: 1)
    guard e.isFinite, e > 0 else { return nil }
    let ep = cost(ref, img, best.s * 1.006, best.dx / W, best.dy / H, step: 1), em = cost(ref, img, best.s / 1.006, best.dx / W, best.dy / H, step: 1)
    let conf = ((ep + em) / 2 - e) / e
    let gain = e0.isFinite && e0 > 0 ? 1 - e / e0 : 0
    // encostou na borda da busca = o pulo de verdade está fora do alcance (não confia)
    if !allowEdge && (best.s < sLo * 1.004 || best.s > sHi / 1.004 || abs(best.dx - cx) > Float(rx) - 0.3 || abs(best.dy - cy) > Float(ry) - 0.3) { return nil }
    guard conf.isFinite, conf >= minConf else { return nil }
    return (SwitchGeometry(s: best.s, tx: best.dx / W, ty: best.dy / H, exact: true), conf, gain)
  }
}

enum SwitchPlan {
  static let spare: Float = 1.008   // o preparo fecha 0,8% a mais: sobra do estabilizado ≠ rápido sai devagar, não em degrau
  static func smooth(_ x: Double) -> Float { let c = Float(min(1, max(0, x))); return c * c * (3 - 2 * c) }
  // aplica g e depois p (mesma convenção do aligned/shader: saída(u) = fonte((u − 0,5 − t) / s + 0,5))
  static func compose(_ p: SwitchGeometry, _ g: SwitchGeometry) -> SwitchGeometry {
    SwitchGeometry(s: p.s * g.s, tx: p.tx + p.s * g.tx, ty: p.ty + p.s * g.ty, exact: true)
  }
  // nunca encolhe (borda) e o deslocamento cabe na sobra da ampliação
  static func valid(_ g: SwitchGeometry) -> SwitchGeometry {
    let s = max(1, g.s), m = (s - 1) / 2
    return SwitchGeometry(s: s, tx: min(m, max(-m, g.tx)), ty: min(m, max(-m, g.ty)), exact: true)
  }
  // preparo da lente VELHA pra troca g (nova→velha): a menor ampliação que deixa velha e nova contínuas e sem borda
  // (nova = preparo ∘ g, também ampliando com o deslocamento dentro da sobra)
  static func pre(_ g: SwitchGeometry) -> SwitchGeometry {
    let m = max(abs(g.tx), abs(g.ty)), den = 1 + g.s - 2 * m
    guard den > 0.05, g.s > 0.5 else { return SwitchGeometry(exact: true) }
    var sP = max(1, 1 / g.s, 2 / den)
    if 1 / g.s > 1.002 { sP *= spare }
    let lim = (sP - 1) / 2
    return SwitchGeometry(s: sP, tx: min(lim, max(-lim, -sP * g.tx)), ty: min(lim, max(-lim, -sP * g.ty)), exact: true)
  }
}

final class LensSwitchHider: @unchecked Sendable {
  static let preWindow = 0.35, postWindow = 0.6, flash = 0.2
  // 0.9.0: o app DESLIGA a geometria (troca com o zoom parado = dissolve curto na tela e no arquivo). O preparo ampliava
  // até ~5% antes da troca e desampliava depois, com a imagem parada = a "volta" ao estacionar (medido nos trechos da 0.8.9,
  // com deslocamento medido em confiança 0,04). Ida-e-volta rápida continua segurando o quadro.
  static var geometryOn = true
  struct Event {
    let t: Double; let from: Int; let to: Int
    let fast: SwitchGeometry?   // medido na saída rápida
    let pred: SwitchGeometry?   // previsto pro quadro estabilizado
    let pre: SwitchGeometry     // preparo da lente velha
    var stab: SwitchGeometry?   // medido no próprio quadro estabilizado
    var stabDone = false
    var step: Double = 1        // passo de zoom entre o último quadro velho e o 1º novo (troca no fim do zoom), já descontado
    var firstSeen: Double?      // pts do 1º quadro (tela/arquivo) que já via esta troca: a rampa nunca começa antes dele
    // janela do preparo: os últimos 0,35 s da lente velha, ou do 1º quadro que já sabia da troca (estabilização com pouco
    // atraso); sem tempo nenhum = sem preparo (fica como antes: nunca pior)
    var rampStart: Double { max(t - LensSwitchHider.preWindow, firstSeen ?? (t - LensSwitchHider.preWindow)) }
    var late: Bool { t - 0.017 - rampStart < 0.05 }
    var prep: SwitchGeometry { late ? SwitchGeometry(exact: true) : pre }
  }
  private let lock = NSLock()
  private var events: [Event] = []
  func reset() { lock.lock(); events.removeAll(); lock.unlock() }
  var count: Int { lock.lock(); defer { lock.unlock() }; return events.count }
  // saída rápida: trocou de sensor com o zoom parado (t = pts do 1º quadro da lente nova)
  // deslocamento abaixo do ruído da medida (~0,3% do quadro, fração de ponto) = zero: corrigir ruído só mexia a imagem
  static func quiet(_ g: SwitchGeometry?) -> SwitchGeometry? {
    g.map { SwitchGeometry(s: $0.s, tx: abs($0.tx) < 0.003 ? 0 : $0.tx, ty: abs($0.ty) < 0.003 ? 0 : $0.ty, exact: true) }
  }
  func add(t: Double, from: Int, to: Int, fast: SwitchGeometry?, pred: SwitchGeometry?, step: Double = 1) {
    let pred = Self.quiet(pred)
    let p = pred.map { SwitchPlan.pre($0) } ?? SwitchGeometry(exact: true)
    lock.lock()
    events.removeAll { $0.t < t - 4 }
    events.append(Event(t: t, from: from, to: to, fast: fast, pred: pred, pre: p, stab: nil, step: step))
    events.sort { $0.t < $1.t }
    lock.unlock()
  }
  // primeiro quadro estabilizado da lente nova chegou: tem troca esperando medida?
  func awaiting(from: Int, to: Int, at p: Double) -> Event? {
    lock.lock(); defer { lock.unlock() }
    return events.last { $0.from == from && $0.to == to && !$0.stabDone && abs($0.t - p) < 0.1 }
  }
  func stabMeasured(t: Double, g: SwitchGeometry?) {
    let g = Self.quiet(g)
    lock.lock(); if let i = events.firstIndex(where: { $0.t == t }) { events[i].stab = g; events[i].stabDone = true }; lock.unlock()
  }
  // geometria do quadro estabilizado de pts p feito pelo sensor id; hold = a tela não mostra este quadro (segura o anterior)
  func geometry(pts p: Double, sensor id: Int, file: Bool) -> (g: SwitchGeometry, hold: Bool) {
    lock.lock()
    for i in events.indices where events[i].firstSeen == nil { events[i].firstSeen = p }
    let ev = events
    lock.unlock()
    guard id != 0, !ev.isEmpty else { return (.identity, false) }
    var skip = Set<Int>(), hold = false
    if !file {
      for i in ev.indices { for j in ev.indices where j > i && ev[j].t - ev[i].t <= Self.flash && ev[j].from == ev[i].to && ev[j].to == ev[i].from {
        skip.insert(i); skip.insert(j)
        if id == ev[i].to && p >= ev[i].t - 0.001 && p < ev[j].t - 0.001 { hold = true }
      } }
    }
    if !Self.geometryOn { return (.identity, hold) }
    // com que geometria a lente nova ENTRA: preparo ∘ pulo medido, somado ao que a lente anterior ainda carregava (troca
    // logo depois de outra — no arquivo a ida-e-volta não é segurada)
    var q: [Int: SwitchGeometry] = [:]
    for i in ev.indices where !skip.contains(i) {
      var g = SwitchPlan.compose(ev[i].prep, ev[i].stab ?? ev[i].pred ?? SwitchGeometry(exact: true))
      if let j = ev.indices.last(where: { $0 < i && !skip.contains($0) && ev[$0].to == ev[i].from && ev[i].t - ev[$0].t < Self.postWindow }), let qj = q[j] {
        g = SwitchPlan.compose(qj.mix(1 - SwitchPlan.smooth((ev[i].t - ev[j].t) / Self.postWindow)), g)
      }
      q[i] = SwitchPlan.valid(g)
    }
    var out = SwitchGeometry(exact: true)
    for (i, e) in ev.enumerated() where !skip.contains(i) && abs(p - e.t) < 2 {
      if p < e.t - 0.001 {
        guard id == e.from else { continue }
        guard !e.late else { continue }
        let x = (p - e.rampStart) / (e.t - 0.017 - e.rampStart)
        if x > 0 { out = SwitchPlan.compose(out, e.pre.mix(SwitchPlan.smooth(x))) }
      } else {
        guard id == e.to, let qi = q[i] else { continue }
        let y = (p - e.t) / Self.postWindow
        guard y < 1 else { continue }
        out = SwitchPlan.compose(out, qi.mix(1 - SwitchPlan.smooth(y)))
      }
    }
    return (SwitchPlan.valid(out), hold)
  }
}

// CHEGADA ASSENTADA (0.10.11; refeita na 0.11.4). Uso real 17/10 (0.10.10, trechos da tela): depois de TODA troca de lente com o
// zoom parado a imagem "assentava" — a lente nova chega com o foco andando devagar (L 0,776→0,655 em 2 s, sem "AF procurando")
// e as lentes mudam de tamanho com o foco (respiração): 1–7% de escala em ~2 s. Foco é do iPhone (lição cara: não mexer).
// Aqui a ESCALA da chegada fica presa: cada quadro estabilizado da lente nova é medido contra o 1º dela e a respiração é desfeita
// na tela e no arquivo (mesma conta).
// 0.11.4 — o que a 0.10.11 errou no aparelho (18/10, trechos 0.11.2: 38 saltos de 0,5–1,5% por quadro = "tremendo"):
//  1. corrigia também o DESLOCAMENTO: isso é mão + Extrema, não respiração; a medida de posição se perdia (13–15% do quadro)
//     e arrastava a escala junto. Agora só ESCALA; posição medida serve só pra descartar medida ruim (>4% = outra cena).
//  2. aplicava a medida crua de cada quadro: o ruído virava tremor. Agora mediana das 5 últimas → limite de 0,18% por medida
//     (a respiração real anda 0,06–0,14%/quadro) → a tela nunca anda mais que isso fora da troca.
//  3. a sobra (pra desfazer imagem que CRESCE) subia em 0,15 s DEPOIS da troca = pulso visível nas trocas seguidas. Agora entra
//     num degrau só NO quadro da troca (o pulo da lente + o dissolve escondem). Sobra aprendida só da escala (0–8%, chave nova).
// O que sobra no fim só sai no PRÓXIMO MOVIMENTO (zoom ou giro do celular), onde não se vê. Nunca borda.
final class ArrivalAnchor: @unchecked Sendable {
  static var on = true
  static let window = 2.6          // s medindo a deriva depois da troca
  static let releaseDur = 0.35     // s: soltar no movimento seguinte
  static let maxScale: Float = 1.12
  static let defaultMargin: Float = 1.03
  static let maxStep: Float = 0.0018   // o que a escala aplicada pode andar por medida (fora da troca)
  static let maxRawJump: Float = 0.02  // medida crua que pula mais que isso da mediana = descartada
  static let maxShift: Float = 0.04    // deslocamento medido acima disso = a medida pegou outra coisa
  private let lock = NSLock()
  private(set) var sensor = 0
  private var from = 0
  private var switchP = 0.0
  private var refP: Double?
  private var ref: [Float]?
  private var margin: Float = 1
  private var lastG: SwitchGeometry?       // última medida aceita (centro da busca)
  private var raw: [Float] = []            // escalas cruas aceitas (mediana)
  private var sf: Float = 1                // escala filtrada (a aplicada, × sobra)
  private var samples: [(p: Double, s: Float)] = []
  private var releaseP: Double?
  private var held: Float = 1
  private var measuring = false
  private var need: Float = 1
  private var stats = (n: 0, bad: 0, lo: Float(1), hi: Float(1), shift: Float(0))
  var onDone: (([String: String]) -> Void)?
  var marginFor: (Int, Int) -> Float? = { a, b in ArrivalMemory.margin(from: a, to: b) }
  var learn: (Int, Int, Float) -> Void = { a, b, n in ArrivalMemory.record(from: a, to: b, need: n) }
  func reset() { lock.lock(); sensor = 0; ref = nil; refP = nil; samples.removeAll(); raw.removeAll(); releaseP = nil; measuring = false; held = 1; lock.unlock() }
  // cada quadro estabilizado (antes da tela e do arquivo). still = zoom do conteúdo parado; moving = zoom andando ou celular
  // girando. Devolve true se este quadro deve ser medido (aí o chamador manda a miniatura em `measure`).
  func frame(pts p: Double, sensor id: Int, prev: Int, still: Bool, moving: Bool) -> Bool {
    guard Self.on, id != 0 else { return false }
    lock.lock(); defer { lock.unlock() }
    if prev != 0, prev != id {
      // troca nova: o que a anterior ainda segurava some junto com o pulo desta (degrau escondido pela troca)
      finishLocked(p)
      sensor = id; from = prev; switchP = p; ref = nil; refP = nil; lastG = nil; raw.removeAll(); sf = 1; samples.removeAll(); releaseP = nil; held = 1
      margin = min(Self.maxScale, max(1, marginFor(prev, id) ?? Self.defaultMargin)); need = 1
      stats = (0, 0, 1, 1, 0); measuring = still
      return still
    }
    guard id == sensor else { return false }
    if releaseP == nil && moving && p > switchP + 0.05 {
      finishLocked(p)
      held = scaleLocked(p); releaseP = p
      return false
    }
    if refP == nil && still && releaseP == nil && p - switchP < 0.5 { return true }   // troca no meio do zoom: chegada = 1º quadro parado
    guard refP != nil, releaseP == nil, measuring, still, p - switchP < Self.window else {
      if refP != nil, measuring, p - switchP >= Self.window { finishLocked(p) }
      return false
    }
    return true
  }
  // miniatura preparada (ZoomImage.prep) do quadro p; roda fora da fila dos quadros (≤1 em voo — o chamador garante)
  func measure(pts p: Double, prepped img: [Float]) {
    lock.lock()
    // quadro de ANTES desta troca (medida que estava em voo quando a lente trocou) nunca vira referência nem medida da nova
    guard releaseP == nil, sensor != 0, p >= switchP - 0.001 else { lock.unlock(); return }
    if ref == nil { ref = img; refP = p; measuring = true; samples.append((p, 1)); lastG = SwitchGeometry(exact: true); lock.unlock(); return }
    let r = ref!, around = lastG ?? SwitchGeometry(exact: true)
    lock.unlock()
    let m = ZoomImage.switchGeo(r, img, around: around)
    lock.lock(); defer { lock.unlock() }
    guard releaseP == nil, ref != nil, p >= switchP - 0.001 else { return }
    stats.n += 1
    let med = Self.median(raw) ?? 1
    guard let g = m?.g, (m?.conf ?? 0) >= 0.05, abs(g.tx) <= Self.maxShift, abs(g.ty) <= Self.maxShift, abs(g.s / med - 1) <= Self.maxRawJump else { stats.bad += 1; return }
    lastG = g
    raw.append(g.s); if raw.count > 5 { raw.removeFirst(raw.count - 5) }
    let target = Self.median(raw) ?? g.s
    // suave: anda 30% do caminho por medida (ruído ÷3), nada abaixo de 0,04% (sem tremidinha), nunca mais que maxStep
    let d = target - sf
    if abs(d) > 0.0004 { sf += max(-Self.maxStep, min(Self.maxStep, d * 0.3)) }
    samples.append((p, sf)); if samples.count > 240 { samples.removeFirst(samples.count - 240) }
    need = max(need, 1 / max(0.5, sf))
    stats.lo = min(stats.lo, sf); stats.hi = max(stats.hi, sf); stats.shift = max(stats.shift, abs(g.tx), abs(g.ty))
  }
  static func median(_ x: [Float]) -> Float? { guard !x.isEmpty else { return nil }; let s = x.sorted(); return s[s.count / 2] }
  private func finishLocked(_ p: Double) {
    guard measuring, sensor != 0 else { return }
    measuring = false
    if stats.n >= 8 && stats.bad * 3 < stats.n { learn(from, sensor, need) }
    let info: [String: String] = ["etapa": "chegada", "de": "\(from)", "para": "\(sensor)", "sobra": String(format: "%.4f", margin),
      "precisou": String(format: "%.4f", need), "deriva": String(format: "%.4f..%.4f desl %.4f", stats.lo, stats.hi, stats.shift),
      "medidos": "\(stats.n)", "ruins": "\(stats.bad)", "ms": String(format: "%.0f", (p - switchP) * 1000), "versao": "2"]
    let cb = onDone
    DispatchQueue.global(qos: .utility).async { cb?(info) }
  }
  // geometria do quadro estabilizado p da lente `id` (tela e arquivo): só escala, no centro
  func geometry(pts p: Double, sensor id: Int) -> SwitchGeometry {
    guard Self.on, id != 0 else { return .identity }
    lock.lock(); defer { lock.unlock() }
    guard id == sensor, p >= switchP - 0.001 else { return .identity }
    let s = scaleLocked(p)
    return abs(s - 1) < 0.0005 ? .identity : SwitchGeometry(s: s, tx: 0, ty: 0, exact: true)
  }
  private func scaleLocked(_ p: Double) -> Float {
    if let rp = releaseP, p >= rp - 0.001 {
      let x = (p - rp) / Self.releaseDur
      return x >= 1 ? 1 : 1 + (held - 1) * (1 - SwitchPlan.smooth(x))
    }
    let s = samples.last(where: { $0.p <= p + 0.001 })?.s ?? 1
    return min(Self.maxScale, max(1, margin * s))
  }
}

// quanta sobra cada par de lentes precisou pra segurar a chegada (só escala; mediana das últimas 7 × 1,005). Chave nova na
// 0.11.4: as medidas da 0.10.11 (com o deslocamento perdido) pediam até 1,44.
enum ArrivalMemory {
  static func key(_ a: Int, _ b: Int) -> String { "arr2_\(a)_\(b)" }
  static func record(from a: Int, to b: Int, need: Float) {
    let d = UserDefaults.standard
    var s = d.array(forKey: key(a, b)) as? [Double] ?? []; s.append(Double(min(need, 1.08))); if s.count > 7 { s.removeFirst(s.count - 7) }
    d.set(s, forKey: key(a, b))
  }
  static func margin(from a: Int, to b: Int) -> Float? {
    let s = UserDefaults.standard.array(forKey: key(a, b)) as? [Double] ?? []
    guard s.count >= 2 else { return nil }
    return Float(min(1.08, (SwitchMemory.median(s) ?? 1) * 1.005))
  }
}

// o que a troca de cada par de sensores costuma fazer (aprende sozinho no uso): escala medida no quadro estabilizado e a
// razão estabilizado ÷ rápido (o corte da estabilização pode ser diferente em cada lente)
enum SwitchMemory {
  static func key(_ a: Int, _ b: Int) -> String { "lsw1_\(a)_\(b)" }
  static func median(_ x: [Double]) -> Double? { guard !x.isEmpty else { return nil }; let s = x.sorted(); return s[s.count / 2] }
  static func record(from a: Int, to b: Int, stab: Float, fast: Float?) {
    let d = UserDefaults.standard
    var s = d.array(forKey: key(a, b)) as? [Double] ?? []; s.append(Double(stab)); if s.count > 7 { s.removeFirst(s.count - 7) }
    d.set(s, forKey: key(a, b))
    if let fast, fast > 0 {
      var r = d.array(forKey: key(a, b) + "r") as? [Double] ?? []; r.append(Double(stab / fast)); if r.count > 7 { r.removeFirst(r.count - 7) }
      d.set(r, forKey: key(a, b) + "r")
    }
  }
  static func scale(from a: Int, to b: Int) -> Float? { median(UserDefaults.standard.array(forKey: key(a, b)) as? [Double] ?? []).map { Float($0) } }
  static func ratio(from a: Int, to b: Int) -> Float {
    Float(min(1.05, max(0.95, median(UserDefaults.standard.array(forKey: key(a, b) + "r") as? [Double] ?? []) ?? 1)))
  }
}

// ---- TROCA ENQUADRADA (0.11.7) ----
// Uso real 19/10 (0.11.6, 3 trechos da tela das 22:08, SIFT quadro a quadro): no clique 1×→2× e no 5× o iPhone troca ultra→principal
// ~80–100 ms DEPOIS de o zoom chegar; a lente nova entra 4,0–4,8% maior e 2,4–6,5% deslocada, e o estabilizador ainda escorrega mais
// 1,3–2,5% em ~0,35 s. Desde a 0.9.0 a geometria da troca estava desligada (só dissolve): o dissolve cruzava duas imagens desalinhadas
// = "na chegada a câmera muda e a posição distorce". A medida do pulo funciona nesses quadros (escala 0,956, deslocamento 2,2–3,8%,
// confiança 0,06–0,19); o que faltava era usar. E a saída rápida vê a troca ~0,5 s ANTES de a tela mostrar o próprio zoom do clique.
// Então:
//  1. PREPARO DENTRO DO MOVIMENTO: a lente velha ganha a escala + posição que a nova vai ter proporcional ao PROGRESSO do zoom (não
//     por tempo, como a 0.8.0): o zoom pousa direto onde a lente nova vai estar e nada anda com a imagem parada.
//  2. ENTRADA MEDIDA: cada quadro estabilizado da lente nova é medido contra o ÚLTIMO da velha (antes de ir pra tela e pro arquivo) e
//     entra exatamente no enquadramento dela — escala e POSIÇÃO, inclusive o escorregão do estabilizador (posição por 0,8 s; escala
//     — respiração do foco — até 2,6 s, filtrada como a chegada assentada).
//  3. FOLGA: a ampliação extra pra caber o escorregão sem borda (aprendida por par) entra junto no preparo, escondida no movimento.
//     Tudo fica parado até o PRÓXIMO zoom, onde solta em 0,35 s (sempre antes da troca seguinte).
// Sem movimento pra esconder (troca com o zoom parado há mais de 0,35 s), estabilização sem atraso (tarde pra preparar) ou sem medida
// nem previsão aprendida: não faz nada (fica como na 0.11.6). Nunca borda: tudo só amplia e o deslocamento cabe na sobra.

// movimento do zoom do conteúdo que terminou logo antes da troca (pts do quadro; z = zoom do aparelho)
struct ZoomMotion {
  let curve: [(p: Double, z: Double)]
  var p0: Double { curve.first?.p ?? 0 }
  var p1: Double { curve.last?.p ?? 0 }
  // 0 no começo do movimento, 1 no fim (em log do zoom: anda junto com o que a tela mostra)
  func progress(_ p: Double) -> Double {
    guard let a = curve.first, let b = curve.last, a.z > 0, b.z > 0, abs(log(b.z / a.z)) > 1e-6 else { return p >= p1 ? 1 : 0 }
    if p <= a.p { return 0 }
    if p >= b.p { return 1 }
    var z = b.z
    for i in 1..<curve.count where curve[i].p >= p {
      let c0 = curve[i - 1], c1 = curve[i], k = (p - c0.p) / max(1e-6, c1.p - c0.p)
      z = c0.z + (c1.z - c0.z) * k; break
    }
    return min(1, max(0, log(z / a.z) / log(b.z / a.z)))
  }
}

extension ZoomImage {
  // seguir a geometria quadro a quadro (troca enquadrada): busca curta em volta da anterior + refinamento parabólico (sem degrau de
  // 1/8 de ponto = 0,13% da largura, que viraria tremidinha). nil = encostou na borda da busca (andou mais que um quadro anda) ou
  // confiança baixa
  static func trackGeo(_ ref: [Float], _ img: [Float], around a: SwitchGeometry, ds: Float = 0.006, dp: Float = 1.5) -> (g: SwitchGeometry, conf: Float)? {
    let W = Float(w), H = Float(h)
    var best = (s: a.s, dx: a.tx * W, dy: a.ty * H, e: Float.infinity)
    func e(_ s: Float, _ dx: Float, _ dy: Float, _ step: Int) -> Float { cost(ref, img, s, dx / W, dy / H, step: step) }
    func t1(_ s: Float, _ dx: Float, _ dy: Float, _ step: Int) { let v = e(s, dx, dy, step); if v < best.e { best = (s, dx, dy, v) } }
    let c0 = best
    let ns = Int((ds / 0.0015).rounded()), np = Int((dp / 0.5).rounded())
    for k in -ns...ns { for y in -np...np { for x in -np...np { t1(c0.s * (1 + Float(k) * 0.0015), c0.dx + Float(x) * 0.5, c0.dy + Float(y) * 0.5, 2) } } }
    let coarse = best
    if abs(coarse.s / c0.s - 1) > ds - 0.0008 || abs(coarse.dx - c0.dx) > dp - 0.25 || abs(coarse.dy - c0.dy) > dp - 0.25 { return nil }
    best.e = e(coarse.s, coarse.dx, coarse.dy, 1)
    for k in -1...1 { for y in -2...2 { for x in -2...2 { t1(coarse.s * (1 + Float(k) * 0.0006), coarse.dx + Float(x) * 0.125, coarse.dy + Float(y) * 0.125, 1) } } }
    var c = best
    // parábola em cada eixo (passo h) em volta do melhor ponto da grade
    func para(_ em: Float, _ e0: Float, _ ep: Float, _ h: Float) -> Float {
      let d = em - 2 * e0 + ep
      guard d > 1e-9 else { return 0 }
      return min(h, max(-h, h * (em - ep) / (2 * d)))
    }
    let hp: Float = 0.0625, hs: Float = 0.0004
    let ddx = para(e(c.s, c.dx - hp, c.dy, 1), c.e, e(c.s, c.dx + hp, c.dy, 1), hp)
    let ddy = para(e(c.s, c.dx, c.dy - hp, 1), c.e, e(c.s, c.dx, c.dy + hp, 1), hp)
    let dds = para(e(c.s * (1 - hs), c.dx, c.dy, 1), c.e, e(c.s * (1 + hs), c.dx, c.dy, 1), hs)
    c.dx += ddx; c.dy += ddy; c.s *= 1 + dds
    let e0 = e(c.s, c.dx, c.dy, 1)
    guard e0.isFinite, e0 > 0 else { return nil }
    let conf = ((e(c.s * 1.006, c.dx, c.dy, 1) + e(c.s / 1.006, c.dx, c.dy, 1)) / 2 - e0) / e0
    guard conf.isFinite, conf >= 0.03 else { return nil }
    return (SwitchGeometry(s: c.s, tx: c.dx / W, ty: c.dy / H, exact: true), conf)
  }
}

final class FrameLock: @unchecked Sendable {
  static var on = true
  static let maxGap = 0.35          // s: troca até isso depois de o zoom parar = dá pra esconder no movimento
  static let minMove = 0.15         // log do zoom: o movimento tem que ser bem maior que o preparo
  static let maxPrep: Float = 1.18
  static let posWindow = 0.8, scaleWindow = 2.6, releaseDur = 0.35, flash = 0.2
  static let maxShiftStep: Float = 0.012   // fração do quadro que a posição pode andar entre duas medidas (o escorregão anda ~0,3%)
  // TROCA ESPERADA (0.11.10): no clique pra tele o iPhone troca ~0,5 s DEPOIS de o zoom parar (medido 29/10, 0,5→5): tarde pra
  // esconder o preparo e a tele entrava 2–3% fora de esquadro. O clique avisa no fim do movimento; o preparo (folga pra posição
  // desconhecida — muda com a distância, paralaxe) entra DENTRO do zoom e fica parado até a troca chegar, aí a lente nova entra
  // medida contra a velha. Sem troca: o próximo zoom solta escondido nele.
  static let expectRoom: Float = 0.035
  enum Need { case none, ref, measure }
  struct Event {
    var t: Double; let from: Int; var to: Int
    var pred: SwitchGeometry        // pulo previsto (nova → velha, quadro estabilizado): o da saída rápida = o pulo INTEIRO
    var aim: SwitchGeometry         // meio do caminho esperado (o estabilizado mostra parte na hora e escorrega o resto)
    var plan: SwitchGeometry        // preparo completo da lente velha
    let motion: ZoomMotion
    var room: Float
    var firstSeen: Double?
    var dead = false
    var ref: [Float]?
    var m: SwitchGeometry?          // última medida aceita
    var mFirst: SwitchGeometry?
    var tF = (x: Float(0), y: Float(0))
    var sRaw: [Float] = []
    var sF: Float = 1
    var track: [(p: Double, g: SwitchGeometry)] = []
    var n = 0, bad = 0, badRun = 0
    var glide: Float = 0
    var releaseP: Double?, releaseEnd: Double?
    var held = SwitchGeometry(exact: true)
    var done = false
    var lastP = 0.0
    var pending = false             // troca esperada (clique), ainda não aconteceu: só o preparo da velha
    var dropP: Double?              // esperada que não veio: soltando no próximo zoom
  }
  private let lock = NSLock()
  private var events: [Event] = []
  private var screenP = -Double.infinity   // último quadro estabilizado que já pediu geometria (onde a tela está)
  var onDone: (([String: String]) -> Void)?
  var learn: (Int, Int, _ first: SwitchGeometry, _ final: SwitchGeometry, _ pred: SwitchGeometry) -> Void = { a, b, f, l, p in LockMemory.record(from: a, to: b, first: f, final: l, pred: p) }
  static let defaultCenter: Float = 0.75   // 19/10: o estabilizado mostrou 53–70% do pulo na hora e escorregou o resto
  // folga padrão (sem nada aprendido): cobre de ~45% a 105% do deslocamento previsto em volta do centro
  static func defaultRoom(_ pred: SwitchGeometry) -> Float { max(0.006, 0.004 + 0.27 * max(abs(pred.tx), abs(pred.ty))) }
  func reset() { lock.lock(); events.removeAll(); lock.unlock() }

  // movimento de zoom que terminou ≤ maxGap antes da troca, no histórico (hora do pedido, zoom); o conteúdo do quadro p tem o zoom
  // pedido em p + lead
  static func findMotion(_ hist: [(Double, Double)], switchAt t: Double, lead: Double) -> ZoomMotion? {
    let h = hist.map { (p: $0.0 - lead, z: $0.1) }.filter { $0.z > 0 }
    guard h.count >= 3 else { return nil }
    var end = -1
    var i = h.count - 1
    while i >= 1 {
      if h[i].p <= t + 0.001 && abs(log(h[i].z / h[i - 1].z)) > 1e-4 { end = i; break }
      i -= 1
    }
    guard end > 0, t - h[end].p <= maxGap else { return nil }
    let dir: Double = h[end].z > h[end - 1].z ? 1 : -1
    var start = end - 1
    while start > 0 && h[start].p - h[start - 1].p < 0.1 && log(h[start].z / h[start - 1].z) * dir > 1e-5 { start -= 1 }
    let curve = Array(h[start...end])
    guard abs(log(curve.last!.z / curve.first!.z)) >= minMove else { return nil }
    return ZoomMotion(curve: curve)
  }
  // preparo P da lente velha pro pulo g (nova → velha): a lente nova entra com C = P∘g sem borda e com folga `room` (fração do quadro)
  // pro escorregão; P desloca a velha pro enquadramento da nova (C sem deslocamento) até onde a sobra deixa. nil = pulo fora da faixa
  static func plan(_ g: SwitchGeometry, room: Float) -> SwitchGeometry? {
    let m = max(abs(g.tx), abs(g.ty)), den = (1 + g.s) / 2 - m - room
    guard g.s > 0.75, g.s < 1.33, den > 0.6, g.s - 2 * room > 0.6 else { return nil }
    let sP = max(1, 1 / den, (1 + 2 * room) / g.s)
    guard sP <= maxPrep else { return nil }
    func axis(_ t: Float) -> Float {
      let a = (sP - 1) / 2, b = (sP * g.s - 1) / 2 - sP * room, want = -sP * t
      let lo = max(-a, want - b), hi = min(a, want + b)
      return lo <= hi ? min(hi, max(lo, want)) : min(a, max(-a, want))
    }
    return SwitchGeometry(s: sP, tx: axis(g.tx), ty: axis(g.ty), exact: true)
  }

  // clique terminando onde a lente deve trocar (saída rápida, fim do movimento): preparo da lente `from` dentro do movimento, sem
  // saber ainda a posição (guess = escala esperada; a folga cobre a posição). Devolve o que fez (diag)
  @discardableResult func expect(from: Int, to: Int, guess: SwitchGeometry?, motion: ZoomMotion, room: Float = FrameLock.expectRoom) -> String {
    guard Self.on else { return "desligada" }
    lock.lock(); defer { lock.unlock() }
    events.removeAll { $0.pending && $0.dropP != nil }
    guard !events.contains(where: { $0.pending && !$0.dead }) else { return "já esperando" }
    let s = guess.map { min(1.1, max(0.92, $0.s)) } ?? 1
    let aim = SwitchGeometry(s: s, tx: 0, ty: 0, exact: true)
    guard let plan = Self.plan(aim, room: room) else { return "pulo fora da faixa" }
    var e = Event(t: motion.p1, from: from, to: to, pred: aim, aim: aim, plan: plan, motion: motion, room: room)
    e.pending = true
    events.append(e)
    events.sort { $0.t < $1.t }
    return String(format: "preparo %.4f no zoom, esperando a troca (%.0f ms de movimento)", plan.s, (motion.p1 - motion.p0) * 1000)
  }
  // saída rápida: troca de `from` pra `to` no pts t, com o pulo previsto pro quadro estabilizado e o movimento que acabou antes dela.
  // Devolve o que fez (diag).
  // center = fração do deslocamento previsto onde mirar; room ≤ 0 = folga padrão
  @discardableResult func add(t: Double, from: Int, to: Int, pred: SwitchGeometry?, motion: ZoomMotion?, room: Float = 0, center: Float = FrameLock.defaultCenter) -> String {
    guard Self.on else { return "desligada" }
    lock.lock(); defer { lock.unlock() }
    events.removeAll { !$0.pending && $0.t < t - 8 }
    // troca esperada pelo clique: o preparo já está na tela (dentro do movimento); a lente nova entra medida contra a velha
    if let j = events.lastIndex(where: { $0.pending && !$0.dead && $0.dropP == nil && $0.from == from }) {
      if events[j].firstSeen != nil && Self.prepAmount(events[j], t) <= 0 { events[j].dead = true }   // a tela não mostrou o preparo
      else {
        for k in events.indices where k != j && events[k].to == from && !events[k].dead { events[k].releaseEnd = t - 0.017 }
        let p = pred ?? events[j].pred
        let c = min(1.2, max(0.3, center))
        // troca no tempo de sempre (fim do movimento) e a tela ainda no movimento: o preparo passa a ser o da MEDIDA (o resto do
        // movimento esconde a diferença); tarde = fica a folga que já está na tela
        let rm = min(0.03, max(0.006, room > 0 ? room : Self.defaultRoom(p)))
        if motion != nil, screenP < events[j].motion.p1 - 0.03, let np = Self.plan(SwitchGeometry(s: p.s, tx: p.tx * c, ty: p.ty * c, exact: true), room: rm) {
          events[j].plan = np; events[j].room = rm
        }
        events[j].pending = false; events[j].t = t; events[j].to = to; events[j].pred = p
        events[j].aim = SwitchGeometry(s: p.s, tx: p.tx * c, ty: p.ty * c, exact: true)
        let e = events[j]
        events.sort { $0.t < $1.t }
        return String(format: "esperada: preparo %.4f %+.4f %+.4f já no zoom (%.0f ms depois de parar)", e.plan.s, e.plan.tx, e.plan.ty, (t - e.motion.p1) * 1000)
      }
    }
    // a anterior (que deu a lente velha desta) termina de soltar antes desta troca
    for k in events.indices where events[k].to == from && !events[k].dead { events[k].releaseEnd = t - 0.017 }
    // ida-e-volta rápida (objeto perto): as duas saem — a tela segura o quadro (LensSwitchHider)
    if let j = events.lastIndex(where: { !$0.dead && $0.from == to && $0.to == from && t - $0.t <= Self.flash }) { events[j].dead = true; return "ida-e-volta" }
    guard let pred else { return "sem medida nem previsão" }
    guard let motion else { return "sem movimento pra esconder" }
    let room = min(0.03, max(0.006, room > 0 ? room : Self.defaultRoom(pred)))
    let c = min(1.2, max(0.3, center))
    let aim = SwitchGeometry(s: pred.s, tx: pred.tx * c, ty: pred.ty * c, exact: true)
    guard let plan = Self.plan(aim, room: room) else { return "pulo fora da faixa" }
    events.append(Event(t: t, from: from, to: to, pred: pred, aim: aim, plan: plan, motion: motion, room: room))
    events.sort { $0.t < $1.t }
    return String(format: "preparo %.4f %+.4f %+.4f no zoom (%.0f ms, termina %.0f ms antes)", plan.s, plan.tx, plan.ty, (motion.p1 - motion.p0) * 1000, (t - motion.p1) * 1000)
  }
  // quanto do preparo o quadro p da lente velha leva: progresso do zoom, a partir do que a tela já mostrava quando soube da troca
  private static func prepAmount(_ e: Event, _ p: Double) -> Float {
    guard let fs = e.firstSeen else { return 0 }
    let x0 = e.motion.progress(fs)
    guard x0 < 0.5 else { return 0 }   // tarde: a tela já mostrou boa parte do movimento sem preparo
    return Float(max(0, (e.motion.progress(p) - x0) / (1 - x0)))
  }
  private static func applied(_ e: Event) -> SwitchGeometry { e.plan.mix(prepAmount(e, e.t - 0.0005)) }
  // geometria da lente nova sem a soltura: a última medida até p, senão a previsão
  private static func composite(_ e: Event, _ p: Double) -> SwitchGeometry {
    if let g = e.track.last(where: { $0.p <= p + 0.001 })?.g { return g }
    return SwitchPlan.valid(SwitchPlan.compose(applied(e), e.aim))
  }
  private static func newGeo(_ e: Event, _ p: Double) -> SwitchGeometry {
    if let rp = e.releaseP, p >= rp - 0.001 {
      var dur = releaseDur
      if let end = e.releaseEnd { dur = min(dur, max(0.05, end - rp)) }
      let x = (p - rp) / dur
      return x >= 1 ? SwitchGeometry(exact: true) : e.held.mix(1 - SwitchPlan.smooth(x))
    }
    return composite(e, p)
  }
  // a troca da lente `id` em p é desta classe? (aí a chegada assentada não mexe nela)
  func owns(sensor id: Int, pts p: Double) -> Bool {
    lock.lock(); defer { lock.unlock() }
    return events.contains { !$0.dead && !$0.pending && $0.to == id && p >= $0.t - 0.001 && p - $0.t < 30 }
  }
  // cada quadro estabilizado, antes da tela e do arquivo. moving = zoom do conteúdo andando ou celular girando
  func frame(pts p: Double, sensor id: Int, prev: Int, moving: Bool, zooming: Bool) -> Need {
    guard Self.on, id != 0 else { return .none }
    lock.lock(); defer { lock.unlock() }
    // esperada que não veio: o próximo zoom solta o preparo (escondido nele)
    for k in events.indices where events[k].pending && !events[k].dead && events[k].dropP == nil && events[k].from == id && zooming && p > events[k].motion.p1 + 0.1 {
      events[k].dropP = p
    }
    guard let i = events.lastIndex(where: { !$0.dead && !$0.pending && $0.to == id && p >= $0.t - 0.001 && p - $0.t < 30 }) else { return .none }
    if events[i].releaseP != nil { return .none }
    // o próximo zoom solta (escondido nele); o giro só para de medir (a ampliação parada não aparece andando com o celular)
    if zooming && p > events[i].t + 0.05 { events[i].held = Self.composite(events[i], p); events[i].releaseP = p; finishLocked(i, p); return .none }
    if events[i].done { return .none }
    if moving && p > events[i].t + 0.05 { finishLocked(i, p); return .none }
    if events[i].ref == nil {
      if prev == events[i].from && abs(p - events[i].t) < 0.1 { return .ref }
      finishLocked(i, p); return .none   // a troca chegou na tela antes de a rápida avisar: fica a previsão
    }
    guard events[i].badRun < 6 else { finishLocked(i, p); return .none }
    let age = p - events[i].t
    if age < Self.posWindow { return .measure }
    if age < Self.scaleWindow { let n = Int((age * 60).rounded()); return n % 2 == 0 ? .measure : .none }
    finishLocked(i, p); return .none
  }
  // 1º quadro da lente nova: referência = último quadro estabilizado da velha; mede em volta da previsão (síncrono, ~10 ms, só na troca)
  func begin(pts p: Double, sensor id: Int, ref: [Float], img: [Float]) {
    lock.lock()
    guard let i = events.lastIndex(where: { !$0.dead && !$0.pending && $0.to == id && abs(p - $0.t) < 0.1 && $0.ref == nil }) else { lock.unlock(); return }
    events[i].ref = ref
    let aim = events[i].aim
    lock.unlock()
    var m = ZoomImage.switchGeo(ref, img, around: aim).map { $0.g }
    if let g = m { m = ZoomImage.trackGeo(ref, img, around: g, ds: 0.003, dp: 1.0)?.g ?? g }
    lock.lock(); defer { lock.unlock() }
    guard let j = events.lastIndex(where: { !$0.dead && $0.to == id && $0.ref != nil && abs(p - $0.t) < 0.1 }) else { return }
    events[j].n += 1
    guard let g = m else { events[j].bad += 1; events[j].badRun = 6; return }   // sem a 1ª medida não se segue nada: fica a previsão
    events[j].m = g; events[j].mFirst = g
    events[j].tF = (g.tx, g.ty); events[j].sF = g.s; events[j].sRaw = [g.s]
    appendLocked(j, p)
  }
  // quadros seguintes da lente nova: contra a MESMA referência, em volta da medida anterior (síncrono, ~3 ms)
  func measure(pts p: Double, sensor id: Int, img: [Float]) {
    lock.lock()
    guard let i = events.lastIndex(where: { !$0.dead && !$0.pending && $0.to == id && $0.ref != nil && p >= $0.t && $0.releaseP == nil && !$0.done }),
          let ref = events[i].ref, let around = events[i].m else { lock.unlock(); return }
    let t = events[i].t
    lock.unlock()
    let r = ZoomImage.trackGeo(ref, img, around: around)
    lock.lock(); defer { lock.unlock() }
    guard let j = events.lastIndex(where: { $0.t == t && !$0.dead }), events[j].releaseP == nil else { return }
    events[j].n += 1
    guard let g = r?.g, abs(g.s / around.s - 1) <= 0.006, abs(g.tx - around.tx) <= Self.maxShiftStep, abs(g.ty - around.ty) <= Self.maxShiftStep else {
      events[j].bad += 1; events[j].badRun += 1; return
    }
    events[j].badRun = 0
    events[j].m = g
    // posição: segue a medida (o escorregão anda ~0,3% por quadro), sem mexer abaixo de 0,06% (tremidinha); só na janela de posição
    if p - t < Self.posWindow {
      if abs(g.tx - events[j].tF.x) > 0.0006 { events[j].tF.x = g.tx }
      if abs(g.ty - events[j].tF.y) > 0.0006 { events[j].tF.y = g.ty }
      if let f = events[j].mFirst { events[j].glide = max(events[j].glide, abs(g.tx - f.tx), abs(g.ty - f.ty)) }
    }
    // escala: como a chegada assentada (mediana das 5 últimas, 30% do caminho, nada abaixo de 0,04%, no máximo 0,18% por medida)
    events[j].sRaw.append(g.s); if events[j].sRaw.count > 5 { events[j].sRaw.removeFirst(events[j].sRaw.count - 5) }
    let target = ArrivalAnchor.median(events[j].sRaw) ?? g.s, d = target - events[j].sF
    if abs(d) > 0.0004 { events[j].sF += max(-ArrivalAnchor.maxStep, min(ArrivalAnchor.maxStep, d * 0.3)) }
    appendLocked(j, p)
  }
  private func appendLocked(_ j: Int, _ p: Double) {
    let e = events[j]
    let g = SwitchPlan.valid(SwitchPlan.compose(Self.applied(e), SwitchGeometry(s: e.sF, tx: e.tF.x, ty: e.tF.y, exact: true)))
    events[j].track.append((p, g)); if events[j].track.count > 200 { events[j].track.removeFirst(events[j].track.count - 200) }
    events[j].lastP = p
  }
  private func finishLocked(_ i: Int, _ p: Double) {
    guard !events[i].done else { return }
    events[i].done = true
    let e = events[i]
    if let f = e.mFirst, e.n >= 8, e.bad * 3 < e.n { learn(e.from, e.to, f, SwitchGeometry(s: e.sF, tx: e.tF.x, ty: e.tF.y, exact: true), e.pred) }
    func tx(_ g: SwitchGeometry?) -> String { g.map { String(format: "%.4f %+.4f %+.4f", $0.s, $0.tx, $0.ty) } ?? "nada" }
    let info: [String: String] = ["etapa": "enquadrada", "de": "\(e.from)", "para": "\(e.to)", "previsto": tx(e.pred), "mira": tx(e.aim), "preparo": tx(e.plan),
      "mostrado": String(format: "%.2f", Self.prepAmount(e, e.t - 0.0005)), "primeira": tx(e.mFirst), "final": tx(e.m),
      "escorregou": String(format: "%.4f", e.glide), "folga": String(format: "%.4f", e.room), "entrou": tx(e.track.first?.g),
      "medidos": "\(e.n)", "ruins": "\(e.bad)", "ms": String(format: "%.0f", (p - e.t) * 1000)]
    let cb = onDone
    DispatchQueue.global(qos: .utility).async { cb?(info) }
  }
  // geometria do quadro estabilizado p da lente `id` (tela e arquivo): preparo nas velhas, entrada medida nas novas
  func geometry(pts p: Double, sensor id: Int) -> SwitchGeometry {
    guard Self.on, id != 0 else { return .identity }
    lock.lock(); defer { lock.unlock() }
    guard !events.isEmpty else { return .identity }
    screenP = max(screenP, p)
    // a tela/arquivo já passou da troca quando a rápida avisou: nada (entrar com geometria no meio da lente nova seria um pulo)
    for i in events.indices where events[i].firstSeen == nil { events[i].firstSeen = p; if !events[i].pending && p >= events[i].t - 0.001 { events[i].dead = true } }
    for i in events.indices where events[i].pending && !events[i].dead { if let d = events[i].dropP, p - d > Self.releaseDur { events[i].dead = true } }
    var out = SwitchGeometry(exact: true)
    for e in events where !e.dead && e.pending && id == e.from {
      var y = Self.prepAmount(e, p)
      if let d = e.dropP { y *= 1 - SwitchPlan.smooth((p - d) / Self.releaseDur) }
      if y > 0 { out = SwitchPlan.compose(out, e.plan.mix(y)) }
    }
    for e in events where !e.dead && !e.pending && abs(p - e.t) < 30 {
      if id == e.from && p < e.t - 0.0005 {
        let y = Self.prepAmount(e, p)
        if y > 0 { out = SwitchPlan.compose(out, e.plan.mix(y)) }
      } else if id == e.to && p >= e.t - 0.0005 {
        out = SwitchPlan.compose(out, Self.newGeo(e, p))
      }
    }
    let v = SwitchPlan.valid(out)
    return v.isIdentity ? .identity : v
  }
}

// o que a troca de cada par fez de verdade no quadro estabilizado (pra prever quando a rápida não mede) e quanto escorregou
enum LockMemory {
  static func key(_ a: Int, _ b: Int) -> String { "lk1_\(a)_\(b)" }
  // linha = [escala final, tx final, ty final, centro vs previsto, centro vs final, meia faixa do escorregão]
  static func record(from a: Int, to b: Int, first: SwitchGeometry, final: SwitchGeometry, pred: SwitchGeometry) {
    let mx = Double(first.tx + final.tx) / 2, my = Double(first.ty + final.ty) / 2
    func proj(_ g: SwitchGeometry) -> Double {
      let n = Double(g.tx * g.tx + g.ty * g.ty)
      return n < 0.005 * 0.005 ? .nan : (mx * Double(g.tx) + my * Double(g.ty)) / n
    }
    let half = Double(max(abs(final.tx - first.tx), abs(final.ty - first.ty))) / 2
    let d = UserDefaults.standard
    var s = d.array(forKey: key(a, b)) as? [[Double]] ?? []
    s.append([Double(final.s), Double(final.tx), Double(final.ty), proj(pred), proj(final), half]); if s.count > 7 { s.removeFirst(s.count - 7) }
    d.set(s, forKey: key(a, b))
  }
  private static func rows(_ a: Int, _ b: Int) -> [[Double]] { (UserDefaults.standard.array(forKey: key(a, b)) as? [[Double]] ?? []).filter { $0.count == 6 } }
  // previsão quando a saída rápida não mede: o que este par fez nas últimas vezes (enquadramento final)
  static func pred(from a: Int, to b: Int) -> SwitchGeometry? {
    let r = rows(a, b)
    guard r.count >= 2, let s = SwitchMemory.median(r.map { $0[0] }), let x = SwitchMemory.median(r.map { $0[1] }), let y = SwitchMemory.median(r.map { $0[2] }) else { return nil }
    return SwitchGeometry(s: Float(s), tx: Float(x), ty: Float(y), exact: true)
  }
  // onde mirar (fração do deslocamento previsto); fromMemory = a previsão veio de `pred` (enquadramento final)
  static func center(from a: Int, to b: Int, fromMemory: Bool) -> Float {
    let v = rows(a, b).map { $0[fromMemory ? 4 : 3] }.filter { $0.isFinite }
    guard v.count >= 2, let c = SwitchMemory.median(v) else { return FrameLock.defaultCenter }
    return Float(min(1.2, max(0.3, c)))
  }
  // folga aprendida (0 = padrão, pelo tamanho do pulo)
  static func room(from a: Int, to b: Int) -> Float {
    let r = rows(a, b)
    guard r.count >= 2, let h = SwitchMemory.median(r.map { $0[5] }) else { return 0 }
    return Float(min(0.03, max(0.006, h + 0.004)))
  }
}

// CLIQUE QUE CRUZA LENTE NUMA TIRADA SÓ (0.11.12). Medido 02/11 (0.11.10, trecho 15:47): no clique "rápido" (160 ms) o
// zoom passa pela troca de lente antes de a lente nova estar pronta — o iPhone só entra com ela DEPOIS de o zoom parar:
// IN 0,5→5 = pousa no recorte borrado da ultra, a principal entra ~200 ms depois (dissolve com fantasma) e a tele ~450 ms
// depois = 3 encaixes; OUT 5→0,5 = a ultra entra ~270 ms depois de parar, a tela segura quadro e o zoom aparece em 2–3
// saltos. Aqui o caminho continua no ritmo pedido até PERTO da última troca e termina numa CAUDA que desacelera (velocidade
// contínua, chega parada): a lente de destino acorda e entra DENTRO do movimento (que esconde). Sem troca no caminho = a
// rampa de sempre (smoothstep, mesma duração).
struct GlideCurve {
  static let tailIn = 0.38, tailOut = 0.36     // s da cauda (tempo pra lente de destino ficar pronta)
  static let leadIn = 0.8, leadOut = 0.5      // stops antes da troca (IN) / acima dela (OUT) onde a cauda começa
  let x0: Double, x1: Double, xa: Double, ta: Double, tb: Double, vj: Double
  let crossAt: Double?                         // zoom da última troca cruzada (nil = sem troca no caminho)
  var total: Double { ta + tb }
  init(from: Double, to: Double, dur: Double, switches: [Double]) {
    x0 = log(from); x1 = log(to); ta = max(0.001, dur)
    let up = to > from
    // só a troca que ATRASA (medido 02/11): subindo, a da tele (a maior); descendo, a da ultra (a menor). As outras entram
    // no tempo do movimento e o clique fica na velocidade de sempre.
    let last = up ? switches.max() : switches.min()
    let cross = last.flatMap { s in (up ? (s > from * 1.001 && s <= to * 1.001) : (s < from * 0.999 && s > to * 1.001)) ? s : nil }
    guard let s = cross else { xa = x1; tb = 0; vj = 0; crossAt = nil; return }
    crossAt = s
    let ls = log(s), mid = (x0 + ls) / 2
    var a = up ? max(ls - Self.leadIn * M_LN2, mid) : min(ls + Self.leadOut * M_LN2, mid)
    if up ? a >= x1 : a <= x1 { a = (x0 + x1) / 2 }
    xa = a; tb = up ? Self.tailIn : Self.tailOut
    let da = a - x0, db = x1 - a
    // velocidade na emenda: a cauda só desacelera (≤ 1,5× a média dela) e a 1ª fase não passa de 2× a média = monótono
    let v = min(abs(1.5 * db / tb), abs(2.0 * da / ta))
    vj = up ? v : -v
  }
  private static func hermite(_ p0: Double, _ p1: Double, _ m0: Double, _ m1: Double, _ T: Double, _ s: Double) -> Double {
    let s2 = s * s, s3 = s2 * s
    return (2 * s3 - 3 * s2 + 1) * p0 + (s3 - 2 * s2 + s) * T * m0 + (-2 * s3 + 3 * s2) * p1 + (s3 - s2) * T * m1
  }
  // 0.14.6 VELOCIDADE CONSTANTE (18/12, operador: "velocidade não linear"; medido 0.14.5: 0,5→5 = 1→5,7× em 160 ms e cauda de
  // 380 ms até 10× = corre e freia): mesma duração total (a lente de destino continua tendo tempo de acordar), mas em ritmo
  // CONSTANTE no log do zoom, só com rampa curta de saída e chegada (trapézio de velocidade). Ida e volta iguais.
  static var constantSpeed = true
  static let rampFrac = 0.18
  static func trapezoid(_ u: Double) -> Double {
    let r = rampFrac, u = min(1, max(0, u))
    if u < r { return u * u / (2 * r * (1 - r)) }
    if u > 1 - r { return 1 - (1 - u) * (1 - u) / (2 * r * (1 - r)) }
    return (u - r / 2) / (1 - r)
  }
  // zoom (bruto) no tempo t desde o começo do deslizamento
  func z(at t: Double) -> Double {
    if t <= 0 { return exp(x0) }
    if t >= total { return exp(x1) }
    // 0.14.7 (18/12 16:07, operador: "velocidade sem curva — speed crescente e decrescente"; trecho: +41% a cada 67 ms e parada
    // quase seca): curva SUAVE no log do zoom — sai parado, acelera, desacelera e chega parado, sem tranco (smootherstep:
    // aceleração zero nas pontas). Mesma duração. Ida e volta iguais.
    if Self.constantSpeed { let u = t / total; return exp(x0 + (x1 - x0) * u * u * u * (u * (u * 6 - 15) + 10)) }
    if tb == 0 { let k = t / ta; return exp(x0 + (x1 - x0) * k * k * (3 - 2 * k)) }
    if t < ta { return exp(Self.hermite(x0, xa, 0, vj, ta, t / ta)) }
    return exp(Self.hermite(xa, x1, vj, 0, tb, (t - ta) / tb))
  }
  // quando o caminho cruza a última troca (s desde o começo) — diag e teste
  var crossT: Double? {
    guard let s = crossAt else { return nil }
    let up = x1 > x0
    var lo = 0.0, hi = total
    for _ in 0..<50 { let m = (lo + hi) / 2; if (z(at: m) < s) == up { lo = m } else { hi = m } }
    return hi
  }
}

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
  // 0.14.8 (18/12 16:52, operador: "mudando muito a posição ao estacionar e ao voltar"): medido nos quadros reais (porta do
  // switchGeo): objeto a poucos cm → a principal entra ~12% MAIOR e ~5% deslocada da ultra (paralaxe + foco). A busca antiga
  // (0,86–1,18, ±8×±6 pontos) batia na BORDA = nunca media; e mesmo medindo, a tela só tem ~4,5% de sobra. Agora, como a troca
  // enquadrada da tela estabilizada fazia: o CLIQUE prepara a tela DURANTE o zoom (amplia um pouco além — invisível, o zoom já
  // está aproximando) pelo pulo que este par de lentes deu na troca anterior (memória da sessão: muda com a distância); na troca
  // a lente nova entra medida contra a velha dentro dessa sobra e fica até o próximo zoom. Medida que falha mantém o preparo.
  static var on = true
  static let maxWait = 0.035       // s segurando o último quadro da lente velha (≤1 quadro a 30 qps)
  static let releaseLog = 0.35     // ln do zoom pra soltar (pinça; o clique solta pelo progresso dele)
  static let maxPrep: Float = 1.35   // 0.14.10: 14,5% de lado medido de perto (1,25 deixava 4,4% sem corrigir)
  static let memAge = 900.0        // s: pulo lembrado vale 15 min (muda com a distância do objeto)
  // 0.14.11 (18/12 21:11, trecho medido): troca com o zoom PARADO (chegada/fim da volta) — a tela segura a velha até 0,12 s pra
  // medida (Vision) chegar; parado, segurar 3 quadros não aparece. No meio do zoom continua ≤ 35 ms (segurar = engasgo).
  // 0.14.12 (19/12 03:23, trechos medidos): a espera virou CONGELAMENTO — 200 ms parado em TODA troca (5 por clique de ida e
  // volta), inclusive no meio da volta (9,8→3,4 com a tela parada) e a medida chegava em ~130 ms = "tarde" mesmo assim. A tela
  // NUNCA segura quadro: a lente nova entra na hora no enquadramento que a tela mostrava (herdado). A janela só decide se uma
  // medida chega a tempo de valer (≤1 quadro).
  static let parkedWait = 0.035
  // 0.14.11 CAUDA DO ZOOM-OUT: medido 21:11 — no 5→0,5 a principal fica parada em ~2,4× (não mostra menos que a troca 2,0) e a
  // ultra entra em 1× com DISSOLVE: a escala pulava ~2,4× num fade ("comendo escala no zoom out"). Lente nova que precisa ser
  // AMPLIADA além de 1,25× pra ficar igual à velha = a tela estava atrás do fim do clique: entra igual à velha e termina o zoom
  // até 1× em 0,45 s (smootherstep), em movimento.
  static let tailMin: Float = 1.25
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
  static func clampTail(_ g: SwitchGeometry, half: Float) -> SwitchGeometry {
    let h = min(0.5, max(0.3, half))
    let s = min(4, max(2 * h, g.s))
    let lim = max(0, 0.5 * s - h)
    return SwitchGeometry(s: s, tx: min(lim, max(-lim, g.tx)), ty: min(lim, max(-lim, g.ty)), exact: true)
  }
  var tailing: Bool { lock.lock(); defer { lock.unlock() }; return tail != nil }
  private let lock = NSLock()
  private var held = SwitchGeometry(exact: true)
  private var heldSid = 0
  private var pending: (from: Int, to: Int, t0: Double, wait: Double)?
  static let expectedWait = 0.035   // 0.14.12: sem segurar quadro (era 0,1 s na 0.14.9 = congelava a tela na troca)
  // 0.14.10: o clique leva o segurado de `a` até `t` pelo PROGRESSO do zoom (espalhado no movimento inteiro, nunca de uma vez);
  // trocando de lente no meio, continua de onde estava na lente nova (k0 = progresso na troca)
  private var prep: (a: SwitchGeometry, t: SwitchGeometry, z0: Double, z1: Double, sid: Int, k0: Float, k: Float)?
  func reset() { lock.lock(); held = SwitchGeometry(exact: true); heldSid = 0; prevSid = 0; pending = nil; prep = nil; tail = nil; click = nil; gov = 1; lock.unlock() }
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
    let m = max(abs(g.tx), abs(g.ty)) * 1.1 + 0.004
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
    click = (z0, z1)
    let a = heldSid == sid ? held : SwitchGeometry(exact: true)
    guard let e = Self.expected(from: sid, up: z1 > z0, at: t) else {
      // sem troca lembrada: o que estiver segurado sai junto com o zoom (espalhado), nada de preparo
      prep = a.isIdentity ? nil : (a, SwitchGeometry(exact: true), z0, z1, sid, 0, 0)
      return a.isIdentity ? "sem troca lembrada" : "sem troca lembrada (solta o segurado no movimento)"
    }
    let p = Self.prepFor(e.g, half: half)
    prep = (a, SwitchGeometry(s: p, tx: 0, ty: 0, exact: true), z0, z1, sid, 0, 0)
    return String(format: "preparo %.3f pra %d (lembrado %.4f %+.4f %+.4f)", p, e.to, e.g.s, e.g.tx, e.g.ty)
  }
  // a saída rápida viu a troca e vai medir: a tela segura o último quadro da lente velha
  // 0.14.12: chamada em TODA troca vista na saída rápida (medindo ou não). prior = zoom do conteúdo da velha ÷ o da nova;
  // speed = velocidade (log/s) do zoom do aparelho na troca. Devolve o que a tela fez (diag).
  // 0.14.14: pulo de escala da LENTE na subida ultra→principal (medido 19/12 07:15 em 5 chegadas: a principal entra 2,96% maior
  // que a ultra no mesmo zoom; histórico 2,9–5%). Compensado na hora, dentro da sobra (lensJump = escala nova→velha).
  static let wideJumpUp: Float = 1 / 1.0296
  @discardableResult func switched(from: Int, to: Int, at t: Double, step: Double = 0, prior: Double = 1, speed: Double = 0, half: Float = 0.45, lensJump: Float = 1) -> String {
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
    if abs(lensJump - 1) > 1e-4 { base = SwitchPlan.compose(base, SwitchGeometry(s: lensJump, tx: 0, ty: 0, exact: true)) }
    held = Self.clamp(base, half: half); heldSid = to
    if let pr = prep, pr.sid == from { prep = (held, pr.t, pr.z0, pr.z1, to, pr.k, pr.k) }
    return String(format: "herdado %.4f %+.4f %+.4f (sem segurar quadro%@)", held.s, held.tx, held.ty, abs(lensJump - 1) > 1e-4 ? String(format: ", pulo da lente %.4f", lensJump) : "")
  }
  // medida da troca (g = lente NOVA → enquadramento da VELHA, no quadro rápido, só o pulo da lente). Devolve o que fez (diag)
  @discardableResult func resolve(from: Int, to: Int, g: SwitchGeometry?, at t: Double, half: Float) -> String {
    guard Self.on else { return "desligada" }
    lock.lock(); defer { lock.unlock() }
    // medida de uma troca anterior chegando depois de outra começar: não mexe na que está em andamento
    if let p = pending, p.from != from || p.to != to { return "troca anterior (ignorada)" }
    if let tl = tail, tl.sid == to { pending = nil; return "cauda pela previsão (medida não mexe)" }
    let base = heldSid == from || heldSid == to ? held : SwitchGeometry(exact: true)
    let late = pending.map { t - $0.t0 > $0.wait } ?? true
    pending = nil
    heldSid = to
    guard let g, !late else {
      // sem medida a tempo: a lente nova fica com o MESMO enquadramento da velha (nunca um pulo a mais que o do iPhone)
      held = Self.clamp(base, half: half)
      if let pr = prep, pr.sid == from { prep = (held, pr.t, pr.z0, pr.z1, to, pr.k, pr.k) }
      return (g == nil ? "sem medida" : "medida tarde") + String(format: " (mantém %.4f %+.4f %+.4f)", base.s, base.tx, base.ty)
    }
    let full = SwitchPlan.compose(base, g)
    if full.s > Self.tailMin {
      tail = (Self.clampTail(full, half: half), 0, t, to, from, Self.clamp(base, half: half)); held = SwitchGeometry(exact: true); prep = nil
      return String(format: "cauda %.4f %+.4f %+.4f (termina o zoom em %.2f s)", full.s, full.tx, full.ty, Self.tailDur)
    }
    held = Self.clamp(full, half: half)
    // troca no meio do clique: o resto do movimento continua levando (agora a lente nova) até o alvo, de onde está
    if let pr = prep, pr.sid == from || pr.sid == to { prep = (held, pr.t, pr.z0, pr.z1, to, pr.k, pr.k) }
    return String(format: "enquadrada %.4f %+.4f %+.4f (preparo/segurada antes %.4f %+.4f %+.4f)", held.s, held.tx, held.ty, base.s, base.tx, base.ty)
  }
  // segurando o último quadro da lente velha (a tela não desenha a nova ainda)
  func holding(at t: Double) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard let p = pending else { return false }
    return t - p.t0 <= p.wait
  }
  // geometria do quadro rápido da lente `sensor` agora; zoomStep = zoom pedido agora ÷ o do desenho anterior (solta pelo movimento);
  // zNow = zoom pedido agora (progresso do preparo do clique)
  func geometry(sensor: Int, zoomStep: Double, half: Float, zNow: Double = 0, now: Double = 0, floor: Double = 0) -> SwitchGeometry {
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

import Foundation

// 0.16.0 — CONTA DE CINEMA (sem tela e sem câmera: o teste de linha de comando compila só este arquivo + ColorMath).
// STOP = dobro ou metade da luz. Tudo aqui é medido em stops em volta do cinza 18%, com o sinal CRU da câmera.
//
// ONDE O APPLE LOG ESTOURA NO IPHONE (muda com o ISO; a Apple não publica a tabela). O que existe publicado, lido em 01/2027:
//  - Leeming Color, guia do iPhone 15/16/17 Pro: até ISO 125 estoura em 80% do sinal; daí sobe, "não linear", até 99% em ISO 2000;
//  - Gamut (gamut.io, tabela dos LUTs do iPhone Pro): até ISO 400 o branco para em 79% (cinza 18% em 49%); acima disso o teto sobe.
// 79% do sinal = 3,6 stops acima do cinza; 99% = 5,9. CONTA NOSSA (dedução, não medida no aparelho do dono): parado em 79% até ISO 400
// e mais 1 stop a cada dobra do ISO, o que dá 5,9 em ISO 2000 e fecha com os dois. Onde eles discordam (ISO 125 a 400) vale o menor:
// o aviso vem antes, nunca depois. Pra trocar por medida: filmar uma luz estourada em cada ISO e mexer só em `clipStops`.
enum CineMath {
  static let grey = 0.18
  static let logClipLow = 0.79, logClipHigh = 0.99, logClipISO = 400.0
  /// HLG: cinza 18% em 38% do sinal (relatório ITU-R BT.2408)
  static let hlgGrey = ColorMath.hlgDecode(0.38)

  // ---------------------------------------------------------------- sinal <-> luz (luz = 0,18 no cinza)
  static func light(_ v: Double, _ s: SourceColor) -> Double {
    switch s {
    case .appleLog: return ColorMath.appleLogDecode(v)
    case .hlg: return ColorMath.hlgDecode(max(0, v)) * grey / hlgGrey
    case .sdr: return v < 0.081 ? v / 4.5 : pow((v + 0.099) / 1.099, 1 / 0.45)   // BT.709 (o iPhone ainda põe curva própria: aproximado)
    }
  }
  static func signal(_ light: Double, _ s: SourceColor) -> Double {
    switch s {
    case .appleLog:
      if light < ColorMath.logR0 { return 0 }
      if light < ColorMath.logRt { let d = light - ColorMath.logR0; return ColorMath.logC * d * d }
      return ColorMath.logG * log2(light + ColorMath.logB) + ColorMath.logD
    case .hlg:
      let e = max(0, light) * hlgGrey / grey
      return e <= 1.0 / 12 ? (3 * e).squareRoot() : 0.17883277 * log(12 * e - 0.28466892) + 0.55991073
    case .sdr: return light < 0.018 ? 4.5 * max(0, light) : 1.099 * pow(light, 0.45) - 0.099
    }
  }
  static func stops(_ light: Double) -> Double { log2(max(light, 1e-6) / grey) }
  static func signal(stops s: Double, _ source: SourceColor) -> Double { signal(grey * pow(2, s), source) }
  static func weights(_ s: SourceColor) -> SIMD3<Double> { s == .sdr ? SIMD3(0.2126, 0.7152, 0.0722) : SIMD3(0.2627, 0.6780, 0.0593) }

  // ---------------------------------------------------------------- pontas: estouro e preto
  static func clipStops(_ s: SourceColor, iso: Double) -> Double {
    guard s == .appleLog else { return stops(light(0.99, s)) }
    let low = stops(light(logClipLow, s)), high = stops(light(logClipHigh, s))
    return min(high, low + max(0, log2(max(1, iso) / logClipISO)))
  }
  /// em degraus de 1/8 de stop, pra baixo: a tabela de cor só é refeita quando muda de verdade e o aviso nunca chega atrasado
  static func clipStep(_ s: SourceColor, iso: Double) -> Double { (clipStops(s, iso: iso) * 8).rounded(.down) / 8 }
  /// preto sem informação: 7 stops abaixo do cinza. No Apple Log são só ~7 de 1023 degraus acima de "luz nenhuma" (15% do sinal)
  static func blackSignal(_ s: SourceColor) -> Double { s == .appleLog ? signal(stops: -7, s) : 0.02 }

  // ---------------------------------------------------------------- obturador e lâmpada
  struct ShutterOption: Equatable, Identifiable {
    let title: String
    let shutter: Double     // 60 = 1/60
    let angle: Double?      // pelo ângulo (setShutterAngle) quando tem
    var id: String { title }
  }
  static func shutterLimits(fps: Double, min lo: Double, max hi: Double) -> ClosedRange<Double> {
    let low = Swift.max(1, Swift.max(fps, lo))   // nunca mais lento que a cadência
    return low...Swift.max(low, hi)
  }
  static func shutterOptions(fps: Double, min lo: Double, max hi: Double) -> [ShutterOption] {
    let r = shutterLimits(fps: fps, min: lo, max: hi), half = fps * 2
    func fits(_ v: Double) -> Bool { v >= r.lowerBound * 0.999 && v <= r.upperBound * 1.001 }
    var out: [ShutterOption] = []
    let fixed: [Double] = [60, 120, 240]
    let twin = fixed.first { abs($0 - half) / half < 0.01 }   // 30 qps: 180° e 1/60 são a mesma coisa
    if fits(half) { out.append(ShutterOption(title: twin == nil ? "180°" : "180° · 1/\(Int(twin ?? 0))", shutter: half, angle: 180)) }
    for v in fixed where v != twin && fits(v) { out.append(ShutterOption(title: "1/\(Int(v))", shutter: v, angle: nil)) }
    return out
  }
  static func shutterLabel(_ shutter: Double, fps: Double) -> String {
    guard shutter > 0 else { return "auto" }
    return abs(360 * fps / shutter - 180) < 3 ? "180°" : "1/\(Int(shutter.rounded()))"
  }
  /// rede de 60 Hz (Brasil): a lâmpada pulsa 120 vezes por segundo. Só não pisca quem pega pulsos inteiros: 1/120, 1/60, 1/40, 1/30
  static func flickers(_ shutter: Double) -> Bool {
    guard shutter > 0 else { return false }
    let pulses = 120 / shutter, whole = pulses.rounded()
    return whole < 1 || abs(pulses - whole) / pulses > 0.02
  }

  // ---------------------------------------------------------------- réguas
  struct Scale: Equatable {
    let low: Double, high: Double
    var log = false
    var step = 1.0
    var stopsAt: [Double] = []   // valores de costume: a régua para neles
    func position(_ v: Double) -> Double {
      guard high > low else { return 0 }
      let c = Swift.max(low, Swift.min(high, v))
      return log ? log2(c / low) / log2(high / low) : (c - low) / (high - low)
    }
    func value(_ p: Double) -> Double {
      let c = Swift.max(0, Swift.min(1, p))
      return log ? low * pow(high / low, c) : low + (high - low) * c
    }
    /// valor que vai pra câmera: o de costume se estiver perto, senão arredondado no passo, sempre dentro dos limites
    func settle(_ p: Double, reach: Double = 0.014) -> Double {
      if let near = stopsAt.min(by: { abs(position($0) - p) < abs(position($1) - p) }), abs(position(near) - p) <= reach { return near }
      return Swift.max(low, Swift.min(high, (value(p) / step).rounded() * step))
    }
  }
  static let isoUsual: [Double] = [25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800]
  static func isoScale(min lo: Double, max hi: Double) -> Scale {
    let low = Swift.max(1, lo), high = Swift.max(low + 1, hi)
    return Scale(low: low, high: high, log: true, step: 1, stopsAt: isoUsual.filter { $0 >= low && $0 <= high })
  }
  static let whiteUsual: [Double] = [3200, 4300, 5600, 6500]
  static let whiteScale = Scale(low: 2000, high: 10000, log: true, step: 50, stopsAt: whiteUsual)
  static let tintScale = Scale(low: -150, high: 150, log: false, step: 1, stopsAt: [0])
  static let focusScale = Scale(low: 0, high: 1, log: false, step: 0.005)

  /// PORTEIRO DA RÉGUA: o dedo anda 120 vezes por segundo e cada ajuste trava a câmera pra configurar. Passa no máximo 15 por segundo,
  /// só se o valor mudou, e o último sempre chega (fica guardado até a vez dele).
  struct SendGate {
    static let gap = 1.0 / 15
    private(set) var waiting: Double?
    private var sent: Double?, at = -1.0
    /// devolve o valor pra mandar agora, ou nil (igual ao anterior ou guardado)
    mutating func offer(_ v: Double, now: Double) -> Double? {
      if let s = sent, s == v { waiting = nil; return nil }
      if now - at < Self.gap { waiting = v; return nil }
      waiting = nil; sent = v; at = now
      return v
    }
    /// chegou a vez (ou o dedo soltou): o que estava guardado
    mutating func flush(now: Double) -> Double? {
      guard let v = waiting else { return nil }
      waiting = nil; sent = v; at = now
      return v
    }
    /// arrasto novo: o mesmo valor de antes volta a passar (no meio tempo ele pode ter voltado pro automático)
    mutating func begin() { sent = nil }
    func wait(now: Double) -> Double { max(0, Self.gap - (now - at)) }
  }

  // ---------------------------------------------------------------- histograma em stops
  struct Histogram: Equatable {
    static let low = -8.0, high = 7.0, perStop = 4
    static let count = Int((high - low) * Double(perStop))
    var bins = [Float](repeating: 0, count: Histogram.count)   // 0–1 (1 = a faixa mais cheia)
    var black = 0.0, clipped = 0.0                             // fração da imagem nas pontas
    static func bin(_ stops: Double) -> Int { max(0, min(count - 1, Int(((stops - low) * Double(perStop)).rounded(.down)))) }
    static func position(_ stops: Double) -> Double { max(0, min(1, (stops - low) / (high - low))) }
  }
  /// amostras em 10 bits (0–1023); `full` = faixa cheia, senão faixa de vídeo (64–940)
  static func histogram(y: [UInt16], cb: [UInt16], cr: [UInt16], full: Bool, source: SourceColor, clip: Double) -> Histogram {
    let n = min(y.count, cb.count, cr.count)
    var h = Histogram()
    guard n > 0 else { return h }
    let table: [Double] = (0...1024).map { i in light(Double(i) / 1024, source) }
    func lit(_ v: Double) -> Double { table[max(0, min(1024, Int((v * 1024).rounded())))] }
    let w = weights(source), sdr = source == .sdr
    let kr = sdr ? 1.5748 : 1.4746, kgb = sdr ? 0.18732 : 0.16455, kgr = sdr ? 0.46812 : 0.57135, kb = sdr ? 1.8556 : 1.8814
    let y0 = full ? 0.0 : 64.0, yr = full ? 1023.0 : 876.0, cs = full ? 1023.0 : 896.0
    let top = signal(stops: clip, source), bottom = blackSignal(source)
    var counts = [Int](repeating: 0, count: Histogram.count), dark = 0, burnt = 0
    for i in 0..<n {
      let l = (Double(y[i]) - y0) / yr, u = (Double(cb[i]) - 512) / cs, v = (Double(cr[i]) - 512) / cs
      let r = l + kr * v, g = l - kgb * u - kgr * v, b = l + kb * u
      let most = max(r, max(g, b))
      if most >= top { burnt += 1 } else if most <= bottom { dark += 1 }
      let sum: Double = w.x * lit(r) + w.y * lit(g) + w.z * lit(b)
      counts[Histogram.bin(stops(sum))] += 1
    }
    // a escala sai do miolo: uma ponta cheia (fundo preto, janela) não achata o resto
    let peak = max(1, counts[1..<(Histogram.count - 1)].max() ?? 1)
    h.bins = counts.map { min(1, Float($0) / Float(peak)) }
    h.black = Double(dark) / Double(n); h.clipped = Double(burnt) / Double(n)
    return h
  }
}

/// faixas da cor falsa, do escuro pro claro
enum ExposureBand: Int, CaseIterable, Identifiable {
  case crushed, minus4, minus2, grey, plus1, plus3, plus5, clipped
  var id: Int { rawValue }
  /// onde a faixa começa, em stops do cinza 18% (a última começa no ponto de estouro)
  var low: Double {
    switch self {
    case .crushed: return -.infinity
    case .minus4: return -5
    case .minus2: return -3
    case .grey: return -0.5
    case .plus1: return 0.5
    case .plus3: return 1.5
    case .plus5: return 4
    case .clipped: return .infinity
    }
  }
  var label: String {
    switch self {
    case .crushed: return "preto"
    case .minus4: return "-4"
    case .minus2: return "-2"
    case .grey: return "18%"
    case .plus1: return "+1"
    case .plus3: return "+3"
    case .plus5: return "+5"
    case .clipped: return "estouro"
    }
  }
  var rgb: SIMD3<Double> {
    switch self {
    case .crushed: return SIMD3(0.35, 0.10, 0.55)
    case .minus4: return SIMD3(0.10, 0.25, 0.85)
    case .minus2: return SIMD3(0.10, 0.65, 0.80)
    case .grey: return SIMD3(0.15, 0.75, 0.25)
    case .plus1: return SIMD3(1, 0.55, 0.70)
    case .plus3: return SIMD3(0.95, 0.85, 0.20)
    case .plus5: return SIMD3(1, 0.55, 0.10)
    case .clipped: return SIMD3(1, 0.08, 0.08)
    }
  }
  /// as que existem com este ponto de estouro (ISO baixo estoura antes do +4: a faixa +5 some da imagem e da legenda)
  static func visible(clip: Double) -> [ExposureBand] { allCases.filter { $0 == .clipped || $0.low < clip - 0.01 } }
  static func at(stops s: Double, clip: Double) -> ExposureBand {
    if s >= clip { return .clipped }
    return visible(clip: clip).last { $0 != .clipped && s >= $0.low } ?? .crushed
  }
}

/// ASSISTENTES DE EXPOSIÇÃO: uma tabela de cor no lugar da que a prévia já usa, medida no sinal cru da câmera
enum ExposureAssist: String, Sendable {
  case off, falseColor, clip
  static let size = 33          // igual à tabela do LUT: mesmo custo na tela
  static let detail = 0.15      // quanto da imagem aparece por baixo da cor (dá pra enquadrar)

  /// quanto da cor de cima entra num ponto da tabela que está a `d` células ABAIXO da divisa. Uma tabela de 33 tem células de ~0,4 stop:
  /// pintar cada ponto de uma cor só erraria a divisa em até 0,2 stop. Assim a interpolação da placa cruza 50% exatamente na divisa.
  static func cover(_ d: Double) -> Double {
    if d >= 0.5 { return 0 }
    if d >= 0 { return (0.5 - d) / (1 - d) }
    return d > -0.5 ? 0.5 / (1 + d) : 1
  }
  private static func normal(_ v: SIMD3<Double>, _ s: SourceColor) -> SIMD3<Double> {
    switch s {
    case .appleLog: return ColorMath.appleLogTo709(v)
    case .hlg: return ColorMath.hlgTo709(v)
    case .sdr: return v
    }
  }
  static func mix(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ t: Double) -> SIMD3<Double> { a + (b - a) * t }

  /// RGBA Float32 na ordem do CIColorCube (vermelho anda primeiro). `off` = nil = a prévia fica como estava.
  static func cube(_ a: ExposureAssist, source: SourceColor, size: Int, iso: Double = 400) -> Data? {
    guard a != .off, size >= 2 else { return nil }
    let cell = 1 / Double(size - 1), clip = CineMath.clipStep(source, iso: iso)
    let lights: [Double] = (0..<size).map { i in CineMath.light(Double(i) * cell, source) }
    let w = CineMath.weights(source)
    let bands = ExposureBand.visible(clip: clip)
    let edges: [Double] = bands.dropFirst().map { b in CineMath.signal(stops: b == .clipped ? clip : b.low, source) }
    let colors: [SIMD3<Double>] = bands.map { $0.rgb }
    let burn = CineMath.signal(stops: clip, source), dark = CineMath.blackSignal(source)
    let red = SIMD3<Double>(1, 0.05, 0.05), blue = SIMD3<Double>(0.05, 0.15, 1)
    var out = [Float](); out.reserveCapacity(size * size * size * 4)
    for bi in 0..<size { for gi in 0..<size { for ri in 0..<size {
      let sum: Double = w.x * lights[ri] + w.y * lights[gi] + w.z * lights[bi]
      let level = CineMath.signal(sum, source)             // o cinza que tem esta mesma luz
      // estouro é por canal (uma cor estourada já perdeu informação). Perto do cinza, 7 dos 8 cantos da célula têm algum canal no
      // ponto de cima e o vermelho chegaria até 0,14 stop cedo: meia célula a menos acerta a divisa
      let peak = Double(max(ri, max(gi, bi))) * cell, apart = (peak - level) / cell
      let most = max(level, peak - 0.5 * cell * max(0, min(1, 2 - apart)))
      var c: SIMD3<Double>
      if a == .falseColor {
        c = colors[0]
        for k in 0..<edges.count {
          let v = bands[k + 1] == .clipped ? most : level
          c = mix(c, colors[k + 1], cover((edges[k] - v) / cell))
        }
        let g = max(0, min(1, level))
        c = mix(c, SIMD3<Double>(g, g, g), detail)
      } else {
        let v = SIMD3<Double>(Double(ri) * cell, Double(gi) * cell, Double(bi) * cell)
        c = normal(v, source)
        c = mix(blue, c, cover((dark - most) / cell))
        c = mix(c, red, cover((burn - most) / cell))
      }
      out.append(Float(c.x)); out.append(Float(c.y)); out.append(Float(c.z)); out.append(1)
    } } }
    return out.withUnsafeBufferPointer { Data(buffer: $0) }
  }
}

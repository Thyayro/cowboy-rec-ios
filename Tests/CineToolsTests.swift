import Foundation

// CONTAS DE CINEMA (0.16.0): cor falsa, estouro, histograma, obturador, lâmpada e régua. Sem tela e sem câmera:
//   swiftc -O Sources/ColorMath.swift Sources/CineMath.swift Tests/CineToolsTests.swift -o /tmp/cine && /tmp/cine
// (com -O o `assert` some: aqui a conferência é por `check`)
var bad = 0
func check(_ ok: Bool, _ msg: String) { if ok { print("OK   " + msg) } else { print("FALHA " + msg); bad += 1 } }

/// a tabela como a placa de vídeo lê: interpolação nos 8 cantos
struct Cube {
  let size: Int
  let v: [Float]
  init(_ d: Data, _ n: Int) { size = n; v = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
  private func node(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Double> {
    let i = ((b * size + g) * size + r) * 4
    return SIMD3(Double(v[i]), Double(v[i + 1]), Double(v[i + 2]))
  }
  func sample(_ c: SIMD3<Double>) -> SIMD3<Double> {
    let top = Double(size - 1)
    var i = [0, 0, 0], f = [0.0, 0.0, 0.0]
    for k in 0..<3 { let p = max(0, min(top, c[k] * top)), b = min(size - 2, Int(p)); i[k] = b; f[k] = p - Double(b) }
    var out = SIMD3<Double>(0, 0, 0)
    for n in 0..<8 {
      let r = n & 1, g = (n >> 1) & 1, b = (n >> 2) & 1
      let wr = r == 1 ? f[0] : 1 - f[0], wg = g == 1 ? f[1] : 1 - f[1], wb = b == 1 ? f[2] : 1 - f[2]
      out += node(i[0] + r, i[1] + g, i[2] + b) * (wr * wg * wb)
    }
    return out
  }
  /// cinza a `s` stops do cinza 18%
  func grey(_ s: Double, _ source: SourceColor) -> SIMD3<Double> { let x = CineMath.signal(stops: s, source); return sample(SIMD3(x, x, x)) }
}
func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }

/// onde a cor cruza metade do caminho entre as faixas A e B, procurando em volta do stop previsto
func crossing(_ cube: Cube, _ source: SourceColor, _ a: ExposureBand, _ b: ExposureBand, near e: Double) -> Double? {
  let way = b.rgb - a.rgb, length = dot(way, way), d = ExposureAssist.detail
  var best: Double?, last = -1.0
  for i in 0...1400 {
    let s = e - 0.7 + Double(i) * 0.001, x = CineMath.signal(stops: s, source)
    let under: SIMD3<Double> = SIMD3<Double>(repeating: x * d), seen: SIMD3<Double> = cube.grey(s, source)
    let c: SIMD3<Double> = (seen - under) / (1 - d)   // tira a imagem que aparece por baixo
    let t = dot(c - a.rgb, way) / length - 0.5
    if i > 0 && last < 0 && t >= 0 && (best == nil || abs(s - e) < abs((best ?? 0) - e)) { best = s }
    last = t
  }
  return best
}
func bandsOnTheSpot(_ source: SourceColor, iso: Double, worst: inout Double) {
  let clip = CineMath.clipStep(source, iso: iso)
  guard let data = ExposureAssist.cube(.falseColor, source: source, size: ExposureAssist.size, iso: iso) else { check(false, "cor falsa sem tabela"); return }
  let cube = Cube(data, ExposureAssist.size), list = ExposureBand.visible(clip: clip)
  for k in 1..<list.count {
    let e = list[k] == .clipped ? clip : list[k].low
    guard let s = crossing(cube, source, list[k - 1], list[k], near: e) else { check(false, "\(source) ISO \(Int(iso)): faixa \(list[k].label) não aparece"); continue }
    worst = max(worst, abs(s - e))
    if abs(s - e) >= 0.1 { check(false, "\(source) ISO \(Int(iso)): faixa \(list[k].label) em \(s), esperado \(e)") }
  }
}

@main struct CineToolsTests {
  static func main() {
    // ---- curvas: ida e volta, cinza 18% no lugar
    for s in [SourceColor.appleLog, .hlg, .sdr] {
      var worst = 0.0
      for i in 0...100 { let l = 0.18 * pow(2, -8 + Double(i) * 0.1); worst = max(worst, abs(CineMath.light(CineMath.signal(l, s), s) - l) / l) }
      check(worst < 0.002, "curva \(s): ida e volta (erro \(worst))")
      check(abs(CineMath.stops(CineMath.light(CineMath.signal(0.18, s), s))) < 0.001, "curva \(s): cinza 18% = 0 stop")
    }
    check(abs(CineMath.signal(0.18, .appleLog) - 0.4883) < 0.001, "cinza 18% em 48,8% do Apple Log")
    check(abs(CineMath.signal(0.18, .hlg) - 0.38) < 0.001, "cinza 18% em 38% do HLG")

    // ---- cor falsa
    check(ExposureAssist.cube(.off, source: .appleLog, size: 33) == nil, "desligado = sem tabela")
    let size = ExposureAssist.size
    if let data = ExposureAssist.cube(.falseColor, source: .appleLog, size: size, iso: 2000) {
      check(data.count == size * size * size * 4 * MemoryLayout<Float>.size, "tamanho da tabela")
      let cube = Cube(data, size), g = cube.grey(0, .appleLog), p = cube.grey(1, .appleLog), hi = cube.grey(6, .appleLog)
      check(g.y > 0.6 && g.y > g.x + 0.3 && g.y > g.z + 0.3, "cinza 18% em verde \(g)")
      check(p.x > 0.85 && p.x > p.y + 0.25 && p.z > p.y, "+1 em rosa \(p)")
      check(hi.x > 0.85 && hi.y < 0.3 && hi.z < 0.3, "estourado em vermelho \(hi)")
      let blue = CineMath.signal(stops: 7, .appleLog), one = cube.sample(SIMD3(0.45, 0.45, min(1, blue)))
      check(one.x > 0.8 && one.y < 0.35, "um canal só estourado também avisa \(one)")
    } else { check(false, "cor falsa sem tabela") }
    var worst = 0.0
    for iso in [55.0, 125, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500] { bandsOnTheSpot(.appleLog, iso: iso, worst: &worst) }
    bandsOnTheSpot(.hlg, iso: 400, worst: &worst); bandsOnTheSpot(.sdr, iso: 400, worst: &worst)
    check(worst < 0.1, "cada faixa muda no stop certo (pior erro \(worst) stop)")
    check(ExposureBand.at(stops: 0, clip: 5) == .grey && ExposureBand.at(stops: 1, clip: 5) == .plus1 && ExposureBand.at(stops: -9, clip: 5) == .crushed && ExposureBand.at(stops: 5, clip: 5) == .clipped, "faixa pelo stop")
    check(!ExposureBand.visible(clip: 3.5).contains(.plus5) && ExposureBand.visible(clip: 5.8).contains(.plus5), "+5 só existe quando o ISO deixa chegar lá")

    // ---- ponto de estouro pelo ISO
    check(abs(CineMath.signal(stops: CineMath.clipStops(.appleLog, iso: 100), .appleLog) - 0.79) < 0.001, "ISO baixo estoura em 79%")
    check(CineMath.signal(stops: CineMath.clipStops(.appleLog, iso: 2000), .appleLog) > 0.98, "ISO 2000 estoura em ~99%")
    check(CineMath.clipStep(.appleLog, iso: 400) <= CineMath.clipStops(.appleLog, iso: 400), "aviso nunca depois do estouro")
    if let data = ExposureAssist.cube(.clip, source: .appleLog, size: size, iso: 400) {
      let cube = Cube(data, size), clip = CineMath.clipStep(.appleLog, iso: 400)
      let x = CineMath.signal(0.18, .appleLog), want = ColorMath.appleLogTo709(SIMD3(x, x, x)), mid = cube.grey(0, .appleLog)
      check(abs(mid.x - want.x) < 0.02 && abs(mid.z - want.z) < 0.02, "estouro: o meio fica na cor normal \(mid)")
      let over = cube.grey(clip + 0.3, .appleLog), under = cube.grey(clip - 0.3, .appleLog), dead = cube.sample(SIMD3(0.151, 0.151, 0.151))
      check(over.x > 0.9 && over.y < 0.25, "acima do ponto: vermelho \(over)")
      check(under.y > 0.6, "abaixo do ponto: sem vermelho \(under)")
      check(dead.z > 0.6 && dead.x < 0.3, "sem luz: azul \(dead)")
    } else { check(false, "estouro sem tabela") }

    // ---- obturador e lâmpada
    let at30 = CineMath.shutterOptions(fps: 30, min: 30, max: 8000)
    check(at30.map { $0.title } == ["180° · 1/60", "1/120", "1/240"], "30 qps: \(at30.map { $0.title })")
    let at24 = CineMath.shutterOptions(fps: 24, min: 24, max: 8000)
    check(at24.map { $0.title } == ["180°", "1/60", "1/120", "1/240"] && at24[0].shutter == 48, "24 qps: \(at24.map { $0.title })")
    let at120 = CineMath.shutterOptions(fps: 120, min: 120, max: 8000)
    check(at120.allSatisfy { $0.shutter >= 120 } && at120.count == 2, "120 qps nunca oferece mais lento que a cadência: \(at120.map { $0.title })")
    check(CineMath.shutterOptions(fps: 30, min: 30, max: 100).map { $0.shutter } == [60], "acima do limite do formato não aparece")
    check(CineMath.shutterLimits(fps: 60, min: 30, max: 8000) == 60...8000, "limite de baixo = cadência")
    check(CineMath.shutterLabel(60, fps: 30) == "180°" && CineMath.shutterLabel(120, fps: 30) == "1/120", "nome do obturador")
    check(!CineMath.flickers(60) && !CineMath.flickers(120) && !CineMath.flickers(59.94) && !CineMath.flickers(30), "1/60, 1/120 e 1/30 não piscam em 60 Hz")
    check(CineMath.flickers(240) && CineMath.flickers(48) && CineMath.flickers(50) && CineMath.flickers(100), "1/240, 1/48, 1/50 e 1/100 piscam")

    // ---- régua
    let iso = CineMath.isoScale(min: 55, max: 2500)
    for (name, s) in [("ISO", iso), ("branco", CineMath.whiteScale), ("tinta", CineMath.tintScale), ("foco", CineMath.focusScale)] {
      var off = 0.0
      for i in 0...200 { let p = Double(i) / 200; off = max(off, abs(s.position(s.value(p)) - p)) }
      check(off < 1e-9, "régua \(name): ida e volta")
      check(s.settle(-1) == s.low && s.settle(2) == s.high, "régua \(name): para nas pontas")
    }
    check(abs((iso.position(400) - iso.position(200)) - (iso.position(1600) - iso.position(800))) < 1e-9, "ISO: cada dobra anda igual")
    check(iso.settle(iso.position(405)) == 400 && iso.settle(iso.position(360)) == 360, "ISO para em 400, mas deixa escolher 360")
    check(CineMath.whiteScale.settle(CineMath.whiteScale.position(5580)) == 5600, "branco para em 5600")
    for v in iso.stopsAt { check(iso.settle(iso.position(v)) == v, "ISO \(Int(v)) volta igual") }

    // ---- porteiro: dedo a 120 por segundo durante 2 s, parando num valor
    var gate = CineMath.SendGate(), sent: [(at: Double, v: Double)] = [], due: Double?
    for i in 0..<360 {
      let now = Double(i) / 120
      if let d = due, now >= d { due = nil; if let x = gate.flush(now: now) { sent.append((now, x)) } }
      let v = Double(min(i, 240))   // depois de 2 s o dedo fica parado em 240
      if let x = gate.offer(v, now: now) { sent.append((now, x)) } else if gate.waiting != nil && due == nil { due = now + gate.wait(now: now) }
    }
    let gaps = zip(sent.dropFirst(), sent).map { $0.at - $1.at }
    check(sent.last?.v == 240, "o último valor chega")
    check((gaps.min() ?? 0) >= CineMath.SendGate.gap - 1e-9 && sent.count <= 32, "no máximo 15 por segundo (\(sent.count) em 2 s)")
    check(Set(sent.map { $0.v }).count == sent.count, "nunca repete valor")

    gate.begin()
    check(gate.offer(240, now: 100) == 240 && gate.offer(240, now: 101) == nil, "arrasto novo manda o mesmo valor uma vez (podia ter voltado pro automático)")

    // ---- histograma
    func flat(_ stops: Double) -> UInt16 { UInt16((64 + 876 * CineMath.signal(stops: stops, .appleLog)).rounded()) }
    let half = [UInt16](repeating: flat(0.1), count: 500) + [UInt16](repeating: flat(-3.9), count: 300) + [UInt16](repeating: 940, count: 200)
    let none = [UInt16](repeating: 512, count: 1000)
    let h = CineMath.histogram(y: half, cb: none, cr: none, full: false, source: .appleLog, clip: 3.5)
    check(h.bins[CineMath.Histogram.bin(0.1)] == 1, "histograma: o cinza é a faixa mais cheia")
    check(abs(h.bins[CineMath.Histogram.bin(-3.9)] - 0.6) < 0.01, "histograma: -4 stops no lugar certo")
    check(abs(h.clipped - 0.2) < 1e-9 && h.black == 0, "histograma: 20% estourado")
    check(CineMath.histogram(y: [], cb: [], cr: [], full: false, source: .appleLog, clip: 3.5).bins.count == CineMath.Histogram.count, "histograma vazio não quebra")

    if bad > 0 { print("\(bad) falha(s)"); exit(1) }
    print("PASS contas de cinema")
  }
}

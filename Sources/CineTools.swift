import Combine
import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

// 0.16.0 — CONTROLES E MEDIDORES DE CINEMA. Obturador, ISO, branco e foco na tela (também gravando) e três jeitos de medir a luz
// antes de gravar. As contas estão em CineMath.swift (testadas no CI); aqui só tem tela e a ponte com a câmera.

// ================================================================ ajustes manuais
enum ManualTool: String, CaseIterable, Identifiable {
  case lock, shutter, iso, white, focus
  var id: String { rawValue }
  var title: String {
    switch self {
    case .lock: return "Luz e cor"
    case .shutter: return "Obturador"
    case .iso: return "ISO"
    case .white: return "Branco"
    case .focus: return "Foco"
    }
  }
}

/// o que a câmera publica, em valores soltos: a coluna e a faixa não observam a câmera inteira
struct ManualValues: Equatable {
  var ready = false, recording = false, locked = false
  var exposureOK = false, exposureManual = false
  var shutter = 60.0, minShutter = 30.0, maxShutter = 8000.0, fps = 30.0
  var iso = 100.0, minISO = 20.0, maxISO = 2000.0
  var whiteOK = false, whiteManual = false, temperature = 5000.0, tint = 0.0
  var focusOK = false, focusManual = false, focus = 0.0
  init() {}
  init(_ c: NativeCamera) {
    ready = c.ready; recording = c.recording; locked = c.colorLocked
    exposureOK = c.exposureAvailable; exposureManual = c.manualExposure
    shutter = c.shutter; minShutter = c.minShutter; maxShutter = c.maxShutter; fps = c.recordFPS
    iso = c.iso; minISO = c.minISO; maxISO = c.maxISO
    whiteOK = c.whiteBalanceAvailable; whiteManual = c.manualWhiteBalance; temperature = c.temperature; tint = c.tint
    focusOK = c.focusAvailable; focusManual = c.manualFocus; focus = c.lensPosition
  }
  func available(_ t: ManualTool) -> Bool {
    switch t {
    case .lock: return true
    case .shutter, .iso: return exposureOK
    case .white: return whiteOK
    case .focus: return focusOK
    }
  }
  /// parado no valor (manual ou travado) = dourado; o iPhone mexendo sozinho = branco
  func held(_ t: ManualTool) -> Bool {
    switch t {
    case .lock: return locked
    case .shutter, .iso: return exposureManual || locked
    case .white: return whiteManual || locked
    case .focus: return focusManual
    }
  }
  func text(_ t: ManualTool) -> String? {
    switch t {
    case .lock: return nil
    case .shutter: return CineMath.shutterLabel(shutter, fps: fps)
    case .iso: return "ISO \(Int(iso.rounded()))"
    case .white: return "\(Int(temperature.rounded()))K"
    case .focus: return focusManual ? "\(Int((focus * 100).rounded()))%" : "auto"
    }
  }
  func icon(_ t: ManualTool) -> String {
    switch t {
    case .lock: return locked ? "lock.fill" : "lock.open.fill"
    case .shutter: return "circle.lefthalf.filled"
    case .iso: return "sun.max.fill"
    case .white: return "thermometer.medium"
    case .focus: return "scope"
    }
  }
}

/// coluna da direita: toque abre (ou fecha) a faixa daquele ajuste
struct ManualColumn: View {
  let values: ManualValues
  @Binding var open: ManualTool?
  var angle: Double = 0
  private var tools: [ManualTool] { ManualTool.allCases.filter { values.available($0) } }
  var body: some View {
    VStack(spacing: 0) { ForEach(tools) { t in button(t) } }
      .disabled(!values.ready).opacity(values.ready ? 1 : 0.4)
      .contentShape(Rectangle()).onTapGesture {}   // vão entre os ícones não vira foco
  }
  private func button(_ t: ManualTool) -> some View {
    let text = values.text(t)
    return KitRound(icon: values.icon(t), on: values.held(t), value: text, angle: angle, label: t.title) { open = open == t ? nil : t }
      .overlay {
        // o desenho gira em volta do centro do conjunto ícone + número: o anel acompanha
        if open == t {
          Circle().stroke(Color.white, lineWidth: 1.5).frame(width: 42, height: 42).offset(y: text == nil ? 0 : -6.5)
            .rotationEffect(.degrees(angle)).allowsHitTesting(false)
        }
      }
  }
}

/// faixa do ajuste aberto, acima das lentes
struct ManualPanel: View {
  let tool: ManualTool
  let values: ManualValues
  let camera: NativeCamera   // só pra mandar ordens: não observa
  var angle: Double = 0
  var body: some View {
    VStack(spacing: 2) {
      header
      content
    }
    .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
    .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
    .padding(.horizontal, 10)
    .contentShape(Rectangle()).onTapGesture {}
    .disabled(!values.ready).opacity(values.ready ? 1 : 0.5)
  }
  @ViewBuilder private var content: some View {
    switch tool {
    case .lock: lockRow
    case .shutter: shutterRow
    case .iso: isoRow
    case .white: whiteRows
    case .focus: focusRow
    }
  }

  // ---- título e uma dica curta
  private var flicker: Bool { (tool == .shutter || tool == .iso) && values.held(tool) && CineMath.flickers(values.shutter) }
  private var hint: String {
    if flicker { return "Pode piscar com lâmpada" }
    switch tool {
    case .lock: return values.locked ? "Nada muda sozinho" : "O iPhone ajusta sozinho"
    case .shutter: return values.held(tool) ? "O ISO fica parado junto" : "O iPhone ajusta sozinho"
    case .iso: return values.held(tool) ? "O obturador fica parado junto" : "O iPhone ajusta sozinho"
    case .white, .focus: return values.held(tool) ? "" : "O iPhone ajusta sozinho"
    }
  }
  private var header: some View {
    HStack(spacing: 6) {
      Image(systemName: values.icon(tool)).rotationEffect(.degrees(angle))
      Text(tool.title)
      Spacer(minLength: 8)
      if flicker { Image(systemName: "lightbulb.fill").foregroundStyle(Kit.gold).rotationEffect(.degrees(angle)) }
      Text(hint).fontWeight(.medium).foregroundStyle(flicker ? Kit.gold : Color.white.opacity(0.7)).lineLimit(1).minimumScaleFactor(0.8)
    }
    .font(.system(size: 12, weight: .bold)).foregroundStyle(.white).frame(height: 18)
  }

  // ---- travar tudo
  private var lockRow: some View {
    HStack(spacing: 8) {
      KitPill(text: "Auto", icon: "a.circle.fill", on: !values.locked && !values.exposureManual && !values.whiteManual) { camera.lockColor(false) }
      KitPill(text: "Travar luz e cor", icon: "lock.fill", on: values.locked) { camera.lockColor(true) }
      Spacer(minLength: 0)
    }
  }

  // ---- obturador
  private var options: [CineMath.ShutterOption] { CineMath.shutterOptions(fps: values.fps, min: values.minShutter, max: values.maxShutter) }
  private func chosen(_ o: CineMath.ShutterOption) -> Bool { values.held(.shutter) && abs(values.shutter - o.shutter) / o.shutter < 0.03 }
  private var shutterRow: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        autoExposure
        ForEach(options) { o in
          KitPill(text: o.title, icon: CineMath.flickers(o.shutter) ? "lightbulb" : nil, on: chosen(o)) {
            keepWhite()
            if let a = o.angle { camera.setShutterAngle(a) } else { camera.setExposure(true, shutter: o.shutter) }
          }
        }
      }
    }.frame(height: 46)
  }
  private var autoExposure: some View {
    KitPill(text: "Auto", icon: "a.circle.fill", on: !values.held(.iso)) { keepWhite(); camera.setExposure(false) }
  }

  // ---- ISO
  private var isoRow: some View {
    HStack(spacing: 10) {
      autoExposure
      CineRuler(name: "ISO", scale: CineMath.isoScale(min: values.minISO, max: values.maxISO), value: values.iso, on: values.held(.iso), quiet: values.recording,
        marks: [100, 200, 400, 800, 1600, 3200], text: { "\(Int($0.rounded()))" }) { v in keepWhite(); camera.setExposure(true, iso: v) }
    }.frame(height: 50)
  }

  // ---- branco
  private func isWhite(_ k: Double) -> Bool { values.held(.white) && abs(values.temperature - k) < 60 }
  private static func whiteIcon(_ k: Double) -> String? { k < 4000 ? "lightbulb.fill" : k < 5000 ? nil : k < 6000 ? "sun.max.fill" : "cloud.fill" }
  private var whiteRows: some View {
    VStack(spacing: 0) {
      whitePills.frame(height: 46)
      whiteRuler.frame(height: 50)
      tintRuler.frame(height: 50)
    }
  }
  private var whitePills: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        KitPill(text: "Auto", icon: "a.circle.fill", on: !values.held(.white)) { keepLight(); camera.setWhiteBalance(false) }
        ForEach(CineMath.whiteUsual, id: \.self) { k in
          KitPill(text: "\(Int(k))", icon: Self.whiteIcon(k), on: isWhite(k)) { setWhite(k, 0) }
        }
      }
    }
  }
  private var whiteRuler: some View {
    CineRuler(name: "Temperatura", scale: CineMath.whiteScale, value: values.temperature, on: values.held(.white), quiet: values.recording,
      marks: CineMath.whiteUsual, text: { "\(Int($0.rounded()))K" }) { v in setWhite(v, values.tint) }
  }
  private var tintRuler: some View {
    CineRuler(name: "Tinta, do verde ao magenta", scale: CineMath.tintScale, value: values.tint, on: values.held(.white), quiet: values.recording,
      marks: [0], text: { $0.rounded() == 0 ? "0" : String(format: "%+.0f", $0) }, left: "circle.fill", right: "circle.fill", tintEnds: true) { v in setWhite(values.temperature, v) }
  }
  private func setWhite(_ k: Double, _ tint: Double) { keepLight(); camera.setWhiteBalance(true, temperature: k, tint: tint) }

  // ---- foco
  private var focusRow: some View {
    HStack(spacing: 10) {
      KitPill(text: "Auto", icon: "a.circle.fill", on: !values.focusManual) { camera.setFocus(false) }
      CineRuler(name: "Foco, do perto ao longe", scale: CineMath.focusScale, value: values.focus, on: values.focusManual, quiet: values.recording,
        marks: [], text: { "\(Int(($0 * 100).rounded()))%" }, left: "camera.macro", right: "mountain.2.fill") { v in camera.setFocus(true, position: v) }
    }.frame(height: 50)
  }

  // Saindo do "travar luz e cor" por um ajuste só, a câmera apaga o cadeado inteiro, mas o outro continua parado no aparelho: vira
  // manual no valor em que está, pra tela dizer a verdade (sem valor novo = a imagem não muda).
  private func keepWhite() { if values.locked { camera.setWhiteBalance(true) } }
  private func keepLight() { if values.locked { camera.setExposure(true) } }
}

// ================================================================ régua
/// manda pra câmera no máximo 15 vezes por segundo, e o último valor sempre chega (mesmo se a faixa fechar)
final class RulerSender: @unchecked Sendable {
  private var gate = CineMath.SendGate()
  private var booked = false
  private var send: ((Double) -> Void)?
  func begin() { gate.begin() }
  func offer(_ v: Double, _ f: @escaping (Double) -> Void) {   // thread principal
    send = f
    let now = CACurrentMediaTime()
    if let x = gate.offer(v, now: now) { f(x); return }
    guard gate.waiting != nil, !booked else { return }
    booked = true
    DispatchQueue.main.asyncAfter(deadline: .now() + gate.wait(now: now)) {
      self.booked = false
      if let x = self.gate.flush(now: CACurrentMediaTime()) { self.send?(x) }
    }
  }
}

/// traços da régua num desenho só
struct RulerTicks: Shape {
  let at: [Double]
  let tall: CGFloat
  func path(in r: CGRect) -> Path {
    var p = Path()
    for a in at { let x = r.minX + r.width * CGFloat(a); p.move(to: CGPoint(x: x, y: r.midY - tall / 2)); p.addLine(to: CGPoint(x: x, y: r.midY + tall / 2)) }
    return p
  }
}

/// régua de arrastar: anda a partir do valor atual (encostar o dedo nunca pula), para nos valores de costume
struct CineRuler: View {
  let name: String
  let scale: CineMath.Scale
  let value: Double
  let on: Bool
  let quiet: Bool            // gravando: sem toque vibrando (o microfone pega)
  let marks: [Double]
  let text: (Double) -> String
  let left: String?
  let right: String?
  let tintEnds: Bool
  let send: (Double) -> Void
  init(name: String, scale: CineMath.Scale, value: Double, on: Bool, quiet: Bool, marks: [Double], text: @escaping (Double) -> String, left: String? = nil, right: String? = nil, tintEnds: Bool = false, send: @escaping (Double) -> Void) {
    self.name = name; self.scale = scale; self.value = value; self.on = on; self.quiet = quiet; self.marks = marks; self.text = text
    self.left = left; self.right = right; self.tintEnds = tintEnds; self.send = send
  }
  @State private var sender = RulerSender()
  @State private var origin: CGPoint?
  @State private var from = 0.0
  @State private var held: Double?
  @State private var turn = 0
  @GestureState private var dragging = false
  private var shown: Double { held ?? value }
  private var color: Color { on || dragging ? Kit.gold : .white }
  var body: some View {
    HStack(spacing: 8) {
      Text(text(shown)).font(.system(size: 14, weight: .bold)).monospacedDigit().foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.7).frame(width: 52, alignment: .leading)
      if let left { end(left, tintEnds ? Color.green : .white) }
      GeometryReader { g in track(g.size) }
      if let right { end(right, tintEnds ? Color(red: 1, green: 0.35, blue: 0.9) : .white) }
    }
    .onChange(of: dragging) { _, now in if !now { release() } }
    .onChange(of: value) { _, _ in if !dragging { held = nil } }
    .accessibilityElement(children: .ignore).accessibilityLabel(name).accessibilityValue(text(shown))
    .accessibilityAdjustableAction { d in
      let p = scale.position(shown)
      send(scale.settle(d == .increment ? p + 0.05 : p - 0.05))
    }
  }
  private func end(_ icon: String, _ c: Color) -> some View { Image(systemName: icon).font(.system(size: 12, weight: .bold)).foregroundStyle(c.opacity(0.85)) }
  private func track(_ size: CGSize) -> some View {
    let labeled = marks.filter { $0 >= scale.low && $0 <= scale.high }
    let x = size.width * CGFloat(scale.position(shown))
    return ZStack {
      Capsule().fill(Color.white.opacity(0.25)).frame(height: 3)
      RulerTicks(at: scale.stopsAt.map { scale.position($0) }, tall: 9).stroke(Color.white.opacity(0.45), lineWidth: 1)
      RulerTicks(at: labeled.map { scale.position($0) }, tall: 15).stroke(Color.white.opacity(0.8), lineWidth: 1.5)
      ForEach(labeled, id: \.self) { m in
        Text(verbatim: "\(Int(m))").font(.system(size: 9, weight: .semibold)).monospacedDigit().foregroundStyle(.white.opacity(0.65))
          .position(x: size.width * CGFloat(scale.position(m)), y: size.height / 2 + 17)
      }
      Circle().fill(color).frame(width: 22, height: 22).shadow(color: .black.opacity(0.6), radius: 2).position(x: x, y: size.height / 2)
    }
    .contentShape(Rectangle())
    .gesture(DragGesture(minimumDistance: 2).updating($dragging) { _, s, _ in s = true }.onChanged { g in move(g, size.width) })
  }
  private func move(_ g: DragGesture.Value, _ width: CGFloat) {
    guard width > 1 else { return }
    if origin != g.startLocation { origin = g.startLocation; from = scale.position(shown); turn += 1; sender.begin() }
    let v = scale.settle(from + Double(g.translation.width / width))
    guard v != shown else { return }
    held = v
    if !quiet, scale.stopsAt.contains(v) { Kit.tap(.light) }
    sender.offer(v, send)
  }
  /// soltou: segura o valor escolhido até a câmera responder; se ela não aceitar, volta pro valor de verdade
  private func release() {
    origin = nil
    let t = turn
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if turn == t && !dragging { held = nil } }
  }
}

// ================================================================ medidores de exposição (só antes de gravar, com o aparelho frio)
/// Liga, desliga e mantém em dia a tabela de cor do assistente. Desliga sozinho ao gravar ou esquentar, mesmo com a faixa fechada.
final class AssistState: ObservableObject, @unchecked Sendable {
  static let shared = AssistState()
  @Published private(set) var assist = ExposureAssist.off
  @Published private(set) var histogramOn = false
  @Published private(set) var source = SourceColor.appleLog
  @Published private(set) var clip = CineMath.clipStep(.appleLog, iso: 400)   // stops acima do cinza onde estoura, no ISO de agora
  @Published private(set) var why = ""        // por que desligou (ou não ligou)
  @Published private(set) var hot = false     // o motivo foi calor: aparece na tela, não só na faixa
  let histogram = HistogramModel()
  private var iso = 400.0, recording = false, heat = 0, build = 0
  private var built: (assist: ExposureAssist, source: SourceColor, clip: Double) = (.off, .appleLog, 0)
  private var setCube: ((Data?, Int) -> Void)?
  private var bag = Set<AnyCancellable>()

  /// uma vez, ao abrir a câmera (thread principal). `setCube` = PreviewRenderer.setAssist
  func attach(_ camera: NativeCamera, setCube f: @escaping (Data?, Int) -> Void) {
    bag.removeAll(); setCube = f
    camera.$recording.removeDuplicates().sink { [weak self] v in self?.recordingChanged(v) }.store(in: &bag)
    camera.$iso.removeDuplicates().sink { [weak self] v in self?.iso = v; self?.refresh() }.store(in: &bag)
    camera.$logEnabled.combineLatest(camera.$hdrEnabled).sink { [weak self] log, hdr in
      guard let self else { return }
      let s: SourceColor = log ? .appleLog : hdr ? .hlg : .sdr
      if s != self.source { self.source = s; self.refresh() }
    }.store(in: &bag)
    DeviceStatus.shared.$heat.removeDuplicates().sink { [weak self] v in self?.heatChanged(v) }.store(in: &bag)
  }
  func toggle(_ a: ExposureAssist) {
    if assist == a { assist = .off; clear(); refresh(); return }
    guard allowed() else { return }
    assist = a; refresh()
  }
  func toggleHistogram() {
    if histogramOn { histogramOn = false; clear(); refresh(); return }
    guard allowed() else { return }
    histogramOn = true; refresh()
  }
  func clear() { if !why.isEmpty { why = "" }; if hot { hot = false } }

  private func allowed() -> Bool {
    clear()
    if recording { why = "Gravando não liga: a força do iPhone fica toda pro arquivo."; return false }
    if heat >= 2 { why = "O iPhone está quente. Ligue de novo quando esfriar."; return false }
    return true
  }
  private func recordingChanged(_ v: Bool) {
    recording = v
    if v { shut("Desligou pra gravar: a força do iPhone fica toda pro arquivo.", heat: false) } else { refresh() }
  }
  private func heatChanged(_ v: Int) {
    heat = v
    if v >= 2 { shut("O iPhone esquentou e os medidores de luz desligaram. Ligue de novo quando esfriar.", heat: true) }
  }
  private func shut(_ reason: String, heat h: Bool) {
    guard assist != .off || histogramOn else { return }
    assist = .off; histogramOn = false; why = reason; hot = h
    refresh()
  }
  private func refresh() {
    if !recording { let c = CineMath.clipStep(source, iso: iso); if c != clip { clip = c } }
    histogram.set(on: histogramOn, source: source, clip: clip)
    let want = (assist: assist, source: source, clip: clip)
    if want.assist == built.assist && (want.assist == .off || (want.source == built.source && want.clip == built.clip)) { return }
    built = want; build += 1
    guard want.assist != .off else { setCube?(nil, ExposureAssist.size); return }
    let n = build, light = iso
    DispatchQueue.global(qos: .userInitiated).async {
      let data = ExposureAssist.cube(want.assist, source: want.source, size: ExposureAssist.size, iso: light)
      DispatchQueue.main.async { if self.build == n { self.setCube?(data, ExposureAssist.size) } }
    }
  }
}

/// histograma 4 vezes por segundo no máximo, com os pontos COPIADOS na hora (segurar o quadro trava a câmera)
final class HistogramModel: ObservableObject, @unchecked Sendable {
  @Published private(set) var data = CineMath.Histogram()
  @Published private(set) var on = false
  @Published private(set) var clip = 3.5
  @Published private(set) var blind = false   // formato de quadro que não dá pra ler
  private let queue = DispatchQueue(label: "cowboy.histogram", qos: .utility)
  private let lock = NSLock()
  private var active = false, busy = false, next = 0.0, source = SourceColor.appleLog, limit = 3.5
  static let every = 0.25, skip = 8

  func set(on v: Bool, source s: SourceColor, clip c: Double) {   // thread principal
    lock.lock(); active = v; source = s; limit = c; lock.unlock()
    if clip != c { clip = c }
    if on != v { on = v; data = CineMath.Histogram(); blind = false }
  }
  /// fila dos quadros rápidos da prévia
  func take(_ pb: CVPixelBuffer) {
    lock.lock()
    let now = CACurrentMediaTime()
    guard active, !busy, now >= next else { lock.unlock(); return }
    busy = true; next = now + Self.every
    let s = source, c = limit
    lock.unlock()
    guard let p = Self.samples(pb) else {
      free(); DispatchQueue.main.async { if self.on && !self.blind { self.blind = true } }
      return
    }
    queue.async {
      let h = CineMath.histogram(y: p.y, cb: p.cb, cr: p.cr, full: p.full, source: s, clip: c)
      self.free()
      DispatchQueue.main.async { if self.on && self.data != h { self.data = h } }
    }
  }
  private func free() { lock.lock(); busy = false; lock.unlock() }

  struct Samples { var y: [UInt16] = [], cb: [UInt16] = [], cr: [UInt16] = []; var full = false }
  /// 1 ponto a cada 8 nos dois sentidos, sempre em 10 bits
  static func samples(_ pb: CVPixelBuffer) -> Samples? {
    var out = Samples(), ten = true, half = true   // half = 4:2:0 (cor com metade das linhas)
    switch CVPixelBufferGetPixelFormatType(pb) {
    case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: break
    case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: out.full = true
    case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: half = false
    case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange: half = false; out.full = true
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: ten = false
    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: ten = false; out.full = true
    default: return nil
    }
    guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
    let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0), ch = CVPixelBufferGetHeightOfPlane(pb, 1)
    let yr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
    let n = (w / skip + 1) * (h / skip + 1)
    out.y.reserveCapacity(n); out.cb.reserveCapacity(n); out.cr.reserveCapacity(n)
    for j in stride(from: skip / 2, to: h, by: skip) {
      let a = yp + j * yr, b = cp + min(ch - 1, half ? j / 2 : j) * cr
      if ten {
        let ya = a.assumingMemoryBound(to: UInt16.self), ca = b.assumingMemoryBound(to: UInt16.self)
        for x in stride(from: skip / 2, to: w - 1, by: skip) { let k = x / 2 * 2; out.y.append(ya[x] >> 6); out.cb.append(ca[k] >> 6); out.cr.append(ca[k + 1] >> 6) }
      } else {
        let ya = a.assumingMemoryBound(to: UInt8.self), ca = b.assumingMemoryBound(to: UInt8.self)
        for x in stride(from: skip / 2, to: w - 1, by: skip) { let k = x / 2 * 2; out.y.append(UInt16(ya[x]) << 2); out.cb.append(UInt16(ca[k]) << 2); out.cr.append(UInt16(ca[k + 1]) << 2) }
      }
    }
    return out
  }
}

struct HistogramBars: Shape {
  let bins: [Float]
  func path(in r: CGRect) -> Path {
    var p = Path()
    guard !bins.isEmpty else { return p }
    let w = r.width / CGFloat(bins.count)
    for (i, b) in bins.enumerated() where b > 0 {
      let h = max(1, r.height * CGFloat(b))
      p.addRect(CGRect(x: r.minX + CGFloat(i) * w, y: r.maxY - h, width: w, height: h))
    }
    return p
  }
}

/// histograma em stops: verde = cinza 18%, vermelho = onde estoura, azul = preto sem detalhe
struct HistogramView: View {
  @ObservedObject var model: HistogramModel
  private let size = CGSize(width: 168, height: 52)
  var body: some View {
    if model.on { box }
  }
  private var box: some View {
    VStack(alignment: .leading, spacing: 2) {
      if model.blind { Text("Sem leitura neste formato").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).frame(width: size.width, height: size.height) }
      else { graph; scaleRow; ends }
    }
    .padding(8).background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10)).allowsHitTesting(false)
    .accessibilityElement(children: .ignore).accessibilityLabel("Histograma").accessibilityValue("estouro \(Self.percent(model.data.clipped)), preto \(Self.percent(model.data.black))")
  }
  private func x(_ stops: Double) -> CGFloat { size.width * CGFloat(CineMath.Histogram.position(stops)) }
  private var graph: some View {
    let burn = x(model.clip), dark = x(-7)
    return ZStack(alignment: .topLeading) {
      Rectangle().fill(Color.blue.opacity(0.35)).frame(width: dark, height: size.height)
      Rectangle().fill(Kit.red.opacity(0.35)).frame(width: max(0, size.width - burn), height: size.height).offset(x: burn)
      HistogramBars(bins: model.data.bins).fill(Color.white.opacity(0.9)).frame(width: size.width, height: size.height)
      Rectangle().fill(Color.green).frame(width: 1.5, height: size.height).offset(x: x(0) - 0.75)
      Rectangle().fill(Kit.red).frame(width: 1.5, height: size.height).offset(x: burn - 0.75)
    }.frame(width: size.width, height: size.height, alignment: .topLeading)
  }
  private var scaleRow: some View {
    ZStack(alignment: .topLeading) {
      mark("-6", -6, .white.opacity(0.65)); mark("-3", -3, .white.opacity(0.65)); mark("18%", 0, .green); mark("+3", 3, .white.opacity(0.65)); mark("+6", 6, .white.opacity(0.65))
    }.frame(width: size.width, height: 11)
  }
  private func mark(_ t: String, _ stops: Double, _ c: Color) -> some View {
    Text(t).font(.system(size: 9, weight: .bold)).monospacedDigit().foregroundStyle(c).fixedSize().position(x: x(stops), y: 5)
  }
  private var ends: some View {
    HStack(spacing: 4) {
      Image(systemName: "moon.fill").foregroundStyle(Color(red: 0.45, green: 0.6, blue: 1)); Text(Self.percent(model.data.black))
      Spacer(minLength: 0)
      Image(systemName: "sun.max.fill").foregroundStyle(Kit.red); Text(Self.percent(model.data.clipped))
    }.font(.system(size: 10, weight: .bold)).monospacedDigit().foregroundStyle(.white).frame(width: size.width)
  }
  static func percent(_ f: Double) -> String { f <= 0 ? "0%" : f < 0.01 ? "<1%" : "\(Int((f * 100).rounded()))%" }
}

/// o que cada cor quer dizer (e o aviso de que desligou por calor)
struct AssistLegend: View {
  @ObservedObject var state: AssistState
  var body: some View {
    if state.assist == .falseColor { strip }
    else if state.assist == .clip { pair }
    else if state.hot && !state.why.isEmpty { KitBanner(level: .warn, text: state.why, close: { state.clear() }).padding(.horizontal, 10) }
  }
  private static func color(_ c: SIMD3<Double>) -> Color { Color(red: c.x, green: c.y, blue: c.z) }
  private var strip: some View {
    HStack(spacing: 2) {
      ForEach(ExposureBand.visible(clip: state.clip)) { b in
        VStack(spacing: 2) {
          Rectangle().fill(Self.color(b.rgb)).frame(height: 9)
          Text(b.label).font(.system(size: 10, weight: .bold)).monospacedDigit().foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
        }.frame(width: 42)
      }
    }
    .padding(6).background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 9)).allowsHitTesting(false)
    .accessibilityElement(children: .ignore).accessibilityLabel("Cor falsa: verde é o cinza 18%, rosa é pele clara, vermelho é estouro")
  }
  private var pair: some View {
    HStack(spacing: 14) {
      item(Color(red: 1, green: 0.05, blue: 0.05), "estourado"); item(Color(red: 0.05, green: 0.15, blue: 1), "preto sem detalhe")
    }
    .padding(.horizontal, 10).padding(.vertical, 7).background(Color.black.opacity(0.55), in: Capsule()).allowsHitTesting(false)
  }
  private func item(_ c: Color, _ t: String) -> some View {
    HStack(spacing: 5) { RoundedRectangle(cornerRadius: 3).fill(c).frame(width: 14, height: 14); Text(t).font(.system(size: 11, weight: .bold)).foregroundStyle(.white) }
  }
}

/// pílulas dos medidores
struct AssistPanel: View {
  @ObservedObject var state: AssistState
  var body: some View {
    VStack(spacing: 2) {
      if let line = note {
        Text(line).font(.system(size: 12, weight: .semibold)).foregroundStyle(state.why.isEmpty ? Color.white.opacity(0.75) : Kit.gold)
          .lineLimit(2).multilineTextAlignment(.center).frame(maxWidth: .infinity)
      }
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          KitPill(text: "Cor falsa", icon: "paintpalette.fill", on: state.assist == .falseColor) { state.toggle(.falseColor) }
          KitPill(text: "Estouro", icon: "exclamationmark.triangle.fill", on: state.assist == .clip) { state.toggle(.clip) }
          KitPill(text: "Histograma", icon: "chart.bar.fill", on: state.histogramOn) { state.toggleHistogram() }
        }
      }.frame(height: 46)
    }
    .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 4)
    .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16)).padding(.horizontal, 10)
    .contentShape(Rectangle()).onTapGesture {}
  }
  private var note: String? {
    if !state.why.isEmpty { return state.hot ? nil : state.why }   // quente: o aviso logo acima já diz
    guard state.assist != .off || state.histogramOn else { return nil }
    return state.source == .sdr ? "Sem Log, a medida é aproximada." : "O ponto de estouro é estimado pelo ISO. O vídeo gravado não muda."
  }
}

#if targetEnvironment(simulator)
extension AssistState {
  /// estado de mentira, sem câmera ligada
  @MainActor func demo(_ a: ExposureAssist, histogram h: Bool = false, iso i: Double = 2000, why w: String = "", hot t: Bool = false) {
    assist = a; histogramOn = h; source = .appleLog; clip = CineMath.clipStep(.appleLog, iso: i); why = w; hot = t
    histogram.demo(h ? Demo.chart(step: 20) : nil, clip: clip)
  }
}
extension HistogramModel {
  @MainActor func demo(_ pb: CVPixelBuffer?, clip c: Double) {
    clip = c; on = pb != nil
    guard let pb, let p = Self.samples(pb) else { return }
    data = CineMath.histogram(y: p.y, cb: p.cb, cr: p.cr, full: p.full, source: .appleLog, clip: c)
  }
}
extension Demo {
  /// carta de teste passada pela MESMA tabela que a prévia usa (nil = Log cru)
  @MainActor private static func cineChart(_ cube: Data?) -> some View {
    var picture: UIImage?
    if let pb = chart(step: 20) {
      let image = PreviewRenderer.filtered(PreviewRenderer.oriented(pb, .right, mirrored: false), cube: cube, size: ExposureAssist.size)
      let options: [CIContextOption: Any] = [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()]
      if let cg = CIContext(options: options).createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()) { picture = UIImage(cgImage: cg) }
    }
    return ZStack { Color.black; if let picture { Image(uiImage: picture).resizable().scaledToFit() } }.ignoresSafeArea()
  }
  @MainActor private static func cineValues(recording: Bool, manual: Bool, locked: Bool = false) -> ManualValues {
    var v = ManualValues()
    v.ready = true; v.recording = recording; v.locked = locked; v.exposureOK = true; v.whiteOK = true; v.focusOK = true
    v.exposureManual = manual; v.whiteManual = manual; v.focusManual = manual
    v.shutter = 60; v.iso = 320; v.minISO = 55; v.maxISO = 2500; v.temperature = 5600; v.tint = 4; v.focus = 0.42
    return v
  }
  /// coluna da direita + a faixa do ajuste aberto (nil = só a coluna)
  @MainActor static func cineManual(_ tool: ManualTool?, manual: Bool = true, locked: Bool = false, shutter: Double = 60, recording: Bool = false, angle: Double = 0) -> AnyView {
    var v = cineValues(recording: recording, manual: manual, locked: locked)
    v.shutter = shutter
    let camera = NativeCamera()
    return AnyView(ZStack {
      cineChart(nil)
      ManualColumn(values: v, open: .constant(tool), angle: angle).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(.top, 90).padding(.trailing, 10)
      if let tool { ManualPanel(tool: tool, values: v, camera: camera, angle: angle).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 200) }
    }.preferredColorScheme(.dark))
  }
  /// cor falsa ou estouro em cima da carta, com a legenda e a faixa. ISO 2000 mostra todas as faixas; 400 estoura antes do +4
  @MainActor static func cineAssist(_ a: ExposureAssist, histogram: Bool = false, iso: Double = 2000) -> AnyView {
    let s = AssistState.shared
    s.demo(a, histogram: histogram, iso: iso)
    return AnyView(ZStack {
      cineChart(ExposureAssist.cube(a, source: .appleLog, size: ExposureAssist.size, iso: iso))
      HistogramView(model: s.histogram).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(.top, 90).padding(.leading, 12)
      VStack(spacing: 8) { AssistLegend(state: s); AssistPanel(state: s) }.frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 200)
    }.preferredColorScheme(.dark))
  }
  /// desligou sozinho por calor: o aviso fica até tocar
  @MainActor static func cineHot() -> AnyView {
    let s = AssistState.shared
    s.demo(.off, why: "O iPhone esquentou e os medidores de luz desligaram. Ligue de novo quando esfriar.", hot: true)
    return AnyView(ZStack {
      cineChart(nil)
      VStack(spacing: 8) { AssistLegend(state: s); AssistPanel(state: s) }.frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 200)
    }.preferredColorScheme(.dark))
  }
}
#endif

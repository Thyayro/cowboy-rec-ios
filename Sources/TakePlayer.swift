import AVFoundation
import Combine
import CoreImage
import ImageIO
import MetalKit
import SwiftUI

// TOCADOR DAS TOMADAS (0.16.0). O arquivo é gravado deitado (como o sensor entrega) e em Apple Log: aqui o quadro sai do tocador em
// 10 bits, sem conversão nenhuma, e a gente gira e dá a cor com a MESMA conta da prévia e da nuvem (ColorMath). Parado = zero desenho.

/// dispara uma vez só (limite de tempo x resposta)
final class TakeOnce<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var f: ((T) -> Void)?
  init(_ f: @escaping (T) -> Void) { self.f = f }
  func run(_ v: T) { lock.lock(); let g = f; f = nil; lock.unlock(); g?(v) }
}

// ------------------------------------------------------------------ como a tomada foi gravada
struct TakeInfo: Equatable {
  var rotation = 0, width = 0, height = 0, fps = 30.0
  var source = SourceColor.sdr, cooked = true
  var look = LookPreset.named("natural")

  /// ficha da tomada (take.json) e, na falta dela, o próprio cabeçalho do vídeo. Lê disco: fora da thread da tela
  static func load(_ cid: String, header: URL?) -> TakeInfo {
    let dir = CloudStream.shared.sideFile(cid, kind: "thumb").deletingLastPathComponent()
    let sheet = (try? Data(contentsOf: dir.appendingPathComponent("take.json"))).flatMap { try? JSONDecoder().decode(CloudStream.Manifest.self, from: $0) }
    let body = (sheet.flatMap { try? JSONSerialization.jsonObject(with: $0.body) } as? [String: Any]) ?? [:]
    return make(body, header: header.flatMap { try? Data(contentsOf: $0) })
  }
  static func make(_ body: [String: Any], header: Data?) -> TakeInfo {
    var i = TakeInfo()
    let s = (body["settings"] as? [String: Any]) ?? [:], h = header.map { Self.read($0) }
    let turn: Double = (s["rotation"] as? NSNumber)?.doubleValue ?? Double(h?.rotation ?? 0)
    i.rotation = ((Int(turn.rounded()) % 360) + 360) % 360
    i.width = (s["width"] as? NSNumber)?.intValue ?? 0; i.height = (s["height"] as? NSNumber)?.intValue ?? 0
    if let f = (s["frameRate"] as? NSNumber)?.doubleValue, f >= 1, f <= 480 { i.fps = f }
    if let c = s["color_profile"] as? String { i.source = c == "applelog" ? .appleLog : c == "hlg" ? .hlg : .sdr } else { i.source = h?.source ?? .sdr }
    i.cooked = s["baked"] != nil
    if let l = body["look"] as? [String: Any], let p = l["p"] as? [String: Any] {
      var n: [String: Double] = [:]
      for (k, v) in p { if let x = (v as? NSNumber)?.doubleValue { n[k] = x } }
      i.look = LookPreset(id: l["id"] as? String ?? "look", label: "", p: n)
    }
    return i
  }
  /// giro (matriz do tkhd) e cor (nclx) direto dos bytes do cabeçalho: serve pra tomada recuperada, que perdeu a ficha
  static func read(_ d: Data) -> (rotation: Int, source: SourceColor?) {
    let b = [UInt8](d.prefix(1 << 16))
    func u16(_ p: Int) -> Int { p + 1 < b.count ? Int(b[p]) << 8 | Int(b[p + 1]) : 0 }
    func fix(_ p: Int) -> Double {   // número 16.16 com sinal
      let high = UInt32(u16(p)), low = UInt32(u16(p + 2))
      let bits: UInt32 = high << 16 | low
      return Double(Int32(bitPattern: bits)) / 65536
    }
    func all(_ tag: String) -> [Int] {
      let t = Array(tag.utf8); guard b.count > 8 else { return [] }
      var out: [Int] = []
      for k in 0..<(b.count - 4) where b[k] == t[0] { if b[k + 1] == t[1], b[k + 2] == t[2], b[k + 3] == t[3] { out.append(k + 4) } }
      return out
    }
    var rotation = 0, source: SourceColor?
    for p in all("tkhd") where p < b.count {
      let m = p + (b[p] == 1 ? 52 : 40)
      guard fix(m + 36) > 0 else { continue }   // faixa de som não tem largura
      rotation = Int((atan2(fix(m + 4), fix(m)) * 180 / .pi).rounded()); break
    }
    if let p = all("nclx").first {
      let wide = u16(p) == 9, curve = u16(p + 2)
      source = curve == 18 ? .hlg : wide && curve == 2 ? .appleLog : .sdr
    }
    return (rotation, source)
  }
  func orientation(_ pb: CVPixelBuffer) -> CGImagePropertyOrientation {
    // se o tocador já entregou em pé um arquivo que foi gravado deitado, não gira de novo
    if rotation == 90 || rotation == 270, width > height, CVPixelBufferGetHeight(pb) > CVPixelBufferGetWidth(pb) { return .up }
    return NativeCamera.orientation(Double(rotation))
  }
}

// ------------------------------------------------------------------ cor e giro
enum TakeColor {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var cubes: [String: Data] = [:]
  /// tabela "como foi gravado -> cor normal" (+ o look escolhido, igual a nuvem faz); nil = a imagem já está pronta
  static func cube(_ i: TakeInfo, raw: Bool) -> Data? {
    let plain = LookPreset.named("natural"), look = raw || i.cooked ? plain : i.look
    guard let fn = ColorMath.previewTransform(source: i.source, rawLog: raw, look: look) else { return nil }
    let key = i.source.rawValue + "|" + look.p.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    lock.lock(); let have = cubes[key]; lock.unlock()
    if let have { return have }
    let floats: [Float] = ColorMath.cubeFloats(fn)
    let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
    lock.lock(); cubes[key] = data; lock.unlock()
    return data
  }
  /// quadro em pé, ainda sem a cor (a tabela entra depois de reduzir: muito menos conta)
  static func upright(_ pb: CVPixelBuffer, _ i: TakeInfo) -> CIImage {
    if CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) == nil {
      CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, i.source == .sdr ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
    }
    return PreviewRenderer.oriented(pb, i.orientation(pb), mirrored: false)
  }
  static let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
  static func jpeg(_ pb: CVPixelBuffer, _ i: TakeInfo, side: CGFloat) -> Data? {
    var image = upright(pb, i)
    let k = side / max(1, max(image.extent.width, image.extent.height))
    image = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
    image = PreviewRenderer.filtered(image, cube: cube(i, raw: false), size: 33)
    image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return context.jpegRepresentation(of: image, colorSpace: space, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
  }
}

// ------------------------------------------------------------------ abrir de verdade um arquivo local
enum TakeFrame {
  /// decodifica o 1º quadro (bloqueia: nunca na thread da tela)
  static func first(_ url: URL, limit: Double = 8) -> CVPixelBuffer? {
    let asset = AVURLAsset(url: url)
    guard let track = asset.tracks(withMediaType: .video).first else { return nil }
    let ten = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, eight = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, key = kCVPixelBufferPixelFormatTypeKey as String
    let ways: [[String: Any]] = [[key: ten, AVVideoAllowWideColorKey: true], [key: ten], [key: eight]]
    let until = CACurrentMediaTime() + limit
    for w in ways where CACurrentMediaTime() < until { if let pb = read(asset, track, w, until - CACurrentMediaTime()) { return pb } }
    return nil
  }
  private static func read(_ asset: AVAsset, _ track: AVAssetTrack, _ settings: [String: Any], _ limit: Double) -> CVPixelBuffer? {
    guard let reader = try? AVAssetReader(asset: asset) else { return nil }
    var out: AVAssetReaderTrackOutput?, ok = false
    let bad = CowboyObjC.catching {
      let o = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
      o.alwaysCopiesSampleData = false
      if reader.canAdd(o) { reader.add(o); out = o; ok = reader.startReading() }
    }
    guard bad == nil, ok, let out else { return nil }
    let stop = DispatchWorkItem { reader.cancelReading() }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.5, limit), execute: stop)
    defer { stop.cancel(); if reader.status == .reading { reader.cancelReading() } }
    for _ in 0..<12 {
      guard let s = out.copyNextSampleBuffer() else { return nil }
      if let pb = CMSampleBufferGetImageBuffer(s) { return pb }
    }
    return nil
  }
  /// cabeçalho + 1º pedaço num arquivo temporário (quem chama apaga): é o menor MP4 que o iPhone abre
  static func join(_ header: URL, _ piece: URL, name: String) -> URL? {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("quadro-\(name).mp4")
    guard FileManager.default.createFile(atPath: out.path, contents: nil), let w = try? FileHandle(forWritingTo: out) else { return nil }
    defer { try? w.close() }
    for u in [header, piece] {
      guard let r = try? FileHandle(forReadingFrom: u) else { try? FileManager.default.removeItem(at: out); return nil }
      defer { try? r.close() }
      var more = true
      while more {
        let ok = autoreleasepool { () -> Bool in
          guard let d = try? r.read(upToCount: 1 << 20), !d.isEmpty else { more = false; return true }
          return (try? w.write(contentsOf: d)) != nil
        }
        if !ok { try? FileManager.default.removeItem(at: out); return nil }   // disco cheio
      }
    }
    return out
  }
}

/// a tomada resgatada só sobe se o vídeo abrir DE VERDADE: 1 quadro decodificado, com limite de tempo (ver CloudStream.opens)
enum TakeOpener {
  static func opens(_ url: URL) async -> Bool {
    await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
      let once = TakeOnce<Bool> { c.resume(returning: $0) }
      DispatchQueue.global(qos: .utility).async { once.run(TakeFrame.first(url, limit: 8) != nil) }
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12) { once.run(false) }
    }
  }
}

// ------------------------------------------------------------------ som: pega pra tocar, devolve como estava (a câmera grava depois)
enum TakeSound {
  private static let queue = DispatchQueue(label: "cowboy.tocador.som", qos: .userInitiated)
  nonisolated(unsafe) private static var before: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
  /// na thread da tela de propósito: entra na fila antes de qualquer `end`, então fechar na hora nunca deixa o som preso no modo de tocar
  @MainActor static func begin() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      queue.async {
        let s = AVAudioSession.sharedInstance()
        if before == nil { before = (s.category, s.mode, s.categoryOptions) }
        try? s.setCategory(.playback, mode: .moviePlayback); try? s.setActive(true)
        c.resume()
      }
    }
  }
  static func end(_ done: @escaping () -> Void) {
    let once = TakeOnce<Void> { _ in done() }
    queue.async {
      if let b = before {
        before = nil
        let s = AVAudioSession.sharedInstance()
        try? s.setActive(false, options: .notifyOthersOnDeactivation)
        try? s.setCategory(b.0, mode: b.1, options: b.2)
      }
      DispatchQueue.main.async { once.run(()) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { once.run(()) }   // o iOS às vezes demora: a tela não espera
  }
  /// a câmera só liga depois de o som voltar pra ela: um "desativar" atrasado do tocador calaria a gravação
  static func settled(_ done: @escaping () -> Void) {
    let once = TakeOnce<Void> { _ in done() }
    queue.async { DispatchQueue.main.async { once.run(()) } }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { once.run(()) }
  }
}

// ------------------------------------------------------------------ desenho
@MainActor final class TakeScreen: NSObject, MTKViewDelegate {
  let device: MTLDevice? = MTLCreateSystemDefaultDevice()
  private lazy var commands: MTLCommandQueue? = device?.makeCommandQueue()
  private lazy var context: CIContext = {
    let o: [CIContextOption: Any] = [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false]
    if let device { return CIContext(mtlDevice: device, options: o) }
    return CIContext(options: o)
  }()
  weak var view: MTKView?
  var info = TakeInfo()
  var cube: Data?
  var onShape: ((CGFloat) -> Void)?
  private(set) var drawn = 0
  private var frame: CVPixelBuffer?
  private var shape: CGFloat = 0

  func show(_ pb: CVPixelBuffer) {
    frame = pb
    let o = info.orientation(pb), side = o == .left || o == .right
    let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(max(1, CVPixelBufferGetHeight(pb)))
    let s: CGFloat = side ? h / max(1, w) : w / h
    if abs(s - shape) > 0.001 { shape = s; onShape?(s) }
    redraw()
  }
  func redraw() { if frame != nil { view?.draw() } }
  func clear() { frame = nil }
  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
  func draw(in view: MTKView) {
    let size = view.drawableSize
    guard let frame, size.width > 8, size.height > 8, let commands, let buffer = commands.makeCommandBuffer(), let drawable = view.currentDrawable else { return }
    var image = TakeColor.upright(frame, info)
    let k = min(size.width / image.extent.width, size.height / image.extent.height)
    image = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
    image = PreviewRenderer.filtered(image, cube: cube, size: 33)
    image = image.transformed(by: CGAffineTransform(translationX: size.width / 2 - image.extent.midX, y: size.height / 2 - image.extent.midY))
    let back = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(origin: .zero, size: size))
    let target = CIRenderDestination(width: Int(size.width), height: Int(size.height), pixelFormat: view.colorPixelFormat, commandBuffer: buffer) { drawable.texture }
    target.isFlipped = true
    _ = try? context.startTask(toRender: image.composited(over: back), to: target)
    buffer.present(drawable); buffer.commit()
    drawn += 1
  }
}
/// só redesenha quando alguém manda ou quando muda de tamanho
final class TakeGlass: MTKView {
  private var last = CGSize.zero
  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.size != last else { return }
    last = bounds.size
    DispatchQueue.main.async { [weak self] in self?.draw() }
  }
}
struct TakeCanvas: UIViewRepresentable {
  let screen: TakeScreen
  func makeUIView(context: Context) -> TakeGlass {
    let v = TakeGlass(frame: .zero, device: screen.device)
    v.framebufferOnly = false; v.colorPixelFormat = .bgra8Unorm
    v.isPaused = true; v.enableSetNeedsDisplay = false; v.autoResizeDrawable = true
    v.backgroundColor = .black; v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    v.isUserInteractionEnabled = false; v.delegate = screen
    screen.view = v
    return v
  }
  func updateUIView(_ v: TakeGlass, context: Context) { if screen.view !== v { screen.view = v } }
}

// ------------------------------------------------------------------ tocador
enum TakeSource: Identifiable {
  case local(CloudStream.Row), cloud(CloudTake)
  var id: String { switch self { case .local(let r): return r.id; case .cloud(let t): return t.id } }
  var title: String { switch self { case .local(let r): return r.title; case .cloud(let t): return t.name } }
}
/// o que muda o tempo todo fica separado: só o relógio e a linha do tempo se refazem
final class TakeClock: ObservableObject { @Published var time = 0.0; @Published var length = 0.0 }

private final class LinkTarget: NSObject {
  let run: (CADisplayLink) -> Void
  init(_ run: @escaping (CADisplayLink) -> Void) { self.run = run }
  @objc func tick(_ l: CADisplayLink) { run(l) }
}

@MainActor final class TakeDeck: ObservableObject {
  enum Stage: Equatable { case loading, ready, failed(String) }
  @Published private(set) var stage = Stage.loading
  @Published private(set) var playing = false
  @Published private(set) var waiting = false
  @Published private(set) var muted = false
  @Published private(set) var raw = false
  @Published private(set) var canRaw = false
  @Published private(set) var shape: CGFloat = 9.0 / 16
  let clock = TakeClock()
  let screen = TakeScreen()
  private let player = AVPlayer()
  private var source: TakeSource?, info = TakeInfo()
  private var output: AVPlayerItemVideoOutput?, server: PieceServer?, link: CADisplayLink?
  private var bag = Set<AnyCancellable>(), watch = Set<AnyCancellable>()
  private var gen = 0, closed = false, asleep = false
  private var seeking = false, next: (Double, Bool)?, wantFrame = false, askedAt = 0.0, dragging = false, resume = false, ended = false
  private var cursor = 0.0, autoplay = true
  private var aim: Double?, tries = 0, hopping = false   // ponto exato pedido na última busca, quantas vezes já refez, e se está indo longe pra voltar

  func open(_ s: TakeSource, autoplay auto: Bool = true, raw r: Bool = false) async {
    guard source == nil, !closed else { return }
    source = s; autoplay = auto; raw = r
    screen.onShape = { [weak self] v in self?.shape = v }
    player.allowsExternalPlayback = false
    player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] s in self?.control(s) }.store(in: &watch)
    let target = LinkTarget { [weak self] l in self?.tick(l) }
    let l = CADisplayLink(target: target, selector: #selector(LinkTarget.tick(_:)))
    l.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60)
    l.isPaused = true; l.add(to: .main, forMode: .common); link = l
    await TakeSound.begin()
    await load(at: 0)
  }
  func again() { Task { await load(at: clock.time) } }

  private func load(at t: Double) async {
    guard !closed, !asleep, let source else { return }
    gen += 1; let g = gen
    drop(); stage = .loading; cursor = t
    var asset: AVURLAsset?
    switch source {
    case .local(let row):
      let id = row.id
      let got = await Task.detached(priority: .userInitiated) { () -> (TakeInfo, PieceServer)? in
        guard let p = CloudStream.shared.localPieces(id), p.count > 1 else { return nil }
        return (TakeInfo.load(id, header: p[0].url), PieceServer(p))
      }.value
      guard g == gen, !closed else { return }
      guard let got else { stage = .failed("Esta tomada não está inteira no iPhone, então não dá pra tocar por aqui."); return }
      info = got.0; server = got.1; clock.length = got.1.seconds
      let url = await got.1.start()
      guard g == gen, !closed else { got.1.stop(); return }
      guard let url else { stage = .failed("O iPhone não deixou abrir a tomada agora. Tente de novo."); return }
      asset = AVURLAsset(url: url)
    case .cloud(let take):
      info = TakeInfo(); info.fps = take.fps; clock.length = Double(take.ms) / 1000   // a cópia da nuvem já vem em pé e em Rec.709
      let cookie = await CowboyCloud.shared.cookieNow()
      guard g == gen, !closed else { return }
      guard let url = take.hls, url.host == CloudStream.origin.host else { stage = .failed("A nuvem ainda está preparando este vídeo."); return }
      guard let cookie else { stage = .failed("Entre na conta Cowboy pra assistir ao que está na nuvem."); return }
      asset = AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: CloudShelf.cookies(cookie)])
    }
    guard let asset else { return }
    canRaw = info.source == .appleLog
    let i = info, r = raw && canRaw
    let table = await Task.detached(priority: .userInitiated) { TakeColor.cube(i, raw: r) }.value
    guard g == gen, !closed else { return }
    screen.info = i; screen.cube = table
    mount(asset, at: t, g)
  }
  private func mount(_ asset: AVURLAsset, at t: Double, _ g: Int) {
    let item = AVPlayerItem(asset: asset)
    let ten = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, key = kCVPixelBufferPixelFormatTypeKey as String
    var out: AVPlayerItemVideoOutput?
    // cor "larga" liberada = o iOS entrega o quadro como foi gravado, sem converter por conta própria
    if CowboyObjC.catching({ out = AVPlayerItemVideoOutput(outputSettings: [key: ten, AVVideoAllowWideColorKey: true]) }) != nil || out == nil {
      out = AVPlayerItemVideoOutput(pixelBufferAttributes: [key: ten])
    }
    guard let out else { stage = .failed("O iPhone não conseguiu abrir o vídeo."); return }
    out.suppressesPlayerRendering = true
    item.add(out); output = out
    if server != nil { item.preferredForwardBufferDuration = 4 }   // 4K do próprio iPhone: não precisa encher a memória
    item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] s in self?.status(s, at: t, g) }.store(in: &bag)
    let nc = NotificationCenter.default
    nc.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item).receive(on: DispatchQueue.main).sink { [weak self] _ in self?.finished() }.store(in: &bag)
    nc.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item).receive(on: DispatchQueue.main).sink { [weak self] _ in self?.broke() }.store(in: &bag)
    player.isMuted = muted
    player.replaceCurrentItem(with: item)
  }
  private func status(_ s: AVPlayerItem.Status, at t: Double, _ g: Int) {
    guard g == gen, !closed else { return }
    if s == .failed { broke(); return }
    guard s == .readyToPlay, stage == .loading else { return }
    if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { clock.length = d }
    stage = .ready
    if t > 0.05 { seek(t, exact: true) }
    else if autoplay { ask() }
    else { seek(0.5, exact: true); seek(0, exact: true) }   // parado no começo o tocador não entrega o 1º quadro: só depois de ir e voltar
    if autoplay { autoplay = false; play() }
  }
  private func broke() {
    guard !closed else { return }
    if let e = player.currentItem?.error as NSError? { Diag.step("tocador-falhou", ["erro": e.localizedDescription, "codigo": e.code, "local": server != nil]) }
    let local = server != nil
    player.pause(); playing = false
    if local { stage = .failed("Não deu pra tocar esta tomada agora. Nada foi apagado.") }
    else { stage = .failed(DeviceStatus.shared.net == .none ? "Sem internet. Este vídeo está na nuvem." : "A nuvem não entregou o vídeo. Tente de novo.") }
    settle()
  }
  private func drop() {
    bag.removeAll(); player.pause(); player.replaceCurrentItem(with: nil); output = nil
    server?.stop(); server = nil
    seeking = false; next = nil; aim = nil; hopping = false; wantFrame = false; playing = false; ended = false; settle()
  }

  // ---- comandos
  func toggle() { playing ? pause() : play() }
  func play() {
    guard stage == .ready else { return }
    if ended || clock.length > 0 && clock.time >= clock.length - 0.05 { ended = false; seek(0, exact: true) }
    playing = true; player.play(); settle()
  }
  func pause() { playing = false; player.pause(); ask() }
  func mute() { muted.toggle(); player.isMuted = muted }
  func jump(_ s: Double) { guard stage == .ready else { return }; ended = false; seek(cursor + s, exact: true) }
  func step(_ n: Int) {
    guard stage == .ready else { return }
    if playing { playing = false; player.pause() }
    ended = false
    let f = (cursor * info.fps).rounded() + Double(n)
    seek((f + 0.2) / info.fps, exact: true)   // um tiquinho depois do começo do quadro: o arredondamento não cai no vizinho
  }
  func drag(_ t: Double, done: Bool) {
    guard stage == .ready else { return }
    if !dragging { dragging = true; resume = playing; if playing { playing = false; player.pause() } }
    ended = false
    seek(t, exact: done)
    if done {
      dragging = false
      // soltou no finzinho: fica no último quadro em vez de recomeçar
      if resume, clock.time < clock.length - 0.1 { play() }
      resume = false; settle()
    }
  }
  func setRaw(_ on: Bool) {
    raw = on
    let i = info
    Task {
      let c = await Task.detached(priority: .userInitiated) { TakeColor.cube(i, raw: on) }.value
      guard raw == on, !closed else { return }
      screen.cube = c; screen.redraw()
    }
  }
  /// app fora da tela: o iOS derruba o servidorzinho. Na volta, remonta no mesmo ponto
  func sleep() {
    guard !closed, !asleep, stage == .ready || stage == .loading else { return }
    asleep = true; gen += 1   // o que ainda estava abrindo é descartado
    let t = cursor; drop(); clock.time = t; cursor = t
  }
  func wake() {
    guard !closed, asleep else { return }
    asleep = false
    Task { guard !closed else { return }; await TakeSound.begin(); await load(at: cursor) }
  }
  func close(_ done: @escaping () -> Void = {}) {
    guard !closed else { done(); return }
    closed = true; gen += 1
    drop(); link?.invalidate(); link = nil; watch.removeAll(); screen.clear()
    TakeSound.end(done)
  }

  // ---- posição e quadros
  private func seek(_ t: Double, exact: Bool, again: Bool = false) {
    let top = clock.length > 0 ? max(0, clock.length - 0.5 / info.fps) : t, to = min(max(0, t), max(0, top))
    cursor = to; if abs(clock.time - to) > 0.0005 { clock.time = to }
    aim = exact ? to : nil; if !again { tries = 0 }
    guard !seeking else { next = (to, exact); return }   // um pedido por vez, sempre o último: arrastar não enfileira
    seeking = true; settle()
    let g = gen, tol = exact ? CMTime.zero : CMTime(seconds: 0.3, preferredTimescale: 600)
    player.seek(to: CMTime(seconds: to, preferredTimescale: 90_000), toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
      Task { @MainActor [weak self] in self?.sought(g) }
    }
  }
  private func sought(_ g: Int) {
    guard g == gen else { return }
    seeking = false; hopping = false
    if let n = next { next = nil; seek(n.0, exact: n.1); ask(); return }
    ask()
  }
  private func ask() { wantFrame = true; askedAt = CACurrentMediaTime(); settle() }
  /// o relógio de quadros só anda tocando, arrastando ou esperando um quadro pedido
  private func settle() { let off = !(playing || dragging || seeking || wantFrame) || output == nil; if link?.isPaused != off { link?.isPaused = off } }
  private func tick(_ l: CADisplayLink) {
    guard let output, let item = player.currentItem else { settle(); return }
    if hopping { return }   // o caminho não aparece
    let now = CACurrentMediaTime(), at = player.rate > 0 ? output.itemTime(forHostTime: l.targetTimestamp) : item.currentTime()
    if output.hasNewPixelBuffer(forItemTime: at) || wantFrame && !seeking && now - askedAt > 0.3 {
      var shown = CMTime.invalid
      if let pb = output.copyPixelBuffer(forItemTime: at, itemTimeForDisplay: &shown) {
        screen.show(pb)
        if !seeking && !dragging {
          wantFrame = false
          let s = shown.isNumeric ? shown.seconds : at.seconds
          if missed(s) { return }
          aim = nil
          if s.isFinite, s >= 0 { cursor = s; if !playing || abs(s - clock.time) >= 0.1 { clock.time = s } }
        }
      }
    }
    if wantFrame, !seeking, now - askedAt > 0.6, missed(nil) { return }
    if wantFrame, !seeking, now - askedAt > 3 { wantFrame = false }   // não veio: para de perguntar
    settle()
  }
  /// busca curta pra frente, parado: o tocador às vezes só anda o relógio e fica num quadro do caminho (pediu 0,50 s, mostrou 0,33 s)
  private func missed(_ shown: Double?) -> Bool {
    guard let a = aim, !playing, !dragging, tries < 2 else { return false }
    if let shown, !(shown.isFinite && abs(a - shown) > 1.5 / max(1, info.fps)) { return false }
    tries += 1; hop(a)
    return true
  }
  /// pedir o mesmo ponto de novo não muda nada (medido): vai longe e volta
  private func hop(_ a: Double) {
    let far = a + 1.5 < clock.length ? a + 1.5 : max(0, a - 1.5), g = gen
    seeking = true; hopping = true; settle()
    player.seek(to: CMTime(seconds: far, preferredTimescale: 90_000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
      Task { @MainActor [weak self] in self?.back(a, g) }
    }
  }
  private func back(_ a: Double, _ g: Int) {
    guard g == gen else { return }
    seeking = false
    if let n = next { next = nil; seek(n.0, exact: n.1) } else { seek(a, exact: true, again: true) }
  }
  private func control(_ s: AVPlayer.TimeControlStatus) {
    let w = s == .waitingToPlayAtSpecifiedRate; if w != waiting { waiting = w }
    // ligação, fone tirado: o iOS pausou sozinho
    if s == .paused, playing, !seeking, player.rate == 0 { playing = false; ask() }
  }
  private func finished() {
    ended = true; playing = false; clock.time = clock.length; cursor = clock.length; settle()
    #if targetEnvironment(simulator)
    if Self.demoLoop { play() }   // as fotos do CI pegam o relógio andando em qualquer hora
    #endif
  }
  #if targetEnvironment(simulator)
  static var demoLoop = false
  #endif
}

// ------------------------------------------------------------------ peças da tela
func takeClockText(_ t: Double, fine: Bool) -> String {
  let c = max(0, Int((t * 100 + 0.001).rounded(.down))), s = c / 100
  let head = s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
  return fine ? head + String(format: ",%02d", c % 100) : head
}
private struct TakeTimes: View {
  @ObservedObject var clock: TakeClock
  var fine: Bool
  var body: some View {
    HStack {
      Text(takeClockText(fine ? clock.time : clock.time + 0.04, fine: fine)).foregroundStyle(.white)
      Spacer(minLength: 8)
      Text(takeClockText(clock.length.rounded(), fine: false)).foregroundStyle(.white.opacity(0.6))
    }.font(.system(size: 13, weight: .semibold)).monospacedDigit()
  }
}
/// linha do tempo: arrasta em qualquer ponto; perto de uma marca, encaixa nela
private struct TakeTimeline: View {
  @ObservedObject var clock: TakeClock
  let marks: [CloudStream.Mark]
  let drag: (Double, Bool) -> Void
  private func x(_ t: Double, _ w: CGFloat) -> CGFloat { clock.length > 0 ? w * CGFloat(min(1, max(0, t / clock.length))) : 0 }
  private func time(_ p: CGFloat, _ w: CGFloat) -> Double {
    let t = Double(min(1, max(0, p / max(1, w)))) * clock.length
    let near = marks.min { abs($0.at - t) < abs($1.at - t) }
    if let near, abs(x(near.at, w) - x(t, w)) < 7 { return near.at }
    return t
  }
  private var here: String? {
    guard let m = marks.first(where: { abs($0.at - clock.time) < 0.25 }) else { return nil }
    return m.text ?? m.k
  }
  var body: some View {
    GeometryReader { g in
      let w = g.size.width, now = x(clock.time, g.size.width)
      ZStack(alignment: .leading) {
        Capsule().fill(.white.opacity(0.25)).frame(height: 5)
        Capsule().fill(.white).frame(width: max(5, now), height: 5)
        ForEach(Array(marks.enumerated()), id: \.offset) { _, m in
          RoundedRectangle(cornerRadius: 1.5).fill(Kit.gold).frame(width: 3, height: 17).offset(x: x(m.at, w) - 1.5)
        }
        Circle().fill(.white).frame(width: 18, height: 18).shadow(radius: 2).offset(x: now - 9)
      }
      .frame(height: 46).contentShape(Rectangle())
      .gesture(DragGesture(minimumDistance: 0).onChanged { drag(time($0.location.x, w), false) }.onEnded { drag(time($0.location.x, w), true) })
      .overlay(alignment: .top) { if let here { Text(here).font(.system(size: 11, weight: .bold)).foregroundStyle(Kit.gold).lineLimit(1).offset(y: -8).allowsHitTesting(false) } }
    }
    .frame(height: 46)
    .accessibilityElement().accessibilityLabel("Linha do tempo").accessibilityValue(takeClockText(clock.time, fine: false))
    .accessibilityAdjustableAction { d in drag(clock.time + (d == .increment ? 5 : -5), true) }
  }
}
/// menos / valor / mais, com toque de 46 pt em cada lado
private struct TakeStepper: View {
  let icon: String, value: String, label: String
  var angle: Double = 0
  let minus: (() -> Void)?, plus: (() -> Void)?
  let tap: (() -> Void)?
  var body: some View {
    HStack(spacing: 0) {
      side("minus", minus, "Diminuir " + label)
      Button { tap?() } label: {
        VStack(spacing: 2) {
          Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
          Text(value).font(.system(size: 15, weight: .bold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
        }.rotationEffect(.degrees(angle)).frame(width: 46, height: 46).contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(tap == nil).accessibilityLabel(label).accessibilityValue(value)
      side("plus", plus, "Aumentar " + label)
    }
    .foregroundStyle(.white).background(Kit.dim, in: Capsule()).overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 1))
  }
  private func side(_ name: String, _ run: (() -> Void)?, _ what: String) -> some View {
    Button { run?() } label: { Image(systemName: name).font(.system(size: 14, weight: .bold)).frame(width: 46, height: 46).contentShape(Rectangle()) }
      .buttonStyle(.plain).disabled(run == nil).opacity(run == nil ? 0.3 : 1).accessibilityLabel(what)
  }
}

// ------------------------------------------------------------------ tela
struct TakePlayerView: View {
  let source: TakeSource
  let close: () -> Void
  private let startRaw: Bool, startPlaying: Bool
  @StateObject private var deck = TakeDeck()
  @State private var full: Bool
  @State private var chrome = true
  @State private var meta = CloudStream.Meta()
  @State private var local: String?          // cid no iPhone (a anotação vai pela fila de sempre)
  @State private var angle: Double = 0
  @State private var editNote = false
  @State private var editScene = false
  @State private var draft = ""
  @State private var warn = ""
  @State private var leaving = false

  init(source: TakeSource, full: Bool = false, raw: Bool = false, playing: Bool = true, close: @escaping () -> Void) {
    self.source = source; self.close = close; startRaw = raw; startPlaying = playing
    _full = State(initialValue: full)
  }

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if full { fullScreen } else { page }
    }
    .foregroundStyle(.white).preferredColorScheme(.dark).statusBarHidden(true).persistentSystemOverlays(.hidden)
    .task { begin(); await deck.open(source, autoplay: startPlaying, raw: startRaw) }
    .onDisappear { deck.close() }
    .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in turn() }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in deck.sleep() }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in deck.wake() }
    .alert("Anotação", isPresented: $editNote) {
      TextField("Ex.: refazer a fala final", text: $draft)
      Button("Guardar") { let t = clean(draft, 120); change { $0.note = t } }
      Button("Cancelar", role: .cancel) {}
    }
    .alert("Cena", isPresented: $editScene) {
      TextField("Ex.: 3 ou 3B", text: $draft)
      Button("Guardar") { let t = clean(draft, 20); change { $0.scene = t } }
      Button("Cancelar", role: .cancel) {}
    }
  }
  private func clean(_ t: String, _ n: Int) -> String { String(t.trimmingCharacters(in: .whitespacesAndNewlines).prefix(n)) }

  // ---- tela normal
  private var page: some View {
    VStack(spacing: 6) {
      topBar
      if !warn.isEmpty { KitBanner(level: .warn, text: warn, close: { warn = "" }).padding(.horizontal, 12) }
      picture.onTapGesture { deck.toggle() }.frame(maxWidth: .infinity, maxHeight: .infinity)
      VStack(spacing: 0) {
        TakeTimeline(clock: deck.clock, marks: meta.marks ?? [], drag: { deck.drag($0, done: $1) })
        TakeTimes(clock: deck.clock, fine: !deck.playing)
      }.padding(.horizontal, 20)
      transport
      notes
    }.padding(.bottom, 6)
  }
  private var topBar: some View {
    HStack(spacing: 2) {
      KitRound(icon: "xmark", angle: angle, label: "Fechar") { leave() }
      Text(source.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75).frame(maxWidth: .infinity)
      if deck.canRaw { KitPill(text: deck.raw ? "Log cru" : "Cor normal", icon: "camera.filters", on: deck.raw) { Kit.tap(); deck.setRaw(!deck.raw) }.fixedSize() }
      KitRound(icon: "arrow.up.left.and.arrow.down.right", angle: angle, label: "Tela cheia") { chrome = true; full = true }
    }.padding(.horizontal, 6)
  }
  private var picture: some View {
    ZStack {
      TakeCanvas(screen: deck.screen).aspectRatio(deck.shape, contentMode: .fit)
      switch deck.stage {
      case .loading: ProgressView().tint(.white)
      case .ready: if deck.waiting { ProgressView().tint(.white) }
      case .failed(let why): failure(why)
      }
    }.contentShape(Rectangle())
  }
  private func failure(_ why: String) -> some View {
    VStack(spacing: 12) {
      Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 30)).foregroundStyle(Kit.gold)
      Text(why).font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.center)
      KitPill(text: "Tentar de novo", icon: "arrow.clockwise") { deck.again() }
    }.padding(20).background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 16)).padding(30)
  }
  private var transport: some View {
    HStack(spacing: 0) {
      KitRound(icon: deck.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", on: deck.muted, angle: angle, label: "Som") { deck.mute() }
      Spacer(minLength: 0)
      small("gobackward.5", "Voltar 5 segundos") { deck.jump(-5) }
      small("backward.frame.fill", "Voltar 1 quadro") { deck.step(-1) }
      playButton(64)
      small("forward.frame.fill", "Avançar 1 quadro") { deck.step(1) }
      small("goforward.5", "Avançar 5 segundos") { deck.jump(5) }
      Spacer(minLength: 0)
      KitRound(icon: "text.bubble", on: !(meta.note ?? "").isEmpty, angle: angle, label: "Anotação") { draft = meta.note ?? ""; editNote = true }
    }.padding(.horizontal, 10)
  }
  private func small(_ icon: String, _ label: String, _ run: @escaping () -> Void) -> some View {
    Button(action: run) { Image(systemName: icon).font(.system(size: 21, weight: .semibold)).rotationEffect(.degrees(angle)).frame(width: 50, height: 56).contentShape(Rectangle()) }
      .buttonStyle(.plain).disabled(deck.stage != .ready).opacity(deck.stage == .ready ? 1 : 0.35).accessibilityLabel(label)
  }
  private func playButton(_ side: CGFloat) -> some View {
    Button { deck.toggle() } label: {
      Image(systemName: deck.playing ? "pause.fill" : "play.fill").font(.system(size: side * 0.45, weight: .bold)).rotationEffect(.degrees(full ? 0 : angle)).frame(width: side, height: side).contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(deck.stage != .ready).opacity(deck.stage == .ready ? 1 : 0.35).accessibilityLabel(deck.playing ? "Pausar" : "Tocar")
  }
  private var notes: some View {
    VStack(spacing: 4) {
      HStack(spacing: 8) {
        KitRound(icon: good ? "star.fill" : "star", on: good, angle: angle, label: "Tomada boa") { Kit.tap(.medium); let g = !good; change { $0.good = g } }
        Spacer(minLength: 0)
        TakeStepper(icon: "film", value: scene.isEmpty ? "–" : scene, label: "cena", angle: angle, minus: bump(-1), plus: bump(1)) { draft = scene; editScene = true }
        TakeStepper(icon: "number", value: meta.shot.map(String.init) ?? "–", label: "número da tomada", angle: angle,
                    minus: fewer, plus: { shot(1) }, tap: nil)
      }.padding(.trailing, 8)   // alinha com os botões redondos de cima
      if let n = meta.note, !n.isEmpty { Text(n).font(.system(size: 13)).foregroundStyle(.white.opacity(0.75)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8) }
    }.padding(.horizontal, 10)
  }

  // ---- tela cheia: quem gira é a imagem (o app fica travado em pé)
  private var fullScreen: some View {
    GeometryReader { g in
      let t = fullTurn, side = abs(t) == 90
      let w = side ? g.size.height : g.size.width, h = side ? g.size.width : g.size.height
      ZStack(alignment: .bottom) {
        picture.frame(width: w, height: h).onTapGesture { chrome.toggle() }
        if chrome { fullBar.padding(.horizontal, side ? 60 : 16).padding(.bottom, side ? 18 : 40) }
      }
      .frame(width: w, height: h).rotationEffect(.degrees(t)).position(x: g.size.width / 2, y: g.size.height / 2)
    }.ignoresSafeArea()
  }
  private var fullTurn: Double {
    if deck.shape > 1 { return angle == -90 ? -90 : 90 }   // deitada: enche a tela, pro lado em que o iPhone está
    return angle == 180 ? 180 : 0
  }
  private var fullBar: some View {
    HStack(spacing: 8) {
      playButton(50)
      VStack(spacing: 0) {
        TakeTimeline(clock: deck.clock, marks: meta.marks ?? [], drag: { deck.drag($0, done: $1) })
        TakeTimes(clock: deck.clock, fine: !deck.playing)
      }
      Button { full = false } label: { Image(systemName: "arrow.down.right.and.arrow.up.left").font(.system(size: 19, weight: .bold)).frame(width: 50, height: 50).contentShape(Rectangle()) }
        .buttonStyle(.plain).accessibilityLabel("Sair da tela cheia")
    }.padding(.horizontal, 8).padding(.vertical, 6).background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
  }

  // ---- anotações
  private var good: Bool { meta.good == true }
  private var scene: String { meta.scene ?? "" }
  /// "3" -> "4", "3B" -> "4B"; cena com nome por extenso só se escreve
  private func bump(_ d: Int) -> (() -> Void)? {
    let digits = scene.prefix { $0.isNumber }, n = Int(digits) ?? 0
    if scene.isEmpty {
      guard d > 0 else { return nil }
      return { change { $0.scene = "1" } }
    }
    guard !digits.isEmpty, n + d >= 1 else { return nil }
    let text: String = "\(n + d)" + String(scene.dropFirst(digits.count))
    return { change { $0.scene = text } }
  }
  private var fewer: (() -> Void)? {
    guard (meta.shot ?? 0) > 1 else { return nil }
    return { shot(-1) }
  }
  private func shot(_ d: Int) { let n = max(1, (meta.shot ?? 0) + d); change { $0.shot = n } }
  private func begin() {
    turn()
    switch source {
    case .local(let r): local = r.id; meta = CloudStream.shared.meta(r.id)
    case .cloud(let t):
      // a mesma tomada ainda está aqui: a anotação daqui é a mais nova
      if let r = CloudStream.shared.list().first(where: { $0.take == t.id }) { local = r.id; meta = r.meta.isEmpty ? t.meta : r.meta } else { meta = t.meta }
    }
  }
  private func change(_ f: @escaping (inout CloudStream.Meta) -> Void) {
    let old = meta; f(&meta); let new = meta
    if let local {
      if CloudStream.shared.meta(local).isEmpty, !old.isEmpty { CloudStream.shared.setMeta(local) { $0 = old; f(&$0) } } else { CloudStream.shared.setMeta(local, f) }
      return
    }
    guard case .cloud(let t) = source else { return }
    Task { if !(await CloudShelf.shared.note(t.id, new)) { meta = old; warn = "A anotação não foi guardada: a nuvem não respondeu." } }
  }
  private func turn() {
    let o = UIDevice.current.orientation
    let a: Double? = o == .portrait ? 0 : o == .landscapeLeft ? 90 : o == .landscapeRight ? -90 : o == .portraitUpsideDown ? 180 : nil
    if let a, a != angle { withAnimation(.easeInOut(duration: 0.25)) { angle = a } }
  }
  /// o som volta pra câmera ANTES de a tela sair
  private func leave() { guard !leaving else { return }; leaving = true; deck.close { close() } }
}

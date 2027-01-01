import CoreImage
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import Vision

// Preview drawn from the SAME stabilized frames that go to the file (what you see is what is recorded), with the
// display LUT (Apple Log/HLG -> Rec.709 + look) applied on the GPU. No color management: code values in, code values out,
// exactly like the .cube the cloud uses.
final class PreviewRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
  let device: MTLDevice?
  private let commandQueue: MTLCommandQueue?
  let context: CIContext
  private let lock = NSLock()
  private var pending: CVPixelBuffer?
  private var pendingPTS: Double?
  private var frozen = false
  private var dropFrames = 0
  // zoom sem atraso: a estabilização entrega o quadro ~0,3–1 s depois; o zoom da tela usa o zoom de AGORA sobre o quadro
  // atrasado (escala = zoom agora ÷ zoom no instante em que o quadro foi captado). O arquivo não muda.
  var zoomNow: (() -> Double?)?
  private var zoomHistory: [(Double, Double)] = []
  // ZOOM PERFEITO: enquanto o zoom se mexe, a tela mostra a saída SEM estabilização (tempo real, quadro inteiro, sem borda
  // inventada), no mesmo enquadramento do estabilizado (corte do estabilizador medido sozinho pelo Vision); parou e o quadro
  // estabilizado alcançou -> volta pra ele. O arquivo é sempre o estabilizado.
  private var fastBuffer: CVPixelBuffer?
  private var fastPTS: Double?
  private var lastZoomMove = 0.0
  // PRÉVIA SEM ATRASO (padrão, como a câmera do iPhone): a tela mostra a saída em tempo real com estabilização leve, no
  // enquadramento do arquivo (corte medido); o arquivo continua com a estabilização Extrema. Zoom e troca de lente na hora.
  var lightPreview = UserDefaults.standard.object(forKey: "lightPreview") as? Bool ?? true
  private var fastFresh = false
  private let eis = PreviewEIS()
  private var fastCorr = (0.0, 0.0)
  private var fastSid = 0                                   // 0.14.1: lente do quadro rápido
  private var prevLive: (image: CIImage, sid: Int)?        // 0.14.1: último quadro mostrado na tela sem atraso
  private var liveXfade: (image: CIImage, t0: Double, dur: Double)?
  // 0.14.7: lente que a tela acabou de deixar (pisca de volta por 1 quadro logo depois da troca = ignorado)
  private var liveLeft: (sid: Int, t: Double)?
  static let liveXfadeDur = 0.35   // tela sem atraso: dissolve da troca mais longo e suave (0,18 s era tranco na chegada)
  static let xfadeMaxTurn = 0.2   // 0.14.15: celular virando mais que isso (rad/s, média ±0,12 s) = corte seco na troca, sem fantasma
  static let liveXfadeParked = 0.25    // 0.14.12: troca depois de parar (tele chega ~0,4 s depois), mesmo enquadramento: nitidez/cor passam devagar
  static let liveXfadeMatched = 0.12   // 0.14.11: lente nova entrou medida (mesmo enquadramento): dissolve curto, sem fantasma
  static let flipGuard = 0.1   // 0.14.12: 0,3 s congelava a volta tele→principal (iPhone desiste da tele de perto)
  // prévia estabilizada: zoom que cada quadro carrega pelo REGISTRO exato do ZoomDriver + trava calibrada no aparelho
  // (ZoomLag/ZoomCalibration); nil = sem calibração aprovada: conta antiga. Só a thread da tela lê e escreve.
  let calibRec = ZoomCalibRecorder()
  let tap = PreviewTap()   // trechos do que a tela mostrou em volta de cada zoom (diagnóstico)
  // ZOOM NA PRÉVIA ESTABILIZADA (0.7.8, medido na tela do aparelho em 5 trechos): o quadro estabilizado (o do arquivo)
  // para LISO sozinho — sobe sem recuar, ultrapassagem ≤0,6%. Todo o vai-e-volta vinha da ampliação que mostra o zoom
  // "na hora" sobre o quadro atrasado: o conteúdo chega ~25 ms ADIANTADO em relação ao zoom lido na tela (variando 0–35 ms
  // de gesto pra gesto com a Extrema), e a ampliação passava do ponto 7–12%. Com o adiantamento medido: ~3,5% em média.
  // zoomInstant = false: a tela mostra exatamente o arquivo (sem ampliação) — liso, mas o zoom aparece ~0,5 s depois.
  // 0.10.8: padrão DESLIGADO também na PINÇA. Medido nos trechos de 16/10 (0.10.7, pinça aproximando): ao soltar a tela estava
  // +3,3% / −3,5% fora do enquadramento final, oscilou 3,8% e 7% e terminou com degrau de 2,7% num quadro — a ampliação adivinha
  // o zoom de um quadro que a Extrema ainda vai entregar. O conteúdo (k = 1, = arquivo) para liso. Quem quiser, liga em Ajustes.
  var zoomInstant = UserDefaults.standard.object(forKey: "zoomInstant2") as? Bool ?? false
  static let contentLead = 0.025
  let zoomTrack = FastZoomTracker()   // zoom real de cada instante, medido na saída rápida (0.7.9)
  // TROCA DE LENTE SEM PULO (0.8.0, ver LensSwitchHider): sensor de cada quadro nas duas saídas; a rápida mede a troca e
  // tela + arquivo se preparam antes de o quadro estabilizado da lente nova chegar
  let switchHider = LensSwitchHider()
  // CHEGADA ASSENTADA (0.10.11, ver ArrivalAnchor): enquadramento da lente nova preso na chegada, deriva desfeita na tela e no
  // arquivo, sobra solta só no próximo movimento
  let arrival = ArrivalAnchor()
  // TROCA ENQUADRADA (0.11.7, ver FrameLock): troca na chegada do zoom = preparo dentro do movimento + lente nova medida quadro a
  // quadro contra a velha (escala e posição) antes da tela e do arquivo
  let frameLock = FrameLock()
  // TROCA ENQUADRADA NA TELA SEM ATRASO (0.14.5, ver LiveLock): segura a velha até medir a nova, nova no enquadramento da velha,
  // solta no próximo zoom
  let liveLock = LiveLock()
  // CLIQUE NA TELA SEM ATRASO (0.15.0, ver ZoomLead): curva própria da tela, posição da lente nova medida na hora da troca
  let lead = ZoomLead()
  weak var fileLead: FileLead?
  var contentZoom: ((Double) -> Double?)?
  private var fastLead = ZoomLead.Out()
  private var leadOld: CVPixelBuffer?   // último quadro da lente velha (completa a borda enquanto a sobra some)
  var leading: Bool { lightPreview && ZoomLead.on }
  // acc = soma das miniaturas CRUAS dos quadros novos já tentados (a lente nova parada: somar tira ruído, o prep normaliza)
  private struct FastRetry { let ref: [Float]; let refPTS: Double; let t: Double; let from: Int; let to: Int; let crop: Double; var tries: Int; var acc: [Float]; var still = true; var prior = 1.0; var via = "" }
  private var fastRetry: FastRetry?
  private var arrivalBusy = false
  private let arrivalQueue = DispatchQueue(label: "cowboy.preview.arrival", qos: .userInitiated)
  var onSwitch: (([String: String]) -> Void)?
  private var lastFast: (buffer: CVPixelBuffer, id: Int, pts: Double)?
  private var lastStab: (buffer: CVPixelBuffer, id: Int)?
  private var pendingSID = 0
  private var switchBusy = false
  private let switchQueue = DispatchQueue(label: "cowboy.preview.switch", qos: .userInitiated)
  // nitidez da saída rápida antes e 2 s depois de cada troca de lente (prova do foco sem pedir teste, 0.8.2)
  private var lastSharp: Float = 0
  var focusProbe: (() -> String)?
  // zoom digital na ultra (0.8.7): agora na tela, pelo pts no arquivo
  var digitalNow: (() -> Double)?
  var digitalAt: ((Double) -> Double)?
  private var lastDZ = 1.0
  // DESFOQUE DE MOVIMENTO (0.8.9, ver MotionBlur): tela com rastro no Live (ou no Render com "ver como render")
  var blurPreview = false
  // 0.13.5: TELA LEVE = Log cru (sem LUT/look, sem vinheta, sem névoa/desfoque na tela) e 30 qps gravando (24 com a câmera
  // sob pressão). Só a tela muda: o mestre ProRes e o arquivo recebem todos os quadros, iguais.
  var rawScreen = UserDefaults.standard.object(forKey: "telaCrua") as? Bool ?? true
  // 0.16.0: medidores de luz. A tabela de cor (cor falsa, estouro) entra no lugar do LUT, e só sem gravar; o histograma lê os quadros rápidos
  private var assistCube: Data?, assistSize = 33
  private var fastTap: ((CVPixelBuffer) -> Void)?
  func setAssist(_ data: Data?, size: Int) { lock.lock(); assistCube = data; assistSize = size; lock.unlock() }
  func setFastTap(_ f: ((CVPixelBuffer) -> Void)?) { lock.lock(); fastTap = f; lock.unlock() }
  var pressure = 0   // pressão do sistema na câmera: 0 normal, 1 média, 2 séria, 3 crítica, 4 desligando
  var mistLevel = 0   // névoa (0.10.3): 0 = desligada; mesma conta do arquivo (Mist.swift)
  var blurShutter: (() -> Double)?   // obturador sintético agora (s), já sem a exposição real
  var blurFOV = 106.0                // campo horizontal do formato no zoom 1 do aparelho (graus)
  var blurHot = false                // aparelho quente: menos cópias na tela (o arquivo não muda)
  // CALOR (0.11.2, "celular inteiro esquentando", 17/10): quente e SEM gravar, com o zoom parado = a TELA desenha a 30 qps
  // (a câmera continua a 60: a latência da Extrema é em quadros), amostras de cor 4/s em vez de 10/s (10/s volta por 1,5 s
  // depois de mexer no zoom/troca), sem trechos de diagnóstico. Modo foto = tela de vídeo PAUSADA (antes desenhava por trás).
  var recordingNow: (() -> Bool)?
  weak var mtkView: MTKView?
  var paused = false { didSet { let p = paused; DispatchQueue.main.async { self.mtkView?.isPaused = p } } }
  private var shownFPS = 60
  // TOQUE NAS LENTES (0.9.0): do toque em diante a tela mostra o QUADRO como ele é (igual ao arquivo: o zoom de edição com o
  // rastro dele), sem ampliação adivinhada — num zoom de milissegundos, 5 ms de erro na adivinhação viram ~10% de escala
  // ("volta" ao estacionar). A pinça continua "na hora" (amplia o quadro atrasado pelo zoom medido).
  private var tapRef: Double?
  private var tapDZ = 1.0
  private var tapZ: Double?
  // 0.9.1: o zoom do aparelho no instante do toque fica CONGELADO. Os quadros que já estavam a caminho da tela (de antes do
  // toque) eram ampliados pelo zoom medido na saída rápida — num zoom de milissegundos a medida erra feio (medido nos trechos
  // da 0.9.0: 5×→1× pôs a tela em 1,52→2,11→1,96× por 0,5 s; 1×→2× e 2×→5× com 2–4%) = o "pulo no clique".
  func tapStart(z: Double, dz: Double) { lock.lock(); tapRef = CACurrentMediaTime(); tapDZ = max(1, dz); tapZ = z > 0 ? z : nil; lock.unlock() }
  func tapEnd() { lock.lock(); if tapRef != nil { tapRef = nil }; lock.unlock() }
  // troca esperada (0.11.10): zoom do aparelho onde a principal passa pra tele (0 = sem tele) e o alvo do clique em andamento
  var teleSwitchRaw: Double = 0
  var wideSwitchRaw: Double = 0   // 0.14.11: 1ª troca (ultra↔principal): a principal não mostra menos que isso
  private var tapTarget: (raw: Double, at: Double)?
  private var fastLens: (sid: Int, name: String?, since: Double) = (0, nil, 0)
  private var lastClickUp: Bool?
  func expectTap(raw: Double) {
    lock.lock(); tapTarget = (raw, CACurrentMediaTime()); let sid = fastLens.sid, c = crop, light = lightPreview; lock.unlock()
    // 0.14.8: tela sem atraso — se este par já trocou neste sentido, a sobra pro pulo da lente se prepara durante o zoom
    let z0 = zoomNow?() ?? 0
    if z0 > 0 { lastClickUp = raw > z0 }
    if light && !ZoomLead.on { let st = liveLock.plan(sid: sid, z0: z0, z1: raw, half: Float(0.5 / max(1, c)), at: CACurrentMediaTime()); onSwitch?(["etapa": "preparo", "status": st]) }
  }
  // troca de lente com o zoom parado (0.9.0): dissolve curto do último quadro da lente velha, sem ampliar/desampliar
  private var prevShown: (image: CIImage, sid: Int)?
  private var xfade: (image: CIImage, t0: Double)?
  static let xfadeDur = 0.18
  private var lastDrawAt = 0.0
  private var focusWatch: (t0: Double, before: Float, items: [String], from: Int, to: Int)?
  var stabSampling = false   // amostras do estabilizado pro alinhador antigo (só o teste antigo; o arquivo usa a troca medida)
  var frameZoom: ((Double) -> Double?)?
  // por quadro estabilizado desenhado: ampliação usada, a que a conta antiga daria e a hora (medição do estacionar/calibração)
  private var shownK: [(pts: Double, k: Double, kOld: Double, at: Double)] = []
  var lensMatch: LensMatch?
  var aligner: SwitchAligner?
  // NUNCA fila de medições: cada medição segura um quadro da câmera; acumuladas, os quadros acabam e a câmera para (0.6.1)
  private var statsBusy = false
  private var stabBusy = false
  private var nextStab = 0.0
  private let statsQueue = DispatchQueue(label: "cowboy.preview.stats", qos: .utility)
  private let stabQueue = DispatchQueue(label: "cowboy.preview.stab", qos: .utility)
  var blackBorder: (() -> Void)?
  private var nextStats = 0.0
  private var fastAt = 0.0
  private var crop = 1.06
  private var shownCrop = 0.0          // corte usado na tela: segue a medida devagar (sem "ajuste" depois do zoom)
  private var shownCropAt = 0.0
  private var cropSamples: [Double] = []
  // CORTE DA TELA FIXO (medido 08/10): recalcular o corte a cada parada do zoom fazia a imagem da tela crescer/encolher
  // sozinha por 1–2 s ("estacionar"). Agora: 5 medidas ao abrir a câmera -> mediana -> fixo até trocar câmera/formato.
  private var cropFrozen = false
  var displayCrop: Double { lock.lock(); defer { lock.unlock() }; return shownCrop }
  func displayK(at t: Double) -> Double? { lock.lock(); defer { lock.unlock() }; return shownK.last(where: { abs($0.pts - t) < 0.004 })?.k }
  func zoomHistorySnapshot() -> [(Double, Double)] { lock.lock(); defer { lock.unlock() }; return zoomHistory }
  func shownSnapshot() -> [(pts: Double, k: Double, kOld: Double, at: Double)] { lock.lock(); defer { lock.unlock() }; return shownK }
  func clearShown() { lock.lock(); shownK.removeAll(); lock.unlock() }
  var displayShake: (Double, Double) { lock.lock(); defer { lock.unlock() }; return fastCorr }
  private var calibFast: (pts: Double, image: CGImage)?
  private var calibBusy = false
  private var nextCalib = 0.0
  private let calibQueue = DispatchQueue(label: "cowboy.preview.calib", qos: .utility)
  var onCrop: ((Double) -> Void)?
  var hasFast: Bool { lock.lock(); defer { lock.unlock() }; return fastBuffer != nil }
  private var cube: Data?
  private var cubeSize = 33
  private var orientation: CGImagePropertyOrientation = .right
  private var mirrored = false
  private(set) var frames = 0

  override init() {
    device = MTLCreateSystemDefaultDevice()
    commandQueue = device?.makeCommandQueue()
    let options: [CIContextOption: Any] = [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false]
    if let device { context = CIContext(mtlDevice: device, options: options) } else { context = CIContext(options: options) }
    super.init()
    arrival.onDone = { [weak self] info in self?.onSwitch?(info) }
    frameLock.onDone = { [weak self] info in self?.onSwitch?(info) }
  }
  func push(_ buffer: CVPixelBuffer, pts: Double? = nil) {
    let sid = LensID.of(buffer)
    lock.lock()
    if frozen { lock.unlock(); return }
    let prevStab = lastStab; lastStab = (buffer, sid)
    lock.unlock()
    // troca enquadrada (0.11.7): a lente nova é medida aqui, antes da tela e do arquivo; a troca que ela cuida não passa pela
    // chegada assentada nem pela medida antiga do estabilizado (seria corrigir duas vezes)
    var owned = false
    if let pts { lockFrame(buffer, pts: pts, sensor: sid, prev: prevStab); owned = frameLock.owns(sensor: sid, pts: pts) }
    // primeiro quadro estabilizado da lente nova: mede o pulo NELE (é o que a tela e o arquivo mostram), em volta da previsão
    // da saída rápida, ANTES de ele ir pra tela e pro arquivo (só na troca; poucos ms)
    if !owned, let pts, let ps = prevStab, ps.id != sid, ps.id != 0, sid != 0, let ev = switchHider.awaiting(from: ps.id, to: sid, at: pts) {
      measureStabSwitch(ps.buffer, buffer, ev: ev)
    }
    if let pts, !owned { arrivalFrame(buffer, pts: pts, sensor: sid, prev: prevStab?.id ?? 0) }
    lock.lock()
    if frozen { lock.unlock(); return }
    if dropFrames > 0 { dropFrames -= 1; lock.unlock(); return }
    pending = buffer; pendingPTS = pts; pendingSID = sid
    let nowS = CACurrentMediaTime()
    let wantStab = stabSampling && aligner != nil && !stabBusy && nowS >= nextStab && pts != nil
    if wantStab { stabBusy = true; nextStab = nowS + 0.1 }   // 10/s (era 33/s: aquecia)
    var match: (pts: Double, image: CGImage)?
    if let cf = calibFast, let pts {
      if abs(cf.pts - pts) < 0.004 { match = cf; calibFast = nil } else if pts > cf.pts + 0.1 { calibFast = nil; calibBusy = false }
    }
    lock.unlock()
    if let pts, calibRec.active { calibRec.feed(buffer, pts: pts, stabilized: true) }
    if let match { calibQueue.async { self.register(stabilized: buffer, fast: match.image) } }
    if wantStab, let pts, let al = aligner {
      stabQueue.async {
        if let r = self.sample(buffer, cube: false) { al.feed("stab", t: pts, luma: r.luma) }
        self.lock.lock(); self.stabBusy = false; self.lock.unlock()
      }
    }
  }
  static func lensRank(_ n: String?) -> Int? { n == "ultra" ? 0 : (n == "wide" ? 1 : (n == "tele" ? 2 : nil)) }
  func pushFast(_ buffer: CVPixelBuffer, pts: Double) {
    let tIn = CACurrentMediaTime()
    let sid = LensID.of(buffer)
    if calibRec.active { calibRec.feed(buffer, pts: pts, stabilized: false) }
    // estabilização própria da tela (só deslocamento; cega ao zoom) — calculada aqui, antes de mostrar
    let lockUsed = lightPreview ? (ZoomLead.on ? lead.used : liveLock.used) : 0
    lock.lock(); let fr = frozen, tapFast = fastTap
    let eisBase: Double = min(0.035, (crop - 1) / 2 - 0.006)
    eis.margin = max(0.005, eisBase - Double(lockUsed)); lock.unlock()
    if fr { return }
    tapFast?(buffer)
    // durante o zoom a imagem muda de tamanho: a medida de tremor erraria e depois "voltaria" — segura enquanto o zoom anda
    lock.lock(); let zooming = CACurrentMediaTime() - lastZoomMove < 0.2
    // só mede enquanto o zoom pedido mudou há pouco (o conteúdo chega ≤35 ms adiantado e o quadro rápido chega ~40 ms depois):
    // parado, o quadro não muda mais — medir só somaria ruído (e trocaria a referência à toa: degrau de ~1%)
    let trackMoving = CACurrentMediaTime() - lastZoomMove < 0.15, zHistFast = zoomAt(pts + Self.contentLead) ?? 0
    // troca de lente (0.8.0): sensor deste quadro rápido × o do anterior, com o zoom PARADO nos dois
    let prevFast = lastFast; lastFast = (buffer, sid, pts)
    var lensNamed: String?
    if sid != 0 && sid != fastLens.sid { fastLens = (sid, LensID.name(buffer), pts); lensNamed = fastLens.name }
    // troca enquadrada: a 1ª medida da troca falhou → tenta de novo no próximo quadro da lente nova (até 6)
    var retryJob: FastRetry?, retryStep = 1.0, retryLost: FastRetry?
    if let r = fastRetry, sid != 0 {
      if sid != r.to { fastRetry = nil; retryLost = r }
      else if !switchBusy && pts > r.t + 0.001 {
        switchBusy = true; fastRetry = nil; var j = r; j.tries += 1; retryJob = j
        if let z1 = zoomAt(pts + Self.contentLead), let z0 = zoomAt(r.refPTS + Self.contentLead), z0 > 0 { retryStep = z1 / z0 }
      }
    }
    var switchJob = false, still = false, switchStep = 1.0, switchPrior = 1.0, switchSpeed = 0.0
    if let pf = prevFast, pf.id != sid, pf.id != 0, sid != 0 {
      if focusWatch == nil { focusWatch = (pts, lastSharp, [], pf.id, sid) }
      // 0.8.6: com a troca automática o iOS troca NA CHEGADA do zoom (não ~1 s depois): a troca no fim do zoom também é
      // preparada — o passo de zoom entre os dois quadros (registrado) é descontado da medida. Zoom rápido (>1,2% por
      // quadro): o movimento esconde. (Antes exigia zoom parado há 150 ms: a troca do clique ficava sem preparo = +1,1%.)
      let zPrev = zoomAt(pf.pts + Self.contentLead) ?? 0
      switchStep = zHistFast > 0 && zPrev > 0 ? zHistFast / zPrev : 1
      // 0.14.11: zoom do CONTEÚDO da lente velha — descendo pra ultra, a principal não mostra menos que a 1ª troca (medido 21:11:
      // parada em ~2,4× com o zoom pedido já em 1,3)
      // 0.14.12: também a TELE (parada em 10 enquanto a volta já descia: 9,8→3,4 medido 19/12)
      let oldName = LensID.name(pf.buffer)
      let floorOld = oldName == "tele" ? teleSwitchRaw : (oldName == "wide" ? wideSwitchRaw : 0)
      let zOldC = zHistFast < zPrev && floorOld > 0 ? max(zPrev, floorOld) : zPrev
      switchPrior = zHistFast > 0 && zOldC > 0 ? zOldC / zHistFast : 1
      switchSpeed = log(max(1e-3, switchStep)) / max(0.008, pts - pf.pts)
      still = abs(log(switchStep)) < 0.012
      // 0.14.6: tela sem atraso também mede a troca com o zoom andando (no clique o iPhone troca NA CHEGADA, ainda na rampa final),
      // mas guiada pelo passo do zoom (sem guia dava BORDA/10% errado) e segurando no máximo 2 quadros
      let liveMove = lightPreview && !ZoomLead.on && LiveLock.on && abs(log(switchStep)) < 0.35
      if (still || liveMove) && !switchBusy { switchBusy = true; switchJob = true }
    }
    let cropNow = crop; lock.unlock()
    if lensNamed == "tele" { UserDefaults.standard.set(sid, forKey: "sidTele") }
    expectFrame(pts: pts, sid: sid)
    if let pf = prevFast, pf.id != sid, pf.id != 0, sid != 0 {
      lensColorSwitch(pf.buffer, buffer, pts: pts)   // cor/luz: em TODA troca (parado ou andando)
      // 0.14.12: a tela decide NA HORA (herda o enquadramento ou começa a cauda pela previsão), medindo ou não — sem segurar quadro
      if lightPreview && !ZoomLead.on {
        // 0.14.15: os 2,96% foram medidos em trocas NO MOVIMENTO do clique; troca atrasada com o zoom parado (velocidade 0)
        // não tem esse pulo (lembrado 1,0037) — compensar ali deixava a principal 3% menor que a ultra
        let up = LensID.name(pf.buffer) == "ultra" && LensID.name(buffer) == "wide" && switchStep >= 0.999 && abs(switchSpeed) > 0.05
        let st = liveLock.switched(from: pf.id, to: sid, at: CACurrentMediaTime(), step: switchStep, prior: switchPrior, speed: switchSpeed, half: Float(0.5 / max(1, cropNow)), lensJump: up ? LiveLock.wideJumpUp : 1)
        onSwitch?(["etapa": "tela", "de": "\(pf.id)", "para": "\(sid)", "status": st, "previsto": String(format: "%.4f", switchPrior), "velocidade": String(format: "%.2f", switchSpeed)])
      }
      if switchJob {
        measureFastSwitch(pf.buffer, buffer, pts: pts, from: pf.id, to: sid, crop: cropNow, step: switchStep, refPTS: pf.pts, still: still, prior: switchPrior)
      }
      else { onSwitch?(["etapa": "rapida", "de": "\(pf.id)", "para": "\(sid)", "medido": still ? "ocupado" : "zoom andando (o movimento esconde)"]) }
    }
    if let r = retryLost { switchQueue.async { self.finishFastSwitch(nil, r, step: 1, why: "lente mudou de novo", releaseBusy: false) } }
    if let r = retryJob {
      switchQueue.async {
        var j = r
        // 0.11.7: média dos quadros novos até aqui (só se o zoom continua parado: senão o quadro novo sozinho)
        if let t = ZoomImage.thumb(buffer) { j.acc = abs(log(retryStep)) < 0.002 && j.acc.count == t.count ? zip(j.acc, t).map { $0 + $1 } : t }
        var m = j.acc.isEmpty || r.ref.isEmpty ? nil : ZoomImage.switchGeo(r.ref, ZoomImage.prep(j.acc))
        m = m.map { (SwitchGeometry(s: $0.g.s * Float(retryStep), tx: $0.g.tx, ty: $0.g.ty, exact: true), $0.conf, $0.gain) }
        if m == nil && r.tries < 6 { self.lock.lock(); self.fastRetry = j; self.switchBusy = false; self.lock.unlock(); return }
        self.finishFastSwitch(m, j, step: retryStep, why: m == nil && !j.acc.isEmpty && !r.ref.isEmpty ? ZoomImage.switchWhy(r.ref, ZoomImage.prep(j.acc)) : nil)
      }
    }
    if !lightPreview && zoomInstant { zoomTrack.feed(pts: pts, zHist: zHistFast, thumb: trackMoving ? ZoomImage.thumb(buffer) : nil, moving: trackMoving, sensor: sid) }
    let corr = lightPreview ? eis.process(buffer, t: pts, hold: zooming, sensor: sid) : (0, 0)
    if lightPreview && Self.visionMode == -1 {
      Self.visionMode = -2
      switchQueue.async {
        let md = self.gray480(buffer, zoom: 1).map { self.learnVision($0) } ?? -1
        Self.visionMode = md < 0 ? -3 : md
        Diag.step("vision-convencao", ["modo": md])
      }
    }
    var out = ZoomLead.Out(), keep: CVPixelBuffer?
    if leading {
      let ct = pts + ZoomLead.contentLag, name = fastLens.sid == sid ? fastLens.name : nil
      let z = contentZoom?(ct) ?? zoomNow?() ?? 1
      out = lead.frame(t: ct, sid: sid, rank: Self.lensRank(name), prevRank: prevFast.flatMap { $0.id != sid ? Self.lensRank(LensID.name($0.buffer)) : nil }, zoom: z,
        floor: name == "tele" ? teleSwitchRaw : (name == "wide" ? wideSwitchRaw : 0), half: Float(0.5 / max(1, cropNow))) { guess, known in
        guard let pf = prevFast, let a = ZoomImage.thumb(pf.buffer), let b = ZoomImage.thumb(buffer) else { return nil }
        return LensJump.measure(ref: a, img: b, guess: guess, known: known)
      }
      if let n = out.note { keep = prevFast?.buffer; onSwitch?(["etapa": "tela-0.15", "de": "\(prevFast?.id ?? 0)", "para": "\(sid)", "status": n, "ms": String(format: "%.0f", (CACurrentMediaTime() - tIn) * 1000)]) }
    }
    if let pf = prevFast, pf.id != sid, pf.id != 0, sid != 0, let fl = fileLead {
      fl.hint(at: pts)
      if out.note != nil { fl.learn(lead.learned, crop: cropNow) }
    }
    lock.lock()
    if frozen { lock.unlock(); return }
    fastLead = out
    if let keep { leadOld = keep } else if out.under == nil { leadOld = nil }
    fastBuffer = buffer; fastPTS = pts; fastFresh = true; fastCorr = corr; fastSid = sid
    let now = CACurrentMediaTime()
    fastAt = now
    let wantStats = now >= nextStats && !statsBusy
    if wantStats { nextStats = now + (blurHot && now - lastZoomMove > 1.5 ? 0.25 : 0.1); statsBusy = true }   // 10/s (era 33/s: aquecia); quente e parado: 4/s
    let calm = now - lastZoomMove > 1.2   // zoom parado há um tempo: dá pra medir o corte
    let go = calm && !calibBusy && now >= nextCalib && !cropFrozen
    if go { calibBusy = true; nextCalib = now + 0.5 }
    lock.unlock()
    if wantStats {
      let lm = lensMatch, al = aligner
      statsQueue.async {
        if let r = self.sample(buffer, cube: true) {
          if let lm, lm.enabled { lm.observe(r.stats, at: pts) }
          al?.feed("fast", t: pts, luma: r.luma)
          self.watchFocus(pts: pts, sharp: ZoomImage.sharpness(r.luma))
        }
        self.lock.lock(); self.statsBusy = false; self.lock.unlock()
      }
    }
    if go { calibQueue.async { if let img = self.small(buffer) { self.lock.lock(); self.calibFast = (pts, img); self.lock.unlock() } else { self.lock.lock(); self.calibBusy = false; self.lock.unlock() } } }
  }
  // troca vista na saída rápida (zoom parado): mede o pulo entre o último quadro da lente velha e o 1º da nova e avisa a
  // tela/arquivo ~0,45 s antes de o quadro estabilizado da nova chegar
  private func measureFastSwitch(_ a: CVPixelBuffer, _ b: CVPixelBuffer, pts: Double, from: Int, to: Int, crop: Double, step: Double = 1, refPTS: Double, still: Bool = true, prior: Double = 1) {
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
      if m == nil, let mm = LiveLock.memory(from: from, to: to, at: now0) {
        // 0.14.9: janela ±6 pontos e ±6% (no aparelho o pulo variou 3 pontos de uma troca pra outra e caía na busca larga, lenta)
        m = ZoomImage.switchGeo(ref, img, around: SwitchGeometry(s: mm.s / Float(step), tx: mm.tx, ty: mm.ty, exact: true), minConf: 0.03, aroundR: 6, aroundS: 1.06)
      }
      if m == nil && still { m = ZoomImage.switchGeo(ref, img) }
      // busca LARGA (paralaxe de perto: até ~25% e ~16%): lenta — se chegar tarde pra tela, fica lembrada pra próxima troca
      if m == nil { m = ZoomImage.switchGeo(ref, img, minConf: 0.05, wide: true) }
      // só o pulo da LENTE: o quadro novo também está `step` mais perto pelo próprio zoom (a ampliação k cuida disso)
      m = m.map { (SwitchGeometry(s: $0.g.s * Float(step), tx: $0.g.tx, ty: $0.g.ty, exact: true), $0.conf, $0.gain) }
      let r = FastRetry(ref: ref, refPTS: refPTS, t: pts, from: from, to: to, crop: crop, tries: 1, acc: tb, still: still, prior: prior, via: m == nil ? "" : via + String(format: " %.0f ms", (CACurrentMediaTime() - now0) * 1000))
      // 0.11.7: no aparelho (19/10, 0.11.6) a medida da rápida deu "não deu" nas trocas do clique — tenta nos próximos quadros da
      // lente nova (até 6 ≈ 0,1 s; ainda ~0,4 s antes de a tela mostrar o zoom)
      if m == nil && FrameLock.on && still { self.lock.lock(); self.fastRetry = r; self.switchBusy = false; self.lock.unlock(); return }
      self.finishFastSwitch(m, r, step: step, why: nil)
    }
  }
  private func finishFastSwitch(_ m: (g: SwitchGeometry, conf: Float, gain: Float)?, _ r: FastRetry, step: Double, why: String?, releaseBusy: Bool = true) {
    let pts = r.t, from = r.from, to = r.to
    var telaLive: String?
    // (pulo de cauda — zoom-out que a tela não acompanhou — não vira preparo do próximo clique)
    let st = Float(max(0.2, step))
    if let m, m.g.s / st <= LiveLock.tailMin, m.g.s / st >= 0.8 { LiveLock.remember(from: from, to: to, g: m.g, up: lastClickUp ?? (step >= 1), at: CACurrentMediaTime()) }
    // 0.14.11 cauda: a tela usa o CONTEÚDO inteiro (o "passo" do zoom entre os dois quadros era falso: a principal estava parada) =
    // a ultra entra idêntica ao último quadro da principal. Sem medida: pelo zoom previsto, sem deslocamento.
    var gLive = m?.g
    if let g = gLive, g.s / st > LiveLock.tailMin { gLive = SwitchGeometry(s: g.s / st, tx: g.tx, ty: g.ty, exact: true) }
    if gLive == nil && Float(r.prior) > LiveLock.tailMin { gLive = SwitchGeometry(s: Float(r.prior), tx: 0, ty: 0, exact: true) }
    if lightPreview { telaLive = liveLock.resolve(from: from, to: to, g: gLive, at: CACurrentMediaTime(), half: Float(0.5 / max(1, r.crop))) }
    if !r.still {
      var info: [String: String] = ["etapa": "rapida", "de": "\(from)", "para": "\(to)", "passo": String(format: "%.4f", step), "tentativas": "\(r.tries)",
        "medido": m.map { Self.geoText($0.g) + String(format: " conf %.2f", $0.conf) } ?? ("não deu" + (why.map { " (\($0))" } ?? "")), "enquadrada": "zoom andando (só a tela sem atraso)"]
      if let telaLive { info["tela"] = telaLive }
      if !r.via.isEmpty { info["metodo"] = r.via }
      info["previsto"] = String(format: "%.4f", r.prior)
      onSwitch?(info)
      if releaseBusy { lock.lock(); switchBusy = false; lock.unlock() }
      return
    }
    // previsão pro quadro estabilizado: escala × razão aprendida deste par (o corte da estabilização pode mudar com a lente),
    // deslocamento × corte (o estabilizado mostra 1/corte do quadro rápido); sem medida: o que este par costuma fazer
    var pred: SwitchGeometry?
    if let m { let c = Float(max(1, r.crop)); pred = SwitchGeometry(s: m.g.s * SwitchMemory.ratio(from: from, to: to), tx: m.g.tx * c, ty: m.g.ty * c, exact: true) }
    else if let s = SwitchMemory.scale(from: from, to: to) { pred = SwitchGeometry(s: s, tx: 0, ty: 0, exact: true) }
    switchHider.add(t: pts, from: from, to: to, fast: m?.g, pred: pred, step: step)
    // troca enquadrada: o pulo inteiro da rápida (escala sem a razão antiga: no aparelho rápida × estabilizado bateram); sem medida,
    // o que este par fez DE VERDADE nas últimas trocas enquadradas (nunca a escala do lsw1, que chegou a dizer 1,0094 pra um 0,956)
    let c = Float(max(1, r.crop))
    let lpred = m.map { SwitchGeometry(s: $0.g.s, tx: $0.g.tx * c, ty: $0.g.ty * c, exact: true) } ?? LockMemory.pred(from: from, to: to)
    lock.lock(); let hist = zoomHistory; lock.unlock()
    let motion = FrameLock.findMotion(hist, switchAt: pts, lead: Self.contentLead)
    let status = frameLock.add(t: pts, from: from, to: to, pred: lpred, motion: motion, room: LockMemory.room(from: from, to: to),
      center: LockMemory.center(from: from, to: to, fromMemory: m == nil))
    var info: [String: String] = ["etapa": "rapida", "de": "\(from)", "para": "\(to)", "passo": String(format: "%.4f", step), "tentativas": "\(r.tries)",
      "medido": m.map { Self.geoText($0.g) + String(format: " conf %.2f", $0.conf) } ?? ("não deu" + (why.map { " (\($0))" } ?? "")), "enquadrada": status]
    if let pred { info["previsto"] = Self.geoText(pred) }
    if let lpred, m == nil { info["memoria"] = Self.geoText(lpred) }
    if let telaLive { info["tela"] = telaLive }
    onSwitch?(info)
    if releaseBusy { lock.lock(); switchBusy = false; lock.unlock() }
  }
  // troca esperada: o clique pra zona da tele terminou e a lente ainda é a principal → o preparo entra no movimento (a saída
  // rápida chega ~0,45 s antes da tela: o fim do movimento ainda não foi mostrado)
  private func expectFrame(pts: Double, sid: Int) {
    guard FrameLock.on else { return }
    lock.lock()
    guard let tt = tapTarget else { lock.unlock(); return }
    let lens = fastLens, tele = teleSwitchRaw, zNow = zoomAt(pts + Self.contentLead) ?? 0, hist = zoomHistory
    let old = CACurrentMediaTime() - tt.at > 3
    let finished = tele <= 0 || tt.raw < tele * 0.999 || lens.name == "tele" || old
    if finished { tapTarget = nil }
    lock.unlock()
    guard !finished, lens.name == "wide", sid == lens.sid, zNow > 0, abs(log(zNow / tt.raw)) < 0.01 else { return }
    lock.lock(); tapTarget = nil; lock.unlock()
    let teleSid = UserDefaults.standard.integer(forKey: "sidTele")
    guard teleSid != 0 else { onSwitch?(["etapa": "esperada", "status": "tele ainda não vista"]); return }
    guard var motion = FrameLock.findMotion(hist, switchAt: pts, lead: Self.contentLead) else { onSwitch?(["etapa": "esperada", "status": "sem movimento"]); return }
    // só o trecho já na principal (a parte na ultra não leva preparo: a troca do meio do movimento já se esconde)
    let cut = motion.curve.filter { $0.p >= lens.since - 0.02 }
    if cut.count >= 2 && cut.count < motion.curve.count { motion = ZoomMotion(curve: cut) }
    let guess = LockMemory.pred(from: lens.sid, to: teleSid) ?? SwitchMemory.scale(from: lens.sid, to: teleSid).map { SwitchGeometry(s: $0, tx: 0, ty: 0, exact: true) }
    let st = frameLock.expect(from: lens.sid, to: teleSid, guess: guess, motion: motion)
    onSwitch?(["etapa": "esperada", "de": "\(lens.sid)", "para": "\(teleSid)", "status": st])
  }
  // troca enquadrada: decide e mede no quadro estabilizado (síncrono, antes da tela e do arquivo; só perto de uma troca)
  private func lockFrame(_ buffer: CVPixelBuffer, pts: Double, sensor: Int, prev: (buffer: CVPixelBuffer, id: Int)?) {
    guard FrameLock.on else { return }
    let cz = abs(contentZoomSpeed(at: pts))
    let turn = MotionHub.shared.rotation(around: pts, half: 0.12).map { ($0.x * $0.x + $0.y * $0.y + $0.z * $0.z).squareRoot() } ?? 0
    switch frameLock.frame(pts: pts, sensor: sensor, prev: prev?.id ?? 0, moving: cz > 0.05 || turn > 0.35, zooming: cz > 0.05) {
    case .ref:
      if let pb = prev?.buffer, let ta = ZoomImage.thumb(pb), let tb = ZoomImage.thumb(buffer) {
        frameLock.begin(pts: pts, sensor: sensor, ref: ZoomImage.prep(ta), img: ZoomImage.prep(tb))
      }
    case .measure:
      // roda na fila dos quadros (a do gravador): medida que passou de 6 ms pula o quadro seguinte (fica a anterior, ~1 quadro)
      if lockSkip { lockSkip = false; return }
      let t0 = CACurrentMediaTime()
      if let tb = ZoomImage.thumb(buffer) { frameLock.measure(pts: pts, sensor: sensor, img: ZoomImage.prep(tb)) }
      lockSkip = CACurrentMediaTime() - t0 > 0.006
    case .none: break
    }
  }
  private var lockSkip = false
  private func watchFocus(pts: Double, sharp: Float) {
    lock.lock()
    var done: [String: String]?
    if var w = focusWatch {
      w.items.append(String(format: "%.0f:%.0f", (pts - w.t0) * 1000, sharp) + (focusProbe?() ?? ""))
      if pts - w.t0 > 2.0 {
        done = ["etapa": "foco", "de": "\(w.from)", "para": "\(w.to)", "antes": String(format: "%.0f", w.before), "depois": w.items.joined(separator: " ")]
        focusWatch = nil
      } else { focusWatch = w }
    }
    lastSharp = sharp
    lock.unlock()
    if let done { onSwitch?(done) }
  }
  // igualar câmeras no quadro EXATO da troca (0.8.1): cor/luz do último quadro da lente velha × 1º da nova, registrado
  // ~0,45 s antes de o quadro estabilizado da nova chegar na tela/arquivo
  private func lensColorSwitch(_ a: CVPixelBuffer, _ b: CVPixelBuffer, pts: Double) {
    guard let lm = lensMatch, lm.enabled, let la = LensID.name(a), let lb = LensID.name(b), la != lb else { return }
    switchQueue.async {
      guard let sa = self.sample(a, cube: true)?.stats, let sb = self.sample(b, cube: true)?.stats else { return }
      lm.switched(at: pts, from: la, before: sa, to: lb, after: sb)
    }
  }
  // 1º quadro estabilizado da lente nova (fila dos quadros, antes da tela e do arquivo): mede em volta da previsão
  private func measureStabSwitch(_ a: CVPixelBuffer, _ b: CVPixelBuffer, ev: LensSwitchHider.Event) {
    var m: (g: SwitchGeometry, conf: Float, gain: Float)?
    if let around = ev.pred, let ta = ZoomImage.thumb(a), let tb = ZoomImage.thumb(b) {
      let st = Float(ev.step)
      m = ZoomImage.switchGeo(ZoomImage.prep(ta), ZoomImage.prep(tb), around: SwitchGeometry(s: around.s / st, tx: around.tx, ty: around.ty, exact: true))
      m = m.map { (SwitchGeometry(s: $0.g.s * st, tx: $0.g.tx, ty: $0.g.ty, exact: true), $0.conf, $0.gain) }
    }
    switchHider.stabMeasured(t: ev.t, g: m?.g)
    if let m { SwitchMemory.record(from: ev.from, to: ev.to, stab: m.g.s, fast: ev.fast?.s) }
    onSwitch?(["etapa": "estabilizado", "de": "\(ev.from)", "para": "\(ev.to)", "previsto": ev.pred.map { Self.geoText($0) } ?? "nada",
      "medido": m.map { Self.geoText($0.g) + String(format: " conf %.2f", $0.conf) } ?? "não deu"])
  }
  // chegada assentada: zoom do conteúdo parado = mede a deriva; zoom andando ou celular girando (giro médio do quadro) = solta
  private func arrivalFrame(_ buffer: CVPixelBuffer, pts: Double, sensor: Int, prev: Int) {
    let cz = abs(contentZoomSpeed(at: pts))
    let turn = MotionHub.shared.rotation(around: pts, half: 0.12).map { ($0.x * $0.x + $0.y * $0.y + $0.z * $0.z).squareRoot() } ?? 0
    guard arrival.frame(pts: pts, sensor: sensor, prev: prev, still: cz < 0.02, moving: cz > 0.05 || turn > 0.35) else { return }
    lock.lock(); let busy = arrivalBusy; if !busy { arrivalBusy = true }; lock.unlock()
    guard !busy else { return }
    guard let t = ZoomImage.thumb(buffer) else { lock.lock(); arrivalBusy = false; lock.unlock(); return }   // ~0,5 ms; o quadro não fica preso
    arrivalQueue.async {
      self.arrival.measure(pts: pts, prepped: ZoomImage.prep(t))
      self.lock.lock(); self.arrivalBusy = false; self.lock.unlock()
    }
  }
  static func geoText(_ g: SwitchGeometry) -> String { String(format: "%.4f %+.4f %+.4f", g.s, g.tx, g.ty) }
  // arquivo: a mesma troca medida que a tela usa (sem segurar quadro: no arquivo a ida-e-volta vira um respiro suave)
  func fileSwitchGeometry(_ pb: CVPixelBuffer?, pts: Double) -> SwitchGeometry {
    guard let pb else { return .identity }
    let sid = LensID.of(pb)
    let g = SwitchPlan.compose(arrival.geometry(pts: pts, sensor: sid), SwitchPlan.compose(frameLock.geometry(pts: pts, sensor: sid), switchHider.geometry(pts: pts, sensor: sid, file: true).g))
    let d = Float(max(1, digitalAt?(pts) ?? 1))
    return d > 1.0005 ? SwitchPlan.compose(SwitchGeometry(s: d, tx: 0, ty: 0, exact: true), g) : g
  }
  // desfoque do quadro captado em p — a MESMA conta pra tela e arquivo (o arquivo chama da fila dos quadros): zoom do
  // conteúdo (registro da tela, adiantado como o resto da ampliação) × digital, giro suavizado e distância focal do quadro
  func fileDigital(at pts: Double) -> SwitchGeometry {   // zoom digital da ultra no arquivo
    let d = Float(max(1, digitalAt?(pts) ?? 1))
    return d > 1.0005 ? SwitchGeometry(s: d, tx: 0, ty: 0, exact: true) : .identity
  }
  func contentZoomSpeed(at p: Double) -> Double {   // d ln(zoom)/dt do conteúdo do quadro captado em p (só o aparelho)
    let h = 1.0 / 60
    lock.lock(); let a = zoomAt(p + Self.contentLead - h), b = zoomAt(p + Self.contentLead + h); lock.unlock()
    guard let a, let b, a > 0, b > 0 else { return 0 }
    return log(b / a) / (2 * h)
  }
  func blurParams(at p: Double, width: Double, height: Double, zoomSpeed: Double? = nil) -> BlurParams {
    guard let shutter = blurShutter?(), shutter > 0.0002 else { return .none }
    let h = 1.0 / 60
    lock.lock()
    let za = zoomAt(p + Self.contentLead - h), zb = zoomAt(p + Self.contentLead + h), z0 = zoomAt(p + Self.contentLead), c = crop
    lock.unlock()
    var v = 0.0
    if let za, let zb, za > 0, zb > 0 { v = log(zb / za) / (2 * h) }
    var d0 = 1.0
    if let dAt = digitalAt { d0 = dAt(p); let da = dAt(p - h), db = dAt(p + h); if da > 0, db > 0 { v += log(db / da) / (2 * h) } }
    if let zoomSpeed { v = zoomSpeed }
    let w = MotionHub.shared.rotation(around: p) ?? (x: 0, y: 0, z: 0)
    let f = MotionBlur.focalNorm(fovDegrees: blurFOV, zoomRaw: z0 ?? 1, crop: c, digital: d0)
    return MotionBlur.params(zoomSpeed: v, omega: w, shutter: shutter, focalNorm: f, width: width, height: height)
  }
  // rastro na tela: cópias do quadro (já na escala da tela, antes do LUT — igual ao arquivo) ao longo do caminho; só nos
  // quadros com movimento (parado = nada a mais pra GPU)
  private func previewBlur(_ image: CIImage, raw: CIImage, at p: Double, orient: CGImagePropertyOrientation, mirror: Bool, scale: Double, fit: CGRect, zoomSpeed: Double? = nil) -> CIImage {
    let W = Double(raw.extent.width), H = Double(raw.extent.height)
    let bp = blurParams(at: p, width: W, height: H, zoomSpeed: zoomSpeed)
    let st = bp.stages(pxScale: scale, spacing: 5, cap: blurHot ? 3 : 5)
    guard st.0 > 1 else { return image }
    // vetor: quadro do sensor (y pra baixo) -> Core Image (y pra cima) -> orientação da tela -> escala da tela
    let t = raw.orientationTransform(for: orient)
    let vx = bp.mx * W, vy = -bp.my * H
    var dx = Double(t.a) * vx + Double(t.c) * vy, dy = Double(t.b) * vx + Double(t.d) * vy
    if mirror { dx = -dx }
    // 0.10.5: o rastro na tela é feito em MEIA resolução (só existe com movimento, que já borra) — em resolução cheia, com a
    // névoa junto, o zoom e o movimento ficavam lentos. O arquivo continua no shader, em resolução cheia.
    let hs: CGFloat = 0.5
    let small = image.transformed(by: CGAffineTransform(scaleX: hs, y: hs))
    let fs = CGRect(x: fit.minX * hs, y: fit.minY * hs, width: fit.width * hs, height: fit.height * hs)
    let c = CGPoint(x: fs.midX, y: fs.midY), sh = scale * Double(hs)
    var out = Self.blurred(small, zoom: bp.zoom, dx: dx * sh, dy: dy * sh, roll: bp.roll, n: st.0, center: c, fit: fs)
    if st.1 > 1 { let k = Double(st.0); out = Self.blurred(out, zoom: bp.zoom / k, dx: dx * sh / k, dy: dy * sh / k, roll: bp.roll / k, n: st.1, center: c, fit: fs) }   // 2ª etapa: o passo da 1ª
    return out.transformed(by: CGAffineTransform(scaleX: 1 / hs, y: 1 / hs)).cropped(to: fit)
  }
  static func blurred(_ image: CIImage, zoom: Double, dx: Double, dy: Double, roll: Double = 0, n: Int, center c: CGPoint, fit: CGRect) -> CIImage {
    let src = image.clampedToExtent()
    var acc: CIImage?
    for i in 0..<n {
      let u = MotionBlur.u(i, n), s = exp(zoom * u)
      let t = CGAffineTransform(translationX: -c.x, y: -c.y).concatenating(CGAffineTransform(rotationAngle: roll * u)).concatenating(CGAffineTransform(scaleX: s, y: s)).concatenating(CGAffineTransform(translationX: c.x + dx * u, y: c.y + dy * u))
      let copy = src.transformed(by: t).cropped(to: fit)
      // média uniforme por dissolução encadeada (a k-ésima cópia entra com peso 1/k): sem alfa parcial no caminho
      acc = acc.map { $0.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: copy, kCIInputTimeKey: 1.0 / Double(i + 1)]) } ?? copy
    }
    return (acc ?? image).cropped(to: fit)
  }
  // quadro pequeno 96×54 (orientação do sensor): cor/luz (depois do LUT, antes da correção) + luma pro alinhamento
  private func sample(_ buffer: CVPixelBuffer, cube useCube: Bool) -> (stats: FrameStats, luma: [Float])? {
    var img = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    let W = SwitchAligner.w, H = Int((Double(W) * img.extent.height / max(1, img.extent.width)).rounded())
    guard H > 4 else { return nil }
    img = img.transformed(by: CGAffineTransform(scaleX: CGFloat(W) / img.extent.width, y: CGFloat(H) / img.extent.height))
    img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    if useCube { let (cube, size) = currentCube(); img = Self.filtered(img, cube: cube, size: size) }
    // via CGImage: linha 0 = TOPO do quadro (mesma convenção do shader e do alinhamento)
    guard let cg = context.createCGImage(img, from: CGRect(x: 0, y: 0, width: W, height: H), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()),
      let data = cg.dataProvider?.data, let base = CFDataGetBytePtr(data), cg.bitsPerPixel == 32 else { return nil }
    var bytes = [UInt8](repeating: 0, count: W * H * 4)
    for y in 0..<min(H, cg.height) { for x in 0..<min(W, cg.width) { let o = y * cg.bytesPerRow + x * 4, d = (y * W + x) * 4; bytes[d] = base[o]; bytes[d + 1] = base[o + 1]; bytes[d + 2] = base[o + 2]; bytes[d + 3] = base[o + 3] } }
    var sum = SIMD3<Float>(0, 0, 0); var lum = [Float](); lum.reserveCapacity(W * H)
    for i in stride(from: 0, to: bytes.count, by: 4) {
      let c = SIMD3<Float>(Float(bytes[i]), Float(bytes[i + 1]), Float(bytes[i + 2])) / 255
      sum += c; lum.append(c.x * 0.2126 + c.y * 0.7152 + c.z * 0.0722)
    }
    let luma = lum
    // detector de BORDA PRETA no quadro em tempo real (estabilizador entortando a imagem durante o zoom?)
    var ring: Float = 0, rn: Float = 0
    for y in 0..<H { for x in 0..<W where x < 2 || y < 2 || x >= W - 2 || y >= H - 2 { let i = (y * W + x) * 4; ring += (Float(bytes[i]) + Float(bytes[i + 1]) + Float(bytes[i + 2])) / 765; rn += 1 } }
    let inner = (sum * SIMD3<Float>(0.2126, 0.7152, 0.0722)).sum() / Float(W * H)
    if rn > 0, ring / rn < 0.015, inner > 0.08 { blackBorder?() }
    lum.sort()
    return (FrameStats(mean: sum / Float(W * H), p25: lum[lum.count / 4], p75: lum[lum.count * 3 / 4]), luma)
  }
  static func matched(_ image: CIImage, _ m: LensCorrection) -> CIImage {
    if m.isIdentity { return image }
    var i = image.applyingFilter("CIGammaAdjust", parameters: ["inputPower": m.gamma])
    i = i.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: CGFloat(m.scale * m.gain.x), y: 0, z: 0, w: 0),
      "inputGVector": CIVector(x: 0, y: CGFloat(m.scale * m.gain.y), z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(m.scale * m.gain.z), w: 0)])
    return i
  }
  private func small(_ buffer: CVPixelBuffer) -> CGImage? {
    var img = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    let s = 480 / max(1, img.extent.width)
    img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
    return context.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
  }
  // 0.14.11 MEDIDA DA TROCA PELO VISION (18/12 21:11, nos quadros da tela): de perto a busca das miniaturas 96×54 ACHAVA a troca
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
  // mesma hora de captura nas duas saídas -> homografia entre o quadro estabilizado e o cru -> escala = corte do estabilizador
  private func register(stabilized: CVPixelBuffer, fast: CGImage) {
    defer { lock.lock(); calibBusy = false; lock.unlock() }
    guard let stab = small(stabilized) else { return }
    let request = VNHomographicImageRegistrationRequest(targetedCGImage: fast, options: [:])
    guard (try? VNImageRequestHandler(cgImage: stab, options: [:]).perform([request])) != nil,
      let obs = request.results?.first as? VNImageHomographicAlignmentObservation else { return }
    let m = obs.warpTransform
    let det = Double(abs(m.columns.0.x * m.columns.1.y - m.columns.1.x * m.columns.0.y))
    guard det > 0.0001 else { return }
    var c = det.squareRoot(); if c < 1 { c = 1 / c }
    guard c >= 1, c <= 1.8 else { return }
    lock.lock()
    guard !cropFrozen else { lock.unlock(); return }
    cropSamples.append(c)
    let sorted = cropSamples.sorted(); crop = sorted[sorted.count / 2]
    if cropSamples.count >= 5 { cropFrozen = true }
    let value = crop, first = cropSamples.count == 5
    lock.unlock()
    if first { onCrop?(value) }
  }
  // troca de câmera/formato: a tela segura o último quadro (sem piscar deitado) até chegarem quadros da configuração nova
  func freeze() { liveLock.reset(); lead.reset(); lock.lock(); frozen = true; leadOld = nil; fastLead = ZoomLead.Out(); pending = nil; prevShown = nil; xfade = nil; prevLive = nil; liveXfade = nil; liveLeft = nil; fastBuffer = nil; lastFast = nil; lastStab = nil; arrival.reset(); frameLock.reset(); fastRetry = nil; eis.reset(); fastCorr = (0, 0); shownK.removeAll(); lock.unlock(); zoomTrack.reset(); switchHider.reset() }
  func thaw(drop: Int = 4) { lock.lock(); frozen = false; dropFrames = drop; zoomHistory.removeAll(); cropSamples.removeAll(); cropFrozen = false; crop = 1.06; shownCrop = 0; nextCalib = 0; calibFast = nil; calibBusy = false; lock.unlock() }
  private func zoomAt(_ t: Double) -> Double? {
    guard let first = zoomHistory.first else { return nil }
    if t <= first.0 { return first.1 }
    var last = first
    for e in zoomHistory { if e.0 > t { let k = (t - last.0) / max(0.0001, e.0 - last.0); return last.1 + (e.1 - last.1) * k }; last = e }
    return last.1
  }
  func setCube(_ data: Data?, size: Int) { lock.lock(); cube = data; cubeSize = size; lock.unlock() }
  func setOrientation(_ value: CGImagePropertyOrientation, mirrored mirror: Bool) { lock.lock(); orientation = value; mirrored = mirror; lock.unlock() }
  func currentCube() -> (Data?, Int) { lock.lock(); defer { lock.unlock() }; return (cube, cubeSize) }

  static func filtered(_ image: CIImage, cube: Data?, size: Int) -> CIImage {
    guard let cube, let filter = CIFilter(name: "CIColorCube") else { return image }
    filter.setValue(image, forKey: kCIInputImageKey)
    filter.setValue(size, forKey: "inputCubeDimension")
    filter.setValue(cube, forKey: "inputCubeData")
    return filter.outputImage ?? image
  }
  static func oriented(_ buffer: CVPixelBuffer, _ orientation: CGImagePropertyOrientation, mirrored: Bool) -> CIImage {
    orient(CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()]), orientation, mirrored: mirrored)
  }
  // alinhamento da troca de lente no quadro do sensor: escala s no centro + deslocamento t (y do sensor pra baixo = −y no CI)
  static func aligned(_ image: CIImage, _ g: SwitchGeometry) -> CIImage {
    let e = image.extent, cx = e.midX, cy = e.midY
    var t = CGAffineTransform(translationX: -cx, y: -cy)
    t = t.concatenating(CGAffineTransform(scaleX: CGFloat(g.s), y: CGFloat(g.s)))
    t = t.concatenating(CGAffineTransform(translationX: cx + CGFloat(g.tx) * e.width, y: cy - CGFloat(g.ty) * e.height))
    return image.clampedToExtent().transformed(by: t).cropped(to: e)
  }
  // lente nova por cima do último quadro da velha (as duas no mesmo enquadramento), com a emenda macia na borda da nova
  static func over(_ new: CIImage, _ g: SwitchGeometry, _ old: CIImage, _ og: SwitchGeometry) -> CIImage {
    let e = new.extent, f = e.width / 96
    let w = e.width * CGFloat(g.s), h = e.height * CGFloat(g.s)
    let r = CGRect(x: e.midX + CGFloat(g.tx) * e.width - w / 2, y: e.midY - CGFloat(g.ty) * e.height - h / 2, width: w, height: h).insetBy(dx: 2 * f, dy: 2 * f)
    // máscara pequena (96 de largura) ampliada: barata
    let small = CGRect(x: (r.minX - e.minX) / f, y: (r.minY - e.minY) / f, width: r.width / f, height: r.height / f)
    let mask = CIImage(color: .white).cropped(to: small).composited(over: CIImage(color: .black).cropped(to: CGRect(x: -60, y: -60, width: 216, height: 216)))
      .applyingGaussianBlur(sigma: 0.8).transformed(by: CGAffineTransform(scaleX: f, y: f).concatenating(CGAffineTransform(translationX: e.minX, y: e.minY))).cropped(to: e)
    return aligned(new, g).applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: aligned(old, og), kCIInputMaskImageKey: mask]).cropped(to: e)
  }
  static func orient(_ source: CIImage, _ orientation: CGImagePropertyOrientation, mirrored: Bool) -> CIImage {
    var image = source.oriented(orientation)
    if mirrored { image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1)) }
    return image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
  func draw(in view: MTKView) {
    let now = CACurrentMediaTime()
    let zNow = zoomNow?()
    let newestFast = zoomTrack.newestPTS
    lock.lock()
    if let zNow, zNow > 0 { zoomHistory.append((now, zNow)); if zoomHistory.count > 600 { zoomHistory.removeFirst(zoomHistory.count - 600) } }
    let buffer = pending, pts = pendingPTS, sid = pendingSID; pending = nil; let cube = rawScreen ? nil : self.cube, size = cubeSize, orient = orientation, mirror = mirrored, helper = assistCube, helperSize = assistSize
    let zFrame = pts.flatMap { zoomAt($0 + Self.contentLead) }
    let zNewest = newestFast.flatMap { zoomAt($0 + Self.contentLead) }   // conteúdo adiantado ~25 ms em relação ao zoom lido
    let tapT = tapRef, tapDz = tapDZ, zTap = tapRef == nil ? nil : (tapZ ?? tapRef.flatMap { zoomAt($0) }), zDisp30 = zoomAt(now - 1.0 / 30)
    if shownCrop == 0 { shownCrop = crop } else { let dt = min(0.1, max(0, now - shownCropAt)); shownCrop += (crop - shownCrop) * (1 - exp(-dt / 1.5)) }
    shownCropAt = now
    let fast = fastBuffer, zFast = fastPTS.flatMap { zoomAt($0) }, cropNow = shownCrop
    if let a = zoomHistory.dropLast().last, let b = zoomHistory.last, abs(a.1 - b.1) > 0.0005 { lastZoomMove = now }
    let zoomMovedNow = lastZoomMove == now
    let parkedLive = now - lastZoomMove > 0.15
    var zStepDraw = 1.0
    if let a = zoomHistory.dropLast().last, let b = zoomHistory.last, a.1 > 0, b.1 > 0 { zStepDraw = b.1 / a.1 }
    let live = lightPreview && fast != nil
    let corrNow = fastCorr
    let liveFrame: CVPixelBuffer? = live && fastFresh ? fast : nil
    let livePTS = fastPTS, liveSid = fastSid, liveLead = fastLead, liveOld = fastLead.under == nil ? nil : leadOld
    let liveName = fastLens.sid == fastSid ? fastLens.name : nil
    if live { fastFresh = false; pending = nil }
    lock.unlock()
    let dzNow = max(1, digitalNow?() ?? 1)
    let dMoved = abs(dzNow - lastDZ) > 1e-4
    let dzSpeed = lastDrawAt > 0 ? log(dzNow / max(1, lastDZ)) / max(1.0 / 120, now - lastDrawAt) : 0
    lastDZ = dzNow; lastDrawAt = now
    var dz = dzNow
    if !blurHot { tap.tick(now: now, moving: zoomMovedNow || dMoved) }
    // quente, sem gravar e com o zoom parado há 1 s: a tela a 30 qps (metade do trabalho de GPU da prévia)
    let recNow = recordingNow?() ?? false
    let assist: Data? = recNow ? nil : helper
    let wantFPS = recNow ? ((rawScreen || pressure >= 2) ? (pressure >= 2 ? 24 : 30) : 60)
      : ((rawScreen || blurHot || pressure >= 2) && now - lastZoomMove > 1.0 && xfade == nil ? 30 : 60)   // 0.13.6: tela leve parada = 30
    if wantFPS != shownFPS { shownFPS = wantFPS; view.preferredFramesPerSecond = wantFPS; Diag.step("screen-fps", ["qps": wantFPS], send: false) }
    if live {
      // 0.14.5: troca enquadrada (LiveLock) — sempre atualizada (solta pelo movimento mesmo sem quadro novo); medindo a lente nova,
      // a tela fica no último quadro da velha
      let floorLive = liveName == "tele" ? teleSwitchRaw : (liveName == "wide" ? wideSwitchRaw : 0)
      let liveGeo = ZoomLead.on ? liveLead.g : liveLock.geometry(sensor: liveSid, zoomStep: zStepDraw, half: Float(0.5 / max(1, cropNow)), zNow: zNow ?? 0, now: now, floor: floorLive)
      guard let liveFrame else { return }   // 0.14.12: nunca segura quadro na troca
      drawLive(view, liveFrame, crop: cropNow, cube: cube, size: size, assist: assist, assistSize: helperSize, orient: orient, mirror: mirror, match: lensMatch?.correction(at: livePTS ?? now, lens: LensID.name(liveFrame)) ?? .identity,
        geo: liveGeo, shake: corrNow, pts: livePTS, sid: liveSid, now: now, parked: parkedLive, speed: ZoomLead.on ? liveLead.speed : nil, under: liveOld, underGeo: liveLead.under)   // 0.14.1: sem o alinhador antigo; 0.14.5: troca medida contra a velha
      return
    }
    // troca de lente (0.8.0): preparo/saída sem pulo; ida-e-volta rápida = a tela segura o quadro anterior
    let sw = pts.map { switchHider.geometry(pts: $0, sensor: sid, file: false) } ?? (g: SwitchGeometry.identity, hold: false)
    if sw.hold && buffer != nil { return }
    guard let buffer, let commandQueue, let drawable = view.currentDrawable, let commandBuffer = commandQueue.makeCommandBuffer() else { return }
    let target = view.drawableSize
    guard target.width > 0, target.height > 0 else { return }
    var raw = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    // + troca enquadrada (0.11.7) + chegada assentada (0.10.11)
    let geo = pts.map { SwitchPlan.compose(arrival.geometry(pts: $0, sensor: sid), SwitchPlan.compose(frameLock.geometry(pts: $0, sensor: sid), sw.g)) } ?? sw.g
    if !geo.isIdentity { raw = Self.aligned(raw, geo) }   // no quadro do sensor (mesma conta do arquivo)
    var image = Self.orient(raw, orient, mirrored: mirror)
    // ampliação = zoom pedido agora ÷ zoom do conteúdo do quadro; nunca < 1 (zoom out: o quadro como está, sem borda inventada)
    // toque: a referência é o zoom do instante do toque (a tela não corre na frente do quadro); do toque em diante, k = 1
    let zRef: Double? = zTap ?? zNow
    let tapContent = tapT != nil && (pts ?? 0) >= (tapT ?? 0) - 0.01
    if let tr = tapT { dz = (pts ?? 0) >= tr - 0.01 ? max(1, digitalAt?(pts ?? 0) ?? 1) : tapDz }
    var kOld = 1.0
    if zoomInstant, let zN0 = zRef, let zFrame, zFrame > 0 { kOld = max(1, min(6, zN0 / zFrame)); if abs(kOld - 1) < 0.004 { kOld = 1 } }
    var k = kOld
    // toque/afastar: nada de medida da saída rápida (quadros de antes do toque: zoom congelado ÷ zoom registrado do quadro)
    if tapT == nil, zoomInstant, let p = pts, let rr = zoomTrack.ratio(newestOver: p) {
      // 0.8.8: o quadro rápido mais novo medido é de ~50 ms atrás — o zoom que ainda andou até agora (pelo zoom pedido, liso
      // e conhecido) entra junto; sem isso a tela POUSAVA curta (~3,6% no 0,5→1 de dia) e completava depois de parar
      var r = rr
      if let zN = zRef, zN > 0, let zH = zNewest, zH > 0 { r *= zN / zH }
      k = max(1, min(6, r)); if abs(k - 1) < 0.0005 { k = 1 }
    }   // zoom REAL medido
    else if tapT == nil, zoomInstant, let zN0 = zRef, let p = pts, let zk = frameZoom?(p), zk > 0 { k = max(1, min(6, zN0 / zk)); if abs(k - 1) < 0.0005 { k = 1 } }
    if tapContent { k = 1; kOld = 1 }
    if let pts { lock.lock(); shownK.append((pts, k, kOld, now)); if shownK.count > 600 { shownK.removeFirst(shownK.count - 600) }; lock.unlock() }
    // scale first: the LUT runs on screen pixels, not on 4K
    let scale = min(target.width / image.extent.width, target.height / image.extent.height)
    let fit = CGRect(x: (target.width - image.extent.width * scale) / 2, y: (target.height - image.extent.height * scale) / 2, width: image.extent.width * scale, height: image.extent.height * scale)
    // Uma fonte só (o quadro ESTABILIZADO, igual ao arquivo) com o zoom de agora: o zoom in amplia o quadro na hora.
    // No zoom out o quadro estabilizado (atrasado) ainda não tem a borda nova: só essa borda vem do quadro em tempo real
    // (saída sem estabilização, no mesmo enquadramento — corte medido pelo Vision), com emenda suave de poucos pixels.
    // Sem troca de fonte (não pula) e sem pixel inventado (não repete nem borra).
    image = image.transformed(by: CGAffineTransform(scaleX: scale * k * dz, y: scale * k * dz))
    image = image.transformed(by: CGAffineTransform(translationX: fit.midX - image.extent.midX, y: fit.midY - image.extent.midY))
    image = image.cropped(to: fit)
    // rastro do zoom na tela: na pinça "na hora" a tela anda com o zoom de AGORA (o quadro atrasado é ampliado); no toque a tela
    // mostra o quadro como ele é, com o movimento que ele carrega
    var screenSpeed: Double?
    if zoomInstant && tapT == nil, let zN = zNow, zN > 0, let z30 = zDisp30, z30 > 0 { screenSpeed = log(zN / z30) * 30 + dzSpeed }
    let lite = rawScreen
    if blurPreview && !lite, let p = pts { image = previewBlur(image, raw: raw, at: p, orient: orient, mirror: mirror, scale: scale * k * dz, fit: fit, zoomSpeed: screenSpeed) }
    if let assist { image = Self.filtered(image, cube: assist, size: helperSize).cropped(to: fit) }
    else if !lite {
      image = Self.matched(Self.filtered(image, cube: cube, size: size), lensMatch?.correction(at: pts ?? now, lens: LensID.name(buffer)) ?? .identity).cropped(to: fit)
      image = LensShading.apply(image, lens: LensID.name(buffer), zoom: (zFrame ?? zNow ?? 1) * k * dz)   // vinheta da ultra (0.10.5)
      if mistLevel > 0 { image = Mist.apply(image, level: mistLevel) }
    } else { image = image.cropped(to: fit) }
    let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(origin: .zero, size: target))
    image = image.composited(over: black)
    // troca de lente com o zoom parado: dissolve curto do último quadro da lente velha (0.9.0) — no meio do zoom o movimento esconde
    if let pv = prevShown, pv.sid != 0, sid != 0, pv.sid != sid, let p = pts, abs(contentZoomSpeed(at: p)) < 0.4 { xfade = (pv.image, now) }
    let fresh = image
    if let x = xfade {
      let a = (now - x.t0) / Self.xfadeDur
      if a >= 1 || a < 0 { xfade = nil } else { image = x.image.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: image, kCIInputTimeKey: a * a * (3 - 2 * a)]) }
    }
    prevShown = (fresh, sid)
    if tap.active { tap.offer(image, size: target, context: context, at: now, pts: pts ?? 0, k: k * dz, kOld: kOld, g: Double(geo.s), gx: Double(geo.tx), gy: Double(geo.ty), z: zNow ?? 0, lens: LensID.name(buffer) ?? lensMatch?.lens(at: pts ?? now) ?? "", focus: focusProbe?() ?? "") }
    let destination = CIRenderDestination(width: Int(target.width), height: Int(target.height), pixelFormat: view.colorPixelFormat, commandBuffer: commandBuffer) { drawable.texture }
    destination.isFlipped = true
    _ = try? context.startTask(toRender: image, to: destination)
    commandBuffer.present(drawable)
    commandBuffer.commit()
    frames += 1
  }

  private func drawLive(_ view: MTKView, _ buffer: CVPixelBuffer, crop: Double, cube: Data?, size: Int, assist: Data?, assistSize: Int, orient: CGImagePropertyOrientation, mirror: Bool, match: LensCorrection, geo: SwitchGeometry, shake: (Double, Double) = (0, 0), pts: Double? = nil, sid: Int = 0, now: Double = CACurrentMediaTime(), parked: Bool = false, speed: Double? = nil, under: CVPixelBuffer? = nil, underGeo: SwitchGeometry? = nil) {
    // 0.14.7: medido 18/12 16:07 — depois de chegar o iPhone foi principal → ultra (1 quadro) → principal: a tela não volta pra
    // lente que acabou de deixar por menos de 0,3 s (fica no último quadro mostrado)
    if let lf = liveLeft, sid != 0, sid == lf.sid, now - lf.t < Self.flipGuard { return }
    guard let commandQueue, let drawable = view.currentDrawable, let commandBuffer = commandQueue.makeCommandBuffer() else { return }
    let target = view.drawableSize
    guard target.width > 0, target.height > 0 else { return }
    var raw = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    // troca de lente (com zoom de cobertura) + tremor da mão (só desloca, dentro da margem do corte — sem zoom extra)
    let g = SwitchGeometry(s: geo.s, tx: geo.tx + Float(shake.0), ty: geo.ty + Float(shake.1))
    if let under, let ug = underGeo {
      raw = Self.over(raw, g, CIImage(cvPixelBuffer: under, options: [.colorSpace: NSNull()]), SwitchGeometry(s: ug.s, tx: ug.tx + Float(shake.0), ty: ug.ty + Float(shake.1), exact: true))
    } else if !g.isIdentity { raw = Self.aligned(raw, g) }
    var image = Self.orient(raw, orient, mirrored: mirror)
    let fitScale = min(target.width / image.extent.width, target.height / image.extent.height)
    let fit = CGRect(x: (target.width - image.extent.width * fitScale) / 2, y: (target.height - image.extent.height * fitScale) / 2, width: image.extent.width * fitScale, height: image.extent.height * fitScale)
    let sc = fitScale * max(1, crop) * Double(geo.cover)
    image = image.transformed(by: CGAffineTransform(scaleX: sc, y: sc))
    image = image.transformed(by: CGAffineTransform(translationX: fit.midX - image.extent.midX, y: fit.midY - image.extent.midY)).cropped(to: fit)
    let lite = rawScreen
    // 0.15.0: rastro pela velocidade que a TELA anda; na tela Log cru, só no zoom (o resto continua leve)
    if blurPreview && (!lite || abs(speed ?? 0) > 0.8), let p = pts { image = previewBlur(image, raw: raw, at: p, orient: orient, mirror: mirror, scale: sc, fit: fit, zoomSpeed: speed) }
    if let assist { image = Self.filtered(image, cube: assist, size: assistSize).cropped(to: fit) }
    else if !lite {
      image = Self.matched(Self.filtered(image, cube: cube, size: size), match).cropped(to: fit)
      image = LensShading.apply(image, lens: LensID.name(buffer), zoom: (zoomNow?() ?? 1) * max(1, crop))   // vinheta da ultra (0.10.5)
      if mistLevel > 0 { image = Mist.apply(image, level: mistLevel) }
    } else { image = image.cropped(to: fit) }
    image = image.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(origin: .zero, size: target)))
    // 0.14.1: troca de lente = o mesmo dissolve curto da tela estabilizada (0,18 s), sem deslocar nem ampliar
    // 0.14.13 (19/12 07:15, trechos): a troca cai no ÚLTIMO quadro do movimento — dissolver o quadro velho (ultra em 9,2×, ainda
    // andando) por 0,35 s em cima da principal em 10× = imagem DUPLA desencaixada ("a posição não encaixou"). Só dissolve com o zoom
    // parado (mesmo zoom nos dois quadros); no movimento, corte seco (o movimento esconde, o salto real da lente é ~3%).
    // 0.14.15 (19/12 23:52, trechos 02-52-13): troca ATRASADA com o zoom parado mas o celular VIRANDO (o iOS segurou a ultra em
    // 10× por 2,6 s com assunto perto/pouca luz e só trocou no meio de uma panorâmica) = o dissolve cruzou duas cenas diferentes
    // ("flickando", imagem dupla nos quadros 40–41). Dissolve só com o zoom parado E o celular parado (giro médio < 0,2 rad/s).
    if let pv = prevLive, pv.sid != 0, sid != 0, pv.sid != sid {
      let turn = pts.flatMap { MotionHub.shared.rotation(around: $0, half: 0.12) }.map { ($0.x * $0.x + $0.y * $0.y + $0.z * $0.z).squareRoot() } ?? MotionHub.shared.rotationSpeed()
      let still = turn < Self.xfadeMaxTurn
      liveXfade = parked && still ? (pv.image, now, Self.liveXfadeParked) : nil; liveLeft = (pv.sid, now)
      onSwitch?(["etapa": "dissolve", "de": "\(pv.sid)", "para": "\(sid)", "zoom_parado": parked ? "sim" : "nao", "giro": String(format: "%.2f", turn), "feito": parked && still ? "dissolve" : "corte seco"])
    }
    let fresh = image
    if let x = liveXfade {
      let a = (now - x.t0) / x.dur
      if a >= 1 || a < 0 { liveXfade = nil } else { image = x.image.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: image, kCIInputTimeKey: a * a * a * (a * (a * 6 - 15) + 10)]) }
    }
    prevLive = (fresh, sid)
    if tap.active { tap.offer(image, size: target, context: context, at: now, pts: pts ?? 0, k: 1, kOld: 1, g: Double(geo.s), gx: Double(geo.tx), gy: Double(geo.ty), z: zoomNow?() ?? 0, lens: LensID.name(buffer) ?? "", focus: focusProbe?() ?? "") }
    let destination = CIRenderDestination(width: Int(target.width), height: Int(target.height), pixelFormat: view.colorPixelFormat, commandBuffer: commandBuffer) { drawable.texture }
    destination.isFlipped = true
    _ = try? context.startTask(toRender: image, to: destination)
    commandBuffer.present(drawable)
    commandBuffer.commit()
    frames += 1
  }

  // First frame of a take -> small JPEG for the cloud library (with the same LUT, so Log takes show in Rec.709).
  func thumbnail(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, mirrored: Bool, applyCube: Bool = true) -> Data? {
    var image = Self.oriented(buffer, orientation, mirrored: mirrored)
    let scale = 360 / max(1, image.extent.width)
    image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    if applyCube { let (cube, size) = currentCube(); image = Self.filtered(image, cube: cube, size: size) }
    image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return context.jpegRepresentation(of: image, colorSpace: space, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
  }
}

struct MetalPreview: UIViewRepresentable {
  let renderer: PreviewRenderer
  func makeUIView(context: Context) -> MTKView {
    let view = MTKView(frame: .zero, device: renderer.device)
    view.framebufferOnly = false
    view.colorPixelFormat = .bgra8Unorm
    view.enableSetNeedsDisplay = false
    view.isPaused = false
    view.preferredFramesPerSecond = 60
    view.autoResizeDrawable = true
    view.backgroundColor = .black
    view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    view.isUserInteractionEnabled = false
    view.delegate = renderer
    renderer.mtkView = view
    view.isPaused = renderer.paused
    return view
  }
  func updateUIView(_ view: MTKView, context: Context) {}
}

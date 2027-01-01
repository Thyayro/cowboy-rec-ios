import AVFoundation
import Combine
import CoreImage
import QuartzCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VideoToolbox

// All device/session operations are serialized on `queue`; frames/audio on `dataQueue`. Published UI state goes to main.
final class NativeCamera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
  let session = AVCaptureSession()
  let renderer = PreviewRenderer()
  private let queue = DispatchQueue(label: "cowboy.native.camera", qos: .userInitiated)
  private let dataQueue = DispatchQueue(label: "cowboy.native.data", qos: .userInteractive)
  // 0.16.0: som em fila própria. Na fila dos quadros, uma conta mais longa (troca de lente) segurava o microfone e o iOS joga fora
  // amostra de som que espera demais.
  private let audioQueue = DispatchQueue(label: "cowboy.native.audio", qos: .userInteractive)
  private let videoOut = AVCaptureVideoDataOutput()
  private let audioOut = AVCaptureAudioDataOutput()
  private let fastOut = AVCaptureVideoDataOutput()   // prévia do zoom: sem estabilização, tempo real (nunca vai pro arquivo)
  private let fastQueue = DispatchQueue(label: "cowboy.native.fast", qos: .userInteractive)
  private var fastOK = false
  private(set) var device: AVCaptureDevice?
  private(set) var base: CGFloat = 1
  private var configured = false
  // VOLTA DA FOTO (0.11.6): a sessão de foto (preset .photo) troca o formato e o espaço de cor do MESMO aparelho (o
  // AVCaptureDevice é um só pras duas sessões). Ao voltar, a de vídeo só religava e a tela aplicava a conversão Log→709
  // num quadro que já não era Log = imagem estourada. Com esta marca o start reaplica o formato do vídeo inteiro.
  private var reapplyAfterPhoto = false
  func resumeFromPhoto() { PhotoRelease.whenFree { self.queue.async { self.reapplyAfterPhoto = true; self.publish { self.start() } } } }
  /// 0.11.9: confere que o aparelho ficou no espaço de cor pedido (Log/HLG) — se outra sessão devolveu o dela, reaplica.
  private func ensureColorSpace(_ attempt: Int = 0) {
    guard let cam = device else { return }
    let want: AVCaptureColorSpace? = requestedLog ? .appleLog : requestedHDR ? .HLG_BT2020 : nil
    guard let want, cam.activeColorSpace != want else {
      if attempt > 0 { Diag.step("photo-back-fix", ["tentativas": attempt, "cor": "\(cam.activeColorSpace.rawValue)"]) }
      return
    }
    if attempt >= 4 { Diag.step("photo-back-fix", ["falhou": true, "cor": "\(cam.activeColorSpace.rawValue)"]); return }
    if attempt < 2, cam.activeFormat.supportedColorSpaces.contains(want) {
      session.beginConfiguration()
      if (try? cam.lockForConfiguration()) != nil { _ = CowboyObjC.catching { cam.activeColorSpace = want }; cam.unlockForConfiguration() }
      session.commitConfiguration()
    } else { _ = try? guarded { try self.configure(cameraID: cam.uniqueID, profile: self.selectedProfile) } }
    queue.asyncAfter(deadline: .now() + 0.3) { self.ensureColorSpace(attempt + 1) }
  }
  private var zoomObservation: NSKeyValueObservation?
  private var rotationObservation: NSKeyValueObservation?
  private var rotation: AVCaptureDevice.RotationCoordinator?
  private var selectedProfile = NativeCaptureProfile.main
  private var requestedHDR = false
  private var requestedLog = UserDefaults.standard.bool(forKey: "log")
  private var requestedCodec = AVVideoCodecType.hevc
  private var availableDevices: [AVCaptureDevice] = []
  private var previewAngle: Double = 90
  private var telemetry: DispatchSourceTimer?
  // gravação (somente dataQueue)
  private var writer: SegmentWriter?
  private var recCid: String?
  // INSTAGRAM AO VIVO (0.10.0): 2º gravador leve (H.264 720p, 30 qps) com os MESMOS quadros do arquivo (cor, look, desfoque,
  // dissolve da troca) — só existe com a live armada no módulo Instagram; erro nele nunca mexe na gravação principal
  private var liveWriter: SegmentWriter?
  // PRORES LOG EXTRA (0.13.0): mestre em pedaços de 2 s, junto da gravação de sempre (ProResMaster.swift)
  private var proRec: ProResRecorder?
  private var liveUplink: IGLiveUplink?
  private var liveLastPTS = 0.0
  var onStreamTake: ((String) -> Void)?   // gravação direto na nuvem terminou (cid): "preparar ao parar" do Instagram
  var onLiveStarted: (() -> Void)?
  private var recOwner: String?
  private var recStart: CMTime?
  private var recAngle: Double = 90
  private var recFront = false
  private var thumbDone = true
  private var gyro: GyroLog?
  private var lastPublish = 0.0
  private var recovering = Set<URL>()
  private var elapsedMs = 0

  struct Lens: Identifiable, Sendable { let id: String; let name: String }
  @Published var lenses: [Lens] = []
  @Published var lensID = ""
  @Published var lensName = "Traseira 0,5–5×"
  @Published var profiles: [NativeCaptureProfile] = []
  @Published var profileID = NativeCaptureProfile.main.id
  @Published var formatLabel = "Aguardando câmera"
  @Published var formatShort = "4K · 60"
  @Published var hdrAvailable = false
  @Published var hdrEnabled = false
  @Published var logAvailable = false
  @Published var logEnabled = false
  @Published var convertRec709 = UserDefaults.standard.object(forKey: "conv709") as? Bool ?? true { didSet { UserDefaults.standard.set(convertRec709, forKey: "conv709") } }
  @Published var codecs: [String] = []
  @Published var codec = "hvc1"
  @Published var torchAvailable = false
  @Published var torchEnabled = false
  @Published var focusAvailable = false
  @Published var manualFocus = false
  @Published var lensPosition: Double = 0
  @Published var exposureAvailable = false
  @Published var manualExposure = false
  @Published var iso: Double = 100
  @Published var minISO: Double = 20
  @Published var maxISO: Double = 2000
  @Published var shutter: Double = 120
  @Published var minShutter: Double = 60
  @Published var maxShutter: Double = 8000
  @Published var exposureBias: Double = 0
  @Published var minExposureBias: Double = -2
  @Published var maxExposureBias: Double = 2
  @Published var whiteBalanceAvailable = false
  @Published var manualWhiteBalance = false
  @Published var temperature: Double = 5000
  @Published var tint: Double = 0
  @Published var status = "Câmera aguardando permissão"
  @Published var ready = false
  @Published var recording = false
  @Published var finishing = false
  @Published var zoom: Double = 1
  @Published var minimumZoom: Double = 0.5
  @Published var maximumZoom: Double = 10
  @Published var zoomPresets: [Double] = [0.5, 1, 2, 5]
  @Published var zoomFactorRaw: Double = 1
  @Published var fieldOfView: Double = 106
  @Published var videoSize = CGSize(width: 2160, height: 3840)   // como aparece na tela
  @Published var front = false
  @Published var activeMode = AVCaptureVideoStabilizationMode.off
  @Published var preferredMode = AVCaptureVideoStabilizationMode.off
  @Published var stabilizationChoice = UserDefaults.standard.object(forKey: "stab") as? Int ?? 4
  @Published var bitrateChoice = UserDefaults.standard.integer(forKey: "bitrate")
  @Published var colorLocked = false
  @Published var lookID = UserDefaults.standard.string(forKey: "look") ?? "natural"
  @Published var rawLog = false
  @Published var lightPreview = UserDefaults.standard.object(forKey: "lightPreview") as? Bool ?? true
  @Published var rawScreen = UserDefaults.standard.object(forKey: "telaCrua") as? Bool ?? true   // 0.13.5: tela leve = Log cru
  // 0.13.8 MODO MESTRE (ligado = mestre ProRes ligado): o mestre é o armazenamento. Câmera a 30 qps (o mestre já é 30; 60
  // só dobrava sensor, estabilização, codificação e calor), tela sem atraso (saída pequena) em Log cru, e gravando: sem
  // conversão, sem efeitos, sem envio, áudio cru, sem contas de tela no quadro 4K.
  @Published var masterMode = ProResPrefs.enabled
  private var masterOn = ProResPrefs.enabled
  @Published var zoomInstant = UserDefaults.standard.object(forKey: "zoomInstant2") as? Bool ?? false   // 0.10.8: padrão = quadro como é (ver PreviewRenderer)
  // Arquivo final: Rec.709 + look convertido NO iPhone a partir do Log real (padrão) ou o Log original (cor na VPS)
  @Published var bake709 = false { didSet { UserDefaults.standard.set(bake709, forKey: "bake709") } }
  @Published var lastThumb: UIImage? = UIImage(contentsOfFile: NativeCamera.thumbURL.path)
  // EFEITOS E ZOOM (0.8.9): velocidade do toque nas lentes, desfoque de movimento e onde ele é aplicado
  //  - Live (padrão): tela e arquivo com o rastro (no shader do arquivo, só nos quadros com movimento: parado não custa);
  //  - Render: grava LIMPO (menos GPU gravando) e a VPS aplica depois, pela mesma conta (arquivo de efeitos .fx);
  //    "ver como render" mostra na tela exatamente o rastro que o render vai pôr.
  static let zoomSpeeds: [(label: String, seconds: Double, floor: Double)] = [("Rápido", 0.16, 0.08), ("Médio", 0.32, 0.15), ("Lento", 0.55, 0.3)]
  @Published var zoomSpeed = max(0, min(2, UserDefaults.standard.object(forKey: "zoomSpeed") as? Int ?? 1))
  @Published var motionBlur = UserDefaults.standard.object(forKey: "motionBlur") as? Bool ?? true
  @Published var blurAngle = MotionBlur.angles.contains(UserDefaults.standard.integer(forKey: "blurAngle")) ? UserDefaults.standard.integer(forKey: "blurAngle") : 720   // pesado (After Effects) por padrão
  @Published var fxRender = UserDefaults.standard.object(forKey: "fxRender") as? Bool ?? false
  @Published var previewAsRender = UserDefaults.standard.object(forKey: "previewAsRender") as? Bool ?? false
  private var fxAngle = 180.0     // cópia do "forte" pra quem lê fora da thread principal
  private var fileBlur = false    // tomada atual: o shader do arquivo aplica (Live)
  private var fxLogOn = false     // tomada atual: cada quadro com rastro vira linha no arquivo de efeitos (Render)
  private var fxBuffer = ""
  private var fxLines = 0
  private var lastFileFrame: (pixel: CVPixelBuffer, sid: Int, geo: SwitchGeometry)?
  private var fileXF: (pixel: CVPixelBuffer, t0: Double, geo: SwitchGeometry)?
  // 0.15.0: troca de lente sem pulo NO ARQUIVO (FileLead decide, FrameWarp reenquadra; fora da troca o quadro passa intacto)
  private let fileLead = FileLead()
  private lazy var frameWarp = FrameWarp()
  private var fileLast: (pixel: CVPixelBuffer?, sid: Int, rank: Int?)?
  private var fileUnder: CVPixelBuffer?
  private var fileNotes: [String] = []
  private var writerStall = 0
  func setZoomSpeed(_ v: Int) { zoomSpeed = max(0, min(2, v)); UserDefaults.standard.set(zoomSpeed, forKey: "zoomSpeed"); Diag.step("fx", ["zoom": Self.zoomSpeeds[zoomSpeed].label], send: false) }
  func setMotionBlur(_ on: Bool) { motionBlur = on; UserDefaults.standard.set(on, forKey: "motionBlur"); syncEffects() }
  // NÉVOA (0.10.3): blur em modo Tela (screen), leve/média/pesada, desligada por padrão (Mist.swift)
  @Published var mistLevel = Mist.level(UserDefaults.standard.integer(forKey: "mist")) == nil ? 0 : UserDefaults.standard.integer(forKey: "mist")
  private var recMist: (sigma: Float, amount: Float)?
  func setMist(_ l: Int) { mistLevel = Mist.level(l) == nil ? 0 : l; UserDefaults.standard.set(mistLevel, forKey: "mist"); if mistLevel > 0 { UserDefaults.standard.set(mistLevel, forKey: "mistLast") }; syncEffects() }
  func setBlurAngle(_ a: Int) { blurAngle = MotionBlur.angles.contains(a) ? a : 720; UserDefaults.standard.set(blurAngle, forKey: "blurAngle"); syncEffects() }
  func setFXRender(_ on: Bool) { fxRender = on; UserDefaults.standard.set(on, forKey: "fxRender"); syncEffects() }
  func setPreviewAsRender(_ on: Bool) { previewAsRender = on; UserDefaults.standard.set(on, forKey: "previewAsRender"); syncEffects() }
  func syncEffects() {
    renderer.blurPreview = motionBlur && (!fxRender || previewAsRender)
    renderer.mistLevel = mistLevel
    fxAngle = Double(blurAngle)
    Diag.step("fx", ["desfoque": motionBlur ? "\(blurAngle)" : "off", "modo": fxRender ? "render" : "live", "tela": renderer.blurPreview ? "com rastro" : "limpa", "zoom": Self.zoomSpeeds[zoomSpeed].label], send: false)
  }
  static let thumbURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("last_thumb.jpg")
  private var recBaker: LutBaker?
  let zoomDriver = ZoomDriver()
  // redutor de ruído (no áudio que vai pro arquivo): médio por padrão
  let noise = NoiseReducer(level: NoiseReducer.Level(rawValue: UserDefaults.standard.object(forKey: "noise") as? Int ?? 2) ?? .medium)
  @Published var noiseLevel = NoiseReducer.Level(rawValue: UserDefaults.standard.object(forKey: "noise") as? Int ?? 2) ?? .medium
  func setNoise(_ l: NoiseReducer.Level) { noise.setLevel(l); noiseLevel = l; UserDefaults.standard.set(l.rawValue, forKey: "noise"); Diag.step("noise", ["level": l.label], send: false) }
  private var constituentObservation: NSKeyValueObservation?
  private(set) var lensMatch: LensMatch?
  private var aligner: SwitchAligner?
  private var observing = false
  // ZOOM ESTILO BLACKMAGIC: em 0,5× a pinça dá zoom SÓ na ultra-angular (lente travada); tocando 1× ou mais, o zoom cruza as
  // lentes (ultra -> principal -> tele). Tocar 0,5 de novo volta a travar na ultra.
  @Published var ultraLock = UserDefaults.standard.object(forKey: "ultraLock") as? Bool ?? true
  // FOCO SEGURADO NO ZOOM (medido 08/10): o vai-e-volta de escala ao estacionar era o FOCO AUTOMÁTICO procurando de novo
  // (o zoom dentro de uma lente é recorte digital: muda a área que o AF analisa e ele caça; as lentes do iPhone mudam de
  // tamanho de imagem quando o foco anda — "focus breathing", forte na tele). Durante o zoom e 1,2 s depois o foco fica
  // TRAVADO onde está (a distância do assunto não mudou); na troca de lente física faz UM ajuste e trava de novo.
  // 0.8.1: DESLIGADO. Medido na tela (trechos 0.8.0): travar no zoom deixava a imagem desfocada depois de cada zoom e a
  // lente nova entrava fora de foco (o "um ajuste" na troca caçava) — ~1 s depois o foco contínuo voltava e procurava.
  // O vai-e-volta de escala era outra coisa (ampliação da tela e troca de lente, já resolvidos). Foco contínuo e suave o
  // tempo todo, como a câmera do iPhone (o iPhone passa o foco de uma lente pra outra sozinho).
  // 0.8.2 (medido nos trechos da 0.8.0 e da 0.8.1): contínuo o tempo todo deixou a lente principal ENTRAR DESFOCADA na
  // troca e o modo suave não achou o foco em >2 s (nitidez 5 contra ~1000 da ultra no mesmo monitor a ~50 cm); a trava da
  // 0.6.8 segurava bem durante o zoom, o ruim era soltar pro contínuo 1,2 s depois (caçava). Agora:
  //  - zoom andando: foco TRAVADO (o AF caça enquanto a imagem muda de tamanho — e a "respiração" muda a escala);
  //  - zoom parou (0,3 s), lente trocou, toque, cena mudou: UM foco rápido (sem o modo suave) e, assentou, contínuo suave.
  // 0.8.3: a 0.8.2 também entrou borrada na troca (o foco nem se mexia por 2 s). Fim dos ajustes por cima do iPhone: foco
  // CONTÍNUO sempre (sem trava no zoom, sem foco forçado, sem modo suave) e troca de lente automática — o padrão da Apple,
  // que é o da câmera nativa. Toque = contínuo no ponto até a cena mudar ou um zoom.
  var focusHoldEnabled = false
  private var focusHeld = false
  // CALOR (0.8.2): aparelho morno/quente e câmera parada (sem gravar) = 30 qps; gravando, a cadência do formato
  private var idleSlow = false
  private var thermalObserver: NSObjectProtocol?
  // 0.13.5: pressão do sistema NA CÂMERA (KVO) + quadros que a câmera descartou antes de chegar no app (didDrop — antes
  // ninguém contava: na tomada de 20/11 sumiram ~2.400 quadros além dos 483 que o gravador recusou)
  private var pressureObs: NSKeyValueObservation?
  private var pressureLevel = 0, pressureMax = 0
  private var capDrop = 0, capLate = 0, capNoBuf = 0, capDropBase = 0, capLateBase = 0, capNoBufBase = 0
  private var capDiagAt = 0.0, capDiagN = 0
  private var recCadence: Double?
  private var recCadenceUntil = 0.0
  private var lastVideoPTS: Double?
  // toque pra focar: foco e luz seguem o ponto tocado até a cena mudar (aviso do iPhone) ou um zoom — aí voltam pro centro
  private var pointFocused = false
  private var subjectObserver: NSObjectProtocol?
  private var focusGen = 0
  @Published var selfTest = ""          // texto do teste automático em andamento ("" = parado)
  private var selfTestResults: [String: [Float]] = [:]
  private var selfTestMode = ""
  var calibrating = false   // calibração do zoom rodando: sem medição do estacionar em paralelo (CPU)
  // aprendizado da trava nos zooms do uso normal (ZoomCalibration.swift) — só na thread principal
  var autoSamples: [GestureSample] = []
  var autoWindow: Double?
  var autoHandled = 0.0
  var autoTimer: Timer?
  var zoomBoundaries: [Double] = []
  // prévia estabilizada: zoom de cada quadro = registro exato do ZoomDriver + trava calibrada (nil = conta antiga). Só main.
  func setFrameLag(_ fit: ZoomFit?) {
    if let fit { let drv = zoomDriver; renderer.frameZoom = { [weak drv] p in drv?.zoom(forFrame: p, fit: fit) } } else { renderer.frameZoom = nil }
  }
  @Published var lensMatchOn = UserDefaults.standard.object(forKey: "lensMatch") as? Bool ?? true
  @Published var lensMatchStatus: [String: Int] = [:]
  // 0.16.0 — COMEÇO E FIM DA TOMADA (TakeCore.swift). O PARAR marca o INSTANTE do toque e a tela responde na hora; a tomada fecha
  // quando chega o quadro desse instante (a Extrema entrega cada quadro ~1,5 s depois). Até a 0.15.0 esse último 1,5 s ia pro lixo.
  // Pedir nova gravação nesse meio-tempo vale: ela entra assim que a anterior fecha, e nada do toque novo se perde.
  private let stopLock = NSLock()
  private var stopCount = 0, stopTapAt = 0.0                  // stopLock
  private var toldCount = 0                                   // stopLock: só os PARAR da pessoa (o app saindo da tela não conta)
  private var captureClock: CMClock?                          // stopLock: relógio que carimba quadros e som
  private var heard: (pts: Double, host: Double) = (0, 0)     // stopLock: fim do último som e quando chegou
  // só a fila dos quadros, daqui até `camLog`
  private let audioRing = AudioRing(seconds: SegmentWriter.preRollSeconds)
  private var window = TakeWindow(), tailGen = 0, curTake = 0, toldBase = 0, marked = false, spaceWarned = false
  private var afterTail: [() -> Void] = []
  private var memWarn: [Double] = [], noBufAt: [Double] = [], hotSince: Double?, frameAt = 0.0
  private var camLog: CamLog?
  // só a thread principal, daqui até `master`
  private var takeNo = 0, mounting = 0
  private var lastArgs: (owner: String, aspect: String, look: LookPreset)?
  private var resumeWant: (why: String, at: Double)?
  private var autoResumes: [Double] = []
  /// aviso grande na tela até o operador tocar (o que parou, por quê, e que o filmado está salvo)
  @Published var notice = ""
  @Published private(set) var micName = ""
  @Published private(set) var master = MasterState.off
  @Published private(set) var takeCid: String?                // tomada na nuvem em andamento (ou a última)
  let live = CameraLive(), meterModel = AudioMeterModel()
  static let spaceStart: Int64 = 800_000_000, spaceStop: Int64 = 500_000_000, spaceWarn: Int64 = 2_000_000_000
  /// volta a gravar sozinho, em outra tomada, quando a câmera volta de uma interrupção de até 3 min (ligação, câmera reiniciada)
  static var autoResume: Bool { get { UserDefaults.standard.object(forKey: "retomarSozinho") as? Bool ?? true } set { UserDefaults.standard.set(newValue, forKey: "retomarSozinho") } }
  /// trechos da tela pra análise de zoom (leitura da GPU na thread da tela): só quando ligado em Ajustes
  static var sendClips: Bool { get { UserDefaults.standard.bool(forKey: "trechosTela") } set { UserDefaults.standard.set(newValue, forKey: "trechosTela") } }
  private var meterAcc: [Float] = []
  private var meterLast = 0.0
  private var holdValues: [Float] = []
  private var holdAt: [Double] = []
  private var clipAt = 0.0
  @Published var recoverableFile: URL?
  var onSaved: ((URL, String?) -> Void)?
  var spaceMeta: (() -> [String: Any])?

  // a ordem é a salva no aparelho: opção nova entra no fim
  static let bitrates: [(label: String, bps: Int?)] = [("Automática", nil), ("80 Mb/s", 80_000_000), ("50 Mb/s", 50_000_000), ("35 Mb/s", 35_000_000), ("20 Mb/s (4G)", 20_000_000), ("100 Mb/s", 100_000_000)]

  func start() {
    if Self.sendClips { renderer.tap.refill() }
    syncEffects()
    LensSwitchHider.geometryOn = false   // 0.9.0: troca parada = dissolve (ver ZoomKernel)
    Task {
      let camera = await AVCaptureDevice.requestAccess(for: .video)
      let audio = await AVCaptureDevice.requestAccess(for: .audio)
      guard camera && audio else { publish { self.status = "Libere câmera e microfone nos Ajustes do iPhone" }; return }
      MotionHub.shared.start()
      // ligação em "faixa" e alarme não cortam a tomada: só se a pessoa atender
      try? AVAudioSession.sharedInstance().setPrefersNoInterruptionsFromSystemAlerts(true)
      observeSession()
      queue.async {
        self.wanted = true
        do {
          if !self.configured { try self.guarded { try self.configure() } }
          else if self.reapplyAfterPhoto {
            self.reapplyAfterPhoto = false
            try self.guarded { try self.configure(cameraID: self.device?.uniqueID, profile: self.selectedProfile) }
            let cs = self.device.map { "\($0.activeColorSpace.rawValue)" } ?? "?"
            Diag.step("photo-back", ["log": self.requestedLog, "hdr": self.requestedHDR, "cor": cs])
            self.queue.asyncAfter(deadline: .now() + 0.4) { self.ensureColorSpace() }
          }
          if !self.session.isRunning { self.session.startRunning() }
          if !self.session.isRunning { self.retryRunning(0) }
          self.configureStabilization()
          self.startTelemetry()
          self.noteClock()
          let on = self.session.isRunning
          self.publish { self.ready = on; self.refreshMaster(); self.tryResume() }
          self.readMic()
        } catch { self.publish { self.status = error.localizedDescription } }
      }
    }
  }
  private func publish(_ action: @escaping @Sendable () -> Void) { DispatchQueue.main.async(execute: action) }
  // outra tela/app (ex.: página web) pegou a câmera, ou o iOS interrompeu: volta sozinho assim que liberar
  private func observeSession() {
    guard !observing else { return }; observing = true
    let nc = NotificationCenter.default
    nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] n in
      let why = (n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int) ?? -1, text = Self.interruption(why)
      Diag.step("session-interrupted", ["why": why])
      self?.publish { self?.ready = false; self?.status = "Câmera parada: \(text). Volta sozinha." }
      self?.dataQueue.async { self?.breakTake(text, resume: why != 1) }
    }
    nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
      Diag.step("session-resumed")
      self?.queue.async {
        guard let self, self.wanted else { return }
        if !self.session.isRunning { self.session.startRunning() }
        let on = self.session.isRunning
        self.publish { self.ready = on; self.tryResume() }
        if !on { self.retryRunning(0) }
      }
    }
    nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
      let err = (n.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "?"
      Diag.step("session-error", ["err": err])
      self?.publish { self?.ready = false }   // a retomada espera a câmera voltar (retryRunning avisa)
      self?.dataQueue.async { self?.breakTake("a câmera do iPhone reiniciou", resume: true) }
      self?.retryRunning(0)
    }
    nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in self?.dataQueue.async { self?.memoryWarning() } }
    nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in self?.readMic() }
    DeviceStatus.shared.onSpace = { [weak self] free in self?.spaceChanged(free) }
  }
  static func interruption(_ why: Int) -> String {
    switch why {
    case 1: return "o app saiu da tela"
    case 2: return "uma ligação ou outro app pegou o microfone"
    case 3: return "outro app pegou a câmera"
    case 4: return "o iPhone não usa a câmera com dois apps na tela"
    case 5: return "o iPhone esquentou demais e desligou a câmera"
    default: return "o iPhone interrompeu a câmera"
    }
  }
  private var wanted = false   // fila `queue`: a câmera de vídeo deve estar aberta?
  private func retryRunning(_ n: Int) {
    queue.asyncAfter(deadline: .now() + 0.5) {
      guard self.wanted else { return }   // fechada de propósito (foto, scan, fundo): não religa a câmera sozinha
      guard !self.session.isRunning else { self.publish { self.ready = true; self.tryResume() }; return }
      self.session.startRunning()
      if self.session.isRunning { Diag.step("session-restarted", ["tries": n + 1]); self.noteClock(); self.publish { self.ready = true; self.tryResume() } }
      else if n < 20 { self.retryRunning(n + 1) }
    }
  }
  private func failure(_ message: String) -> NSError { NSError(domain: "CowboyCamera", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }

  // ---- estabilização: 0 desligada · 1 standard · 2 cinematic · 3 cinematic extended · 4 EXTREMA (cinematicExtendedEnhanced, iOS 18)
  static func mode(for choice: Int) -> AVCaptureVideoStabilizationMode {
    switch choice {
    case 0: return .off
    case 1: return .standard
    case 2: return .cinematic
    case 3: return .cinematicExtended
    default:
      if #available(iOS 18.0, *) { return .cinematicExtendedEnhanced }
      return .cinematicExtended
    }
  }
  static func label(_ mode: AVCaptureVideoStabilizationMode) -> String {
    if #available(iOS 18.0, *), mode == .cinematicExtendedEnhanced { return "Extrema" }
    switch mode {
    case .off: return "Desligada"
    case .standard: return "Standard"
    case .cinematic: return "Cinematic"
    case .cinematicExtended: return "Cinematic Extended"
    case .previewOptimized: return "Prévia"
    case .auto: return "Automática"
    default: return "Sistema"
    }
  }
  private var desired: AVCaptureVideoStabilizationMode { Self.mode(for: stabilizationChoiceValue) }
  private var stabilizationChoiceValue = UserDefaults.standard.object(forKey: "stab") as? Int ?? 4
  private func fallbackChain() -> [AVCaptureVideoStabilizationMode] {
    let want = desired
    if want == .off { return [.off] }
    var chain = [want]
    for m in [Self.mode(for: 4), .cinematicExtended, .cinematic, .standard] where !chain.contains(m) {
      // nunca cai pra cima do pedido: só pra modos mais fracos
      if Self.rank(m) < Self.rank(want) { chain.append(m) }
    }
    return chain + [.off]
  }
  static func rank(_ m: AVCaptureVideoStabilizationMode) -> Int {
    if #available(iOS 18.0, *), m == .cinematicExtendedEnhanced { return 5 }
    switch m { case .cinematicExtended: return 4; case .cinematic: return 3; case .standard: return 2; default: return 0 }
  }

  // ---- formatos
  private func descriptors(_ cam: AVCaptureDevice) -> [NativeFormatDescriptor] {
    cam.formats.enumerated().map { index, f in
      let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
      let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
      let ten = sub == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
      return NativeFormatDescriptor(index: index, width: Int(d.width), height: Int(d.height), ranges: f.videoSupportedFrameRateRanges.map { NativeFrameRange(min: $0.minFrameRate, max: $0.maxFrameRate) }, hdr: f.supportedColorSpaces.contains(.HLG_BT2020), stabilized: f.isVideoStabilizationModeSupported(desired), log: f.supportedColorSpaces.contains(.appleLog), tenBit: ten)
    }
  }
  private func name(_ cam: AVCaptureDevice) -> String {
    if cam.position == .front { return "Frontal" }
    switch cam.deviceType {
    case .builtInTripleCamera: return "Traseira 0,5–5× (automática)"
    case .builtInDualWideCamera: return "Traseira 0,5–1× (automática)"
    case .builtInDualCamera: return "Traseira 1–2× (automática)"
    case .builtInWideAngleCamera: return "Só a principal 1×"
    case .builtInUltraWideCamera: return "Só a ultra-angular 0,5×"
    case .builtInTelephotoCamera: return "Só a teleobjetiva"
    default: return "Traseira"
    }
  }
  // 1× = lente principal. Na câmera virtual, fator 1 = ultra-angular (0,5×) e a principal entra no 1º ponto de troca.
  private func displayBase(_ cam: AVCaptureDevice) -> CGFloat {
    if cam.deviceType == .builtInUltraWideCamera { return 2 }
    if cam.isVirtualDevice && cam.constituentDevices.contains(where: { $0.deviceType == .builtInUltraWideCamera }) {
      return CGFloat(cam.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue ?? 2)
    }
    if cam.deviceType == .builtInTelephotoCamera,
      let virtual = availableDevices.first(where: { $0.deviceType == .builtInTripleCamera }),
      let last = virtual.virtualDeviceSwitchOverVideoZoomFactors.last?.doubleValue {
      let main = virtual.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue ?? 2
      return CGFloat(main / last)
    }
    return 1
  }
  private func defaultBack() -> AVCaptureDevice? {
    for type in [AVCaptureDevice.DeviceType.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera] {
      if let d = availableDevices.first(where: { $0.position == .back && $0.deviceType == type }) { return d }
    }
    return availableDevices.first { $0.position == .back }
  }
  private func configure(cameraID: String? = nil, profile: NativeCaptureProfile? = nil, hdr: Bool? = nil, codec: AVVideoCodecType? = nil, log: Bool? = nil, zoom: Double? = nil) throws {
    if availableDevices.isEmpty {
      availableDevices = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera], mediaType: .video, position: .unspecified).devices
      let choices = availableDevices.map { Lens(id: $0.uniqueID, name: name($0)) }
      publish { self.lenses = choices }
    }
    let saved = UserDefaults.standard.string(forKey: "lens")
    let cam = cameraID.flatMap { id in availableDevices.first { $0.uniqueID == id } } ?? device ?? saved.flatMap { id in availableDevices.first { $0.uniqueID == id } } ?? defaultBack()
    guard let cam else { throw failure("Câmera indisponível") }
    var chosen = profile ?? selectedProfile
    var wantsHDR = hdr ?? requestedHDR, wantsLog = log ?? requestedLog
    let encoding = codec ?? requestedCodec
    // 0.13.9: modo mestre = Extrema de padrão (uma vez; depois vale o que o operador escolher em Ajustes)
    if masterOn && UserDefaults.standard.object(forKey: "stabMestre") == nil {
      UserDefaults.standard.set(true, forKey: "stabMestre"); UserDefaults.standard.set(4, forKey: "stab")
      stabilizationChoiceValue = 4; publish { self.stabilizationChoice = 4 }
    }
    let catalog = descriptors(cam)
    if wantsLog && !catalog.contains(where: { $0.log }) { wantsLog = false }   // lente/aparelho sem Log: segue sem, avisa no seletor
    if wantsLog { wantsHDR = false }
    // 0.13.8 MODO MESTRE: o mestre sai a 30 — captar a 60 só dobrava o trabalho e o calor (24/11: pressão séria aos 45 s)
    if masterOn, chosen.fps > 31, let p30 = NativeCapturePolicy.profiles(catalog, hdr: wantsHDR, log: wantsLog).first(where: { $0.width == chosen.width && $0.height == chosen.height && abs($0.fps - 30) < 0.6 }) {
      Diag.step("modo-mestre-30", ["de": chosen.label, "para": p30.label], send: false)
      chosen = p30
    }
    if masterOn && !renderer.lightPreview { setLightPreview(true) }   // a 30 qps a tela estabilizada atrasaria ~1 s
    if NativeCapturePolicy.select(chosen, hdr: wantsHDR, formats: catalog, log: wantsLog) == nil, profile == nil, cameraID != nil {
      // trocando de câmera: a frontal pode não ter 4K60 — usa o melhor que ela tiver no mesmo qps, senão o melhor geral
      if let best = NativeCapturePolicy.profiles(catalog, hdr: wantsHDR, log: wantsLog).first(where: { abs($0.fps - chosen.fps) < 0.5 }) ?? NativeCapturePolicy.profiles(catalog, hdr: wantsHDR, log: wantsLog).first { chosen = best }
    }
    guard let index = NativeCapturePolicy.select(chosen, hdr: wantsHDR, formats: catalog, log: wantsLog) else {
      throw failure("\(name(cam)) não tem \(chosen.label)\(wantsLog ? " em Apple Log" : wantsHDR ? " HDR" : ""). Escolha outro formato — a qualidade não é reduzida sozinha.")
    }
    if (wantsHDR || wantsLog) && encoding != .hevc { throw failure("HDR/Log exige HEVC") }
    let input = try AVCaptureDeviceInput(device: cam)
    let oldVideo = session.inputs.compactMap { $0 as? AVCaptureDeviceInput }.first { $0.device.hasMediaType(.video) }
    let wasConfigured = configured
    session.automaticallyConfiguresCaptureDeviceForWideColor = false
    session.beginConfiguration()
    defer { session.commitConfiguration() }
    try cam.lockForConfiguration()
    defer { cam.unlockForConfiguration() }
    do {
      if let oldVideo { session.removeInput(oldVideo) }
      guard session.canAddInput(input) else { throw failure("Esta câmera não pode ser aberta") }
      session.addInput(input)
      if !wasConfigured {
        guard let mic = AVCaptureDevice.default(for: .audio) else { throw failure("Microfone indisponível") }
        let audio = try AVCaptureDeviceInput(device: mic)
        guard session.canAddInput(audio), session.canAddOutput(videoOut), session.canAddOutput(audioOut) else { throw failure("Gravação indisponível") }
        session.addInput(audio); session.addOutput(videoOut); session.addOutput(audioOut)
        videoOut.alwaysDiscardsLateVideoFrames = false
        videoOut.setSampleBufferDelegate(self, queue: dataQueue)
        audioOut.setSampleBufferDelegate(self, queue: audioQueue)
        if session.canAddOutput(fastOut) {
          session.addOutput(fastOut); fastOut.alwaysDiscardsLateVideoFrames = true; fastOut.setSampleBufferDelegate(self, queue: fastQueue); fastOK = true
        }
        Diag.step("fast-output", ["ok": fastOK])
      }
      session.sessionPreset = .inputPriority
      cam.activeFormat = cam.formats[index]
      let duration = CMTime(seconds: 1 / chosen.fps, preferredTimescale: 600000)
      cam.activeVideoMinFrameDuration = duration; cam.activeVideoMaxFrameDuration = duration
      cam.automaticallyAdjustsVideoHDREnabled = false
      if cam.activeFormat.isVideoHDRSupported { cam.isVideoHDREnabled = wantsHDR }
      if wantsLog { cam.activeColorSpace = .appleLog }
      else if wantsHDR { cam.activeColorSpace = .HLG_BT2020 }
      else if cam.activeFormat.supportedColorSpaces.contains(.sRGB) { cam.activeColorSpace = .sRGB }
      // os quadros chegam no formato nativo do sensor (10 bits no Log/HLG), sem conversão
      let sub = CMFormatDescriptionGetMediaSubType(cam.activeFormat.formatDescription)
      if videoOut.availableVideoPixelFormatTypes.contains(sub) { videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: sub] }
      if fastOK, fastOut.availableVideoPixelFormatTypes.contains(sub) { fastOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: sub] }
      // LEVEZA (0.7.8): a saída rápida só serve à tela e às medidas — quadro do tamanho da tela em vez do 4K inteiro
      // (o celular esquentava e travava os outros apps)
      if fastOK { _ = CowboyObjC.catching { self.fastOut.automaticallyConfiguresOutputBufferDimensions = false; self.fastOut.deliversPreviewSizedOutputBuffers = true } }
      // troca de lente AUTOMÁTICA (0.8.3) = o padrão da Apple, o mesmo da câmera nativa: o iOS escolhe a lente por zoom,
      // distância de foco (perto demais pra principal = ultra), luz e obstrução, e cuida do foco na passagem. O "só pelo zoom"
      // (restricted) e a ultra travada no 0,5× deixavam a lente entrar sem foco (medido: principal borrada por >2 s). Os
      // pulos de tamanho/cor da troca são cuidados pelo LensSwitchHider e pelo igualar câmeras.
      if cam.isVirtualDevice { _ = CowboyObjC.catching { cam.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: []) } }
      let nativeBase = displayBase(cam)
      let relative = zoom ?? (cam.uniqueID == device?.uniqueID ? Double(cam.videoZoomFactor / base) : Double(cam.minAvailableVideoZoomFactor / nativeBase))
      cam.videoZoomFactor = max(cam.minAvailableVideoZoomFactor, min(CGFloat(relative) * nativeBase, cam.maxAvailableVideoZoomFactor))
      if relative <= 0.51 { publish { self.ultraLock = true; UserDefaults.standard.set(true, forKey: "ultraLock") } }
      if cam.isFocusModeSupported(.continuousAutoFocus) { cam.focusMode = .continuousAutoFocus }
      // FOCO SUAVE (0.10.8): uso real 16/10 (0.10.7) "parado numa cena desfoca sozinho e volta DE UMA VEZ" = o contínuo rápido
      // caçando. A Apple recomenda o suave pra filmagem (a lente anda devagar, sem o "estalo" de volta). Os >2 s da 0.8.1 eram com a
      // troca `.restricted` forçando a principal perto demais; com `.auto` o iOS já escolhe a lente que foca. Na troca de lente e
      // no toque o suave sai por ~1,2 s (achar rápido) e volta (`smoothFocus`).
      if cam.isSmoothAutoFocusSupported { cam.isSmoothAutoFocusEnabled = true }
      if cam.isExposureModeSupported(.continuousAutoExposure) { cam.exposureMode = .continuousAutoExposure }
      if cam.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { cam.whiteBalanceMode = .continuousAutoWhiteBalance }
      guard let connection = videoOut.connection(with: .video) else { throw failure("Saída de vídeo indisponível") }
      let isFront = cam.position == .front
      // frontal: o iPhone gira os quadros (mais simples e certo pro espelho); traseira: quadro do sensor + rotação no arquivo
      if isFront, connection.isVideoRotationAngleSupported(previewAngle) { connection.videoRotationAngle = previewAngle }
      else if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
      if connection.isVideoMirroringSupported { connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = false }
      if fastOK, let fc = fastOut.connection(with: .video) {
        // prévia: estabilização de baixa latência (a da câmera do iPhone); a Extrema fica só no arquivo
        // a estabilização de prévia da Apple fazia a ESCALA ir e voltar depois do zoom (medido 08/10): a tela recebe o quadro
        // cru e estabiliza sozinha (PreviewEIS, só deslocamento)
        let light: AVCaptureVideoStabilizationMode = .off
        if fc.isVideoStabilizationSupported {
          if CowboyObjC.catching({ fc.preferredVideoStabilizationMode = light }) != nil { _ = CowboyObjC.catching { fc.preferredVideoStabilizationMode = .standard } }
        }
        let lightName = Self.label(light)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Diag.step("preview-stab", ["asked": lightName, "active": Self.label(fc.activeVideoStabilizationMode)]) }
        if isFront, fc.isVideoRotationAngleSupported(previewAngle) { fc.videoRotationAngle = previewAngle } else if fc.isVideoRotationAngleSupported(0) { fc.videoRotationAngle = 0 }
        if fc.isVideoMirroringSupported { fc.automaticallyAdjustsVideoMirroring = false; fc.isVideoMirrored = false }
      }
      zoomObservation?.invalidate(); rotationObservation?.invalidate()
      device = cam; base = nativeBase; selectedProfile = chosen; requestedHDR = wantsHDR; requestedLog = wantsLog; requestedCodec = encoding; configured = true
      UserDefaults.standard.set(cam.uniqueID, forKey: "lens"); UserDefaults.standard.set(wantsLog, forKey: "log")
      DispatchQueue.main.async { self.rotation = AVCaptureDevice.RotationCoordinator(device: cam, previewLayer: nil) }
      renderer.zoomNow = { [weak cam] in cam.map { Double($0.videoZoomFactor) } }
      renderer.blurShutter = { [weak self, weak cam] in
        guard let self, let cam else { return 0 }
        let fd = CMTimeGetSeconds(cam.activeVideoMinFrameDuration), ex = CMTimeGetSeconds(cam.exposureDuration)
        return MotionBlur.shutter(angle: self.fxAngle, frameDuration: fd.isFinite && fd > 0 ? fd : 1.0 / 60, exposure: ex.isFinite ? ex : 0)
      }
      renderer.blurHot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
      lastPrimary = nil
      zoomDriver.lead = renderer.lead; zoomDriver.fileLead = fileLead; renderer.fileLead = fileLead
      zoomDriver.leadOn = { [weak self] in self?.renderer.leading ?? false }
      renderer.contentZoom = { [weak self] t in self?.zoomDriver.zoomSet(until: t) }
      renderer.digitalNow = { [weak self] in self?.zoomDriver.digital ?? 1 }
      renderer.digitalAt = { [weak self] p in self?.zoomDriver.digital(at: p) ?? 1 }
      let bounds = (cam.isVirtualDevice ? cam.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue } : []) + cam.activeFormat.secondaryNativeResolutionZoomFactors.map { Double($0) }
      DispatchQueue.main.async {
        self.setFrameLag(ZoomLag.load()); self.zoomBoundaries = bounds
        // aprendizado em segundo plano DESLIGADO (0.7.7): no aparelho os pares tinham saltos de 8–28% que nenhum modelo de
        // atraso explica (trocas de lente); só gastava processador. Primeiro: ver o que a tela mostra.
        self.renderer.tap.allowed = { [weak self] in guard let self else { return false }; return !self.recording }   // 0.14.5: também na tela sem atraso
        self.renderer.tap.onClip = { data in Diag.postClip(data) }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        Diag.step("zoom-lag-state", ["trava_ms": ZoomLag.load()?.text ?? "nenhuma (conta antiga)", "previa": self.renderer.lightPreview ? "sem atraso" : "estabilizada"])
      }
      // igualar câmeras: lente ativa a cada instante (o quadro atrasado do arquivo procura a lente pelo próprio horário)
      let match = lensMatch ?? LensMatch(deviceKey: cam.deviceType.rawValue)
      lensMatch = match; renderer.lensMatch = match
      let al = aligner ?? SwitchAligner()
      aligner = al; renderer.aligner = al
      let rnd = renderer
      al.probe = { [weak cam] in
        guard let c = cam else { return "" }
        let crop = rnd.displayCrop, sh = rnd.displayShake
        let lens = LensMatch.name(c.activePrimaryConstituent?.deviceType ?? c.deviceType)
        return String(format: "z%.3f %@%@ L%.3f c%.4f E%+.4f,%+.4f", Double(c.videoZoomFactor), lens, c.isRampingVideoZoom ? " R" : "", c.lensPosition, crop, sh.0, sh.1)
      }
      al.settleStream = { [weak rnd] in (rnd?.lightPreview ?? true) ? "fast" : "stab" }
      al.displayScale = { [weak rnd] t in rnd?.displayK(at: t) }
      al.onSettle = { [weak self] txt, amp, tag in
        DispatchQueue.main.async {
          guard let self else { return }
          if !tag.isEmpty {
            self.selfTestResults[tag, default: []].append(amp)
            Diag.step("zoom-selftest-trace", ["passo": tag, "volta": String(format: "%.4f", amp), "quadros": String(txt.prefix(7000))])
            if tag == "pinça 3" { self.finishSelfTest() }
          }
          else { Diag.step("zoom-settle-image", ["amplitude": String(format: "%.4f", amp), "ms:escala": String(txt.prefix(2500))]) }
        }
      }
      // pinça na ultra travada bateu no limite digital dela (medido 08/10: parou em ~1,4×): libera o cruzamento de lentes e o
      // zoom continua subindo pela principal, sem "travar" o gesto
      zoomDriver.onStuck = { [weak self] txt in
        Diag.step("zoom-stuck", ["info": txt])
        DispatchQueue.main.async {
          guard let self, self.ultraLock else { return }
          self.ultraLock = false; UserDefaults.standard.set(false, forKey: "ultraLock")
          self.queue.async { if let c = self.device { self.applyLensLock(c) } }
        }
      }
      zoomDriver.onTrace = { txt in Diag.step("zoom-settle-cmd", ["zoom": String(txt.prefix(3000))]) }
      al.lensAt = { [weak match] t in match?.lens(at: t) ?? LensMatch.reference }
      al.onAlign = { stream, g, e, e0 in Diag.step("lens-align", ["stream": stream, "s": String(format: "%.4f", g.s), "tx": String(format: "%.4f", g.tx), "ty": String(format: "%.4f", g.ty), "gain": String(format: "%.2f", e0 > 0 ? 1 - e / e0 : 0)]) }
      match.motion = { MotionHub.shared.rotationSpeed() }
      renderer.onSwitch = { info in Diag.step("lens-switch", info) }
      renderer.recordingNow = { [weak self] in self?.recording ?? false }
      var lastBorderDiag = 0.0
      renderer.blackBorder = { [weak cam] in
        let now = CACurrentMediaTime(); guard now - lastBorderDiag > 4 else { return }; lastBorderDiag = now
        Diag.step("fast-black-border", ["zoom": String(format: "%.2f", Double(cam?.videoZoomFactor ?? 0)), "ramping": cam?.isRampingVideoZoom ?? false])
      }
      match.onLearn = { [weak self] lens, c in
        guard let self else { return }
        let st = match.status(); self.publish { self.lensMatchStatus = st }
        if c.samples == 1 || c.samples % 5 == 0 { Diag.step("lens-match", ["lens": lens, "n": c.samples, "gamma": String(format: "%.3f", c.gamma), "scale": String(format: "%.3f", c.scale), "gain": String(format: "%.3f %.3f %.3f", c.gain.x, c.gain.y, c.gain.z)]) }
      }
      constituentObservation?.invalidate()
      if cam.isVirtualDevice {
        constituentObservation = cam.observe(\.activePrimaryConstituent, options: [.initial, .new]) { [weak self] cam, _ in
          match.lensChanged(LensMatch.name(cam.activePrimaryConstituent?.deviceType))
          self?.queue.async {
            self?.applyLensLock(cam)
            self?.lastFocusCause = CACurrentMediaTime()
            self?.focusNewLens(cam)
            // lente física nova: o foco fica com o iPhone (0.8.4). Reafirmar o contínuo aqui fazia a lente de foco dar um
            // passinho 0,4–0,7 s depois de cada troca (medido: 0,227→0,216, 0,518→0,502…) = o "foco ajustando entre as lentes"
          }
        }
      } else { match.lensChanged(LensMatch.name(cam.deviceType)) }
      let st0 = match.status()
      zoomDriver.attach(cam)
      // diagnóstico: posição da lente de foco e se o AF está andando, junto da nitidez depois de cada troca de lente
      watchFocusHunt(cam)
      renderer.focusProbe = { [weak cam] in
        guard let c = cam else { return "" }
        return String(format: "L%.3fI%.0fE%.0f", c.lensPosition, c.iso, CMTimeGetSeconds(c.exposureDuration) * 10000) + (c.isAdjustingFocus ? "A" : "") + (c.isAdjustingExposure ? "X" : "") + (c.focusMode == .continuousAutoFocus ? "" : c.focusMode == .locked ? "T" : "U")
      }
      if thermalObserver == nil {
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
          Diag.step("thermal", ["estado": Self.thermalName()])
          self?.renderer.blurHot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
          self?.updateHot()
          self?.applyIdleRate()
        }
      }
      pressureObs = cam.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] d, _ in
        guard let self else { return }
        let st = d.systemPressureState, l = st.level
        let lv = l == .shutdown ? 4 : l == .critical ? 3 : l == .serious ? 2 : l == .fair ? 1 : 0
        if lv != self.pressureLevel {
          self.pressureLevel = lv
          var f: [String] = []
          if st.factors.contains(.systemTemperature) { f.append("temperatura") }
          if st.factors.contains(.peakPower) { f.append("pico_energia") }
          if st.factors.contains(.depthModuleTemperature) { f.append("modulo_prof") }
          Diag.step("pressao", ["nivel": l.rawValue, "fatores": f.joined(separator: ","), "bits": st.factors.rawValue, "gravando": self.recording, "calor": Self.thermalName()])
        }
        if self.recording { self.pressureMax = max(self.pressureMax, lv) }
        self.renderer.pressure = lv
        self.updateHot()
        self.applyIdleRate()
      }
      renderer.rawScreen = rawScreen
      idleSlow = false
      applyIdleRate()
      if let o = subjectObserver { NotificationCenter.default.removeObserver(o) }
      subjectObserver = NotificationCenter.default.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: cam, queue: nil) { [weak self] _ in self?.recenterFocus("cena mudou") }
      DispatchQueue.main.async { self.lensMatchStatus = st0 }
      renderer.onCrop = { c in Diag.step("crop-calib", ["crop": String(format: "%.3f", c)]) }
      zoomObservation = cam.observe(\.videoZoomFactor, options: [.initial, .new]) { [weak self] cam, _ in
        guard let self else { return }
        let value = Double(cam.videoZoomFactor / nativeBase), raw = Double(cam.videoZoomFactor)
        let total = value * self.zoomDriver.digital
        self.publish { self.zoom = total; self.zoomFactorRaw = raw }
      }
      let low = Double(cam.minAvailableVideoZoomFactor / nativeBase), high = Double(min(cam.maxAvailableVideoZoomFactor / nativeBase, 25))
      let switches = cam.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
      // 0.11.10: a frontal tem mínimo 1× — [mínimo, 1, 2] mostrava "1× 1× 2"; casas a menos de 5% uma da outra viram uma só
      let rawPresets = cam.isVirtualDevice ? ZoomMath.presets(base: Double(nativeBase), switchOvers: switches, minDisplay: low, maxDisplay: high) : [abs(low - 1) < 0.05 ? 1 : low, 1, 2].filter { $0 >= low - 0.01 && $0 <= high + 0.01 }
      var presets: [Double] = []
      for v in rawPresets.sorted() where !presets.contains(where: { abs($0 - v) < 0.05 * max(1, v) }) { presets.append(v) }
      renderer.teleSwitchRaw = cam.isVirtualDevice && switches.count >= 2 ? (switches.last ?? 0) : 0
      renderer.wideSwitchRaw = cam.isVirtualDevice ? (switches.first ?? 0) : 0
      let options = NativeCapturePolicy.profiles(catalog, hdr: wantsHDR, log: wantsLog)
      let hdrOK = catalog.contains { $0.supports(chosen, hdr: true) }
      let logOK = catalog.contains { $0.supports(chosen, hdr: false, log: true) }
      let codecNames = videoOut.availableVideoCodecTypes.filter { $0 == .hevc || $0 == .h264 }.map { $0.rawValue }
      let display = name(cam), minimumISO = Double(cam.activeFormat.minISO), maximumISO = Double(cam.activeFormat.maxISO)
      let exposureMinimum = CMTimeGetSeconds(cam.activeFormat.minExposureDuration)
      let dims = CMVideoFormatDescriptionGetDimensions(cam.activeFormat.formatDescription)
      let fov = Double(cam.activeFormat.videoFieldOfView)
      renderer.blurFOV = fov
      renderer.setOrientation(isFront ? .up : Self.orientation(previewAngle), mirrored: isFront)
      let portrait = isFront ? false : (previewAngle == 90 || previewAngle == 270)
      let shown = portrait ? CGSize(width: Int(dims.height), height: Int(dims.width)) : CGSize(width: Int(dims.width), height: Int(dims.height))
      let frontShown = isFront && (previewAngle == 90 || previewAngle == 270) ? CGSize(width: Int(min(dims.width, dims.height)), height: Int(max(dims.width, dims.height))) : shown
      publish {
        self.minimumZoom = low; self.maximumZoom = high; self.zoomPresets = presets; self.lensID = cam.uniqueID; self.lensName = display
        self.profiles = options; self.profileID = chosen.id; self.formatLabel = chosen.label; self.formatShort = chosen.short
        self.hdrAvailable = hdrOK; self.hdrEnabled = wantsHDR; self.logAvailable = logOK; self.logEnabled = wantsLog
        self.codecs = codecNames; self.codec = encoding.rawValue; self.front = isFront; self.fieldOfView = fov
        self.videoSize = isFront ? frontShown : shown
        self.torchAvailable = cam.hasTorch; self.torchEnabled = cam.torchMode == .on
        self.focusAvailable = cam.isFocusModeSupported(.locked) && cam.isLockingFocusWithCustomLensPositionSupported; self.manualFocus = false
        self.exposureAvailable = cam.isExposureModeSupported(.custom); self.manualExposure = false
        self.minISO = minimumISO; self.maxISO = maximumISO
        self.minShutter = chosen.fps; self.maxShutter = max(chosen.fps, 1 / max(exposureMinimum, 0.000001))
        self.minExposureBias = Double(cam.minExposureTargetBias); self.maxExposureBias = Double(cam.maxExposureTargetBias)
        self.whiteBalanceAvailable = cam.isWhiteBalanceModeSupported(.locked); self.manualWhiteBalance = false; self.colorLocked = false
        self.refreshLook()
      }
      configureStabilization()
    } catch {
      session.inputs.compactMap { $0 as? AVCaptureDeviceInput }.filter { $0.device.hasMediaType(.video) }.forEach { session.removeInput($0) }
      if let oldVideo, session.canAddInput(oldVideo) { session.addInput(oldVideo) }
      throw error
    }
  }
  static func orientation(_ angle: Double) -> CGImagePropertyOrientation {
    switch Int(angle) { case 0: return .up; case 180: return .down; case 270: return .left; default: return .right }
  }
  private func reconfigure(_ action: @escaping @Sendable () throws -> Void) {
    dataQueue.async {
      let busy = "Pare a gravação antes de trocar câmera, formato ou codec"
      guard self.writer == nil || self.window.stopAt != nil else { self.publish { self.status = busy }; return }
      self.whenFree {
        guard !self.isRecording else { self.publish { self.status = busy }; return }
        self.publish { self.ready = false }
        self.renderer.freeze()
        do { try self.guarded(action); self.noteClock(); let on = self.session.isRunning; self.publish { self.ready = on; self.refreshMaster() } }
        catch { Diag.step("config-fail", ["err": error.localizedDescription]); self.publish { self.ready = self.session.isRunning; self.status = error.localizedDescription } }
        self.renderer.thaw()
        DeviceStatus.shared.refresh()
      }
    }
  }
  /// roda na `queue` quando não há tomada aberta (se a última ainda está recebendo os quadros finais, espera ela fechar)
  private func whenFree(_ action: @escaping () -> Void) {
    dataQueue.async {
      let go: () -> Void = { self.queue.async { action() } }
      if self.writer != nil { self.afterTail.append(go) } else { go() }
    }
  }
  /// montar tomada: gravar/parar/gravar bem rápido põe duas montagens na fila. Se a anterior acabou de entrar no ar (e já vai parar), esta
  /// espera ela fechar; senão o gravador dela seria trocado no meio, sem fechar o arquivo
  private func mountWhenFree(_ action: @escaping () -> Void) { whenFree { if self.isRecording { self.mountWhenFree(action) } else { action() } } }
  // o AVFoundation recusa configuração inválida com exceção (fecharia o app): vira erro comum
  private func guarded(_ action: () throws -> Void) throws {
    var thrown: Error?
    if let ex = CowboyObjC.catching({ do { try action() } catch { thrown = error } }) { throw failure(ex) }
    if let thrown { throw thrown }
  }
  private var isRecording: Bool { dataQueue.sync { writer != nil } }
  func selectLens(_ id: String) { reconfigure { try self.configure(cameraID: id) } }
  func flip() {
    reconfigure {
      let goFront = self.device?.position != .front
      let target = goFront ? self.availableDevices.first { $0.position == .front } : self.defaultBack()
      guard let target else { throw self.failure("Câmera indisponível") }
      try self.configure(cameraID: target.uniqueID, zoom: goFront ? 1 : 0.5)
    }
  }
  func selectProfile(_ id: String) {
    reconfigure {
      guard let cam = self.device, let p = NativeCapturePolicy.profiles(self.descriptors(cam), hdr: self.requestedHDR, log: self.requestedLog).first(where: { $0.id == id }) else { throw self.failure("Formato indisponível") }
      UserDefaults.standard.set(p.fps, forKey: "qpsPedido")
      try self.configure(profile: p)
    }
  }
  func setHDR(_ enabled: Bool) { reconfigure { try self.configure(hdr: enabled, log: false) } }
  func setLog(_ enabled: Bool) { reconfigure { try self.configure(hdr: false, log: enabled) } }
  func setCodec(_ value: String) { reconfigure { try self.configure(codec: AVVideoCodecType(rawValue: value)) } }
  func setStabilization(_ value: Int) {
    UserDefaults.standard.set(value, forKey: "stab")
    queue.async {
      self.stabilizationChoiceValue = value
      self.publish { self.stabilizationChoice = value }
      guard !self.isRecording, let cam = self.device else { return }
      // o formato atual pode não ter o modo pedido no mesmo 4K/60: procura um formato idêntico que tenha
      if let idx = NativeCapturePolicy.select(self.selectedProfile, hdr: self.requestedHDR, formats: self.descriptors(cam), log: self.requestedLog), cam.formats[idx] != cam.activeFormat {
        do { try self.configure(profile: self.selectedProfile) } catch { self.publish { self.status = error.localizedDescription } }
      } else { self.configureStabilization() }
    }
  }
  func setZoomInstant(_ value: Bool) { UserDefaults.standard.set(value, forKey: "zoomInstant2"); renderer.zoomInstant = value; publish { self.zoomInstant = value } }
  func setMasterMode(_ on: Bool) {
    ProResPrefs.enabled = on; masterOn = on; publish { self.masterMode = on; self.refreshMaster() }
    if on { setLightPreview(true); setRawScreen(true); UserDefaults.standard.set(4, forKey: "stab"); UserDefaults.standard.set(true, forKey: "stabMestre"); publish { self.stabilizationChoice = 4 } }
    Diag.step("modo-mestre", ["on": on])
    reconfigure {
      guard let cam = self.device else { return }
      if on { self.stabilizationChoiceValue = 4 }   // 0.13.9: Extrema (o formato é escolhido entre os que aceitam)
      var p = self.selectedProfile
      // desligando: volta ao qps que o operador escolheu (o modo mestre tinha descido pra 30)
      let want = UserDefaults.standard.object(forKey: "qpsPedido") as? Double ?? 60
      if !on, abs(p.fps - want) > 0.5, let back = NativeCapturePolicy.profiles(self.descriptors(cam), hdr: self.requestedHDR, log: self.requestedLog).first(where: { $0.width == p.width && $0.height == p.height && abs($0.fps - want) < 0.6 }) { p = back }
      try self.configure(profile: p)
    }
  }
  func setRawScreen(_ value: Bool) { UserDefaults.standard.set(value, forKey: "telaCrua"); renderer.rawScreen = value; publish { self.rawScreen = value }; applyIdleRate() }
  func setLightPreview(_ value: Bool) { UserDefaults.standard.set(value, forKey: "lightPreview"); renderer.lightPreview = value; publish { self.lightPreview = value } }
  func setBitrate(_ value: Int) { UserDefaults.standard.set(value, forKey: "bitrate"); publish { self.bitrateChoice = value } }
  // interface girou (retrato/deitado): a prévia acompanha; o arquivo usa o ângulo do horizonte travado ao começar
  func setPreviewAngle(_ angle: Double) {
    queue.async {
      guard self.previewAngle != angle else { return }
      self.previewAngle = angle
      guard let cam = self.device else { return }
      let isFront = cam.position == .front
      if isFront, !self.isRecording, let c = self.videoOut.connection(with: .video), c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
      if isFront, self.fastOK, let c = self.fastOut.connection(with: .video), c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
      self.renderer.setOrientation(isFront ? .up : Self.orientation(angle), mirrored: isFront)
      let dims = CMVideoFormatDescriptionGetDimensions(cam.activeFormat.formatDescription)
      let portrait = angle == 90 || angle == 270
      let long = Int(max(dims.width, dims.height)), short = Int(min(dims.width, dims.height))
      self.publish { self.videoSize = portrait ? CGSize(width: short, height: long) : CGSize(width: long, height: short) }
    }
  }
  private func configureStabilization() {
    guard let cam = device, let connection = videoOut.connection(with: .video) else { return }
    let mode = fallbackChain().first { cam.activeFormat.isVideoStabilizationModeSupported($0) } ?? .off
    if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = mode }
    let actual = connection.activeVideoStabilizationMode
    let aceita = [AVCaptureVideoStabilizationMode.standard, .cinematic, .cinematicExtended, Self.mode(for: 4)].filter { cam.activeFormat.isVideoStabilizationModeSupported($0) }.map { Self.label($0) }
    Diag.step("estabilizacao", ["pedida": Self.label(desired), "aplicada": Self.label(mode), "ativa": Self.label(actual), "formato_aceita": aceita.joined(separator: ","), "fmt": selectedProfile.label, "log": requestedLog])
    let description = "\(name(cam)) · \(selectedProfile.label)\(requestedLog ? " · Apple Log" : requestedHDR ? " · HDR" : "") · estabilização \(Self.label(mode))"
    publish { self.preferredMode = mode; self.activeMode = actual; self.status = description }
  }

  // ---- LUT da prévia
  func setLook(_ id: String) { lookID = id; UserDefaults.standard.set(id, forKey: "look"); refreshLook() }
  func setRawLog(_ value: Bool) { rawLog = value; refreshLook() }
  func refreshLook() {
    let source: SourceColor = logEnabled ? .appleLog : hdrEnabled ? .hlg : .sdr
    let look = LookPreset.named(lookID), raw = rawLog
    DispatchQueue.global(qos: .userInitiated).async {
      if let fn = ColorMath.previewTransform(source: source, rawLog: raw, look: look) {
        let floats = ColorMath.cubeFloats(size: 33, fn)
        self.renderer.setCube(floats.withUnsafeBufferPointer { Data(buffer: $0) }, size: 33)
      } else { self.renderer.setCube(nil, size: 33) }
    }
  }

  // ---- zoom: rampa da própria câmera (atravessa 0,5 → 1 → 5 sem trocar de câmera, sem pulo)
  func rampZoom(to display: Double, seconds: Double = 0.38) {
    queue.async {
      guard let cam = self.device else { return }
      do {
        try cam.lockForConfiguration(); defer { cam.unlockForConfiguration() }
        let target = max(cam.minAvailableVideoZoomFactor, min(CGFloat(display) * self.base, cam.maxAvailableVideoZoomFactor))
        let rate = ZoomMath.rampRate(from: Double(cam.videoZoomFactor), to: Double(target), seconds: seconds)
        _ = CowboyObjC.catching { cam.ramp(toVideoZoomFactor: target, withRate: Float(rate)) }
      } catch { self.publish { self.status = error.localizedDescription } }
    }
  }
  // pinça/roda: segue o dedo com uma rampa rápida (suaviza sem atraso perceptível)
  // 0,5×: lente travada na ultra (zoom digital nela). 1× em diante: troca de lente pelo zoom.
  private func applyLensLock(_ cam: AVCaptureDevice, leaving: Bool = false) {
    guard cam.isVirtualDevice, cam.position == .back else { return }
    // REGRA DO FILMMAKER (0.8.5): no 0,5× a ULTRA fica TRAVADA — pinça partindo do 0,5× vai pela 0,5 (zoom digital nela),
    // sem o iOS alternar ultra↔principal perto do 1× (medido na 0.8.3/0.8.4 com a troca automática: ia e voltava). Tocou
    // em 1×/2×/5× = troca automática (o iOS escolhe a lente e cuida do foco na passagem). Pinça que bate no limite digital
    // da ultra destrava (onStuck) e segue pela principal.
    // 0.8.7: NUNCA travada — `.locked` congelou o foco em 1,000 (infinito) e outros devs relatam o mesmo no 16 Pro Max.
    // A regra do 0,5× é feita pelo zoom digital na ultra (ZoomDriver), com o iPhone sempre no automático.
    let lockUltra = false
    let want: AVCaptureDevice.PrimaryConstituentDeviceSwitchingBehavior = .auto
    guard cam.primaryConstituentDeviceSwitchingBehavior != want else { return }
    _ = CowboyObjC.catching {
      if (try? cam.lockForConfiguration()) != nil {
        cam.setPrimaryConstituentDeviceSwitchingBehavior(want, restrictedSwitchingBehaviorConditions: [])
        cam.unlockForConfiguration()
      }
    }
    Diag.step("lens-lock", ["mode": lockUltra ? "ultra" : "auto"])
  }
  private func holdFocus(_ seconds: Double) {
    queue.async {
      guard self.focusHoldEnabled, let cam = self.device, !self.manualFocus, cam.position == .back else { return }
      self.focusGen += 1; let gen = self.focusGen
      if !self.focusHeld && cam.isFocusModeSupported(.locked) {
        _ = CowboyObjC.catching { if (try? cam.lockForConfiguration()) != nil { cam.focusMode = .locked; cam.unlockForConfiguration() } }
        self.focusHeld = true
      }
      self.queue.asyncAfter(deadline: .now() + seconds) {
        guard gen == self.focusGen, self.focusHeld else { return }
        self.focusHeld = false
        guard !self.manualFocus, let cam = self.device else { return }
        _ = CowboyObjC.catching { if (try? cam.lockForConfiguration()) != nil { self.continuousFocusLocked(cam); cam.unlockForConfiguration() } }
      }
    }
  }
  // foco contínuo no ponto de interesse atual (pôr o ponto e o modo de novo = o AF recomeça ali). Fila da câmera, travada.
  private func continuousFocusLocked(_ cam: AVCaptureDevice, force: Bool = false) {
    guard force || !manualFocus, cam.isFocusModeSupported(.continuousAutoFocus) else { return }
    focusGen += 1; focusHeld = false
    if cam.isFocusPointOfInterestSupported { cam.focusPointOfInterest = cam.focusPointOfInterest }
    cam.focusMode = .continuousAutoFocus
  }
  // LENTE NOVA (0.10.7): o foco da passagem é 100% do iPhone — NENHUM comando (volta à regra da 0.8.4). O one-shot da 0.8.9
  // na troca, MEDIDO no uso real de 15/10 (0.10.5): deixava o foco em `.autoFocus`/travado ~1,2 s depois de cada troca
  // (marcas U/T no diag), 2 de 9 trocas "achou false", e ultra→principal levou a lente de foco de 0,855 pro INFINITO (1,000)
  // com a nitidez caindo 1282→736 e ficando lá = "foco bugado / mudança repentina de foco". Aqui só MEDE (diag), sem mexer.
  // `forced` = o one-shot do TOQUE (focusAt), o único que devolve o contínuo no fim.
  private var lastPrimary: AVCaptureDevice.DeviceType?
  private var lensFocus: (gen: Int, t0: Double, l0: Float, moved: Bool, from: String, to: String, forced: Bool)?
  private func focusNewLens(_ cam: AVCaptureDevice) {
    let type = cam.activePrimaryConstituent?.deviceType
    let before = lastPrimary; lastPrimary = type
    guard let before, let type, before != type, cam.position == .back, !manualFocus else { return }
    if let w = lensFocus, w.forced { return }   // foco do toque em andamento: ele termina e devolve o contínuo
    smoothFocus(cam, false, back: 1.2)   // lente nova acha o foco no ritmo normal; depois volta o suave (sem mexer em modo/ponto)
    lensFocus = (focusGen, CACurrentMediaTime(), cam.lensPosition, false, LensMatch.name(before), LensMatch.name(type), false)
    queue.asyncAfter(deadline: .now() + 0.04) { self.lensFocusTick() }
  }
  private func lensFocusTick() {
    guard var w = lensFocus, let cam = device else { return }
    guard w.gen == focusGen else { lensFocus = nil; return }   // toque/zoom/foco manual assumiu: não mexe
    if cam.isAdjustingFocus { w.moved = true; lensFocus = w }
    let el = CACurrentMediaTime() - w.t0
    guard (w.moved && !cam.isAdjustingFocus) || el > 1.2 else { queue.asyncAfter(deadline: .now() + 0.04) { self.lensFocusTick() }; return }
    lensFocus = nil
    if w.forced && !manualFocus { _ = CowboyObjC.catching { if (try? cam.lockForConfiguration()) != nil { cam.focusMode = .continuousAutoFocus; cam.unlockForConfiguration() } }; smoothFocus(cam, true) }
    Diag.step(w.forced ? "focus-tap-done" : "focus-new-lens", ["de": w.from, "para": w.to, "ms": Int(el * 1000), "L": String(format: "%.3f>%.3f", w.l0, cam.lensPosition), "achou": w.moved, "modo": w.forced ? "toque" : "iphone"])
  }
  // liga/desliga o foco suave (só a velocidade da lente; não troca modo nem ponto). back = volta pro suave depois de N s
  private var smoothGen = 0
  // locked = quem chama JÁ segurou lockForConfiguration (control/toque): seta direto, sem pedir a trava de novo (0.10.10)
  private func smoothFocus(_ cam: AVCaptureDevice, _ on: Bool, back: Double? = nil, locked: Bool = false) {
    guard cam.isSmoothAutoFocusSupported else { return }
    smoothGen += 1; let gen = smoothGen
    if cam.isSmoothAutoFocusEnabled != on {
      if locked { _ = CowboyObjC.catching { cam.isSmoothAutoFocusEnabled = on } }
      else { _ = CowboyObjC.catching { if (try? cam.lockForConfiguration()) != nil { cam.isSmoothAutoFocusEnabled = on; cam.unlockForConfiguration() } } }
    }
    if let back { queue.asyncAfter(deadline: .now() + back) { [weak self, weak cam] in guard let self, let cam, gen == self.smoothGen else { return }; self.smoothFocus(cam, true) } }
  }
  // FOCO CAÇANDO SOZINHO (diag 0.10.8): o AF começou a andar sem toque/zoom/troca nos últimos 2 s = a "desfocada sozinha".
  // Mede quanto a lente andou e quanto tempo levou; no máximo 20 por abertura.
  private var focusAdjustObservation: NSKeyValueObservation?
  private var huntStart: (t: Double, l: Float)?
  private var huntCount = 0
  var lastFocusCause = 0.0   // toque/zoom/troca de lente (hora)
  private func watchFocusHunt(_ cam: AVCaptureDevice) {
    focusAdjustObservation?.invalidate(); huntCount = 0
    focusAdjustObservation = cam.observe(\.isAdjustingFocus, options: [.new]) { [weak self] cam, _ in
      guard let self else { return }
      let now = CACurrentMediaTime(), adj = cam.isAdjustingFocus, l = cam.lensPosition
      self.queue.async {
        if adj { self.huntStart = (now, l); return }
        guard let h = self.huntStart else { return }; self.huntStart = nil
        guard now - self.lastFocusCause > 2, self.huntCount < 20, !cam.isRampingVideoZoom else { return }
        self.huntCount += 1
        Diag.step("focus-hunt", ["lente": LensMatch.name(cam.activePrimaryConstituent?.deviceType ?? cam.deviceType), "ms": Int((now - h.t) * 1000),
          "L": String(format: "%.3f>%.3f", h.l, l), "suave": cam.isSmoothAutoFocusEnabled, "zoom": String(format: "%.2f", Double(cam.videoZoomFactor)), "n": self.huntCount])
      }
    }
  }
  /// aparelho "quente" pro envio: calor ≥ quente OU pressão da câmera ≥ séria (gravando, a nuvem espera)
  private func updateHot() { RecGate.setHot(ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue || pressureLevel >= 2) }
  static func thermalName() -> String {
    switch ProcessInfo.processInfo.thermalState { case .nominal: return "normal"; case .fair: return "morno"; case .serious: return "quente"; case .critical: return "crítico"; @unknown default: return "?" }
  }
  // parado (sem gravar) e o aparelho morno ou quente: 30 qps (metade do trabalho do sensor, da estabilização e da tela)
  private func applyIdleRate() {
    queue.async {
      guard self.configured, let cam = self.device, !self.isRecording else { return }
      let full = self.selectedProfile.fps
      // 0.8.7: só no CRÍTICO — a 30 qps o atraso da Extrema DOBRA (0,57 -> 1,08 s, medido nos trechos): zoom e tela lentos
      // 0.13.6: com a tela leve, já no QUENTE ou com a câmera sob pressão séria (24/11: abriu quente e esquentou parado)
      let hot = ProcessInfo.processInfo.thermalState.rawValue >= (self.rawScreen ? ProcessInfo.ThermalState.serious : ProcessInfo.ThermalState.critical).rawValue || (self.rawScreen && self.pressureLevel >= 2)
      let slow = hot && full > 31 && cam.activeFormat.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30.01 && $0.maxFrameRate >= 29.99 }
      guard slow != self.idleSlow else { return }
      self.idleSlow = slow
      let d = CMTime(seconds: 1 / (slow ? 30 : full), preferredTimescale: 600000)
      _ = CowboyObjC.catching { if (try? cam.lockForConfiguration()) != nil { cam.activeVideoMinFrameDuration = d; cam.activeVideoMaxFrameDuration = d; cam.unlockForConfiguration() } }
      Diag.step("idle-rate", ["qps": slow ? 30 : full, "calor": Self.thermalName()])
    }
  }
  private var pinchTarget: Double?
  static let ultraEdge = 0.99   // logo abaixo do 1× (onde a principal entraria)
  static let pinchDigitalOnUltra = false   // true = regra antiga (pinça do 0,5× fica na ultra com zoom digital)
  // digital só se o arquivo for convertido no iPhone (o shader amplia o quadro); senão a tela mostraria o que o arquivo não tem
  // 0.9.3: pinça partindo do 0,5× vai pela ultra até o MÁXIMO da câmera (o mesmo teto da pinça nas outras lentes, até 25×).
  // O teto fixo 2,0 parava a pinça em 0,99 × 2 ≈ 2× (reclamação do filmmaker 10/10).
  var maxDigital: Double { bake709 ? max(1, maximumZoom / Self.ultraEdge) : 1.0 }
  // PINÇA (0.9.1): APROXIMANDO = tela "na hora" (amplia o quadro atrasado pelo zoom medido); AFASTANDO = a tela mostra o
  // quadro como ele é (contínuo, igual ao arquivo). Afastar "na hora" só ia até a borda do quadro atrasado e o resto chegava
  // 0,55 s depois — medido nos trechos da 0.9.0: 0,60 -> pausa -> 0,41 = o pulo no arrasto. O modo é escolhido no começo do
  // gesto e não muda no meio; gesto logo depois de outro "quadro como é" (o atrasado ainda chegando) continua assim.
  private var gestureMode = 0   // 0 = sem gesto, 1 = na hora, 2 = quadro como é
  private var contentModeUntil = 0.0
  func followZoom(_ display: Double) {
    if gestureMode == 0 {
      let out = display < zoom * 0.999
      gestureMode = (out || CACurrentMediaTime() < contentModeUntil) ? 2 : 1
      if gestureMode == 2 { renderer.tapStart(z: zoomFactorRaw, dz: zoomDriver.digital) } else { renderer.tapEnd() }
    }
    pinchTarget = display; recenterFocus("zoom"); holdFocus(0.3); lastFocusCause = CACurrentMediaTime()
    // 0.10.2: pinça partindo do 0,5× = IGUAL À CÂMERA ORIGINAL — ao entrar na faixa de outra lente o iPhone troca pra ela
    // (pedido do filmmaker 10/10: "em vez de manter o zoom inteiro na 0,5"). O zoom digital na ultra (0.8.7–0.9.3) fica desligado.
    if Self.pinchDigitalOnUltra && ultraLock && maxDigital > 1 {
      let want = min(display, Self.ultraEdge * maxDigital)
      zoomDriver.setDigital(max(1, want / Self.ultraEdge))
      zoomDriver.follow(CGFloat(min(want, Self.ultraEdge)) * base)
      if want > Self.ultraEdge { zoom = want }   // o aparelho parou em 0,99×: o rótulo mostra o total
    } else {
      zoomDriver.setDigital(1)
      zoomDriver.follow(CGFloat(display) * base)
    }
  }
  // foco e luz de volta pro centro, contínuos (o ponto tocado antigo não vale mais depois de zoom ou de a cena mudar)
  func recenterFocus(_ why: String) {
    queue.async {
      guard self.pointFocused, let cam = self.device, !self.manualFocus else { return }
      self.pointFocused = false
      _ = CowboyObjC.catching {
        if (try? cam.lockForConfiguration()) != nil {
          let c = CGPoint(x: 0.5, y: 0.5)
          if cam.isFocusPointOfInterestSupported { cam.focusPointOfInterest = c }
          if cam.isExposurePointOfInterestSupported && cam.exposureMode != .locked && cam.exposureMode != .custom { cam.exposurePointOfInterest = c; cam.exposureMode = .continuousAutoExposure }
          cam.isSubjectAreaChangeMonitoringEnabled = false
          self.continuousFocusLocked(cam)
          cam.unlockForConfiguration()
        }
      }
      Diag.step("focus-center", ["por": why])
    }
  }
  func endZoomGesture() {
    if gestureMode == 2 { contentModeUntil = CACurrentMediaTime() + 0.7 }
    gestureMode = 0
    holdFocus(0.3); zoomDriver.endFollow()
    // pinça que terminou no 0,5× = "está no 0,5": trava a ultra de novo (a próxima pinça vai pela 0,5)
    if let t = pinchTarget, t <= 0.51, !ultraLock {
      ultraLock = true; UserDefaults.standard.set(true, forKey: "ultraLock")
      queue.async { if let c = self.device { self.applyLensLock(c) } }
    }
    pinchTarget = nil
    let user = selfTestMode.hasPrefix("VOCÊ")
    if user { userPinches += 1 }
    if !recording && !calibrating && !selfTestMode.isEmpty { aligner?.startSettle(CACurrentMediaTime(), tag: user ? "pinça \(userPinches)" : selfTestMode) }
  }
  func selectZoom(_ value: Double) {
    renderer.tapStart(z: zoomFactorRaw, dz: zoomDriver.digital)   // toque: a tela mostra o quadro como ele é (zoom de edição, sem adivinhação)
    gestureMode = 0
    recenterFocus("zoom")
    let toUltra = value <= 0.51
    ultraLock = toUltra; UserDefaults.standard.set(toUltra, forKey: "ultraLock")
    queue.async {
      if let cam = self.device {
        // destrava ANTES de subir (pra cruzar as lentes); voltando pra 0,5 trava quando a ultra assumir (observador acima)
        if !toUltra { self.applyLensLock(cam, leaving: true) }
      }
      DispatchQueue.main.async {
        let sp = Self.zoomSpeeds[max(0, min(2, self.zoomSpeed))]
        self.renderer.expectTap(raw: value * Double(self.base))
        let dur = self.zoomDriver.glide(to: CGFloat(value) * self.base, seconds: sp.seconds, floor: sp.floor)
        self.contentModeUntil = CACurrentMediaTime() + dur + 0.7   // pinça logo depois do toque: continua "quadro como é"
        self.zoomDriver.leaveDigital(toRaw: value * Double(self.base), dur: dur)
        self.holdFocus(dur + 0.15)
        let tag = self.selfTestMode
        DispatchQueue.main.asyncAfter(deadline: .now() + dur) { if !self.recording && !self.calibrating && !tag.isEmpty { self.aligner?.startSettle(CACurrentMediaTime(), tag: tag) } }
      }
    }
  }

  // ---- TESTE DO ZOOM (v3): mede de 0,3 s ANTES do zoom parar até 2 s depois, contra o quadro final (zoom relativo +
  // deslizamento + correção da estabilização da tela). Cliques EXATOS nas fronteiras do iPhone (1× = troca 0,5→1, 2× = modo
  // 48 MP do sensor, 5× = tele) × logo antes (1,97×), e no fim 3 pinças feitas pelo filmmaker. Ideal: "volta" ≈ 0.
  private var userPinches = 0
  private var selfTestGen = 0
  private var selfTestEnd: (() -> Void)?
  func finishSelfTest() { let f = selfTestEnd; selfTestEnd = nil; f?() }
  func runZoomSelfTest() {
    guard selfTest.isEmpty, ready, !recording else { return }
    let wasUltra = ultraLock, startZoom = zoom
    selfTestResults = [:]; userPinches = 0; selfTestGen += 1
    let gen = selfTestGen
    var steps: [(Double, () -> Void)] = []
    func say(_ t: String) { steps.append((0, { self.selfTest = t })) }
    func wait(_ s: Double) { steps.append((s, {})) }
    func tap(_ from: Double, _ to: Double) {
      steps.append((0, { self.selfTestMode = String(format: "clique %.2f→%.2f", from, to); self.selectZoom(to) })); wait(3.4)
    }
    selfTestEnd = {
      self.selfTestMode = ""
      let r = self.selfTestResults
      let txt = r.keys.sorted().map { k in String(format: "%@ %.2f%%", k, (r[k]!.max() ?? 0) * 100) }.joined(separator: " · ")
      Diag.step("zoom-selftest", ["volta_por_passo": txt])
      self.selfTest = "Pronto — obrigado! Resultado enviado."
      self.selectZoom(wasUltra ? 0.5 : startZoom)
      DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.selfTest = "" }
    }
    say("Teste do zoom: celular PARADO e apoiado, apontado pra uma cena com detalhes…")
    steps.append((0, {
      self.queue.async {
        guard let c = self.device else { return }
        let f = c.activeFormat
        Diag.step("zoom-selftest-info", ["camera": c.deviceType.rawValue, "trocas": c.virtualDeviceSwitchOverVideoZoomFactors.map { String(format: "%.2f", $0.doubleValue) }.joined(separator: ","),
          "sensor2x": f.secondaryNativeResolutionZoomFactors.map { String(format: "%.2f", Double($0)) }.joined(separator: ","), "formato": "\(CMVideoFormatDescriptionGetDimensions(f.formatDescription).width)x\(CMVideoFormatDescriptionGetDimensions(f.formatDescription).height)",
          "base": String(format: "%.2f", Double(self.base)), "estab_tela": self.renderer.lightPreview ? "propria" : "apple"])
      }
    }))
    steps.append((0, { self.selectZoom(1) })); wait(3.0)
    say("Teste 1/2 — cliques (automático, não toque)")
    tap(1, 2); tap(2, 1); tap(1, 1.97); tap(1.97, 1); tap(1, 5); tap(5, 1); tap(1, 0.5); tap(0.5, 1)
    steps.append((0, {
      self.selfTestMode = "VOCÊ pinça"
      self.selfTest = "Teste 2/2 — AGORA VOCÊ: faça 3 zooms com a PINÇA, do jeito que dá o tremido. Solte e espere 3 s entre um e outro."
      DispatchQueue.main.asyncAfter(deadline: .now() + 45) { if self.selfTestGen == gen { self.finishSelfTest() } }   // não fez as 3: encerra sozinho
    }))
    var t = 0.0
    for (delay, action) in steps { t += delay; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: action) }
  }
  func setLensMatch(_ on: Bool) { lensMatch?.setEnabled(on); lensMatchOn = on }
  func resetLensMatch() { lensMatch?.reset(); lensMatchStatus = [:] }
  func setZoom(_ value: Double) { followZoom(value) }

  private func startTelemetry() {
    guard telemetry == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .seconds(1))
    timer.setEventHandler { [weak self] in
      guard let self, let cam = self.device, self.session.isRunning else { return }
      let seconds = CMTimeGetSeconds(cam.exposureDuration), position = (Double(cam.lensPosition) * 1000).rounded() / 1000
      let iso = Double(cam.iso).rounded(), shutter = (1 / max(0.000001, seconds)).rounded(), bias = (Double(cam.exposureTargetBias) * 100).rounded() / 100
      var temp = self.temperature, tint = self.tint
      _ = CowboyObjC.catching {
        var g = cam.deviceWhiteBalanceGains; let mx = cam.maxWhiteBalanceGain
        guard g.redGain.isFinite, g.greenGain.isFinite, g.blueGain.isFinite, mx >= 1 else { return }
        g.redGain = max(1, min(mx, g.redGain)); g.greenGain = max(1, min(mx, g.greenGain)); g.blueGain = max(1, min(mx, g.blueGain))
        let v = cam.temperatureAndTintValues(for: g)
        temp = (Double(v.temperature) / 10).rounded() * 10; tint = Double(v.tint).rounded()
      }
      let actual = self.videoOut.connection(with: .video)?.activeVideoStabilizationMode ?? .off
      // 0.16.0: só avisa a tela do que mudou
      self.publish {
        self.put(\.iso, iso); self.put(\.shutter, shutter); self.put(\.lensPosition, position); self.put(\.exposureBias, bias)
        self.put(\.temperature, temp); self.put(\.tint, tint); self.put(\.activeMode, actual)
      }
      self.everySecond(cam, iso: iso, exposure: seconds, temp: temp, tint: tint, focus: position)
    }
    telemetry = timer; timer.resume()
  }
  private func put<T: Equatable>(_ k: ReferenceWritableKeyPath<NativeCamera, T>, _ v: T) { if self[keyPath: k] != v { self[keyPath: k] = v } }
  /// 1×/s na `queue`: linha do relatório da câmera + vigia (câmera que parou de mandar quadro, calor no limite)
  private func everySecond(_ cam: AVCaptureDevice, iso: Double, exposure: Double, temp: Double, tint: Double, focus: Double) {
    let at = clockNow, zoom = Double(cam.videoZoomFactor / base), st = DeviceStatus.shared, heat = DeviceStatus.heatNow
    let type = cam.activePrimaryConstituent?.deviceType ?? cam.deviceType
    let lens = type == .builtInUltraWideCamera ? "ultra" : type == .builtInTelephotoCamera ? "tele" : cam.position == .front ? "frontal" : "principal"
    dataQueue.async {
      let a = self.meterModel.second()
      guard let w = self.writer, self.window.stopAt == nil else { self.hotSince = nil; return }
      if let log = self.camLog, let v0 = w.firstVideoPTS {
        log.add(CamLog.line(t: max(0, at - v0), iso: iso, exposure: exposure, wb: temp, tint: tint, lens: lens, zoom: zoom, focus: focus, heat: heat, pressure: self.pressureLevel,
          battery: st.battery, freeGB: Double(st.freeBytes) / 1e9, drops: w.dropped + (self.recStart == nil ? 0 : self.capDrop - self.capDropBase), rms: a.rms, peak: a.peak))
      }
      let now = CACurrentMediaTime()
      // calor: o degrau depois do crítico é o iPhone DESLIGAR a câmera. 20 s no crítico → larga o mestre pra salvar a tomada
      if self.pressureLevel >= 3 { if let h = self.hotSince { if now - h > 20 { self.dropMaster("o iPhone chegou no limite do calor") } } else { self.hotSince = now } } else { self.hotSince = nil }
      if now - self.frameAt > 4 {
        Diag.step("camera-parada", ["s": String(format: "%.1f", now - self.frameAt), "calor": Self.thermalName(), "pressao": self.pressureLevel])
        self.publish { self.ready = false }   // idem: só volta a gravar com a câmera ligada de novo
        self.breakTake("a câmera parou de mandar imagem", resume: true)
        self.queue.async {
          guard self.wanted, !self.session.isInterrupted else { return }
          self.session.stopRunning(); self.session.startRunning(); self.noteClock()
          let on = self.session.isRunning
          self.publish { self.ready = on; self.tryResume() }
          if !on { self.retryRunning(0) }
        }
      }
    }
  }
  func lockColor(_ locked: Bool) {
    control { cam in
      if locked {
        if cam.isExposureModeSupported(.locked) { cam.exposureMode = .locked }
        if cam.isWhiteBalanceModeSupported(.locked) { cam.whiteBalanceMode = .locked }
      } else {
        if cam.isExposureModeSupported(.continuousAutoExposure) { cam.exposureMode = .continuousAutoExposure }
        if cam.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { cam.whiteBalanceMode = .continuousAutoWhiteBalance }
      }
      self.publish { self.colorLocked = locked; self.manualExposure = false; self.manualWhiteBalance = false }
    }
  }
  private func control(_ action: @escaping @Sendable (AVCaptureDevice) throws -> Void) {
    queue.async {
      guard let cam = self.device, self.session.isRunning else { return }
      do { try cam.lockForConfiguration(); defer { cam.unlockForConfiguration() }; try self.guarded { try action(cam) } }
      catch { Diag.step("control-fail", ["err": error.localizedDescription]); self.publish { self.status = error.localizedDescription } }
    }
  }
  func setTorch(_ enabled: Bool) {
    control { cam in
      guard cam.hasTorch, cam.isTorchAvailable else { throw self.failure("Lanterna indisponível nesta câmera") }
      if enabled { try cam.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel) } else { cam.torchMode = .off }
      self.publish { self.torchEnabled = enabled }
    }
  }
  func setFocus(_ manual: Bool, position: Double? = nil) {
    control { cam in
      self.focusGen += 1; self.focusHeld = false
      if manual {
        guard cam.isFocusModeSupported(.locked), cam.isLockingFocusWithCustomLensPositionSupported else { throw self.failure("Foco manual indisponível nesta lente") }
        cam.setFocusModeLocked(lensPosition: Float(max(0, min(1, position ?? Double(cam.lensPosition)))), completionHandler: nil)
      } else if cam.isFocusModeSupported(.continuousAutoFocus) { cam.focusMode = .continuousAutoFocus }
      self.publish { self.manualFocus = manual; if let position { self.lensPosition = max(0, min(1, position)) } }
    }
  }
  // ponto na imagem mostrada (0–1 em x/y da tela) -> ponto do sensor
  func focusAt(normalized p0: CGPoint) {
    let angle = previewAngle, isFront = front
    // a tela mostra o quadro ESTABILIZADO = recorte do centro do campo do sensor (corte medido, ~1,12): o toque é levado pro
    // campo inteiro (0.8.1; antes o foco caía fora do toque, até ~5% perto das bordas)
    let c = max(1, min(1.4, renderer.displayCrop)) * max(1, zoomDriver.digital)
    let p = CGPoint(x: 0.5 + (p0.x - 0.5) / c, y: 0.5 + (p0.y - 0.5) / c)
    let point: CGPoint
    if isFront { point = CGPoint(x: p.y, y: p.x) }
    else {
      switch Int(angle) {
      case 0: point = p
      case 180: point = CGPoint(x: 1 - p.x, y: 1 - p.y)
      case 270: point = CGPoint(x: 1 - p.y, y: p.x)
      default: point = CGPoint(x: p.y, y: 1 - p.x)
      }
    }
    Diag.step("focus-tap", ["toque": String(format: "%.3f,%.3f", p0.x, p0.y), "sensor": String(format: "%.3f,%.3f", point.x, point.y), "corte": String(format: "%.3f", c)])
    lastFocusCause = CACurrentMediaTime()
    control { cam in
      self.focusGen += 1; self.focusHeld = false
      self.smoothFocus(cam, false, back: 3, locked: true)   // toque acha rápido como no iPhone; o suave volta quando assentar (lensFocusTick)
      // contínuo NO PONTO (segue o assunto se ele chegar perto/longe), até a cena mudar ou um zoom
      if cam.isFocusPointOfInterestSupported && cam.isFocusModeSupported(.autoFocus) {
        cam.focusPointOfInterest = point
        // FOCO NO TOQUE como na câmera do iPhone (0.9.2): UM foco já, no ponto (o foco por fase acha em ~0,1–0,3 s) e,
        // assentou, contínuo no MESMO ponto (segue o assunto) até a cena mudar ou um zoom
        self.focusGen += 1; self.focusHeld = false
        cam.focusMode = .autoFocus
        self.lensFocus = (self.focusGen, CACurrentMediaTime(), cam.lensPosition, false, "toque", "ponto", true)
        self.queue.asyncAfter(deadline: .now() + 0.04) { self.lensFocusTick() }
        self.publish { self.manualFocus = false }
      }
      if cam.isExposurePointOfInterestSupported && cam.exposureMode != .locked && cam.exposureMode != .custom {
        cam.exposurePointOfInterest = point; cam.exposureMode = .continuousAutoExposure
        // toque novo = luz medida no ponto, sem a compensação do toque anterior (o sol volta pro meio, como no iPhone)
        if cam.exposureTargetBias != 0 { cam.setExposureTargetBias(0, completionHandler: nil); self.publish { self.exposureBias = 0 } }
      }
      cam.isSubjectAreaChangeMonitoringEnabled = true
      self.pointFocused = true
    }
  }
  func setExposure(_ manual: Bool, iso: Double? = nil, shutter: Double? = nil) {
    control { cam in
      if manual {
        guard cam.isExposureModeSupported(.custom) else { throw self.failure("Exposição manual indisponível") }
        let sensitivity = Float(max(Double(cam.activeFormat.minISO), min(Double(cam.activeFormat.maxISO), iso ?? Double(cam.iso))))
        let minimum = CMTimeGetSeconds(cam.activeFormat.minExposureDuration)
        let maximum = min(CMTimeGetSeconds(cam.activeFormat.maxExposureDuration), 1 / self.selectedProfile.fps)
        let seconds = max(minimum, min(maximum, shutter.map { 1 / max(1, $0) } ?? CMTimeGetSeconds(cam.exposureDuration)))
        cam.setExposureModeCustom(duration: CMTime(seconds: seconds, preferredTimescale: 1000000000), iso: sensitivity, completionHandler: nil)
      } else if cam.isExposureModeSupported(.continuousAutoExposure) { cam.exposureMode = .continuousAutoExposure }
      self.publish {
        self.manualExposure = manual; self.colorLocked = false
        if let iso { self.iso = max(self.minISO, min(self.maxISO, iso)) }
        if let shutter { self.shutter = max(self.minShutter, min(self.maxShutter, shutter)) }
      }
    }
  }
  /// obturador de cinema pelo ângulo: 180° em 30 qps = 1/60. `nil` volta pro automático
  func setShutterAngle(_ degrees: Double?) {
    guard let degrees else { setExposure(false); return }
    setExposure(true, iso: nil, shutter: recordFPS * 360 / max(1, min(360, degrees)))
  }
  /// cadência do formato (o obturador por ângulo depende dela)
  var recordFPS: Double { Double(profileID.components(separatedBy: "@").last ?? "") ?? 30 }
  func setExposureBias(_ value: Double) {
    control { cam in
      let bias = max(Double(cam.minExposureTargetBias), min(Double(cam.maxExposureTargetBias), value))
      cam.setExposureTargetBias(Float(bias), completionHandler: nil)
      self.publish { self.exposureBias = bias }
    }
  }
  func setWhiteBalance(_ manual: Bool, temperature: Double? = nil, tint: Double? = nil) {
    control { cam in
      if manual {
        guard cam.isWhiteBalanceModeSupported(.locked) else { throw self.failure("Balanço de branco manual indisponível") }
        let current = cam.temperatureAndTintValues(for: cam.deviceWhiteBalanceGains)
        var gains = cam.deviceWhiteBalanceGains(for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(max(2000, min(10000, temperature ?? Double(current.temperature)))), tint: tint.map { Float(max(-150, min(150, $0))) } ?? current.tint))
        gains.redGain = max(1, min(cam.maxWhiteBalanceGain, gains.redGain)); gains.greenGain = max(1, min(cam.maxWhiteBalanceGain, gains.greenGain)); gains.blueGain = max(1, min(cam.maxWhiteBalanceGain, gains.blueGain))
        cam.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
      } else if cam.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { cam.whiteBalanceMode = .continuousAutoWhiteBalance }
      self.publish { self.manualWhiteBalance = manual; self.colorLocked = false; if let temperature { self.temperature = max(2000, min(10000, temperature)) }; if let tint { self.tint = tint } }
    }
  }

  // ---- gravar: direto na nuvem
  // ---- 0.16.0: relógio da câmera, tomada no ar, corte por fora e volta sozinha
  private func noteClock() { let c = session.synchronizationClock; stopLock.lock(); captureClock = c; stopLock.unlock() }   // fila `queue`
  /// "agora" no mesmo relógio que carimba quadros e som
  private var clockNow: Double {
    stopLock.lock(); let c = captureClock, h = heard; stopLock.unlock()
    let t = CMClockGetTime(c ?? CMClockGetHostTimeClock()).seconds, host = CACurrentMediaTime()
    // o relógio tem de bater com o carimbo do microfone; se não bater, vale o carimbo
    if h.host > 0, host - h.host < 2, abs(h.pts + host - h.host - t) > 0.5 { return h.pts + host - h.host }
    return t
  }
  private func notStarted(_ no: Int, _ why: String) {
    Diag.step("nao-gravou", ["por": why])
    publish {
      if self.mounting == no { self.mounting = 0 }
      guard self.takeNo == no else { return }
      self.recording = false; self.finishing = false; self.notice = "Não começou a gravar: \(why)."; self.refreshMaster()
    }
  }
  /// põe no ar a tomada já montada; PARAR pedido enquanto ela montava vale do mesmo jeito
  private func install(_ no: Int, since n: Int, told: Int, _ body: @escaping () -> Void) {
    dataQueue.async {
      if self.writer != nil { Diag.step("tomada-por-cima"); self.endTake() }   // nunca troca um gravador aberto sem fechar
      self.tailGen += 1   // o prazo do PARAR de uma tomada antiga nunca fecha esta
      self.toldBase = told
      self.curTake = no; self.window = TakeWindow(); self.marked = false; self.spaceWarned = false; self.memWarn = []; self.noBufAt = []; self.hotSince = nil; self.frameAt = CACurrentMediaTime()
      body()
      DeviceStatus.shared.setRecording(true)
      self.publish { if self.mounting == no { self.mounting = 0 } }
      self.stopLock.lock(); let asked = self.stopCount != n, at = self.stopTapAt; self.stopLock.unlock()
      if asked { Diag.step("parar-durante-inicio"); self.beginStop(at: at, immediate: false) }
    }
  }
  private func takeAudio(_ s: CMSampleBuffer) {   // fila dos quadros; `s` é cópia própria
    audioRing.add(s)
    guard let writer else { return }
    let dur = Double(CMSampleBufferGetNumSamples(s)) / (SegmentWriter.sampleRate(s) ?? 48000)
    guard window.takesAudio(CMSampleBufferGetPresentationTimeStamp(s).seconds, seconds: dur) else { return }
    proRec?.appendAudio(s); writer.appendAudio(s); liveWriter?.appendAudio(s)
  }
  /// a tomada foi cortada por fora (ligação, câmera reiniciou, gravador falhou): fecha o que há, avisa e, se der, volta a gravar
  private func breakTake(_ why: String, resume: Bool) {   // fila dos quadros
    guard writer != nil else { return }
    let asked = window.stopAt != nil, at = CameraLive.clock(elapsedMs / 1000), now = CACurrentMediaTime(), base = toldBase
    if !asked { window.stop(at: clockNow) }
    Diag.step("tomada-cortada", ["por": why, "em": at, "ja_parando": asked, "volta": resume])
    endTake()
    guard !asked else { return }
    publish {
      self.notice = "A gravação parou em \(at): \(why). O que foi filmado está salvo."
      // a pessoa tocou em PARAR enquanto esta fechava: não volta a gravar
      self.stopLock.lock(); let told = self.toldCount != base; self.stopLock.unlock()
      if resume && !told { self.resumeWant = (why, now); self.tryResume() }
    }
  }
  private func tryResume() {   // thread principal
    guard let w = resumeWant, Self.autoResume, ready, !recording, let a = lastArgs, UIApplication.shared.applicationState == .active else { return }
    let now = CACurrentMediaTime()
    guard now - w.at < 180 else { resumeWant = nil; return }
    autoResumes = autoResumes.filter { now - $0 < 60 }
    guard autoResumes.count < 3 else { resumeWant = nil; notice = "A gravação caiu 3 vezes seguidas (\(w.why)). Toque em gravar quando a câmera voltar ao normal."; return }
    autoResumes.append(now); resumeWant = nil
    Diag.step("volta-a-gravar", ["por": w.why])
    record(owner: a.owner, aspect: a.aspect, look: a.look)
    notice = "Voltou a gravar sozinho, em uma tomada nova (antes: \(w.why)). O trecho anterior está salvo."
  }
  /// memória do iPhone apertada: o mestre ProRes é o que mais pesa e sai primeiro; o arquivo principal não perde quadro
  private func memoryWarning() {   // fila dos quadros
    let now = CACurrentMediaTime()
    memWarn = memWarn.filter { now - $0 < 20 } + [now]
    if writer != nil, memWarn.filter({ now - $0 < 10 }).count >= 2 { dropMaster("o iPhone ficou sem memória") }
  }
  private func dropMaster(_ why: String) { guard let pr = proRec, pr.running else { return }; pr.abandon(why) }   // avisa pelo onStop
  private func masterStopped(_ why: String) {   // fila dos quadros
    let at = CameraLive.clock(elapsedMs / 1000)
    publish { self.master = .stopped(why); self.notice = "O mestre ProRes parou em \(at): \(why). A gravação principal segue com todos os quadros." }
  }
  private func refreshMaster() {   // thread principal
    guard !recording else { return }
    put(\.master, !masterMode ? .off : DeviceStatus.shared.freeBytes < ProResPolicy.minFreeBytes + 1_000_000_000 ? .noSpace : .ready)
  }
  /// espaço medido (2 s gravando, 20 s parado): quanto ainda cabe, aviso e parada limpa antes de o disco encher
  private func spaceChanged(_ free: Int64) {
    publish {
      let p = self.videoSize, w = Int(max(p.width, p.height)), h = Int(min(p.width, p.height)), fps = self.recordFPS
      let bps = Self.bitrates[max(0, min(Self.bitrates.count - 1, self.bitrateChoice))].bps ?? BitratePolicy.auto(width: w, height: h, fps: fps, master: self.masterMode, freeBytes: free)
      let rate = ProResPolicy.gbPerMinute(HomePC.shared.reachable ? ProResPrefs.home : ProResPrefs.away, width: w, height: h, fps: fps)
      self.live.room(BitratePolicy.minutes(freeBytes: free, bitrate: bps), self.masterMode ? max(0, Int(Double(free - ProResPolicy.minFreeBytes) / 1e9 / max(0.1, rate))) : -1)
      self.refreshMaster()
    }
    dataQueue.async {
      guard self.writer != nil, self.window.stopAt == nil else { return }
      let no = self.curTake
      if free < Self.spaceStop {
        let at = self.clockNow, mark = CameraLive.clock(self.elapsedMs / 1000)
        Diag.step("parou-sem-espaco", ["livre_mb": free / 1_000_000, "em": mark])
        self.publish { if self.takeNo == no { self.recording = false; self.finishing = true; self.notice = "A gravação parou em \(mark): o iPhone ficou sem espaço. O que foi filmado está salvo." } }
        self.beginStop(at: at, immediate: false)
      } else if free < Self.spaceWarn, !self.spaceWarned {
        self.spaceWarned = true
        DispatchQueue.global(qos: .utility).async { CloudStream.shared.relieve(pieces: false) }   // cópias que a nuvem já confirmou inteiras dão lugar à gravação
        self.publish { self.notice = String(format: "Pouco espaço: %.1f GB livres no iPhone. A gravação para sozinha, com tudo salvo, antes de encher.", Double(free) / 1e9) }
      }
    }
  }
  /// marca um instante da tomada ("boa", "errou", microfone trocado): vai junto pra galeria e pro agente da VPS
  func addMark(_ kind: String, text: String? = nil) {
    let at = clockNow
    dataQueue.async {
      guard let cid = self.recCid, let v0 = self.writer?.firstVideoPTS else { return }
      CloudStream.shared.addMark(cid, at: max(0, at - v0), kind: kind, text: text)
    }
  }
  /// qual microfone está valendo; trocou no meio da tomada = aviso e marca no ponto
  private func readMic() {
    audioQueue.async {
      let name = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? ""
      self.publish {
        guard name != self.micName else { return }
        let before = self.micName; self.micName = name
        guard !before.isEmpty, self.recording else { return }
        Diag.step("microfone-mudou", ["de": before, "para": name])
        self.addMark("microfone", text: name.isEmpty ? "sem microfone" : name)
        self.notice = name.isEmpty ? "O microfone saiu do ar. A imagem segue gravando e o som volta quando ele voltar." : "O microfone mudou para \(name)."
      }
    }
  }

  func record(owner: String, aspect: String, look: LookPreset) {
    guard !recording else { return }
    takeNo += 1; let no = takeNo
    mounting = no; lastArgs = (owner, aspect, look); resumeWant = nil
    recording = true; finishing = false; live.begin(); meterModel.beginTake()   // a tela responde no toque
    let convert = convertRec709, bitrate = Self.bitrates[max(0, min(Self.bitrates.count - 1, bitrateChoice))].bps
    let fxLive = motionBlur && !fxRender && !masterOn, fxRend = motionBlur && fxRender && !masterOn, fxDeg = blurAngle   // 0.13.8: modo mestre sem efeitos
    let mistL = Mist.level(mistLevel)
    let horizon: Double? = rotation.map { Double($0.videoRotationAngleForHorizonLevelCapture) }   // lido na thread principal
    stopLock.lock(); let myStop = stopCount, myTold = toldCount; stopLock.unlock()
    mountWhenFree {
      guard self.configured, self.session.isRunning, !self.session.isInterrupted, let cam = self.device else { self.notStarted(no, "a câmera não está ligada"); return }
      let freeNow = DeviceStatus.shared.freeBytes
      guard freeNow > Self.spaceStart else { self.notStarted(no, String(format: "o iPhone tem só %.1f GB livres. Libere espaço", Double(freeNow) / 1e9)); return }
      self.noteClock()
      do {
        _ = self.frameWarp   // prepara a GPU aqui, fora da fila dos quadros
        Diag.step("record-tap", ["codec": self.requestedCodec.rawValue, "fmt": self.selectedProfile.label, "log": self.requestedLog])
        if self.idleSlow {
          self.idleSlow = false
          let fps = self.selectedProfile.fps, d = CMTime(seconds: 1 / fps, preferredTimescale: 600000)
          _ = CowboyObjC.catching { if (try? cam.lockForConfiguration()) != nil { cam.activeVideoMinFrameDuration = d; cam.activeVideoMaxFrameDuration = d; cam.unlockForConfiguration() } }
          self.dataQueue.sync { self.recCadence = fps; self.recCadenceUntil = CACurrentMediaTime() + 1.3 }
          Diag.step("idle-rate", ["qps": fps, "por": "gravar"])
        }
        let source: SourceColor = self.requestedLog ? .appleLog : self.requestedHDR ? .hlg : .sdr
        let bakeOn = self.bake709 && !self.masterOn   // 0.13.8: modo mestre nunca converte no iPhone (a VPS faz a cópia 709)
        var bakeFn = bakeOn ? ColorMath.previewTransform(source: source, rawLog: false, look: look) : nil
        if bakeFn == nil && bakeOn && mistL != nil { bakeFn = { $0 } }   // SDR natural com névoa: o shader passa a cor igual e aplica a névoa
        let incoming = (self.videoOut.videoSettings?[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value ?? CMFormatDescriptionGetMediaSubType(cam.activeFormat.formatDescription)
        if bakeFn != nil && !LutBaker.supports(incoming) { Diag.step("bake-unsupported", ["fmt": incoming]) }
        let baker = LutBaker.supports(incoming) ? bakeFn.flatMap { LutBaker(transform: $0) } : nil
        if bakeFn != nil && baker == nil { Diag.step("bake-init-fail") }
        var (videoSettings, how) = self.writerVideoSettings(cam, bake: baker != nil)
        var compression = (videoSettings[AVVideoCompressionPropertiesKey] as? [String: Any]) ?? [:]
        let codecName = (videoSettings[AVVideoCodecKey] as? AVVideoCodecType)?.rawValue ?? (videoSettings[AVVideoCodecKey] as? String) ?? ""
        if codecName == AVVideoCodecType.hevc.rawValue || codecName == AVVideoCodecType.h264.rawValue {
          compression[AVVideoMaxKeyFrameIntervalDurationKey] = 1.0
          compression[AVVideoExpectedSourceFrameRateKey] = Int(self.selectedProfile.fps.rounded())
          compression[AVVideoAverageBitRateKey] = bitrate ?? BitratePolicy.auto(width: self.selectedProfile.width, height: self.selectedProfile.height, fps: self.selectedProfile.fps, master: self.masterOn, freeBytes: freeNow)
        }
        videoSettings[AVVideoCompressionPropertiesKey] = compression
        // AAC estéreo explícito: o "recomendado" do iPhone 16 pode ser áudio espacial (APAC/4 canais), que o MP4 fragmentado recusa
        let audioSettings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256000]
        let isFront = cam.position == .front
        let angle: Double = isFront ? 0 : (horizon ?? self.previewAngle)
        let transform = CGAffineTransform(rotationAngle: CGFloat(angle * .pi / 180))
        Diag.step("record-start", ["how": how, "fmt": self.selectedProfile.label, "log": self.requestedLog, "codec": self.requestedCodec.rawValue, "angle": angle, "video": String(String(describing: videoSettings).prefix(600))])
        var writer: SegmentWriter
        var localFile: URL?
        do { writer = try SegmentWriter.make(video: videoSettings, audio: audioSettings, transform: transform, file: nil) }
        catch {
          // o iPhone recusou o modo "direto na nuvem": grava em arquivo e sobe ao parar (não perde a tomada)
          Diag.step("writer-stream-fail", ["err": error.localizedDescription])
          let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CowboyCaptures")
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          let file = dir.appendingPathComponent(UUID().uuidString + ".mov")
          writer = try SegmentWriter.make(video: videoSettings, audio: audioSettings, transform: transform, file: file)
          localFile = file
          let why = error.localizedDescription
          self.publish { self.status = "Modo direto na nuvem recusado pelo iPhone (\(why)) — gravando no aparelho e subindo ao parar" }
        }
        Diag.step("writer-ok", ["mode": localFile == nil ? "nuvem" : "arquivo", "audio": writer.hasAudio], send: false)
        let pro = ProResPrefs.enabled ? self.makeProRes(cam, owner: owner, transform: transform, angle: horizon ?? self.previewAngle, front: cam.position == .front) : nil
        let mode = self.videoOut.connection(with: .video)?.activeVideoStabilizationMode ?? .off
        let profile = self.selectedProfile
        let colorProfile = baker != nil ? "rec709" : self.requestedLog ? "applelog" : self.requestedHDR ? "hlg" : "rec709"
        var meta = NativeCaptureMetadata(width: profile.width, height: profile.height, frameRate: profile.fps, hdr: self.requestedHDR, codec: self.requestedCodec.rawValue, lens: self.name(cam), stabilization: Self.label(mode), colorProfile: colorProfile, convertRec709: convert, captureMode: "avfoundation-stream").settings
        if baker != nil { meta["baked"] = "\(source == .appleLog ? "Apple Log" : source == .hlg ? "HLG" : "SDR") -> Rec.709\(look.neutral ? "" : " + look " + look.label) (no iPhone, 10 bits)" }
        meta["zoom"] = Double(cam.videoZoomFactor / self.base); meta["bitrate"] = bitrate ?? (compression[AVVideoAverageBitRateKey] as? Int ?? 0); meta["rotation"] = angle
        // efeitos (0.8.9): live = já no arquivo; render = a VPS aplica pelo arquivo .fx; live sem conversão no iPhone = só na tela
        meta["efeitos"] = fxRend ? "render" : fxLive ? (baker != nil ? "live" : "live-so-tela") : "off"
        if fxLive || fxRend { meta["desfoque"] = "\(fxDeg)°" }
        if let mistL { meta["nevoa"] = baker != nil ? mistL.label : mistL.label + " (só na tela: arquivo em Log)" }
        let mistFile: (sigma: Float, amount: Float)? = baker != nil ? mistL.map { (Float($0.sigma), Float($0.amount)) } : nil
        let lookBody: Any = look.neutral ? NSNull() : ["id": look.id, "p": look.p]
        let body: [String: Any] = ["label": self.name(cam), "mime": "video/mp4", "settings": meta, "stabilization": ["enabled": false], "facing": isFront ? "user" : "environment",
          "convert": (colorProfile != "rec709" && convert) ? "keep" : "none", "aspect": aspect, "look": lookBody, "recorded_at": ISO8601DateFormatter().string(from: Date())]
        let f = DateFormatter(); f.locale = Locale(identifier: "pt_BR"); f.timeZone = TimeZone(identifier: "America/Sao_Paulo"); f.dateFormat = "dd/MM HH:mm"
        pro?.onStop = { [weak self] why in self?.masterStopped(why) }
        if let localFile {
          do { try JSONEncoder().encode(owner).write(to: localFile.appendingPathExtension("owner"), options: .atomic) } catch { pro?.abandon("a gravação não começou"); throw error }
          let m = NativeCaptureMetadata(width: profile.width, height: profile.height, frameRate: profile.fps, hdr: self.requestedHDR, codec: self.requestedCodec.rawValue, lens: self.name(cam), stabilization: Self.label(mode), colorProfile: colorProfile, convertRec709: convert, captureMode: "avfoundation-file")
          try? JSONEncoder().encode(m).write(to: localFile.appendingPathExtension("capture"), options: .atomic)
          self.install(no, since: myStop, told: myTold) {
            let pre = self.audioRing.snapshot(); writer.preload(pre); pro?.preload(pre)   // o som de antes do toque
            self.proRec = pro; self.camLog = nil
            self.recBaker = baker; self.recMist = mistFile
            self.fileBlur = fxLive && baker != nil; self.fxLogOn = false; self.fxBuffer = ""; self.fxLines = 0; self.lastFileFrame = nil; self.fileXF = nil; self.writerStall = 0
            RecGate.begin(nil, strict: self.masterOn); self.pressureMax = self.pressureLevel; self.capDiagN = 0
            self.writer = writer; self.recCid = nil; self.recOwner = owner; self.recStart = nil; self.recAngle = angle; self.recFront = isFront; self.thumbDone = false; self.gyro = nil; self.elapsedMs = 0
            self.beginFileLead()
            self.publish { self.takeCid = nil; if pro != nil { self.master = .recording } }
          }
          return
        }
        let cid = CloudStream.shared.begin(owner: owner, title: "iPhone \(f.string(from: Date()))", body: body)
        pro?.streamCid = cid
        if !look.neutral && baker == nil {
          let text = ColorMath.cubeText(title: "Cowboy \(look.label)") { ColorMath.grade($0, look.p) }
          CloudStream.shared.side(cid, kind: "cube", data: Data(text.utf8))
        }
        let gyro = GyroLog(url: CloudStream.shared.sideFile(cid, kind: "gcsv"), lens: self.name(cam))
        let report = CamLog(url: CloudStream.shared.sideFile(cid, kind: "cam"))
        writer.onSegment = { [weak self, unowned writer] data in
          guard let self else { return }
          CloudStream.shared.push(cid, data, durationMs: self.elapsedMs, seconds: writer.segSeconds)
        }
        var liveW: SegmentWriter?
        let uplink = IGLiveUplink.take()
        if let uplink {
          let w0 = max(2, profile.width), h0 = max(2, profile.height)
          let short = max(2, Int((1280.0 * Double(min(w0, h0)) / Double(max(w0, h0)) / 2).rounded()) * 2)
          let (lw, lh) = w0 >= h0 ? (1280, short) : (short, 1280)
          let lv: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: lw, AVVideoHeightKey: lh, AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_500_000, AVVideoMaxKeyFrameIntervalDurationKey: 1.0, AVVideoExpectedSourceFrameRateKey: 30, AVVideoAllowFrameReorderingKey: false, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel] as [String: Any]]
          let la: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128000]
          do {
            let w = try SegmentWriter.make(video: lv, audio: la, transform: transform, file: nil)
            w.onSegment = { uplink.push($0) }
            liveW = w
            Diag.step("ig-live-writer", ["w": lw, "h": lh, "bake": baker != nil])
          } catch { Diag.step("ig-live-writer-fail", ["err": error.localizedDescription]); uplink.close() }
        }
        self.install(no, since: myStop, told: myTold) {
          // o som de antes do toque: a imagem começa com o quadro que a estabilização ainda estava segurando
          let pre = self.audioRing.snapshot(); writer.preload(pre); pro?.preload(pre); liveW?.preload(pre)
          self.proRec = pro; self.camLog = report
          self.liveWriter = liveW; self.liveUplink = liveW == nil ? nil : uplink; self.liveLastPTS = 0
          if liveW != nil { self.publish { self.onLiveStarted?() } }
          self.recBaker = baker; self.recMist = mistFile
          self.fileBlur = fxLive && baker != nil; self.fxLogOn = fxRend; self.fxBuffer = ""; self.fxLines = 0; self.lastFileFrame = nil; self.fileXF = nil; self.writerStall = 0
          self.writer = writer; self.recCid = cid; self.recStart = nil; self.recAngle = angle; self.recFront = isFront; self.thumbDone = false; self.gyro = gyro; self.elapsedMs = 0
          RecGate.begin(cid, strict: self.masterOn); self.pressureMax = self.pressureLevel; self.capDiagN = 0
          MotionHub.shared.attach(gyro)
          self.beginFileLead()
          self.publish { self.takeCid = cid; if pro != nil { self.master = .recording } }
        }
      } catch {
        Diag.step("record-fail", ["err": error.localizedDescription])
        self.notStarted(no, error.localizedDescription)
      }
    }
  }
  /// Mestre ProRes Log extra: sabor pela rede (casa = PC no Wi-Fi → LT; fora = VPS → HQ). Qualquer recusa só desliga o
  /// mestre desta tomada — a gravação de sempre segue igual.
  private func makeProRes(_ cam: AVCaptureDevice, owner: String, transform: CGAffineTransform, angle: Double, front: Bool) -> ProResRecorder? {
    let home = HomePC.shared.reachable
    let flavor = home ? ProResPrefs.home : ProResPrefs.away
    var movCodecs: [AVVideoCodecType] = []
    _ = CowboyObjC.catching { movCodecs = self.videoOut.availableVideoCodecTypesForAssetWriter(writingTo: .mov) }
    let codec = AVVideoCodecType(rawValue: flavor.rawValue)
    guard movCodecs.contains(codec) else {
      Diag.step("prores-indisponivel", ["sabor": flavor.label, "codecs": movCodecs.map { $0.rawValue }.joined(separator: ",")])
      publish { self.master = .stopped("indisponível neste formato"); self.notice = "ProRes \(flavor.label) indisponível neste formato. Gravando só o arquivo principal." }
      return nil
    }
    let free = DeviceStatus.shared.freeBytes
    guard free >= ProResPolicy.minFreeBytes else {
      Diag.step("prores-sem-espaco", ["livre_gb": Double(free) / 1e9])
      publish { self.master = .noSpace; self.notice = String(format: "Sem mestre ProRes nesta tomada: %.1f GB livres no iPhone (precisa de 5). O arquivo principal grava normal.", Double(free) / 1e9) }
      return nil
    }
    let d = CMVideoFormatDescriptionGetDimensions(cam.activeFormat.formatDescription)
    var mv: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: Int(d.width), AVVideoHeightKey: Int(d.height)]
    var rec: [String: Any]?
    if CowboyObjC.catching({ rec = self.videoOut.recommendedVideoSettings(forVideoCodecType: codec, assetWriterOutputFileType: .mov) }) == nil, let rec, rec[AVVideoWidthKey] != nil,
      (rec[AVVideoCodecKey] as? AVVideoCodecType) == codec || (rec[AVVideoCodecKey] as? String) == codec.rawValue { mv = rec }
    let pcm: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24,
      AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
    let fps = selectedProfile.fps
    let f = DateFormatter(); f.locale = Locale(identifier: "pt_BR"); f.timeZone = TimeZone(identifier: "America/Sao_Paulo"); f.dateFormat = "dd/MM HH:mm"
    do {
      let r = try ProResRecorder(owner: owner, flavor: flavor, home: home, video: mv, audio: pcm, transform: transform, fps: fps, width: Int(d.width), height: Int(d.height),
        rotation: front ? 0 : angle, title: "iPhone \(f.string(from: Date())) · ProRes", queue: dataQueue)
      let mins = Double(free - ProResPolicy.minFreeBytes) / 1e9 / max(0.1, ProResPolicy.gbPerMinute(flavor, width: Int(d.width), height: Int(d.height), fps: ProResPolicy.masterFPS(fps)))
      publish { self.status = String(format: "Mestre ProRes %@: cabe ~%.0f min no iPhone (%.0f GB livres)", flavor.label, max(0, mins), Double(free) / 1e9) }
      Diag.step("prores-start", ["min_cabem": String(format: "%.1f", mins), "sabor": flavor.label, "destino": home ? "pc" : "vps", "fmt": "\(d.width)x\(d.height)", "qps_mestre": ProResPolicy.masterFPS(fps), "livre_gb": Double(free) / 1e9, "video": String(String(describing: mv).prefix(300))])
      return r
    } catch {
      Diag.step("prores-writer-fail", ["err": error.localizedDescription, "sabor": flavor.label])
      let why = error.localizedDescription
      publish { self.master = .stopped(why); self.notice = "O iPhone recusou o ProRes (\(why)). Gravando só o arquivo principal." }
      return nil
    }
  }
  // Configuração do codificador. 0.5.1 travava aqui: recommendedVideoSettings LANÇA exceção (NSException) em alguns
  // formatos do iPhone 16 Pro (medido: AVFCapture dentro de record, 07/10). Agora: codec que o escritor aceita, recomendado
  // protegido (mp4, depois mov) e, se o iPhone recusar os dois, configuração montada à mão pelo formato ativo.
  private func writerVideoSettings(_ cam: AVCaptureDevice, bake: Bool = false) -> ([String: Any], String) {
    var codecs: [AVVideoCodecType] = []
    _ = CowboyObjC.catching { codecs = self.videoOut.availableVideoCodecTypesForAssetWriter(writingTo: .mp4) }
    // HEVC/H.264 sempre: o "recomendado" do iPhone em Apple Log é ProRes 422 HQ (apch, 760 Mb/s — medido 07/10), que não
    // sobe ao vivo e não aceita quadro-chave por segundo. O codificador HEVC 10 bits aceita os quadros Log do mesmo jeito.
    let codec: AVVideoCodecType = requestedCodec == .h264 ? .h264 : .hevc
    if codecs.contains(codec) && !bake {
      for type in [AVFileType.mp4, .mov] {
        var got: [String: Any]?
        let ex = CowboyObjC.catching { got = self.videoOut.recommendedVideoSettings(forVideoCodecType: codec, assetWriterOutputFileType: type) }
        if let ex { Diag.step("recommended-fail", ["type": type.rawValue, "codec": codec.rawValue, "err": ex]) }
        if ex == nil, let got, got[AVVideoWidthKey] != nil, (got[AVVideoCodecKey] as? AVVideoCodecType) == codec || (got[AVVideoCodecKey] as? String) == codec.rawValue {
          return (got, "recomendado-" + (type == .mp4 ? "mp4" : "mov"))
        }
      }
    } else { Diag.step("codec-manual", ["codecs": codecs.map { $0.rawValue }.joined(separator: ",")], send: true) }
    let d = CMVideoFormatDescriptionGetDimensions(cam.activeFormat.formatDescription)
    let w = Int(d.width), h = Int(d.height), fps = selectedProfile.fps
    let bitrate = max(8_000_000, min(100_000_000, Int(Double(w * h) * fps * 0.12)))
    var compression: [String: Any] = [AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: Int(fps.rounded())]
    if codec == .hevc { compression[AVVideoProfileLevelKey] = (requestedLog || requestedHDR || bake) ? (kVTProfileLevel_HEVC_Main10_AutoLevel as String) : (kVTProfileLevel_HEVC_Main_AutoLevel as String) }
    else { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
    var settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: w, AVVideoHeightKey: h, AVVideoCompressionPropertiesKey: compression]
    if requestedHDR && !bake {
      settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
    } else if !requestedLog || bake {
      settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
    }   // Apple Log: a etiqueta de cor vem dos próprios quadros (o escritor copia)
    return (settings, bake ? "manual-709" : "manual")
  }
  private func beginFileLead() {   // fila dos quadros
    fileLast = nil; fileUnder = nil; fileNotes = []; frameWarp?.resetCounters(); fileLead.reset(on: frameWarp != nil)
  }
  // o quadro como vai pro arquivo: na troca de lente, no mesmo enquadramento (posição e tamanho seguem sem degrau)
  private func fileFrame(_ sample: CMSampleBuffer) -> CMSampleBuffer {
    guard let warp = frameWarp, let pb = CMSampleBufferGetImageBuffer(sample) else { return sample }
    let p = CMSampleBufferGetPresentationTimeStamp(sample).seconds, sid = LensID.of(pb), prev = fileLast
    let name = LensID.name(pb), rank = PreviewRenderer.lensRank(name) ?? (prev?.sid == sid ? prev?.rank : nil)
    let ct = p + ZoomLead.contentLag, z = zoomDriver.zoomSet(until: ct) ?? Double(device?.videoZoomFactor ?? 1)
    let out = fileLead.frame(t: ct, sid: sid, rank: rank, prevRank: prev.flatMap { $0.sid != sid ? $0.rank : nil }, zoom: z,
      floor: name == "tele" ? renderer.teleSwitchRaw : (name == "wide" ? renderer.wideSwitchRaw : 0)) { guess, known in
      guard let old = prev?.pixel, let a = ZoomImage.thumb(old), let b = ZoomImage.thumb(pb) else { return nil }
      return LensJump.measure(ref: a, img: b, guess: guess, known: known)
    }
    if let n = out.note { fileUnder = prev?.pixel; if fileNotes.count < 24 { fileNotes.append(n) } }
    if out.under == nil && out.note == nil { fileUnder = nil }
    fileLast = (fileLead.wantsKeep(p, late: CACurrentMediaTime() - p) ? pb : nil, sid, rank)
    if out.g.isIdentity { return sample }
    return warp.warp(sample, g: out.g, old: fileUnder, under: out.under) ?? sample
  }
  /// PARAR: a tela responde na hora; o arquivo fecha quando chega o quadro do instante do toque. `now` = sem esperar (app saindo da tela)
  func stopRecording(now immediate: Bool = false) {
    let at = clockNow
    stopLock.lock(); stopCount += 1; if !immediate { toldCount += 1 }; stopTapAt = at; stopLock.unlock()
    // ligação atendida tira o app da tela: o pedido de voltar a gravar continua valendo (até 3 min)
    publish { if !immediate { self.resumeWant = nil }; if self.recording { self.recording = false; self.finishing = true } }
    dataQueue.async { self.beginStop(at: at, immediate: immediate) }
  }
  private func beginStop(at t: Double, immediate: Bool) {   // fila dos quadros
    guard writer != nil else { publish { if !self.recording, self.mounting == 0 { self.finishing = false } }; return }
    window.stop(at: t)
    if immediate { endTake(); return }
    // prazo: se a câmera parar de mandar quadro, a tomada fecha com o que chegou
    tailGen += 1; let g = tailGen, lag = lastVideoPTS.map { max(0, clockNow - $0) } ?? 0
    dataQueue.asyncAfter(deadline: .now() + min(3.5, max(0.4, lag + 1))) {
      guard self.tailGen == g, self.writer != nil else { return }
      Diag.step("parar-prazo", ["atraso_s": String(format: "%.2f", lag)])
      self.endTake()
    }
  }
  /// fecha a tomada: tira os gravadores do ar, grava os acompanhantes e solta quem esperava (tomada nova, troca de câmera)
  private func endTake() {   // fila dos quadros
    guard let writer else { return }
    self.writer = nil; tailGen += 1
    writer.settle()
    let no = curTake, began = recStart != nil, tail = window.stopAt.map { max(0, clockNow - $0) } ?? 0
    let capD = began ? capDrop - capDropBase : 0, capL = began ? capLate - capLateBase : 0, capB = began ? capNoBuf - capNoBufBase : 0, pMax = pressureMax
    let report = camLog; camLog = nil
    defer {
      RecGate.end(); DeviceStatus.shared.setRecording(false)
      let next = afterTail; afterTail = []; next.forEach { $0() }
    }
    if let pr = proRec { proRec = nil; pr.finish() }
    applyIdleRate()
    if let b = recBaker, b.failures > 0 { Diag.step("bake-failures", ["n": b.failures, "err": b.lastError]) }
    recBaker = nil
    if let w = frameWarp, w.done + w.failures > 0 || !fileNotes.isEmpty {
      Diag.step("arquivo-troca-lente", ["quadros": w.done, "falhas": w.failures, "erro": w.lastError, "ms_max": String(format: "%.1f", w.worstMs), "trocas": fileNotes.joined(separator: " ;; ")])
    }
    fileLead.reset(on: false); fileLast = nil; fileUnder = nil; fileNotes = []
    let fx = fxBuffer, fxN = fxLines
    fxBuffer = ""; fxLines = 0; fileBlur = false; fxLogOn = false; lastFileFrame = nil; fileXF = nil
    publish { if self.takeNo == no { self.recording = false; self.finishing = true } }
    if let file = writer.fileURL {
      let owner = recOwner; recOwner = nil
      writer.finish { ok in
        Diag.step("stop-file", ["ok": ok])
        self.publish {
          if self.takeNo == no { self.finishing = false; self.refreshMaster() }
          if ok { self.onSaved?(file, owner) } else { self.recoverableFile = file; self.notice = "A gravação terminou com erro. O arquivo está guardado no iPhone." }
        }
      }
      return
    }
    guard let cid = recCid else { publish { if self.takeNo == no { self.finishing = false } }; return }
    recCid = nil
    if let lw = liveWriter { let up = liveUplink; liveWriter = nil; liveUplink = nil; lw.finish { _ in up?.close() } }
    publish { self.onStreamTake?(cid) }
    let gyro = self.gyro; self.gyro = nil; MotionHub.shared.attach(nil)
    let dropped = writer.dropped, shown = elapsedMs
    // duração de verdade: do 1º ao último quadro, mais o tempo do último na tela
    let frame = recStart == nil ? 0 : 1 / max(1, selectedProfile.fps)
    let duration = writer.firstVideoPTS.flatMap { a in writer.lastVideoPTS.map { Int((($0 - a + frame) * 1000).rounded()) } } ?? shown
    if !fx.isEmpty { CloudStream.shared.side(cid, kind: "fx", data: Data(fx.utf8)); Diag.step("fx-file", ["linhas": fxN]) }
    if let meta = spaceMeta?() {
      var space = meta; space["camera"] = lensName; space["source"] = "ios-native"; space["fov_long_deg"] = fieldOfView; space["dropped_frames"] = dropped + capD
      if let data = try? JSONSerialization.data(withJSONObject: space) { CloudStream.shared.side(cid, kind: "space", data: data) }
    }
    let closed: @Sendable (Bool) -> Void = { ok in
      gyro?.close(); report?.close()
      if (gyro?.lines ?? 0) == 0 { try? FileManager.default.removeItem(at: CloudStream.shared.sideFile(cid, kind: "gcsv")) }
      CloudStream.shared.close(cid, durationMs: duration, a0: writer.firstAudioPTS, v0: writer.firstVideoPTS)
      var audioOver = 0
      if let a = writer.firstAudioPTS, let v = writer.lastVideoPTS { let end: Double = a + Double(writer.aSamples) / 48000; audioOver = Int((end - v - frame) * 1000) }
      // em partes: um dicionário só, deste tamanho, o compilador não resolve
      var d: [String: Any] = ["ok": ok, "ms": duration, "dropped": dropped, "camera_drop": capD, "cam_atrasado": capL, "cam_sem_buffer": capB, "pressao_max": pMax]
      d["pedacos"] = writer.segs; d["mb"] = writer.segBytes / 1_000_000; d["v"] = writer.vOK; d["a"] = writer.aOK; d["a_fora"] = writer.aSkip
      d["a_buracos"] = writer.aGapFills; d["a_buracos_s"] = String(format: "%.2f", writer.aGapSec); d["a_mudo"] = writer.aMuteFills
      d["a_convertido"] = writer.aReformat; d["a_repetido"] = writer.aOverlap; d["pre_rolo"] = writer.aPreRoll; d["som_sobra_ms"] = audioOver
      d["cauda_ms"] = Int(tail * 1000); d["esperas"] = writer.waits; d["fila_quadros"] = writer.heldMax; d["status"] = writer.statusCode
      Diag.step("stop-stream", d)
      self.publish {
        if self.takeNo == no { self.finishing = false; self.refreshMaster() }
        if !ok && writer.segs > 0 { self.notice = "A gravação terminou com erro. O que foi filmado até ali está salvo." }
      }
    }
    writer.finish(closed)
  }
  /// retrato do momento pro assistente da VPS (thread principal); a fila de envio entra depois, fora daqui
  func liveState() -> [String: Any] {
    let st = DeviceStatus.shared, a = meterModel.now, busy = recording || finishing
    var d: [String: Any] = ["state": recording ? "recording" : finishing ? "finishing" : resumeWant != nil ? "interrupted" : ready ? "ready" : "closed"]
    if busy, let c = takeCid { d["take"] = c }
    d["elapsed"] = busy ? live.seconds : 0; d["drops"] = busy ? live.dropped : 0
    d["fps"] = selectedProfile.fps; d["w"] = selectedProfile.width; d["h"] = selectedProfile.height
    d["codec"] = (codec == "hvc1" ? "HEVC" : codec == "avc1" ? "H.264" : codec) + (logEnabled ? " Log" : hdrEnabled ? " HDR" : "")
    d["heat"] = st.heat; d["pressure"] = pressureLevel; d["charging"] = st.charging; d["lowPower"] = st.lowPower
    if st.battery >= 0 { d["bat"] = Double(st.battery) / 100 }
    if st.freeGB > 0 { d["freeGB"] = (Double(st.freeGB) * 10).rounded() / 10 }
    if live.minutesLeft >= 0 { d["minutesLeft"] = live.minutesLeft }
    d["net"] = st.net == .none ? "none" : st.net == .wifi ? "wifi" : "cell"
    let word: String
    switch master { case .off: word = "desligado"; case .ready: word = "pronto"; case .noSpace: word = "sem espaço"; case .recording: word = "gravando"; case .stopped: word = "parou" }
    d["prores"] = ["on": master.on, "state": word, "flavor": ProResPrefs.away == .hq ? "HQ" : ProResPrefs.away.label, "pendingGB": (ProResUploader.shared.pendingGB * 10).rounded() / 10] as [String: Any]
    if ready || busy { d["audio"] = ["rms": Double(a.rms), "peak": Double(a.peak), "route": micName, "clips": a.clips] as [String: Any] }
    return d
  }
  func close(_ completion: (@Sendable () -> Void)? = nil) {
    let gone = UIApplication.shared.applicationState == .background
    if gone && recording { notice = "A gravação parou em \(live.clock): o app saiu da tela. O que foi filmado está salvo." }
    stopRecording(now: gone)
    queue.async { self.wanted = false }
    whenFree {
      // abriram a câmera de novo enquanto a última tomada fechava: fica ligada
      guard !self.wanted else { self.publish { completion?() }; return }
      self.telemetry?.cancel(); self.telemetry = nil
      if self.session.isRunning { self.session.stopRunning() }
      self.publish { self.ready = false; completion?() }
    }
  }

  // ---- garimpo dos dados por quadro (só diagnóstico, 1× por abertura): procura um valor de zoom/recorte que o iPhone
  // anexe a cada quadro — se existir, a prévia estabilizada passa a saber o zoom EXATO de cada quadro até no escuro
  private var metaScout = 0, metaScoutStab = 0, metaZoomLogs = 8, metaLastZoom = 0.0   // garimpo encerrado (0.7.8)
  static func flatMeta(_ sample: CMSampleBuffer, numbersOnly: Bool) -> String {
    var out: [String] = []
    func walk(_ prefix: String, _ v: Any) {
      if let d = v as? [String: Any] { for (k, x) in d.sorted(by: { $0.key < $1.key }) { walk(prefix.isEmpty ? k : prefix + "." + k, x) } }
      else if let n = v as? NSNumber { out.append(prefix + "=" + n.stringValue) }
      else if !numbersOnly {
        if let t = v as? String { out.append(prefix + "=" + String(t.prefix(40))) }
        else if let d = v as? Data { out.append(prefix + "=<\(d.count)B>") }
        else if let a = v as? [Any] { out.append(prefix + "=[\(a.count)]") }
        else { out.append(prefix + "=?") }
      }
    }
    if let a = CMCopyDictionaryOfAttachments(allocator: nil, target: sample, attachmentMode: kCMAttachmentMode_ShouldPropagate) as? [String: Any] { walk("sb", a) }
    if let a = CMCopyDictionaryOfAttachments(allocator: nil, target: sample, attachmentMode: kCMAttachmentMode_ShouldNotPropagate) as? [String: Any] { walk("sbn", a) }
    if let pb = CMSampleBufferGetImageBuffer(sample), let a = CVBufferCopyAttachments(pb, .shouldPropagate) as? [String: Any] { walk("pb", a) }
    return String(out.joined(separator: " ").prefix(3800))
  }
  private func scoutMeta(_ sample: CMSampleBuffer, fast: Bool) {
    if !fast { if metaScoutStab > 0 { metaScoutStab -= 1; Diag.step("frame-meta", ["saida": "estabilizada", "meta": Self.flatMeta(sample, numbersOnly: false)]) }; return }
    let z = Double(device?.videoZoomFactor ?? 0)
    let moving = abs(z - metaLastZoom) > 1e-4; metaLastZoom = z
    if metaScout > 0 { metaScout -= 1; Diag.step("frame-meta", ["saida": "rapida", "z": String(format: "%.4f", z), "meta": Self.flatMeta(sample, numbersOnly: false)]) }
    else if moving && metaZoomLogs < 8 {
      metaZoomLogs += 1
      Diag.step("frame-meta-zoom", ["z": String(format: "%.4f", z), "pts": String(format: "%.4f", CMSampleBufferGetPresentationTimeStamp(sample).seconds),
        "agora": String(format: "%.4f", CACurrentMediaTime()), "meta": Self.flatMeta(sample, numbersOnly: true)])
    }
  }

  // ---- quadros
  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    if output === fastOut {
      let t = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
      zoomDriver.frameTick(t)   // pinça: um passo de zoom por quadro capturado
      if metaScout > 0 || metaZoomLogs < 8 { scoutMeta(sampleBuffer, fast: true) }
      if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) { renderer.pushFast(pb, pts: t) }
      return
    }
    if output === audioOut {   // fila do som
      meter(sampleBuffer)
      let clean = masterOn ? nil : noise.process(sampleBuffer)   // modo mestre: áudio cru (0.13.8); senão roda sempre
      let own = SegmentWriter.copyAudio(clean ?? sampleBuffer)   // cópia própria: nunca segura a memória da câmera
      let end = CMSampleBufferGetPresentationTimeStamp(own).seconds + Double(CMSampleBufferGetNumSamples(own)) / (SegmentWriter.sampleRate(own) ?? 48000)
      stopLock.lock(); heard = (end, CACurrentMediaTime()); stopLock.unlock()
      dataQueue.async { self.takeAudio(own) }
      return
    }
    let pixel = CMSampleBufferGetImageBuffer(sampleBuffer)
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    let prevVideoPTS = lastVideoPTS; lastVideoPTS = pts.seconds; frameAt = CACurrentMediaTime()
    let inTake = writer != nil && window.takesVideo(pts.seconds)   // depois do PARAR ainda entram os quadros de ANTES do toque
    // estava a 30 qps parada (aparelho quente): o arquivo só começa com os quadros já na cadência do formato
    var cadenceWait = false
    if let writer, inTake, !writer.started, let want = recCadence {
      if pts.seconds - (prevVideoPTS ?? 0) > 1.5 / want && CACurrentMediaTime() < recCadenceUntil { cadenceWait = true } else { recCadence = nil }
    }
    // 0.13.5 — GRAVAÇÃO BLINDADA: sem conversão no iPhone, o mestre ProRes e o arquivo recebem o quadro ANTES de qualquer
    // conta da tela (troca de lente, medidas). A tela pode pular quadro; o arquivo não.
    let early = recBaker == nil && inTake && !cadenceWait
    let toFile = inTake && !cadenceWait ? fileFrame(sampleBuffer) : sampleBuffer
    if early, let writer { proRec?.appendVideo(toFile); writer.appendVideo(toFile) }
    if metaScoutStab > 0 && !early { scoutMeta(sampleBuffer, fast: false) }
    // 0.13.8: gravando com a tela sem atraso e sem conversão, o quadro 4K não serve à tela — não segura buffer nem faz conta
    if let pixel, !(early && renderer.lightPreview) { renderer.push(pixel, pts: pts.seconds) }
    if writer != nil, !inTake, window.isOver(videoPTS: pts.seconds, now: clockNow) { endTake() }   // chegou o quadro do toque: fecha
    guard let writer, inTake, !cadenceWait else { return }
    // desfoque de movimento (0.8.9): Live = no shader do arquivo; Render = linha no arquivo de efeitos (a VPS aplica)
    var blur = BlurParams.none, stages = (1, 1)
    if fileBlur || fxLogOn, let pixel {
      blur = renderer.blurParams(at: pts.seconds, width: Double(CVPixelBufferGetWidth(pixel)), height: Double(CVPixelBufferGetHeight(pixel)))
      stages = blur.stages(cap: 12)
    }
    // troca de lente com o zoom parado (0.9.0): dissolve curto do último quadro da lente velha, em vez de ampliar/desampliar
    let sidNow = pixel.map { LensID.of($0) } ?? 0
    let led = frameWarp != nil   // a troca já vem resolvida no próprio quadro: sobra só o zoom digital da ultra
    let geoNow = recBaker == nil ? .identity : (led ? renderer.fileDigital(at: pts.seconds) : renderer.fileSwitchGeometry(pixel, pts: pts.seconds))   // só a conversão no iPhone usa
    if recBaker != nil, !led, let lf = lastFileFrame, lf.sid != 0, sidNow != 0, lf.sid != sidNow, abs(renderer.contentZoomSpeed(at: pts.seconds)) < 0.4 { fileXF = (lf.pixel, pts.seconds, lf.geo) }
    var xfOld: CVPixelBuffer?, xfBlend: Float = 0, xfGeo = SwitchGeometry.identity
    if let x = fileXF {
      let a = (pts.seconds - x.t0) / PreviewRenderer.xfadeDur
      if a >= 1 || a < 0 { fileXF = nil } else { xfOld = x.pixel; xfBlend = Float(1 - a * a * (3 - 2 * a)); xfGeo = x.geo }
    }
    if let pixel, recBaker != nil, !led { lastFileFrame = (pixel, sidNow, geoNow) }
    var baked: CMSampleBuffer?
    if let recBaker {
      baked = recBaker.convert(toFile, match: lensMatch?.correction(at: pts.seconds, lens: pixel.flatMap { LensID.name($0) }) ?? .identity, geo: geoNow,
        blur: fileBlur ? blur : .none, stages: stages, old: xfOld, blend: xfBlend, oldGeo: xfGeo, mist: recMist,
        shading: (Float(LensShading.k(lens: pixel.flatMap { LensID.name($0) })), Float(renderer.frameZoom?(pts.seconds) ?? zoomDriver.lastSet?.1 ?? 1)))
      if baked == nil { return }   // quadro que não converteu é descartado (nunca entra Log no meio do Rec.709)
    }
    if !early {
      proRec?.appendVideo(toFile)   // mestre ProRes: quadro do sensor (Log 10 bits), nunca o convertido
      writer.appendVideo(baked ?? toFile)
    }
    if let lw = liveWriter, pts.seconds - liveLastPTS >= 1.0 / 30 - 0.004 { liveLastPTS = pts.seconds; lw.appendVideo(baked ?? toFile) }   // live: 30 qps
    if let f = writer.failed {
      Diag.step("writer-error", ["err": f, "s": elapsedMs / 1000])
      breakTake("o gravador do iPhone falhou (\(f))", resume: true); return
    }
    // relógio do 1º quadro e do 1º som já na ficha da tomada: se o app cair, o servidor ainda sincroniza certo
    if !marked, let cid = recCid, let v = writer.firstVideoPTS, let a = writer.firstAudioPTS { marked = true; CloudStream.shared.mark(cid, a0: a, v0: v) }
    if recStart == nil, writer.started { recStart = pts; gyro?.begin(at: pts.seconds); capDropBase = capDrop; capLateBase = capLate; capNoBufBase = capNoBuf }
    if fxLogOn, blur.active, let s = recStart { fxBuffer += MotionBlur.line(t: (pts - s).seconds, blur, stages: stages); fxLines += 1 }
    // gravador sem soltar pedaço nenhum (0.9.0): diagnóstico e, se o áudio não entra, fecha a faixa de áudio pro vídeo seguir
    if let s = recStart, writer.fileURL == nil, writer.segs == 0 {
      let el = (pts - s).seconds
      if writerStall == 0 && el > 3.5 {
        writerStall = 1
        let stuckAudio = writer.hasAudio && (writer.aOK == 0 || writer.aSkip > writer.aOK)
        Diag.step("writer-sem-pedacos", ["s": String(format: "%.1f", el), "v": writer.vOK, "v_drop": writer.dropped, "a": writer.aOK, "a_fora": writer.aSkip, "status": writer.statusCode, "solta_audio": stuckAudio])
        if stuckAudio { writer.endAudio() }
      } else if writerStall == 1 && el > 8 {
        writerStall = 2
        Diag.step("writer-sem-pedacos-2", ["v": writer.vOK, "v_drop": writer.dropped, "a": writer.aOK, "a_fora": writer.aSkip, "status": writer.statusCode])
        writer.endAudio()
      }
    }
    if let s = recStart { elapsedMs = Int((pts - s).seconds * 1000) }
    if !thumbDone, let pixel {
      thumbDone = true
      let angle = recAngle, isFront = recFront, cid = recCid
      let thumbPixel = baked.flatMap { CMSampleBufferGetImageBuffer($0) } ?? pixel, cooked = baked != nil
      DispatchQueue.global(qos: .utility).async {
        guard let jpeg = self.renderer.thumbnail(thumbPixel, orientation: isFront ? .up : Self.orientation(angle), mirrored: false, applyCube: !cooked) else { return }
        if let cid { CloudStream.shared.side(cid, kind: "thumb", data: jpeg) }
        try? jpeg.write(to: Self.thumbURL, options: .atomic)
        let img = UIImage(data: jpeg)
        self.publish { self.lastThumb = img }
      }
    }
    let now = CACurrentMediaTime()
    if now - lastPublish > 0.25 {
      lastPublish = now
      let cd = recStart == nil ? 0 : capDrop - capDropBase
      let e = Double(elapsedMs) / 1000, d = writer.dropped + cd, no = curTake
      if window.stopAt == nil { publish { if self.takeNo == no { self.live.tick(e, d) } } }   // parando: o tempo na tela fica no do toque
      // 0.13.5: quadro caindo = diag NA HORA (com calor e pressão), no máximo 1 a cada 5 s
      if d > capDiagN && now - capDiagAt > 5 {
        capDiagAt = now; capDiagN = d
        Diag.step("quadros-caindo", ["s": String(format: "%.1f", e), "camera": cd, "atrasado": capLate - capLateBase, "sem_buffer": capNoBuf - capNoBufBase, "gravador": writer.dropped,
          "calor": Self.thermalName(), "pressao": pressureLevel, "tela_crua": renderer.rawScreen, "conversao": recBaker != nil, "prores": proRec != nil])
      }
    }
  }
  // 0.13.5: quadro que a câmera jogou fora antes de chegar (só o do arquivo conta; a saída rápida da tela pode pular)
  func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard output === videoOut else { return }
    let why = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String ?? ""
    capDrop += 1
    if why == (kCMSampleBufferDroppedFrameReason_FrameWasLate as String) { capLate += 1 }
    else if why == (kCMSampleBufferDroppedFrameReason_OutOfBuffers as String) {
      capNoBuf += 1
      // câmera sem buffer = memória no fim. O mestre ProRes sai pra o arquivo principal não perder mais nenhum quadro. Só quando é de
      // verdade: 3 em 10 s (quadro solto, minutos depois do outro, não tira o mestre do resto da tomada)
      let t = CACurrentMediaTime(); noBufAt = noBufAt.filter { t - $0 < 10 } + [t]
      if writer != nil, recStart != nil, let pr = proRec, pr.running, noBufAt.count >= 3 || (memWarn.last.map { t - $0 < 20 } ?? false) { dropMaster("o iPhone ficou sem memória") }
    }
  }

  // ---- medidor: lê as amostras REAIS do microfone (as mesmas que vão pro arquivo), pico por canal
  private func meter(_ sample: CMSampleBuffer) {
    guard let desc = CMSampleBufferGetFormatDescription(sample), let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return }
    let asbd = asbdPtr.pointee
    let channels = max(1, Int(asbd.mChannelsPerFrame)), isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, bits = Int(asbd.mBitsPerChannel)
    let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    var sizeNeeded = 0
    CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
    guard sizeNeeded > 0 else { return }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: 16); defer { raw.deallocate() }
    let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
    var block: CMBlockBuffer?
    guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: sizeNeeded, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block) == noErr else { return }
    var peaks = [Float](repeating: 0, count: channels), sum = 0.0, count = 0
    for (bi, buf) in UnsafeMutableAudioBufferListPointer(abl).enumerated() {
      guard let data = buf.mData else { continue }
      let chInBuf = nonInterleaved ? 1 : max(1, Int(buf.mNumberChannels))
      if isFloat && bits == 32 {
        let n = Int(buf.mDataByteSize) / 4, p = data.bindMemory(to: Float.self, capacity: n)
        for i in 0..<n { let c = nonInterleaved ? bi : i % chInBuf; if c < channels { peaks[c] = max(peaks[c], abs(p[i])) }; sum += Double(p[i] * p[i]) }
        count += n
      } else if bits == 16 {
        let n = Int(buf.mDataByteSize) / 2, p = data.bindMemory(to: Int16.self, capacity: n)
        for i in 0..<n { let c = nonInterleaved ? bi : i % chInBuf, v = Float(p[i]) / 32768; if c < channels { peaks[c] = max(peaks[c], abs(v)) }; sum += Double(v * v) }
        count += n
      } else if bits == 32 {
        let n = Int(buf.mDataByteSize) / 4, p = data.bindMemory(to: Int32.self, capacity: n)
        for i in 0..<n { let c = nonInterleaved ? bi : i % chInBuf, v = Float(Double(p[i]) / 2147483648); if c < channels { peaks[c] = max(peaks[c], abs(v)) }; sum += Double(v * v) }
        count += n
      }
    }
    meterModel.feed(sum: sum, count: count, peak: peaks.max() ?? 0)
    if meterAcc.count != channels { meterAcc = [Float](repeating: 0, count: channels); holdValues = [Float](repeating: -80, count: channels); holdAt = [Double](repeating: 0, count: channels) }
    for c in 0..<channels { meterAcc[c] = max(meterAcc[c], peaks[c]) }
    let now = CACurrentMediaTime()
    if peaks.contains(where: { $0 >= 0.989 }) { clipAt = now }
    guard now - meterLast >= 0.05 else { return }
    meterLast = now
    let db = meterAcc.map { $0 > 0 ? max(-80, 20 * log10($0)) : -80 }
    for c in 0..<channels where db[c] >= holdValues[c] || now - holdAt[c] > 1.5 { holdValues[c] = db[c]; holdAt[c] = now }
    meterAcc = [Float](repeating: 0, count: channels)
    let hold = holdValues, clip = now - clipAt < 1.5
    publish { self.meterModel.show(db, hold, clip) }
  }

  // Capturas antigas (.mov da versão anterior / modo AR) continuam pela fila de arquivos.
  func recoverSaved(owner: String) {
    queue.async {
      let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CowboyCaptures")
      let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
      for file in files where file.pathExtension == "mov" {
        guard let data = try? Data(contentsOf: file.appendingPathExtension("owner")), (try? JSONDecoder().decode(String.self, from: data)) == owner, self.recovering.insert(file).inserted else { continue }
        Task {
          let asset = AVURLAsset(url: file)
          guard let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0 else {
            self.publish { self.recoverableFile = file; self.status = "Captura interrompida mantida; exporte o arquivo para recuperação" }
            return
          }
          self.publish { self.onSaved?(file, owner) }
        }
      }
    }
  }
}

#if targetEnvironment(simulator)
/// estado de mentira pras fotos do CI (ver Demo.swift)
extension NativeCamera {
  @MainActor func demo(recording on: Bool, seconds: Int = 0, drops: Int = 0, master m: MasterState, minutes: Int, masterMinutes: Int, mic: String = "", notice n: String = "") {
    ready = true; status = "Câmera pronta"; formatShort = "4K · 30"; formatLabel = "3840×2160 · 30 qps"; logAvailable = true; logEnabled = true; torchAvailable = true
    focusAvailable = true; exposureAvailable = true; whiteBalanceAvailable = true; iso = 320; shutter = 60; maxISO = 2500; minShutter = 30; activeMode = .cinematicExtended
    live.begin(); live.tick(Double(seconds), drops); live.room(minutes, masterMinutes); master = m; micName = mic; notice = n
    meterModel.show([-18, -21], [-9, -11], false); recording = on
  }
}
#endif

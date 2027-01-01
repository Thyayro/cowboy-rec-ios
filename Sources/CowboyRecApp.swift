import SwiftUI
import AVFoundation

@main struct CowboyRecApp: App {
  @UIApplicationDelegateAdaptor(CowboyAppDelegate.self) private var appDelegate   // 0.13.2: envio em 2º plano
  var body: some Scene {
    WindowGroup {
      #if targetEnvironment(simulator)
      if let view = Demo.screen() { view } else { RecorderView() }
      #else
      RecorderView()
      #endif
    }
  }
}

// TOQUE (0.9.2): a prévia inteira pega o toque pra focar/medir luz; os vãos em volta dos botões caíam nela ("ponto de luz"
// ao errar o parar por pouco). A faixa de baixo e a coluna de ferramentas engolem o toque, cada botão tem área maior que o
// desenho e o foco ignora toque a menos de 14 pt dos controles.
struct ControlsTopKey: PreferenceKey {
  static var defaultValue: CGFloat = .infinity
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}
struct ToolsFrameKey: PreferenceKey {
  static var defaultValue: CGRect = .zero
  static func reduce(value: inout CGRect, nextValue: () -> CGRect) { let n = nextValue(); if n != .zero { value = n } }
}

enum CameraTool: String, CaseIterable, Identifiable {
  case grid, level, space, lut, match, frame, aspect
  var id: String { rawValue }
  var icon: String {
    switch self {
    case .grid: return "grid"
    case .level: return "level"
    case .space: return "cube.transparent"
    case .lut: return "camera.filters"
    case .match: return "circle.lefthalf.filled"
    case .frame: return "rectangle.dashed"
    case .aspect: return "aspectratio"
    }
  }
  var title: String {
    switch self {
    case .grid: return "Grade"
    case .level: return "Nível"
    case .space: return "3D"
    case .lut: return "LUT"
    case .match: return "Igualar"
    case .frame: return "Moldura"
    case .aspect: return "Enquadrar"
    }
  }
}

struct RecorderView: View {
  @StateObject private var camera = NativeCamera()
  @StateObject private var tools = OverlayState()
  @ObservedObject private var stream = CloudStream.shared
  @ObservedObject private var ig = IGModule.shared   // módulo Instagram (desligado por padrão)
  @State private var igOpen = false
  @State private var portal: CowboyPortal?
  @State private var portalControl = CowboyPortalControl()
  @State private var captureWarning = false
  @State private var settings = false
  @State private var arPresentation = false
  @State private var photoMode = false   // área de fotografia (0.11.0): sessão própria, a de vídeo fecha antes
  @State private var scanMode = false    // SCAN 3D (0.12.0): ARKit + fotos automáticas → malha no PC (fila scanner3d)
  @State private var panel: CameraTool?
  @State private var interfaceAngle: Double = 90
  @State private var pinchStart: Double?
  @State private var dialStart: Double?
  @State private var focusPoint: CGPoint?
  @State private var sunStart: Double?      // compensação de luz no começo do arrasto do sol
  @State private var focusToken = 0
  @State private var toast: String?
  @State private var iconAngle: Double = 0
  @State private var noisePanel = false
  @State private var fxOpen = false
  @State private var statusOpen = false  // cartão com o estado por extenso
  @State private var dark = false        // tela apagada gravando
  @State private var takesOpen = false   // Tomadas (nativa)
  @State private var toGallery = false   // saiu das Tomadas pra Galeria completa (web)
  @State private var manual: ManualTool?      // ajuste manual aberto (obturador, ISO, branco, foco)
  @State private var assistOpen = false       // faixa dos medidores de luz
  @ObservedObject private var assist = AssistState.shared
  @State private var controlsTop: CGFloat = .infinity   // topo dos controles de baixo (coordenada da tela)
  @State private var toolsFrame: CGRect = .zero          // coluna de ferramentas (coordenada da tela)
  @Environment(\.scenePhase) private var phase
  private var cloud: CowboyCloud { .shared }
  private let gold = Color(red: 1, green: 0.8, blue: 0)
  private let rec = Color(red: 1, green: 0.23, blue: 0.19)

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      GeometryReader { geo in
        let video = videoRect(geo.size)
        ZStack {
          MetalPreview(renderer: camera.renderer)
            .frame(width: max(1, video.width), height: max(1, video.height))
            .position(x: video.midX, y: video.midY)
          CameraOverlay(video: video, interfaceAngle: interfaceAngle, levelAngle: iconAngle, tools: tools, camera: camera)
          Color.clear.contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { p in
              guard video.contains(p) else { return }
              // perto dos controles (gravar/parar, lentes, pílula, ferramentas) nunca vira foco/luz
              let g = geo.frame(in: .global), pg = CGPoint(x: p.x + g.minX, y: p.y + g.minY)
              if pg.y > controlsTop - 14 || (toolsFrame != .zero && toolsFrame.insetBy(dx: -14, dy: -14).contains(pg)) { return }
              camera.focusAt(normalized: CGPoint(x: (p.x - video.minX) / video.width, y: (p.y - video.minY) / video.height))
              focusPoint = p; sunStart = nil; holdFocusUI()
            }
            .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { v in
              // SOL (luz), como na câmera do iPhone: arrastar pra cima clareia, pra baixo escurece (perto do quadrado)
              guard let fp = focusPoint, pinchStart == nil else { return }
              if sunStart == nil {
                guard hypot(v.startLocation.x - fp.x, v.startLocation.y - fp.y) < 140 else { return }
                sunStart = camera.exposureBias
              }
              let lo = camera.minExposureBias, hi = max(camera.minExposureBias, camera.maxExposureBias)
              camera.setExposureBias(max(lo, min(hi, (sunStart ?? 0) - Double(v.translation.height) / 90)))
              holdFocusUI()
            }.onEnded { _ in if sunStart != nil { sunStart = nil; holdFocusUI() } })
            .gesture(MagnifyGesture().onChanged { v in
              sunStart = nil
              if pinchStart == nil { pinchStart = camera.zoom }
              camera.followZoom(clampZoom((pinchStart ?? 1) * v.magnification))
            }.onEnded { _ in pinchStart = nil; camera.endZoomGesture() })
          if let p = focusPoint {
            // quadrado do foco + sol da luz ao lado (do outro lado perto da borda); trilho só enquanto arrasta
            let sx = p.x + 52 > geo.size.width - 18 ? p.x - 52 : p.x + 52
            let sy = p.y - CGFloat(max(-3, min(3, camera.exposureBias))) * 22
            ZStack {
              RoundedRectangle(cornerRadius: 3).stroke(gold, lineWidth: 1.5).frame(width: 74, height: 74).position(p)
              if sunStart != nil { Rectangle().fill(gold.opacity(0.7)).frame(width: 1, height: 140).position(x: sx, y: p.y) }
              Image(systemName: "sun.max.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(gold).shadow(radius: 2).position(x: sx, y: sy)
            }.allowsHitTesting(false).transition(.opacity)
          }
        }
        .onChange(of: geo.size) { _, _ in updateAngle() }
      }
      .ignoresSafeArea()
      controls
      if ig.enabled { IGLiveOverlay(ig: ig).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(.top, 96).padding(.leading, 76) }
      if !camera.selfTest.isEmpty {
        Text(camera.selfTest).font(.system(size: 14, weight: .semibold)).multilineTextAlignment(.center).padding(14)
          .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal, 30)
          .frame(maxHeight: .infinity, alignment: .top).padding(.top, 120).allowsHitTesting(false)
      }
      if statusOpen {
        StatusCard(live: camera.live, recording: camera.recording, ready: camera.ready, status: camera.status, master: camera.master, mic: camera.micName,
          format: camera.formatShort, stabilization: NativeCamera.label(camera.activeMode), angle: iconAngle) { statusOpen = false }
          .frame(maxHeight: .infinity, alignment: .top).padding(.top, Self.topHeight + 8)
      }
      HardwareShutter(enabled: shutterKeys, recording: camera.recording, start: { shutter() }, stop: { shutter() }, hint: { dark = false; flash("Segure pra parar") })
        .frame(width: 1, height: 1).accessibilityHidden(true)
      if dark {
        DarkScreen(live: camera.live, recording: camera.recording, master: camera.master, angle: iconAngle) { why in
          dark = false
          if let why, camera.notice.isEmpty { camera.notice = why }   // acendeu sozinha: o motivo fica na tela até o toque
        }
      }
      if let toast {
        Text(toast).font(.footnote).padding(.horizontal, 14).padding(.vertical, 9).background(.black.opacity(0.78), in: Capsule())
          .frame(maxHeight: .infinity, alignment: .center).allowsHitTesting(false)
      }
    }
    .tint(gold).preferredColorScheme(.dark).statusBarHidden(true).persistentSystemOverlays(.hidden)
    .defersSystemGestures(on: camera.recording ? .all : [])   // gravando: um esbarrão na borda não tira o app da tela
    .onChange(of: dark) { _, on in if camera.masterMode || !on { camera.renderer.paused = on } }   // apagada no modo mestre: nem a prévia é desenhada
    .fullScreenCover(item: $portal, onDismiss: {
      camera.start()   // a câmera volta na hora; a conta confere por fora (antes esperava a internet)
      Task { await cloud.refresh(); if let owner = cloud.owner { camera.recoverSaved(owner: owner) } }
    }) { destination in
      VStack(spacing: 0) {
        HStack {
          if let d = portalControl.downloadText { Text(d).font(.caption.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7) }
          else { Text("Cowboy Rec").font(.caption.weight(.bold)) }
          Spacer()
          Button("Voltar à câmera") {
            Task { if await portalControl.canReturnToCamera() { portal = nil } else { captureWarning = true } }
          }.buttonStyle(.borderedProminent)
        }.padding(12).background(Color.black)
        CowboyAccountView(destination: destination, control: portalControl)
      }
      .alert("Gravação em andamento", isPresented: $captureWarning) { Button("OK", role: .cancel) {} } message: { Text("Pare a gravação antes de voltar à câmera nativa.") }
      .preferredColorScheme(.dark)
    }
    .sheet(isPresented: $settings) { settingsSheet }
    .sheet(isPresented: $igOpen) { InstagramPanel(ig: ig, logWithoutBake: camera.logEnabled && !camera.bake709, recording: camera.recording) }
    .fullScreenCover(isPresented: $arPresentation, onDismiss: { camera.start() }) { NativeARRecorderView() }
    .fullScreenCover(isPresented: $photoMode, onDismiss: { camera.renderer.paused = false; camera.resumeFromPhoto() }) { PhotoCameraView { photoMode = false } }
    .fullScreenCover(isPresented: $scanMode, onDismiss: { camera.renderer.paused = false; camera.resumeFromPhoto() }) { Scan3DView { scanMode = false } }
    .fullScreenCover(isPresented: $takesOpen, onDismiss: { takesClosed() }) { takesCover }
    .task {
      #if targetEnvironment(simulator)
      if Demo.on { updateAngle(); Demo.run(camera); if Demo.scene == "ajustes" { settings = true }; return }
      #endif
      ScreenDim.restore()   // o app fechou com a tela apagada: devolve o brilho
      Diag.live = { [weak camera] in camera?.liveState() ?? [:] }
      Diag.install(); Diag.step("open")
      if UIApplication.shared.applicationState != .background { Diag.onScreen(true) }
      UIDevice.current.beginGeneratingDeviceOrientationNotifications()
      UIApplication.shared.isIdleTimerDisabled = true
      DeviceStatus.shared.start(); ProResUploader.shared.start()
      AssistState.shared.attach(camera) { [weak r = camera.renderer] data, size in r?.setAssist(data, size: size) }
      camera.renderer.setFastTap { AssistState.shared.histogram.take($0) }
      camera.spaceMeta = { [tools, camera] in tools.meta(zoom: camera.zoom, fov: camera.fieldOfView) }
      camera.onStreamTake = { cid in Task { @MainActor in IGModule.shared.recordingFinished(cid: cid) } }
      camera.onLiveStarted = { Task { @MainActor in IGModule.shared.liveStarted() } }
      camera.onSaved = { file, owner in
        do {
          try cloud.enqueue(file, owner: owner)
          for suffix in ["owner", "capture", "ar"] { try? FileManager.default.removeItem(at: file.appendingPathExtension(suffix)) }
          try? FileManager.default.removeItem(at: file)
          camera.recoverableFile = nil
        } catch { camera.recoverableFile = file; camera.status = "Vídeo preservado: \(error.localizedDescription)" }
      }
      updateAngle()
      updateIconAngle()
      // conta lembrada: a câmera liga na hora, sem esperar a rede (sem internet a gravação vai pro iPhone)
      // (o iOS também abre o app escondido, só pra entregar envios: aí a câmera não liga)
      let started = cloud.owner != nil
      if started, UIApplication.shared.applicationState != .background { camera.start() }
      await cloud.refresh()
      if let owner = cloud.owner {
        camera.recoverSaved(owner: owner)
        if cloud.offline || cloud.email == nil { CloudStream.shared.resume(owner: owner) }   // sem internet ou sem login: a fila aparece do mesmo jeito
        if !started { camera.start() }
      } else { open(.account) }
    }
    .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
      updateIconAngle()
    }
    .onChange(of: phase) { _, value in
      #if targetEnvironment(simulator)
      if Demo.on { return }
      #endif
      if value != .inactive { Diag.onScreen(value == .active) }
      if value == .background { camera.close(); CloudStream.shared.enterBackground(); ProResUploader.shared.handOff(); MotionHub.shared.stop() }
      if value == .active { CloudStream.shared.leaveBackground(); ProResUploader.shared.resumeFront() }   // 0.13.2: de volta à tela, o laço normal reassume (qualquer tela)
      if value == .active && portal == nil && !arPresentation && !photoMode && !scanMode {
        if !takesOpen { camera.start() }   // no tocador a câmera continua fechada (ela segura o som e esquenta junto)
        Task { await cloud.refresh() }
      }
    }
  }

  // em pé: a imagem começa logo abaixo da faixa de cima (como a câmera do iPhone); deitado: centralizada na tela inteira
  private func videoRect(_ size: CGSize) -> CGRect {
    let full = CGRect(origin: .zero, size: size)
    guard size.height > size.width else { return Geometry.fit(camera.videoSize, in: full) }
    let top = (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow?.safeAreaInsets.top ?? 47) + Self.topHeight
    let area = CGRect(x: 0, y: top, width: size.width, height: max(100, size.height - top))
    var r = Geometry.fit(camera.videoSize, in: area)
    r.origin.y = area.minY
    return r
  }

  // ---------------------------------------------------------------- controles (respeitam a área segura)
  private var controls: some View {
    VStack(spacing: 0) {
      topBar
      // avisos empurram as colunas pra baixo: nada fica coberto
      Banners(notice: Binding(get: { camera.notice }, set: { camera.notice = $0 }), openTakes: camera.recording ? nil : { openTakes() })
        .padding(.horizontal, 12).padding(.top, 8)
      columns
      bottomControls
    }
    .onPreferenceChange(ControlsTopKey.self) { controlsTop = $0 }
    .onPreferenceChange(ToolsFrameKey.self) { toolsFrame = $0 }
    .animation(.easeOut(duration: 0.18), value: camera.recording)
    .animation(.easeOut(duration: 0.18), value: panel)
    .animation(.easeOut(duration: 0.18), value: fxOpen)
    .animation(.easeOut(duration: 0.18), value: manual)
    .animation(.easeOut(duration: 0.18), value: assistOpen)
    // uma faixa aberta por vez
    .onChange(of: panel) { _, v in if v != nil { fxOpen = false; manual = nil; assistOpen = false } }
    .onChange(of: fxOpen) { _, v in if v { panel = nil; manual = nil; assistOpen = false } }
    .onChange(of: manual) { _, v in if v != nil { panel = nil; fxOpen = false; assistOpen = false } }
    .onChange(of: assistOpen) { _, v in if v { panel = nil; fxOpen = false; manual = nil } }
  }
  /// esquerda: ferramentas (ou, gravando, apagar a tela e marcar) · direita: luz, cor e foco na mão. Ocupa o que sobrar no meio: nunca
  /// empurra a barra de cima nem o botão de gravar pra fora da tela
  private var columns: some View {
    HStack(alignment: .top, spacing: 0) {
      if camera.recording { recordColumn.transition(.opacity) } else { toolColumn.transition(.opacity) }
      if !camera.recording { HistogramView(model: assist.histogram).padding(.top, 4) }
      Spacer(minLength: 0)
      VStack(spacing: 0) {
        if !camera.recording {
          KitRound(icon: "paintpalette.fill", on: assist.assist != .off || assist.histogramOn, angle: iconAngle, label: "Medidores de luz") { assistOpen.toggle() }
        }
        ManualColumn(values: ManualValues(camera), open: $manual, angle: iconAngle)
      }
      .contentShape(Rectangle()).onTapGesture {}   // vão entre os ícones não vira foco
    }
    .padding(.horizontal, 10).padding(.top, 10)
    .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
  }
  private var bottomControls: some View {
    let focused = manual != nil || (assistOpen && !camera.recording)   // com uma régua aberta, o resto sai da frente
    return VStack(spacing: 0) {
      if !camera.recording { AssistLegend(state: assist).padding(.bottom, 6) }
      if assistOpen && !camera.recording { AssistPanel(state: assist).padding(.bottom, 8) }
      if let manual { ManualPanel(tool: manual, values: ManualValues(camera), camera: camera, angle: iconAngle).padding(.bottom, 8) }
      if let panel, !camera.recording {
        if panel == .lut && camera.masterMode { lockNote }
        panelView(panel).padding(.bottom, 10)
      }
      if fxOpen { if camera.masterMode { lockNote }; fxPanel.padding(.bottom, 6).transition(.opacity) }
      if !focused { fxPill.padding(.bottom, 2) }   // efeitos e zoom (ícones) em destaque na prévia
      lensBar.padding(.bottom, 8)   // também gravando: tocar = zoom até a lente (0.8.1)
      if !camera.recording && !focused && stream.pendingMB > 1 { uploadLine.padding(.bottom, 2) }   // gravando, a faixa de cima já diz
      if !camera.recording && !camera.finishing { modeRow.padding(.bottom, 2) }
      bottomRow.padding(.bottom, 2)
    }
    .background(GeometryReader { g in Color.clear.preference(key: ControlsTopKey.self, value: g.frame(in: .global).minY) })
  }
  /// modo mestre: o que esta faixa muda de verdade
  private var lockNote: some View { LockNote(log: camera.logEnabled, rawScreen: camera.rawScreen).padding(.horizontal, 12).padding(.bottom, 6) }
  static let topHeight: CGFloat = 84   // 4 + botões 38 + medidor 12 + estado 18 + respiros; a imagem começa logo abaixo
  private var topBar: some View {
    VStack(spacing: 2) {
      HStack(spacing: 8) {
        Button { settings = true } label: {
          HStack(spacing: 5) {
            Text(camera.formatShort).font(.system(size: 13, weight: .bold)).lineLimit(1).fixedSize()
            FormatBadges(log: camera.logEnabled, hdr: camera.hdrEnabled, master: camera.master)
            if !ig.enabled { Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).opacity(0.7) }   // com o botão do Instagram falta largura
          }.foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 6).background(.white.opacity(0.12), in: Capsule())
        }.disabled(camera.recording)
        Spacer()
        LiveClock(live: camera.live).font(.system(size: 16, weight: .semibold, design: .monospaced)).fixedSize().foregroundStyle(.white).rotationEffect(.degrees(abs(iconAngle) == 90 ? 0 : iconAngle))
          .padding(.horizontal, 10).padding(.vertical, 4).background(camera.recording ? rec : .white.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        Spacer()
        if camera.torchAvailable {
          Button { camera.setTorch(!camera.torchEnabled) } label: { Image(systemName: camera.torchEnabled ? "bolt.fill" : "bolt.slash").font(.system(size: 15, weight: .semibold)).frame(width: 34, height: 34).background(camera.torchEnabled ? gold : .white.opacity(0.12), in: Circle()).foregroundStyle(camera.torchEnabled ? .black : .white).frame(width: 46, height: 46).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("Lanterna")
        }
        if ig.enabled {
          Button { igOpen = true } label: {
            Image(systemName: "camera.aperture").font(.system(size: 15, weight: .semibold)).frame(width: 34, height: 34)
              .background(ig.liveArmed || ig.liveRunning ? rec : ig.autoPost ? gold : .white.opacity(0.12), in: Circle()).foregroundStyle(ig.autoPost && !(ig.liveArmed || ig.liveRunning) ? .black : .white)
              .overlay(alignment: .topTrailing) { if ig.pendingApproval > 0 { Text("\(ig.pendingApproval)").font(.system(size: 9, weight: .heavy)).padding(3).background(rec, in: Circle()).foregroundStyle(.white).offset(x: 4, y: -4) } }
              .frame(width: 46, height: 46).contentShape(Rectangle())
          }.buttonStyle(.plain).disabled(camera.recording).accessibilityLabel("Instagram")
        }
        Button { settings = true } label: { Image(systemName: "slider.horizontal.3").font(.system(size: 15, weight: .semibold)).frame(width: 34, height: 34).background(.white.opacity(0.12), in: Circle()).foregroundStyle(.white).frame(width: 46, height: 46).contentShape(Rectangle()) }.buttonStyle(.plain).disabled(camera.recording).accessibilityLabel("Ajustes")
      }
      .frame(height: 38)   // o toque dos botões continua com 46
      LiveMeter(model: camera.meterModel, noiseOn: camera.noiseLevel != .off && !camera.masterMode) { withAnimation(.easeOut(duration: 0.15)) { noisePanel.toggle() } }
      if noisePanel {
        HStack(spacing: 6) {
          Text("Redutor de ruído").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
          if camera.masterMode { Text("desligado: no modo mestre o som é gravado puro").font(.system(size: 11)).foregroundStyle(.white.opacity(0.7)).lineLimit(1).minimumScaleFactor(0.8).frame(height: 32) }
          else {
            ForEach(NoiseReducer.Level.allCases, id: \.rawValue) { l in
              pill(l.label, camera.noiseLevel == l) { camera.setNoise(l); DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { withAnimation { noisePanel = false } } }
            }
          }
        }.padding(.vertical, 2)
      }
      StatusStrip(live: camera.live, recording: camera.recording, ready: camera.ready, status: camera.status, master: camera.master, mic: camera.micName, angle: iconAngle) { statusOpen.toggle() }
    }
    .padding(.horizontal, 12).padding(.top, 4)
    .frame(height: noisePanel ? Self.topHeight + 38 : Self.topHeight, alignment: .top)
    .background(Color.black.ignoresSafeArea(edges: .top))
  }
  // ---------------------------------------------------------------- ferramentas (chaves independentes, como no Rec web)
  private func isOn(_ t: CameraTool) -> Bool {
    switch t {
    case .grid: return tools.grid
    case .level: return tools.level
    case .space: return tools.space
    case .lut: return !LookPreset.named(camera.lookID).neutral || ((camera.logEnabled || camera.hdrEnabled) && !camera.rawLog)
    case .match: return camera.lensMatchOn
    case .frame: return !tools.frame.isEmpty
    case .aspect: return tools.aspect != "livre"
    }
  }
  private func setOn(_ t: CameraTool, _ on: Bool) {
    switch t {
    case .grid: tools.grid = on
    case .level: tools.level = on
    case .space: tools.space = on; if on && tools.floor == nil { _ = CameraOverlay.fixFloor(tools: tools) }
    case .lut:
      if on { camera.setRawLog(false); if LookPreset.named(camera.lookID).neutral && !(camera.logEnabled || camera.hdrEnabled) { camera.setLook(UserDefaults.standard.string(forKey: "lastLook") ?? "cowboy") } }
      else { if !LookPreset.named(camera.lookID).neutral { UserDefaults.standard.set(camera.lookID, forKey: "lastLook") }; camera.setLook("natural"); camera.setRawLog(true) }
    case .match: camera.setLensMatch(on)
    case .frame: tools.frame = on ? (UserDefaults.standard.string(forKey: "lastFrame") ?? "reels") : ""
    case .aspect: tools.aspect = on ? (UserDefaults.standard.string(forKey: "lastAspect") ?? "9:16") : "livre"
    }
  }
  /// gravando: apagar a tela (bateria e calor em tomada longa) e marcar o trecho bom (a marca vai com a tomada pra galeria)
  private var recordColumn: some View {
    VStack(spacing: 0) {
      KitRound(icon: "moon.fill", angle: iconAngle, label: "Apagar a tela") { statusOpen = false; dark = true }
      KitRound(icon: "star.fill", angle: iconAngle, label: "Marcar trecho bom") { Kit.tap(.medium); camera.addMark("boa"); flash("Trecho marcado como bom") }
    }
    .contentShape(Rectangle()).onTapGesture {}
  }
  private var toolColumn: some View {
    VStack(spacing: 0) {
      ForEach(CameraTool.allCases) { t in
        Button {
          let on = isOn(t)
          if !on { setOn(t, true); panel = t == .level ? nil : t; flash(t.title) }
          else if panel == t || t == .level { setOn(t, false); panel = nil; flash(t.title + " desligado") }
          else { panel = t }
        } label: {
          Image(systemName: t.icon).font(.system(size: 17, weight: .semibold))
            .frame(width: 42, height: 42)
            .background(isOn(t) ? gold : Color.black.opacity(0.45), in: Circle())
            .overlay(Circle().stroke(panel == t ? Color.white : .clear, lineWidth: 1.5))
            .foregroundStyle(isOn(t) ? .black : .white)
            .rotationEffect(.degrees(iconAngle))
            .frame(width: 58, height: 50).contentShape(Rectangle())   // toque maior que o desenho
        }.buttonStyle(.plain).accessibilityLabel(t.title)
      }
    }
    .contentShape(Rectangle()).onTapGesture {}   // vão entre os ícones não vira foco
    .background(GeometryReader { g in Color.clear.preference(key: ToolsFrameKey.self, value: g.frame(in: .global)) })
  }
  @ViewBuilder private func panelView(_ t: CameraTool) -> some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        switch t {
        case .grid:
          pill("Terços", tools.gridKind == "tercos") { tools.gridKind = "tercos" }
          pill("Quadriculado", tools.gridKind == "quadriculado") { tools.gridKind = "quadriculado" }
        case .level: EmptyView()
        case .space:
          pill(tools.floor == nil ? "Fixar chão" : "Refixar chão", tools.floor != nil) { if let e = CameraOverlay.fixFloor(tools: tools) { flash(e) } else { flash("Chão fixado — a grade fica presa no piso") } }
          stepper("altura", String(format: "%.2f m", tools.height).replacingOccurrences(of: ".", with: ",")) { tools.height = max(0.2, min(4, tools.height - 0.05)) } plus: { tools.height = max(0.2, min(4, tools.height + 0.05)) }
          stepper("lente", "\(Int((tools.fovAdj * 100).rounded()))%") { tools.fovAdj = max(0.6, min(1.6, tools.fovAdj - 0.02)) } plus: { tools.fovAdj = max(0.6, min(1.6, tools.fovAdj + 0.02)) }
          pill("Soltar", false) { tools.floor = nil }
          pill("AR 6DoF…", false) { panel = nil; camera.close { Task { @MainActor in arPresentation = true } } }
        case .lut:
          if camera.logEnabled || camera.hdrEnabled {
            pill(camera.logEnabled ? "Rec.709" : "HLG→709", !camera.rawLog) { camera.setRawLog(false) }
            pill(camera.logEnabled ? "LOG cru" : "HLG cru", camera.rawLog) { camera.setRawLog(true) }
            Divider().frame(height: 20)
          }
          ForEach(LookPreset.all) { l in pill(l.label, camera.lookID == l.id) { camera.setLook(l.id); if !l.neutral { UserDefaults.standard.set(l.id, forKey: "lastLook") } } }
        case .match:
          ForEach([("ultra", "0,5×"), ("tele", "5×")], id: \.0) { item in
            let n = camera.lensMatchStatus[item.0] ?? 0
            pill(n > 0 ? "\(item.1) igualada (\(n))" : "\(item.1) aprendendo…", n > 0) {}
          }
          pill("Reaprender", false) { camera.resetLensMatch(); flash("Passe o zoom devagar por 1× e por 5× apontando pra mesma cena") }
        case .frame:
          ForEach([("reels", "Reels"), ("stories", "Stories"), ("feed", "Feed 4:5"), ("anuncio", "Anúncio")], id: \.0) { item in
            pill(item.1, tools.frame == item.0) { tools.frame = item.0; UserDefaults.standard.set(item.0, forKey: "lastFrame") }
          }
          pill("Zonas", tools.frameUI) { tools.frameUI.toggle() }
        case .aspect:
          ForEach(Framing.options, id: \.id) { o in pill(o.label, tools.aspect == o.id) { tools.aspect = o.id; if o.id != "livre" { UserDefaults.standard.set(o.id, forKey: "lastAspect") } } }
        }
      }.padding(.horizontal, 14)
    }
    .frame(height: 40)
  }
  // ---------------------------------------------------------------- efeitos: LIVE/RENDER · desfoque · velocidade do zoom (ícones)
  static func blurIcon(_ a: Int) -> String { a >= 720 ? "aqi.high" : a >= 360 ? "aqi.medium" : "aqi.low" }
  static func speedIcon(_ i: Int) -> String { i == 0 ? "hare.fill" : i == 2 ? "tortoise.fill" : "gauge.with.dots.needle.50percent" }
  static func blurName(_ a: Int) -> String { a >= 720 ? "pesado 720°" : a >= 360 ? "forte 360°" : "natural 180°" }
  private var fxPill: some View {
    Button { fxOpen.toggle() } label: {
      HStack(spacing: 10) {
        Image(systemName: camera.fxRender ? "cloud.fill" : "bolt.fill").rotationEffect(.degrees(iconAngle))
        Image(systemName: "wind").rotationEffect(.degrees(iconAngle)).opacity(camera.motionBlur ? 1 : 0.35)
        if camera.mistLevel > 0 { Image(systemName: Mist.level(camera.mistLevel)?.icon ?? "cloud.fog").rotationEffect(.degrees(iconAngle)) }
        Image(systemName: Self.speedIcon(camera.zoomSpeed)).rotationEffect(.degrees(iconAngle))
      }
      .font(.system(size: 13, weight: .bold))
      .padding(.horizontal, 12).padding(.vertical, 7)
      .background(camera.motionBlur ? gold : Color.black.opacity(0.55), in: Capsule())
      .foregroundStyle(camera.motionBlur ? .black : .white)
      .overlay(Capsule().stroke(.white.opacity(fxOpen ? 0.9 : 0), lineWidth: 1.5))
      .padding(.horizontal, 14).padding(.vertical, 6).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel("Efeitos e zoom")
  }
  private func iconPill(_ symbol: String, _ on: Bool, _ label: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
        .frame(width: 40, height: 40)
        .background(on ? gold : Color.black.opacity(0.55), in: Circle())
        .foregroundStyle(on ? .black : .white)
        .rotationEffect(.degrees(iconAngle))
        .frame(width: 46, height: 48).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel(label)
  }
  private var fxPanel: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 2) {
        iconPill("bolt.fill", !camera.fxRender, "Live") { camera.setFXRender(false); flash("Live: efeito na hora, na tela e no arquivo") }.disabled(camera.recording)
        iconPill("cloud.fill", camera.fxRender, "Render") { camera.setFXRender(true); flash("Render: grava limpo, a nuvem aplica depois") }.disabled(camera.recording)
        if camera.fxRender { iconPill(camera.previewAsRender ? "eye.fill" : "eye", camera.previewAsRender, "Ver como render") { camera.setPreviewAsRender(!camera.previewAsRender); flash(camera.previewAsRender ? "Tela mostra o render" : "Tela limpa (render só no arquivo)") } }
        Divider().frame(height: 26).padding(.horizontal, 4)
        iconPill("wind", camera.motionBlur, "Desfoque de movimento") { camera.setMotionBlur(!camera.motionBlur); flash(camera.motionBlur ? "Desfoque de movimento ligado" : "Desfoque de movimento desligado") }
        if camera.motionBlur {
          ForEach(MotionBlur.angles, id: \.self) { a in iconPill(Self.blurIcon(a), camera.blurAngle == a, "Desfoque " + Self.blurName(a)) { camera.setBlurAngle(a); flash("Desfoque " + Self.blurName(a)) } }
        }
        Divider().frame(height: 26).padding(.horizontal, 4)
        iconPill("cloud.fog", camera.mistLevel > 0, "Névoa") { camera.setMist(camera.mistLevel > 0 ? 0 : (UserDefaults.standard.object(forKey: "mistLast") as? Int ?? 1)); flash(camera.mistLevel > 0 ? "Névoa " + (Mist.level(camera.mistLevel)?.label.lowercased() ?? "") : "Névoa desligada") }
        if camera.mistLevel > 0 {
          ForEach(Mist.levels, id: \.id) { m in iconPill(m.icon, camera.mistLevel == m.id, "Névoa " + m.label) { camera.setMist(m.id); flash("Névoa " + m.label.lowercased()) } }
        }
        Divider().frame(height: 26).padding(.horizontal, 4)
        ForEach(NativeCamera.zoomSpeeds.indices, id: \.self) { i in
          iconPill(Self.speedIcon(i), camera.zoomSpeed == i, "Zoom " + NativeCamera.zoomSpeeds[i].label) { camera.setZoomSpeed(i); flash("Zoom " + NativeCamera.zoomSpeeds[i].label.lowercased()) }
        }
      }.padding(.horizontal, 10)
    }
    .frame(height: 50)
    .contentShape(Rectangle()).onTapGesture {}
  }
  private func pill(_ text: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(text).font(.system(size: 13, weight: on ? .bold : .medium)).padding(.horizontal, 13).padding(.vertical, 8)
        .background(on ? gold : Color.black.opacity(0.55), in: Capsule()).foregroundStyle(on ? .black : .white)
    }.buttonStyle(.plain)
  }
  private func stepper(_ label: String, _ value: String, minus: @escaping () -> Void, plus: @escaping () -> Void) -> some View {
    HStack(spacing: 6) {
      Text(label).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
      Button(action: minus) { Image(systemName: "minus").frame(width: 26, height: 26).background(.white.opacity(0.12), in: Circle()) }.buttonStyle(.plain)
      Text(value).font(.system(size: 12, weight: .semibold)).monospacedDigit().frame(minWidth: 44)
      Button(action: plus) { Image(systemName: "plus").frame(width: 26, height: 26).background(.white.opacity(0.12), in: Circle()) }.buttonStyle(.plain)
    }.foregroundStyle(.white).padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 3).background(Color.black.opacity(0.55), in: Capsule())
  }

  // ---------------------------------------------------------------- zoom: lentes (rampa contínua) + roda (arrastar) + pinça
  private func clampZoom(_ z: Double) -> Double { max(camera.minimumZoom, min(camera.maximumZoom, z)) }
  private var activePreset: Double? {
    // 0.10.3: como a câmera original — a casa ativa é a MAIOR lente que o zoom já alcançou e mostra o valor atual
    // (1,4 na casa do 1; 3 na do 2; 6 na do 5). Antes a "trava do 0,5" segurava a casa do 0,5 a pinça inteira.
    return camera.zoomPresets.last { $0 <= camera.zoom * 1.01 } ?? camera.zoomPresets.first
  }
  private var lensBar: some View {
    HStack(spacing: 6) {
      ForEach(camera.zoomPresets, id: \.self) { value in
        let current = activePreset == value
        Button {
          UIImpactFeedbackGenerator(style: .light).impactOccurred()
          camera.selectZoom(value)
        } label: {
          Text(current ? ZoomMath.label(camera.zoom) : ZoomMath.label(value).replacingOccurrences(of: "×", with: ""))
            .font(.system(size: current ? 13 : 12, weight: .bold)).monospacedDigit()
            .foregroundStyle(current ? gold : .white)
            .frame(minWidth: current ? 44 : 34, minHeight: current ? 44 : 34)
            .background(Color.black.opacity(0.5), in: Circle())
            .rotationEffect(.degrees(iconAngle))
            .frame(minWidth: 46, minHeight: 50).contentShape(Rectangle())
        }.buttonStyle(.plain)
      }
    }
    .padding(5).background(Color.black.opacity(0.28), in: Capsule())
    .contentShape(Capsule())
    .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { v in
      if dialStart == nil { dialStart = camera.zoom }
      camera.followZoom(clampZoom((dialStart ?? 1) * pow(2, -Double(v.translation.width) / 110)))
    }.onEnded { _ in dialStart = nil; camera.endZoomGesture() })
    .disabled(!camera.ready)
    .opacity(camera.zoomPresets.isEmpty ? 0 : 1)
  }
  /// o que falta subir; tocar abre a fila
  private var uploadLine: some View {
    Button { openTakes() } label: {
      HStack(spacing: 6) {
        Image(systemName: stream.health == .offline ? "icloud.slash" : "icloud.and.arrow.up").font(.system(size: 11, weight: .bold))
        Text(stream.line.isEmpty ? "Subindo pra nuvem" : stream.line).lineLimit(1)
        Text("· " + Kit.size(Int64(stream.pendingMB * 1_000_000))).fixedSize()
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).opacity(0.7)
      }
      .font(.system(size: 11, weight: .semibold)).foregroundStyle(stream.health == .offline || stream.health == .error ? rec : stream.health == .slow ? .yellow : .white.opacity(0.85))
      .padding(.horizontal, 10).padding(.vertical, 4).background(Color.black.opacity(0.45), in: Capsule())
      .padding(.vertical, 8).padding(.horizontal, 12).contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(camera.finishing).accessibilityLabel("Fila de envio")
  }
  // rodapé SEM fundo: só os três botões sobre a imagem. Área de toque (0.9.2): gravar = 150 pt de largura na faixa inteira,
  // PARAR (gravando) = 220 pt; galeria e câmera = 84 pt; o resto da faixa engole o toque (nunca vira foco/luz)
  // VÍDEO | FOTO, como na câmera do iPhone (a foto abre a área de fotografia com sessão própria)
  private var modeRow: some View {
    HStack(spacing: 26) {
      Text("VÍDEO").font(.system(size: 13, weight: .heavy)).foregroundStyle(gold)
      Button { panel = nil; fxOpen = false; camera.renderer.paused = true; MotionHub.shared.stop(); camera.close { Task { @MainActor in photoMode = true } } } label: {
        Text("FOTO").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.85)).padding(.vertical, 6).padding(.horizontal, 8).contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(!camera.ready).accessibilityLabel("Modo foto")
      Button { panel = nil; fxOpen = false; camera.renderer.paused = true; MotionHub.shared.stop(); camera.close { Task { @MainActor in scanMode = true } } } label: {
        Text("SCAN 3D").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.85)).padding(.vertical, 6).padding(.horizontal, 8).contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(!camera.ready || camera.recording).accessibilityLabel("Scanner 3D")
    }
  }
  private var bottomRow: some View {
    HStack(spacing: 0) {
      Button { openTakes() } label: {
        Group {
          if let thumb = camera.lastThumb {
            Image(uiImage: thumb).resizable().scaledToFill().frame(width: 50, height: 50).clipShape(RoundedRectangle(cornerRadius: 12))
              .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.8), lineWidth: 1.5))
          } else {
            Image(systemName: "photo.stack").font(.system(size: 20, weight: .semibold)).frame(width: 50, height: 50)
              .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.white)
          }
        }.rotationEffect(.degrees(iconAngle))
          .frame(width: 84, height: 100).contentShape(Rectangle())
      }.buttonStyle(.plain).opacity(camera.recording ? 0 : 1).disabled(camera.recording || camera.finishing).accessibilityLabel("Tomadas")
      Spacer(minLength: 0)
      Button(action: shutter) {
        ZStack {
          Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
          RoundedRectangle(cornerRadius: camera.recording ? 7 : 31).fill(rec).frame(width: camera.recording ? 30 : 62, height: camera.recording ? 30 : 62)
          if camera.finishing { ProgressView().tint(.white) }
        }
        .frame(width: camera.recording ? 220 : 150, height: 100).contentShape(Rectangle())
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: camera.recording)
      }.buttonStyle(.plain).disabled(!camera.ready).accessibilityLabel(camera.recording ? "Parar gravação" : "Gravar")
      Spacer(minLength: 0)
      Button { camera.flip() } label: {
        Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 20, weight: .semibold)).frame(width: 50, height: 50)
          .background(Color.black.opacity(0.45), in: Circle()).foregroundStyle(.white).rotationEffect(.degrees(iconAngle))
          .frame(width: 84, height: 100).contentShape(Rectangle())
      }.buttonStyle(.plain).opacity(camera.recording ? 0 : 1).disabled(camera.recording || camera.finishing || !camera.ready).accessibilityLabel("Trocar câmera")
    }
    .padding(.horizontal, 10)
    .frame(height: 100)
    .contentShape(Rectangle()).onTapGesture {}   // a faixa inteira nunca vira foco/luz
  }

  // ---------------------------------------------------------------- ajustes
  private var settingsSheet: some View {
    NavigationStack {
      Form {
        NativeCameraSettings(camera: camera, configuringDisabled: camera.recording || camera.finishing || !camera.ready)
        SendSettings(camera: camera) { settings = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { openTakes() } }
        Section("Conta e biblioteca") {
          Text(cloud.email ?? "Você ainda não entrou na conta")
          Text(cloud.status).font(.caption)
          Button("Entrar / gerenciar conta") { settings = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { open(.account) } }.disabled(camera.recording || camera.finishing)
          Button("Rec completo (web: ao vivo, chroma, galeria)") { settings = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { open(.rec) } }.disabled(camera.recording || camera.finishing)
          if let file = camera.recoverableFile { ShareLink("Exportar captura preservada", item: file) }
        }
        Section {
          Toggle("Módulo Instagram", isOn: $ig.enabled)
          Text(ig.enabled ? "Ligado: botão de abertura no topo. Publicar (sempre com aprovação), Editados, Perfil real e Ao vivo nos 2 Instagrams do Cowboy, usando tudo que a câmera grava." : "Desligado: nada do Instagram aparece nem roda.").font(.caption2)
        } header: { Text("Instagram (teste)") }
        Section("Espaço 3D com posição (ARKit)") {
          Button("Chão 3D / rastreamento 6DoF") {
            settings = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { camera.close { Task { @MainActor in arPresentation = true } } }
          }.disabled(camera.recording || camera.finishing)
          Text("O botão 3D da câmera é o guia pelo giroscópio (gira em volta). Este modo rastreia também o deslocamento (ARKit) e manda as poses pro Blender; usa os formatos do ARKit, sem Apple Log nem estabilização.").font(.caption2)
        }
        Section { Text("Cowboy Rec \(Self.version)").font(.caption).foregroundStyle(.secondary) }
      }.navigationTitle("Câmera").toolbar { Button("OK") { settings = false } }
    }.presentationDetents([.medium, .large])
  }

  static var version: String {
    let i = Bundle.main.infoDictionary
    return "\(i?["CFBundleShortVersionString"] as? String ?? "?") (\(i?["CFBundleVersion"] as? String ?? "?"))"
  }

  // ---------------------------------------------------------------- ações
  private func shutter() {
    if camera.recording { UIImpactFeedbackGenerator(style: .medium).impactOccurred(); camera.stopRecording(); return }
    guard let owner = cloud.owner else { open(.account); return }
    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    withAnimation(.easeOut(duration: 0.15)) { panel = nil; assistOpen = false; statusOpen = false }
    camera.record(owner: owner, aspect: tools.aspect, look: LookPreset.named(camera.lookID))
  }
  private func open(_ destination: CowboyPortal) { camera.close(); portal = destination }
  /// a tela abre na hora e a câmera fecha por baixo: ligada, ela segura o som e esquenta junto com o 4K do tocador
  private func openTakes() {
    guard !camera.recording, !camera.finishing else { return }
    panel = nil; fxOpen = false; statusOpen = false; manual = nil; assistOpen = false; takesOpen = true
    camera.renderer.paused = true; MotionHub.shared.stop(); camera.close()
  }
  private var takesCover: some View {
    TakesView(owner: cloud.owner, openGallery: { toGallery = true; takesOpen = false }, close: { takesOpen = false })
  }
  private func takesClosed() {
    camera.renderer.paused = false
    if toGallery { toGallery = false; open(.library) } else { TakeSound.settled { if !takesOpen && portal == nil { camera.start() } } }
  }
  /// os botões do aparelho (volume, Controle da Câmera, gimbal) só gravam com a câmera na frente; com outra tela por cima o volume volta a ser volume
  private var shutterKeys: Bool {
    let covered = settings || igOpen || photoMode || scanMode || arPresentation || takesOpen || portal != nil
    return camera.ready && !camera.finishing && !covered
  }
  // o quadrado e o sol ficam 3 s depois do último toque/arrasto (como no iPhone) e somem devagar
  private func holdFocusUI() {
    focusToken += 1; let tk = focusToken
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if focusToken == tk && sunStart == nil { withAnimation(.easeOut(duration: 0.35)) { focusPoint = nil } } }
  }
  private func flash(_ text: String) {
    toast = text
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { if toast == text { toast = nil } }
  }
  private func updateIconAngle() {
    let o = UIDevice.current.orientation
    let a: Double? = o == .portrait ? 0 : o == .landscapeLeft ? 90 : o == .landscapeRight ? -90 : o == .portraitUpsideDown ? 180 : nil
    if let a, a != iconAngle { withAnimation(.easeInOut(duration: 0.25)) { iconAngle = a } }
  }
  private func updateAngle() {
    let o = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.interfaceOrientation ?? .portrait
    let angle: Double = o == .landscapeLeft ? 180 : o == .landscapeRight ? 0 : o == .portraitUpsideDown ? 270 : 90
    if angle != interfaceAngle { interfaceAngle = angle }
    camera.setPreviewAngle(angle)
  }
}

/// ENVIO (Ajustes): o que está acontecendo, as chaves que valem na hora e o caminho pra fila de verdade, que mora nas Tomadas
struct SendSettings: View {
  @ObservedObject var camera: NativeCamera
  let openTakes: () -> Void
  @ObservedObject private var stream = CloudStream.shared
  @State private var wifi = CloudStream.wifiOnly
  @State private var paused = CloudStream.pausedAll
  @State private var again = NativeCamera.autoResume
  var body: some View {
    Section("Envio pra nuvem") {
      Text(stream.line.isEmpty ? "Tudo na nuvem" : stream.line).font(.subheadline)
      Button("Ver tomadas e fila", action: openTakes).disabled(camera.recording || camera.finishing)
      Button("Tentar enviar agora") { Task { await CowboyCloud.shared.refresh(); CloudStream.shared.kick(); ProResUploader.shared.wake() } }.disabled(paused)
      Toggle("Enviar só no Wi-Fi", isOn: $wifi).onChange(of: wifi) { _, v in CloudStream.wifiOnly = v }
      Toggle("Pausar todos os envios", isOn: $paused).onChange(of: paused) { _, v in CloudStream.pausedAll = v; if !v { ProResUploader.shared.wake() } }
      if paused { Text("Nada sobe até você desligar esta chave. As gravações ficam no iPhone.").font(.caption2).foregroundStyle(.orange) }
      Text(camera.masterMode
        ? "Gravando, tudo fica no iPhone e nada sobe: o aparelho trabalha só pro arquivo. Ao parar, a tomada sobe sozinha. A cópia do iPhone só sai depois que a nuvem confirma a tomada inteira."
        : "Cada segundo é salvo no iPhone na hora e sobe enquanto grava. A cópia do iPhone só sai depois que a nuvem confirma a tomada inteira.").font(.caption2)
    }
    Section("Gravação") {
      Picker("Taxa de gravação", selection: Binding(get: { camera.bitrateChoice }, set: { camera.setBitrate($0) })) {
        ForEach(NativeCamera.bitrates.indices, id: \.self) { i in Text(NativeCamera.bitrates[i].label).tag(i) }
      }.disabled(camera.recording)
      Text("Automática: a melhor taxa pro formato; com pouco espaço no iPhone ela baixa sozinha pra caber mais tempo. Não muda o mestre ProRes.").font(.caption2)
      Toggle("Voltar a gravar sozinho", isOn: $again).onChange(of: again) { _, v in NativeCamera.autoResume = v }
      Text("Se uma ligação ou o sistema interromper a câmera no meio, a gravação recomeça sozinha em outra tomada assim que a câmera volta.").font(.caption2)
    }
  }
}

/// só estes dois pedaços da tela se refazem a cada leitura (antes o medidor refazia a tela inteira ~16× por segundo)
struct LiveClock: View { @ObservedObject var live: CameraLive; var body: some View { Text(live.clock) } }
struct LiveMeter: View {
  @ObservedObject var model: AudioMeterModel
  var noiseOn = false
  var onMic: () -> Void = {}
  var body: some View { AudioMeter(levels: model.levels, holds: model.holds, clip: model.clip, noiseOn: noiseOn, onMic: onMic) }
}

// Medidor de áudio: uma barra por canal, verde até -12 dB, amarelo até -6, vermelho acima; traço = pico dos últimos 1,5 s;
// "CLIP" acende se estourar. Escala -60…0 dBFS.
struct AudioMeter: View {
  let levels: [Float]
  let holds: [Float]
  let clip: Bool
  var noiseOn = false
  var onMic: () -> Void = {}
  private func x(_ db: Float) -> CGFloat { CGFloat(max(0, min(1, (db + 60) / 60))) }
  var body: some View {
    HStack(spacing: 6) {
      Button(action: onMic) {
        HStack(spacing: 2) {
          Image(systemName: "mic.fill").font(.system(size: 10, weight: .bold))
          if noiseOn { Image(systemName: "waveform.badge.minus").font(.system(size: 9, weight: .bold)) }
        }.foregroundStyle(levels.allSatisfy { $0 <= -79 } ? Color.red : noiseOn ? Color(red: 1, green: 0.8, blue: 0) : .white.opacity(0.8))
        .padding(.horizontal, 6).padding(.vertical, 3).background(.white.opacity(0.12), in: Capsule())
      }.buttonStyle(.plain)
      VStack(spacing: 2) {
        ForEach(Array(levels.enumerated()), id: \.offset) { i, db in
          GeometryReader { g in
            ZStack(alignment: .leading) {
              Capsule().fill(Color.white.opacity(0.12))
              LinearGradient(stops: [.init(color: .green, location: 0), .init(color: .green, location: 0.78), .init(color: .yellow, location: 0.86), .init(color: .red, location: 0.95)], startPoint: .leading, endPoint: .trailing)
                .mask(alignment: .leading) { Capsule().frame(width: g.size.width * x(db)) }
              if i < holds.count { Rectangle().fill(Color.white).frame(width: 2).offset(x: max(0, g.size.width * x(holds[i]) - 2)) }
            }
          }.frame(height: levels.count > 1 ? 3 : 5)
        }
      }
      Text(clip ? "CLIP" : String(format: "%.0f", max(-60, levels.max() ?? -80)))
        .font(.system(size: 9, weight: .heavy, design: .monospaced)).foregroundStyle(clip ? Color.red : .white.opacity(0.75)).frame(width: 30, alignment: .trailing)
    }.frame(height: 12).padding(.horizontal, 2)
  }
}

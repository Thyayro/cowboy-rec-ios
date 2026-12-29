import AVFoundation
import QuartzCore
import UIKit

// ZOOM COMO O DA CÂMERA DO IPHONE, no ritmo dos QUADROS da câmera (não da tela):
// - toque numa lente: deslizamento com velocidade constante em escala logarítmica (como a rampa nativa), mas aplicado POR
//   QUADRO aqui (0.7.5) — a rampa nativa do AVFoundation muda o zoom por dentro, sem dizer quando cada valor entra; aqui
//   cada valor posto tem hora exata (registro abaixo), e a prévia estabilizada sabe o zoom de cada quadro atrasado;
// - pinça/roda: o alvo segue o dedo e o zoom anda um passo amortecido POR QUADRO capturado (chamado pela saída de vídeo).
// 0.5.9 atualizava a 120 Hz pela tela com a câmera a 60 qps: passos irregulares no meio da escala.
final class ZoomDriver: @unchecked Sendable {
  weak var device: AVCaptureDevice?
  private let lock = NSLock()
  private var target: CGFloat?
  private var lastTick = 0.0
  private var lastTickWall = 0.0   // quando o último quadro CHEGOU (relógio de agora)
  // FREIO SEM TREMOR: ao soltar os dedos eles não saem juntos e a distância entre eles muda nos últimos milissegundos — o
  // iOS entrega isso como um vai-e-volta da pinça (pior no zoom IN, dedos afastados). Inversão de direção pequena (< 4%)
  // é ignorada; inversão de verdade (o filmmaker decidiu voltar) passa.
  private var gestureDir: Double = 0
  private var gestureRef: CGFloat = 0
  // deslizamento do toque (por quadro)
  private var glidePlan: (from: CGFloat, to: CGFloat, dur: Double, t0: Double?, curve: ClickZoom)?
  // tela sem atraso (0.15.0): a tela segue a própria curva do clique (ver ZoomLead)
  weak var lead: ZoomLead?
  weak var fileLead: FileLead?   // o arquivo recebe os mesmos comandos, no horário do conteúdo de cada quadro
  var leadOn: (() -> Bool)?
  // REGISTRO DE CADA VALOR POSTO (hora exata, valor) — o zoom que um quadro carrega é o último valor posto até a hora de
  // captura dele menos a "trava" do aparelho (calibrada; ver ZoomCalibration)
  private var setLog: [(Double, Double)] = []
  private var glideGen = 0
  // ZOOM DIGITAL NA ULTRA (0.8.7) — regra do filmmaker: pinça que parte do 0,5× fica na 0,5. Travar a lente (.locked, 0.8.5)
  // CONGELOU o foco em 1,000 (infinito) no 16 Pro Max (medido nos trechos + relatos de outros devs). Então o iPhone fica no
  // automático e a pinça leva o zoom do aparelho só até 0,99× (abaixo do 1× a principal nem pode entrar = sem alternar);
  // dali pra frente a ampliação é DIGITAL do app, na tela (na hora) e no arquivo (pelo pts de cada quadro).
  private var digitalTarget = 1.0, digitalNow = 1.0
  private var digitalLog: [(Double, Double)] = []   // (pts, ampliação digital)
  private var digitalGlide: (fromRaw: Double, toRaw: Double, devFrom: Double, devTo: Double, t0: Double?, dur: Double)?
  var digital: Double { lock.lock(); defer { lock.unlock() }; return digitalNow }
  // ampliação digital do quadro captado em p (arquivo)
  func digital(at p: Double) -> Double {
    lock.lock(); defer { lock.unlock() }
    guard let first = digitalLog.first else { return digitalNow }
    if p < first.0 { return 1 }
    return digitalLog.last(where: { $0.0 <= p })?.1 ?? 1
  }
  func setDigital(_ v: Double) {
    lock.lock(); defer { lock.unlock() }
    digitalGlide = nil; digitalTarget = max(1, v)
    if CACurrentMediaTime() - lastTickWall > 0.25 { digitalNow = digitalTarget; digitalLog.append((CACurrentMediaTime(), digitalNow)) }   // sem quadros: direto
  }
  // toque numa lente saindo do digital: a parte digital desce acompanhando o progresso REAL da rampa do aparelho — a tela
  // anda sempre pro mesmo lado (sem mergulho nem passar do ponto)
  func leaveDigital(toRaw: Double, dur: Double) {
    lock.lock(); defer { lock.unlock() }
    digitalTarget = 1
    guard digitalNow > 1.0005, let d = device else { digitalGlide = nil; return }
    let dev = Double(d.videoZoomFactor)
    digitalGlide = (dev * digitalNow, toRaw, dev, toRaw, nil, max(0.25, dur))
  }

  func attach(_ d: AVCaptureDevice) { lock.lock(); device = d; target = nil; glidePlan = nil; setLog = []; digitalTarget = 1; digitalNow = 1; digitalLog = []; digitalGlide = nil; lock.unlock() }
  private func clamp(_ d: AVCaptureDevice, _ z: CGFloat) -> CGFloat { max(d.minAvailableVideoZoomFactor, min(d.maxAvailableVideoZoomFactor, z)) }
  private func configure(_ d: AVCaptureDevice, _ body: () -> Void) {
    _ = CowboyObjC.catching { if (try? d.lockForConfiguration()) != nil { body(); d.unlockForConfiguration() } }
  }
  // põe o zoom e registra a hora (lock do driver NÃO segurado)
  private func put(_ d: AVCaptureDevice, _ z: CGFloat) {
    configure(d) { if d.isRampingVideoZoom { d.cancelVideoZoomRamp() }; d.videoZoomFactor = z }
    let now = CACurrentMediaTime()
    lock.lock()
    if setLog.last?.1 != Double(z) { setLog.append((now, Double(z))); if setLog.count > 1200 { setLog.removeFirst(setLog.count - 1200) } }
    lock.unlock()
  }
  // zoom que o quadro captado em p carrega pelo registro (trava + suavização calibradas; nil = sem registro cobrindo)
  func zoom(forFrame p: Double, fit: ZoomFit) -> Double? {
    lock.lock(); defer { lock.unlock() }
    return ZoomLag.model(setLog, p, fit)
  }
  // último zoom posto até t (conteúdo do quadro na tela sem atraso); o que foi posto por fora do registro vale pelo aparelho
  func zoomSet(until t: Double) -> Double? {
    lock.lock(); defer { lock.unlock() }
    guard let d = device, let l = setLog.last else { return nil }
    let real = Double(d.videoZoomFactor)
    if t - l.0 > 0.1 && abs(log(real / l.1)) > 0.003 { return real }
    return setLog.last(where: { $0.0 <= t })?.1 ?? setLog.first?.1
  }
  var lastSet: (Double, Double)? { lock.lock(); defer { lock.unlock() }; return setLog.last }
  func setLogSnapshot() -> [(Double, Double)] { lock.lock(); defer { lock.unlock() }; return setLog }

  // gesto: só atualiza o alvo; quem anda é o tick de cada quadro
  func follow(_ factor: CGFloat) {
    lock.lock(); glideGen += 1
    guard let d = device else { lock.unlock(); return }
    if glidePlan != nil { lead?.cancel(); fileLead?.cancel(at: CACurrentMediaTime()) }
    glidePlan = nil
    var z = clamp(d, factor)
    if let cur = target, gestureRef > 0 {
      let step = log(Double(z / gestureRef))
      if gestureDir != 0 && step * gestureDir < 0 && abs(step) < 0.04 { z = cur }      // tremor de soltar: segura
      else if abs(step) > 0.004 { gestureDir = step > 0 ? 1 : -1; gestureRef = z }
    } else { gestureRef = z; gestureDir = 0 }
    target = z
    // sem quadro há mais de 250 ms (saída parada): o gesto não pode "travar" — aplica direto
    let direct = CACurrentMediaTime() - lastTickWall > 0.25
    lock.unlock()
    if direct { put(d, z) }
  }
  private var stuck = 0
  private var lastCur: CGFloat = 0
  var onStuck: ((String) -> Void)?
  private var trace: [String] = []
  private var traceUntil = 0.0
  var onTrace: ((String) -> Void)?
  func endFollow() { lock.lock(); gestureDir = 0; gestureRef = 0; traceUntil = lastTick + 1.2; trace = []; lock.unlock() }   // soltou o dedo: o zoom termina de chegar no alvo (amortecido) e para sozinho
  // lente: deslizamento com velocidade constante (em potências de 2), um valor por quadro
  // ZOOM DE EDIÇÃO (0.9.0): o toque numa lente vai QUADRO A QUADRO por uma rampa que acelera do parado e desacelera até
  // parar (ease in-out), na duração pedida (rápido ≈ 0,13–0,16 s). A rampa NATIVA não obedece a velocidade: acelera devagar
  // por dentro, e a chegada em 3 etapas (0.8.8) pegava o zoom no meio do caminho — medido nos trechos da 0.8.9: 0,5→1 levava
  // 1,1 s em vez de 0,3, e o "rápido" ficava MAIS lento que o lento. Aqui cada valor tem hora exata (registro `setLog`).
  @discardableResult func glide(to factor: CGFloat, seconds: Double = 0.32, floor minDur: Double = 0.15) -> Double {
    lock.lock(); target = nil; glidePlan = nil; gestureDir = 0; gestureRef = 0; glideGen += 1; let d = device; lock.unlock()
    guard let d else { return 0 }
    let to = clamp(d, factor), from = d.videoZoomFactor
    let stops = abs(log2(Double(to / from)))
    guard stops > 0.003 else { return 0 }
    let dur = max(minDur, seconds * (0.7 + 0.3 * min(1, stops / 3.3)))
    // cruza troca de lente: cauda que desacelera até a lente de destino entrar (GlideCurve, 0.11.12)
    let sw = d.isVirtualDevice ? d.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue } : []
    let old = GlideCurve(from: Double(from), to: Double(to), dur: dur, switches: sw)
    // 0.15.0: mais curto e com speed ramp (arranca rápido, freia longo); na tela sem atraso, tela e aparelho têm curvas próprias
    let led = lead != nil && (leadOn?() ?? false)
    let curve = ClickZoom(from: Double(from), to: Double(to), dur: old.total, wideSwitch: d.isVirtualDevice ? (sw.first ?? 0) : 0, lead: led)
    if led { lead?.begin(curve) }
    fileLead?.begin(curve, at: CACurrentMediaTime())
    // IN e OUT usam a MESMA curva por quadro e a MESMA duração do modo.
    // A rampa nativa do OUT impunha ~0,6 s mesmo com alvo rápido (~0,15 s).
    // Nenhum recorte da prévia simula o avanço: cada passo vai à câmera real.
    configure(d) { if d.isRampingVideoZoom { d.cancelVideoZoomRamp() } }
    lock.lock(); glidePlan = (from, to, curve.deviceT, nil, curve); let direct = CACurrentMediaTime() - lastTickWall > 0.25; lock.unlock()
    // OUT não salta ao alvo se a saída estiver temporariamente sem quadros.
    // O plano começa no primeiro quadro disponível; o IN conserva seu caminho.
    if direct && to >= from { put(d, to) }
    Diag.step("zoom-clique", ["de": Double(from), "para": Double(to), "tela_ms": Int(curve.screenT * 1000), "aparelho_ms": Int(curve.deviceT * 1000),
      "cruza_ms": Int(curve.tc * 1000), "tela_propria": led ? "sim" : "nao"])
    return curve.total
  }
  // degrau direto (calibração)
  func jump(to factor: CGFloat) {
    lock.lock(); glideGen += 1; target = nil; glidePlan = nil; gestureDir = 0; gestureRef = 0; let d = device; lock.unlock()
    guard let d else { return }
    lead?.cancel(); fileLead?.cancel(at: CACurrentMediaTime())
    put(d, clamp(d, factor))
  }
  // um passo por quadro capturado (fila da saída de vídeo)
  func frameTick(_ t: Double) {
    lock.lock()
    guard let d = device else { lock.unlock(); return }
    let dt = lastTick == 0 ? 1.0 / 60 : min(0.05, max(0.004, t - lastTick)); lastTick = t; lastTickWall = CACurrentMediaTime()
    // zoom digital: amortecido como a pinça; saindo por toque de lente, segue a rampa do aparelho
    var dNew = digitalNow
    if var g = digitalGlide {
      if g.t0 == nil { g.t0 = t; digitalGlide = g }
      let dev = Double(d.videoZoomFactor)
      var prog = abs(log(g.devTo / g.devFrom)) > 0.02 ? log(dev / g.devFrom) / log(g.devTo / g.devFrom) : (t - g.t0!) / g.dur
      prog = min(1, max(0, prog))
      dNew = prog >= 1 ? 1 : max(1, g.fromRaw * pow(g.toRaw / g.fromRaw, prog) / max(1e-6, dev))
      if prog >= 1 { digitalGlide = nil }
    } else if abs(log(digitalTarget / digitalNow)) > 0.0006 {
      dNew = exp(log(digitalNow) + log(digitalTarget / digitalNow) * (1 - exp(-dt / 0.07)))
    } else { dNew = digitalTarget }
    if dNew != digitalNow { digitalNow = dNew; digitalLog.append((t, dNew)); if digitalLog.count > 1200 { digitalLog.removeFirst(digitalLog.count - 1200) } }
    if var g = glidePlan {
      if g.t0 == nil {
        g.t0 = t; glidePlan = g
        // o passo posto agora aparece no PRÓXIMO quadro: a curva da tela conta dali
        lead?.started(at: t + dt - 1.0 / 60 + ZoomLead.contentLag)
        fileLead?.started(at: t + dt - 1.0 / 60 + ZoomLead.contentLag)
      }
      // o 1º quadro do deslizamento já anda um passo (igual à rampa nativa); rampa de edição: acelera do parado e
      // desacelera até parar — cruzando lente, com a cauda da GlideCurve
      let tt = t - g.t0! + 1.0 / 60
      let done = tt >= g.dur
      let z = CGFloat(g.curve.device(tt))
      if done { glidePlan = nil }
      let kk = done ? 1.0 : 0.0
      lock.unlock()
      put(d, clamp(d, z))
      if kk >= 1 {
        Diag.step("zoom-frame-sync-v1", ["de": Double(g.from), "para": Double(g.to),
          "pedido_ms": Int(g.dur * 1000), "decorrido_ms": Int((t - g.t0! + 1.0 / 60) * 1000),
          "real": Double(d.videoZoomFactor)])
      }
      return
    }
    guard let tgt = target else { lock.unlock(); return }
    lock.unlock()
    let cur = d.videoZoomFactor
    lock.lock()
    if traceUntil > 0 {
      if t < traceUntil { trace.append(String(format: "%.4f", Double(cur))) }
      else { let txt = "alvo \(String(format: "%.4f", Double(tgt))) | " + trace.joined(separator: " "); trace = []; traceUntil = 0; lock.unlock(); onTrace?(txt); lock.lock() }
    }
    lock.unlock()
    let diff = log(Double(tgt / cur))
    guard abs(diff) > 0.0006 else { stuck = 0; lastCur = cur; return }
    // zoom que NÃO anda: alvo longe e o zoom real parado quadro após quadro (ex.: limite digital da ultra travada)
    if abs(diff) > 0.03 && abs(cur - lastCur) < cur * 0.0004 { stuck += 1 } else { stuck = 0 }
    lastCur = cur
    if stuck == 8 {
      stuck = -60   // espera ~1 s antes de avisar de novo
      onStuck?("alvo \(tgt) atual \(cur) min \(d.minAvailableVideoZoomFactor) max \(d.maxAvailableVideoZoomFactor) rampa \(d.isRampingVideoZoom) lente \(d.activePrimaryConstituent?.deviceType.rawValue ?? "-") troca \(d.primaryConstituentDeviceSwitchingBehavior.rawValue)")
    }
    let next = clamp(d, CGFloat(exp(log(Double(cur)) + diff * (1 - exp(-dt / 0.07)))))
    put(d, next)
  }
}

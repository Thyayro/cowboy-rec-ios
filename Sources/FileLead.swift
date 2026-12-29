import Foundation

// O PULO DA LENTE NO ARQUIVO (0.15.0) — até a 0.14.15 o arquivo e o mestre ProRes guardavam o quadro como saiu do iPhone: na
// troca de lente a imagem pulava de lugar. Aqui o arquivo passa pela MESMA conta da tela (ZoomLead), com a medida feita nos
// PRÓPRIOS quadros do arquivo. O quadro estabilizado chega ~0,45 s depois do rápido, então os comandos de zoom entram numa
// fila e valem no horário do CONTEÚDO de cada quadro; a saída rápida avisa a troca antes (paralaxe já medida, quadro da velha
// guardado só na hora certa — guardar sempre roubaria buffer da câmera).
// Fora da troca o quadro segue INTACTO (nenhuma conta, nenhum bit mudado).
final class FileLead: @unchecked Sendable {
  private enum Event { case begin(ClickZoom), started(Double), cancel }
  private let lock = NSLock()
  private var events: [(t: Double, e: Event)] = []
  private var hints: [Double] = []
  private var on = false
  private var beginAt = 0.0, planUntil = 0.0
  let lead = ZoomLead()
  init() { lead.keeps = false; lead.calm = 0.45 }

  // gravação começou/terminou (sem gravar, nada se acumula)
  func reset(on v: Bool) { lock.lock(); on = v; events = []; hints = []; planUntil = 0; lock.unlock(); lead.reset() }
  func begin(_ p: ClickZoom, at t: Double) { lock.lock(); if on { beginAt = t; events.append((t, .begin(p))) }; lock.unlock() }
  func started(at t0: Double) { lock.lock(); if on { events.append((beginAt, .started(t0))) }; lock.unlock() }
  func cancel(at t: Double) { lock.lock(); if on { events.append((t, .cancel)) }; lock.unlock() }
  // a saída rápida viu a lente mudar no quadro captado em t
  func hint(at t: Double) { lock.lock(); if on { hints.append(t); if hints.count > 8 { hints.removeFirst() } }; lock.unlock() }

  // vale guardar o quadro captado em p como "último da lente velha"? (late = segundos entre a captura e a chegada dele aqui)
  func wantsKeep(_ p: Double, late: Double) -> Bool {
    lock.lock(); defer { lock.unlock() }
    return late < 0.1 || p < planUntil || hints.contains { p > $0 - 0.12 && p < $0 + 0.12 }
  }
  // paralaxe medida agora há pouco na saída rápida (crop = corte da estabilização: no arquivo o desvio é maior)
  func learn(_ q: (x: Float, y: Float, t: Double)?, crop: Double) {
    if let q { lead.learn(x: q.x * Float(crop), y: q.y * Float(crop), t: q.t) }
  }
  func frame(t: Double, sid: Int, rank: Int?, prevRank: Int?, zoom: Double, floor: Double, measure: (SwitchGeometry, Bool) -> LensJump.Result?) -> ZoomLead.Out {
    lock.lock()
    var due: [Event] = []
    while let f = events.first, f.t <= t {
      due.append(f.e); events.removeFirst()
      if case .begin(let p) = f.e { planUntil = f.t + p.total + 1.0 }
      if case .cancel = f.e { planUntil = 0 }
    }
    lock.unlock()
    for e in due {
      switch e { case .begin(let p): lead.begin(p); case .started(let x): lead.started(at: x); case .cancel: lead.cancel() }
    }
    return lead.frame(t: t, sid: sid, rank: rank, prevRank: prevRank, zoom: zoom, floor: floor, half: 0.5, measure: measure)
  }
}

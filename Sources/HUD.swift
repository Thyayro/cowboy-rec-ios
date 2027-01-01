import AVKit
import Combine
import SwiftUI
import UIKit

// 0.16.0 — O QUE A PESSOA ENXERGA ENQUANTO FILMA. Uma linha de ícones (sempre na mesma ordem) que abre um cartão por extenso, selos
// que dizem a verdade sobre o mestre, avisos que ficam até o toque, tela apagada e os botões do aparelho. Nada aqui tem relógio próprio
// nem animação: cada pedaço só se refaz quando o número DELE muda.

// ---------------------------------------------------------------- contas e palavras (sem tela)
/// quanto cabe e quadros perdidos. Cópia do CameraLive sem o cronômetro: a faixa não se refaz a cada segundo de gravação
struct HUDRoom: Equatable {
  var main = -1, master = -1, drops = 0
  /// Com o mestre ligado os DOIS arquivos dividem o mesmo espaço: mestre + normal até sobrar 5 GB, daí em diante só o normal. O
  /// CameraLive mede cada um como se gravasse sozinho (88 GB dava "2 h 51", mas acabava em uns 40 min).
  func split(masterOn: Bool, freeGB: Double) -> (total: Int, master: Int) {
    guard masterOn, main > 0, master > 0, freeGB > 5 else { return (main, master) }
    let mainRate: Double = (freeGB - 0.8) / Double(main)       // GB por minuto de cada arquivo (0,8 e 5 GB = as reservas do gravador)
    let masterRate: Double = (freeGB - 5) / Double(master)
    let both: Double = (freeGB - 5) / (mainRate + masterRate)
    let rest: Double = 4.2 / mainRate
    return (min(main, Int(both + rest)), min(master, Int(both)))
  }
}
private struct HUDFeed: ViewModifier {
  let live: CameraLive
  @Binding var room: HUDRoom
  func body(content: Content) -> some View {
    content
      .onReceive(live.$minutesLeft) { v in if room.main != v { room.main = v } }
      .onReceive(live.$masterMinutes) { v in if room.master != v { room.master = v } }
      .onReceive(live.$dropped) { v in if room.drops != v { room.drops = v } }
  }
}

enum HUDInfo {
  static let blue = Color(red: 0.4, green: 0.7, blue: 1)
  static func roomColor(_ m: Int) -> Color { m < 0 || m >= 20 ? .white : m >= 5 ? Kit.gold : Kit.red }
  static func batteryIcon(_ b: Int, _ charging: Bool) -> String {
    if charging { return "battery.100.bolt" }
    return b < 0 || b > 85 ? "battery.100" : b > 60 ? "battery.75" : b > 35 ? "battery.50" : b > 10 ? "battery.25" : "battery.0"
  }
  static func batteryColor(_ b: Int, _ charging: Bool) -> Color { b < 0 || charging || b > 20 ? .white : b > 10 ? Kit.gold : Kit.red }
  static func heatIcon(_ h: Int) -> String { h <= 0 ? "thermometer.low" : h == 1 ? "thermometer.medium" : "thermometer.high" }
  static func heatColor(_ h: Int) -> Color { h <= 0 ? .white.opacity(0.45) : h == 1 ? .white.opacity(0.85) : h == 2 ? Kit.gold : Kit.red }
  static func netIcon(_ n: DeviceStatus.Net) -> String { n == .none ? "wifi.slash" : n == .wifi ? "wifi" : "antenna.radiowaves.left.and.right" }
  /// o motivo do gravador em uma ou duas palavras
  static func short(_ why: String) -> String {
    let w = why.lowercased()
    if w.contains("espaço") || w.contains("gb livres") { return "sem espaço" }
    if w.contains("calor") { return "calor" }
    if w.contains("memória") { return "memória" }
    return "parou"
  }
  static func capital(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
  /// motivo do gravador/da nuvem como frase, com um ponto só no fim
  static func phrase(_ s: String) -> String { capital(s) + (s.hasSuffix(".") || s.hasSuffix("!") || s.hasSuffix("?") ? "" : ".") }
  static func decimal(_ gb: Double) -> String { Kit.size(Int64(max(0, gb) * 1e9)) }
  static func pending(_ c: CloudStream) -> Int64 { Int64(max(0, c.pendingMB) * 1_048_576) }   // a nuvem conta em MB de 1024
  static func kept(_ c: CloudStream) -> [CloudStream.Row] { c.rows.filter { $0.phase == .kept } }
  static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
}

// ---------------------------------------------------------------- 1) a linha de ícones
private struct HUDItem: View {
  let icon: String
  var text = ""
  var color: Color = .white
  var angle: Double = 0
  var width: CGFloat = 16
  var body: some View {
    HStack(spacing: 3) {
      Image(systemName: icon).font(.system(size: 11, weight: .bold)).frame(width: width, height: 16).rotationEffect(.degrees(angle))
      if !text.isEmpty { Text(text).font(.system(size: 11, weight: .semibold)).monospacedDigit().lineLimit(1) }
    }.foregroundStyle(color)
  }
}
/// a linha tem 18 pt; o toque tem 46 (sobra pra baixo, longe do medidor de som)
private struct StripTouch: Shape {
  func path(in r: CGRect) -> Path { Path(CGRect(x: r.minX, y: r.minY - 4, width: r.width, height: max(46, r.height + 28))) }
}

struct StatusStrip: View {
  let live: CameraLive
  let recording: Bool
  let ready: Bool
  let status: String
  let master: MasterState
  let mic: String
  let angle: Double
  let tap: () -> Void
  @ObservedObject private var device = DeviceStatus.shared
  @ObservedObject private var cloud = CloudStream.shared
  @ObservedObject private var up = ProResUploader.shared
  @State private var room: HUDRoom
  init(live: CameraLive, recording: Bool, ready: Bool, status: String, master: MasterState, mic: String, angle: Double, tap: @escaping () -> Void) {
    self.live = live; self.recording = recording; self.ready = ready; self.status = status; self.master = master; self.mic = mic; self.angle = angle; self.tap = tap
    _room = State(initialValue: HUDRoom(main: live.minutesLeft, master: live.masterMinutes, drops: live.dropped))
  }

  var body: some View {
    Button(action: tap) {
      Group { if ready { line } else { waiting } }
        .frame(maxWidth: .infinity).frame(height: 18).contentShape(StripTouch())
    }
    .buttonStyle(.plain).accessibilityLabel("Estado da câmera").accessibilityValue(spoken).accessibilityHint("Abre os detalhes")
    .modifier(HUDFeed(live: live, room: $room))
  }
  private var waiting: some View {
    Text(status).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.85)).lineLimit(1).minimumScaleFactor(0.7)
  }
  // não coube: sai primeiro o nome do microfone, depois a fila do mestre (os dois continuam no cartão)
  private var line: some View {
    ViewThatFits(in: .horizontal) {
      row(micName: true, queue: true)
      row(micName: false, queue: true)
      row(micName: false, queue: false).minimumScaleFactor(0.8)
    }
  }
  private func row(micName: Bool, queue: Bool) -> some View {
    HStack(spacing: 8) {
      HUDItem(icon: HUDInfo.netIcon(device.net), color: device.net == .none ? Kit.gold : .white, angle: angle)
      cloudItem
      HUDItem(icon: "internaldrive", text: room.main < 0 ? "" : Kit.span(minutes: split.total), color: HUDInfo.roomColor(split.total), angle: angle)
      masterItem(queue)
      HUDItem(icon: HUDInfo.batteryIcon(device.battery, device.charging), text: device.battery < 0 ? "" : "\(device.battery)%", color: HUDInfo.batteryColor(device.battery, device.charging), angle: angle, width: 22)
      HUDItem(icon: HUDInfo.heatIcon(device.heat), color: HUDInfo.heatColor(device.heat), angle: angle)
      if room.drops > 0 { HUDItem(icon: "minus.rectangle.fill", text: "\(room.drops)", color: Kit.red, angle: angle) }
      if !mic.isEmpty { HUDItem(icon: "mic.fill", text: micName ? String(mic.prefix(10)) : "", angle: angle) }
    }
  }
  private var split: (total: Int, master: Int) { room.split(masterOn: master.on, freeGB: device.freeGB) }

  private var cloudItem: some View {
    let left = HUDInfo.pending(cloud), kept = HUDInfo.kept(cloud).count
    let bad = kept > 0 || cloud.health == .error
    let waits = left > 1_000_000 || up.pendingGB > 0.01 || recording
    let sending = cloud.rows.contains { $0.phase == .sending }
    let icon: String = bad ? "exclamationmark.icloud.fill" : !waits ? "checkmark.icloud" : cloud.health == .offline ? "icloud.slash" : sending ? "icloud.and.arrow.up" : "icloud"
    let color: Color = bad ? Kit.red : cloud.health == .offline || cloud.health == .slow ? Kit.gold : .white
    return HUDItem(icon: icon, text: left > 1_000_000 ? Kit.size(left) : "", color: color, angle: angle)
  }
  private func masterItem(_ queue: Bool) -> some View {
    HStack(spacing: 5) {
      HUDItem(icon: "film.stack", text: masterText, color: masterColor, angle: angle)
      if queue && up.pendingGB > 0.05 { HUDItem(icon: "arrow.up", text: HUDInfo.decimal(up.pendingGB), color: .white.opacity(0.8), angle: angle, width: 11) }
    }
  }
  private var masterText: String {
    switch master {
    case .off: return ""
    case .ready, .recording: return split.master < 0 ? "" : Kit.span(minutes: split.master)
    case .noSpace: return "sem espaço"
    case .stopped(let why): return HUDInfo.short(why)
    }
  }
  private var masterColor: Color {
    switch master {
    case .off: return .white.opacity(0.35)
    case .noSpace, .stopped: return Kit.red
    case .ready, .recording: return split.master >= 0 && split.master < 5 ? Kit.gold : master == .recording ? HUDInfo.blue : .white
    }
  }
  private var spoken: String {
    guard ready else { return status }
    var p: [String] = []
    if room.main >= 0 { p.append("cabe \(Kit.span(minutes: split.total))") }
    if device.battery >= 0 { p.append("bateria \(device.battery)%") }
    if !masterText.isEmpty { p.append("mestre \(masterText)") }
    if room.drops > 0 { p.append("\(room.drops) quadros perdidos") }
    return p.joined(separator: ", ")
  }
}

// ---------------------------------------------------------------- 2) o cartão por extenso
private struct HUDLine: Identifiable {
  let id: String, icon: String, title: String, detail: String
  var color: Color = .white
}

struct StatusCard: View {
  let live: CameraLive
  let recording: Bool
  let ready: Bool
  let status: String
  let master: MasterState
  let mic: String
  let format: String          // camera.formatShort
  let stabilization: String   // NativeCamera.label(camera.activeMode): a que está valendo, não a pedida
  let angle: Double
  let close: () -> Void
  @ObservedObject private var device = DeviceStatus.shared
  @ObservedObject private var cloud = CloudStream.shared
  @ObservedObject private var up = ProResUploader.shared
  @State private var room: HUDRoom
  init(live: CameraLive, recording: Bool, ready: Bool, status: String, master: MasterState, mic: String, format: String, stabilization: String, angle: Double, close: @escaping () -> Void) {
    self.live = live; self.recording = recording; self.ready = ready; self.status = status; self.master = master; self.mic = mic
    self.format = format; self.stabilization = stabilization; self.angle = angle; self.close = close
    _room = State(initialValue: HUDRoom(main: live.minutesLeft, master: live.masterMinutes, drops: live.dropped))
  }
  private var sideways: Bool { abs(angle) == 90 }

  // de lado o cartão gira inteiro (duas colunas), sem empurrar o resto da tela. Fora do cartão o toque passa: dá pra parar de gravar
  var body: some View {
    Color.clear.frame(maxWidth: .infinity).frame(height: 560).allowsHitTesting(false)
      .overlay(alignment: sideways ? .center : .top) {
        Button(action: close) { card }.buttonStyle(.plain).frame(width: sideways ? 556 : 380).fixedSize(horizontal: false, vertical: true)
          .rotationEffect(.degrees(angle)).accessibilityHint("Toque pra fechar")
      }
      .modifier(HUDFeed(live: live, room: $room))
  }
  private var card: some View {
    let all = lines, half = (all.count + 1) / 2
    return VStack(alignment: .leading, spacing: 10) {
      if sideways {
        HStack(alignment: .top, spacing: 14) { column(Array(all.prefix(half))); column(Array(all.dropFirst(half))) }
      } else { column(all) }
      Text("Toque pra fechar").font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.5)).frame(maxWidth: .infinity)
    }
    .padding(14).background(Color(white: 0.09).opacity(0.96), in: RoundedRectangle(cornerRadius: 18))
    .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.14), lineWidth: 1)).contentShape(Rectangle())
  }
  private func column(_ list: [HUDLine]) -> some View {
    VStack(alignment: .leading, spacing: 9) { ForEach(list) { line($0) } }.frame(maxWidth: .infinity, alignment: .topLeading)
  }
  private func line(_ l: HUDLine) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: l.icon).font(.system(size: 15, weight: .semibold)).foregroundStyle(l.color).frame(width: 26, height: 18)
      VStack(alignment: .leading, spacing: 1) {
        Text(l.title).font(.system(size: 13, weight: .bold)).foregroundStyle(l.color).multilineTextAlignment(.leading)
        if !l.detail.isEmpty { Text(l.detail).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.leading).lineLimit(3) }
      }
    }
  }

  private var lines: [HUDLine] {
    var l: [HUDLine] = []
    if !ready { l.append(HUDLine(id: "camera", icon: "camera.fill", title: status, detail: "", color: Kit.gold)) }
    l.append(roomLine); l.append(masterLine); l.append(cloudLine); l.append(netLine); l.append(batteryLine); l.append(heatLine)
    if room.drops > 0 || recording { l.append(dropLine) }
    l.append(HUDLine(id: "mic", icon: "mic.fill", title: mic.isEmpty ? "Microfone do iPhone" : "Microfone: \(mic)", detail: ""))
    l.append(HUDLine(id: "formato", icon: "video.fill", title: format, detail: "Estabilização: \(stabilization)"))
    l.append(HUDLine(id: "versao", icon: "info.circle", title: "Cowboy Rec \(HUDInfo.version)", detail: "", color: .white.opacity(0.7)))
    return l
  }
  private var split: (total: Int, master: Int) { room.split(masterOn: master.on, freeGB: device.freeGB) }

  private var roomLine: HUDLine {
    let m = split.total, free = HUDInfo.decimal(device.freeGB)
    guard room.main >= 0 else { return HUDLine(id: "espaco", icon: "internaldrive", title: "Medindo o espaço", detail: "") }
    let title = m < 1 ? "Cabe menos de 1 min" : "Cabe \(Kit.span(minutes: m))"
    let detail: String = m >= 20 ? "\(free) livres no iPhone." : recording ? "Pare e libere espaço. \(free) livres." : "Libere espaço antes de gravar. \(free) livres."
    return HUDLine(id: "espaco", icon: "internaldrive", title: title, detail: detail, color: HUDInfo.roomColor(m))
  }
  private var masterLine: HUDLine {
    let m = split.master, fits = m < 0 ? "" : m < 1 ? "Cabe menos de 1 min de mestre. " : "Cabem \(Kit.span(minutes: m)) de mestre. "
    let queue = up.pendingGB > 0.05 ? " Falta enviar \(HUDInfo.decimal(up.pendingGB))." : ""
    let low = m >= 0 && m < 5
    switch master {
    case .off: return HUDLine(id: "mestre", icon: "film.stack", title: "Mestre ProRes desligado", detail: "Liga em Ajustes." + queue, color: .white.opacity(0.7))
    case .ready: return HUDLine(id: "mestre", icon: "film.stack", title: "Mestre ProRes pronto", detail: fits + "Depois segue só a gravação normal." + queue, color: low ? Kit.gold : .white)
    case .recording: return HUDLine(id: "mestre", icon: "film.stack", title: "Gravando o mestre ProRes", detail: fits + "Depois segue só a gravação normal." + queue, color: low ? Kit.gold : HUDInfo.blue)
    case .noSpace: return HUDLine(id: "mestre", icon: "film.stack", title: "Sem espaço pro mestre ProRes", detail: (recording ? "Esta tomada tem só a gravação normal." : "Libere espaço: precisa de 6 GB livres.") + queue, color: Kit.red)
    case .stopped(let why): return HUDLine(id: "mestre", icon: "film.stack", title: "O mestre ProRes parou", detail: HUDInfo.phrase(why) + (recording ? " A gravação normal segue." : "") + queue, color: Kit.red)
    }
  }
  private var cloudLine: HUDLine {
    let kept = HUDInfo.kept(cloud), left = HUDInfo.pending(cloud)
    let wait = left > 1_000_000 ? "Falta enviar \(Kit.size(left))." : ""
    if let k = kept.first {
      let title = kept.count == 1 ? "1 gravação só no iPhone" : "\(kept.count) gravações só no iPhone"
      return HUDLine(id: "nuvem", icon: "exclamationmark.icloud.fill", title: title, detail: HUDInfo.phrase(k.why) + " Abra as Tomadas pra resolver.", color: Kit.red)
    }
    let color: Color = cloud.health == .error ? Kit.red : cloud.health == .offline || cloud.health == .slow ? Kit.gold : .white
    return HUDLine(id: "nuvem", icon: cloud.health == .offline ? "icloud.slash" : cloud.health == .error ? "exclamationmark.icloud.fill" : "icloud", title: cloud.line.isEmpty ? "Nuvem" : HUDInfo.capital(cloud.line),
      detail: wait.isEmpty && cloud.line.isEmpty ? "Nada esperando envio." : wait, color: color)
  }
  private var netLine: HUDLine {
    let icon = HUDInfo.netIcon(device.net)
    switch device.net {
    case .none: return HUDLine(id: "rede", icon: icon, title: "Sem internet", detail: "Pode filmar: fica tudo no iPhone até a rede voltar.", color: Kit.gold)
    case .wifi: return HUDLine(id: "rede", icon: icon, title: "No Wi-Fi", detail: "")
    case .cell: return HUDLine(id: "rede", icon: icon, title: "Na internet do celular", detail: CloudStream.wifiOnly ? "Você escolheu enviar só no Wi-Fi." : "O envio usa o seu plano de dados.")
    }
  }
  private var batteryLine: HUDLine {
    let b = device.battery, c = device.charging
    let tip: String = c ? "Carregando." : b >= 0 && b <= 10 ? "Ligue no carregador agora." : b >= 0 && b <= 20 ? "Ligue no carregador." : ""
    let saver = device.lowPower ? (tip.isEmpty ? "" : " ") + "O modo de pouca energia está ligado." : ""
    return HUDLine(id: "bateria", icon: HUDInfo.batteryIcon(b, c), title: b < 0 ? "Bateria sem leitura" : "Bateria em \(b)%", detail: tip + saver, color: HUDInfo.batteryColor(b, c))
  }
  private var heatLine: HUDLine {
    let h = device.heat, icon = HUDInfo.heatIcon(h)
    if h <= 0 { return HUDLine(id: "calor", icon: icon, title: "Temperatura normal", detail: "") }
    if h == 1 { return HUDLine(id: "calor", icon: icon, title: "iPhone morno", detail: "Esperado filmando em 4K.") }
    if h == 2 { return HUDLine(id: "calor", icon: icon, title: "iPhone quente", detail: "Tire do sol e da capinha.", color: Kit.gold) }
    return HUDLine(id: "calor", icon: icon, title: "iPhone quente demais", detail: "Pare assim que puder e deixe esfriar.", color: Kit.red)
  }
  private var dropLine: HUDLine {
    let n = room.drops
    if n == 0 { return HUDLine(id: "quadros", icon: "checkmark.rectangle", title: "Nenhum quadro perdido", detail: "") }
    return HUDLine(id: "quadros", icon: "minus.rectangle.fill", title: n == 1 ? "1 quadro perdido" : "\(n) quadros perdidos", detail: "A imagem pode dar um salto. Se a cena importa, grave de novo.", color: Kit.red)
  }
}

// ---------------------------------------------------------------- 3) selos do formato
struct FormatBadges: View {
  let log: Bool
  let hdr: Bool
  let master: MasterState
  var body: some View {
    HStack(spacing: 4) {
      if log { badge("LOG", fill: .purple) } else if hdr { badge("HDR", fill: .orange) }
      switch master {
      case .off: EmptyView()
      case .ready: badge("PRORES", fill: .clear, line: HUDInfo.blue)
      case .recording: badge("PRORES", fill: .blue)
      case .noSpace, .stopped: badge("PRORES !", fill: Kit.red).accessibilityLabel("Sem mestre ProRes")
      }
    }
  }
  private func badge(_ text: String, fill: Color, line: Color = .clear) -> some View {
    Text(text).font(.system(size: 10, weight: .heavy)).foregroundStyle(line == .clear ? .white : line).lineLimit(1).fixedSize()
      .padding(.horizontal, 4).padding(.vertical, 1).background(fill, in: RoundedRectangle(cornerRadius: 3))
      .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(line, lineWidth: 1))
  }
}

// ---------------------------------------------------------------- 4) avisos que ficam até o toque
struct HUDNotice: Identifiable {
  let id: String, level: Kit.Level, text: String
  var open: (() -> Void)? = nil
  let close: () -> Void
}
/// os 2 mais graves e quantos faltam (cada aviso tem no máximo 3 linhas: a pilha não passa de 150 pt)
struct BannerStack: View {
  let items: [HUDNotice]
  private var ranked: [HUDNotice] {
    items.enumerated().sorted { a, b in
      let x = a.element.level.rawValue, y = b.element.level.rawValue
      return x == y ? a.offset < b.offset : x > y
    }.map { $0.element }
  }
  var body: some View {
    let list = ranked
    VStack(spacing: 6) {
      ForEach(Array(list.prefix(2))) { banner($0) }
      if list.count > 2 {
        Text("+\(list.count - 2)").font(.system(size: 11, weight: .bold)).foregroundStyle(.white).padding(.horizontal, 9).padding(.vertical, 2)
          .background(Color.black.opacity(0.7), in: Capsule()).allowsHitTesting(false).accessibilityLabel("Mais \(list.count - 2) avisos")
      }
    }
  }
  private func banner(_ n: HUDNotice) -> some View {
    KitBanner(level: n.level, text: n.text, action: n.open.map { (title: "Tomadas", run: $0) }, close: n.close)
  }
}

struct Banners: View {
  @Binding var notice: String          // camera.notice
  let openTakes: (() -> Void)?         // nil = agora não dá pra abrir (gravando): o aviso sai sem o botão
  @ObservedObject private var cloud = CloudStream.shared
  @ObservedObject private var up = ProResUploader.shared
  @ObservedObject private var inbox = AgentInbox.shared
  @State private var seenKept = ""     // fechou o aviso das guardadas: só volta se aparecer outra (a nuvem da faixa segue vermelha)
  init(notice: Binding<String>, openTakes: (() -> Void)?) { _notice = notice; self.openTakes = openTakes }

  var body: some View { BannerStack(items: items) }
  private var items: [HUDNotice] {
    var l: [HUDNotice] = []
    if !notice.isEmpty { l.append(HUDNotice(id: "camera", level: Self.level(notice), text: notice, close: { closeCamera() })) }
    // a parada do mestre chega pelos dois lados: se a câmera já contou, não repete
    let why = up.notice
    if !why.isEmpty && !notice.contains(why) { l.append(HUDNotice(id: "mestre", level: .bad, text: "O mestre ProRes parou: \(why).", close: { ProResUploader.shared.notice = "" })) }
    if let k = keptNotice { l.append(k) }
    if !cloud.notice.isEmpty { l.append(HUDNotice(id: "nuvem", level: cloud.notice.contains("consertada") ? .info : .warn, text: cloud.notice, close: { CloudStream.shared.notice = "" })) }
    for n in inbox.notes {
      let level: Kit.Level = n.sev == "bad" ? .bad : n.sev == "warn" ? .warn : .info
      l.append(HUDNotice(id: "assistente-" + n.id, level: level, text: n.text, close: { AgentInbox.shared.dismiss(n.id) }))
    }
    return l
  }
  private var keptNotice: HUDNotice? {
    let kept = HUDInfo.kept(cloud), key = kept.map(\.id).sorted().joined(separator: "|")
    guard let k = kept.first, key != seenKept else { return nil }
    let text = kept.count == 1 ? "\(k.title) está só no iPhone. \(HUDInfo.phrase(k.why))" : "\(kept.count) gravações estão só no iPhone e não vão subir sozinhas."
    return HUDNotice(id: "guardadas", level: .bad, text: text, open: openTakes, close: { seenKept = key })
  }
  private func closeCamera() {
    if !up.notice.isEmpty && notice.contains(up.notice) { ProResUploader.shared.notice = "" }
    notice = ""
  }
  private static func level(_ t: String) -> Kit.Level {
    let bad = ["parou", "Não começou", "caiu", "com erro", "saiu do ar"]
    return t.hasPrefix("Voltou a gravar") ? .warn : bad.contains(where: { t.contains($0) }) ? .bad : .warn
  }
}

// ---------------------------------------------------------------- 5) apagar a tela gravando
/// Brilho do aparelho: o valor de antes fica no disco, então volta mesmo se o app fechar com a tela apagada (restore() ao abrir)
@MainActor enum ScreenDim {
  private static let key = "brilhoAntes"
  static func dim() {
    if UserDefaults.standard.object(forKey: key) == nil { UserDefaults.standard.set(Double(UIScreen.main.brightness), forKey: key) }
    UIScreen.main.brightness = 0
  }
  static func restore() {
    guard let was = UserDefaults.standard.object(forKey: key) as? Double else { return }
    UIScreen.main.brightness = CGFloat(was)
    UserDefaults.standard.removeObject(forKey: key)
  }
}

/// Engole todos os toques (ninguém para a gravação por engano com a tela preta). `close` recebe o motivo quando acende sozinha.
struct DarkScreen: View {
  let live: CameraLive
  let recording: Bool
  let master: MasterState
  let angle: Double
  let close: (String?) -> Void
  @ObservedObject private var device = DeviceStatus.shared
  @State private var room: HUDRoom
  @State private var left = false
  init(live: CameraLive, recording: Bool, master: MasterState, angle: Double, close: @escaping (String?) -> Void) {
    self.live = live; self.recording = recording; self.master = master; self.angle = angle; self.close = close
    _room = State(initialValue: HUDRoom(main: live.minutesLeft, master: live.masterMinutes, drops: live.dropped))
  }
  private var minutes: Int { room.split(masterOn: master.on, freeGB: device.freeGB).total }
  private var tight: Bool { minutes >= 0 && minutes < 5 }
  private var flat: Bool { device.battery >= 0 && device.battery <= 5 && !device.charging }

  var body: some View {
    watched
      .onAppear { if recording { ScreenDim.dim() } else { leave(nil) } }   // a gravação acabou no mesmo instante do toque: não apaga
      .onDisappear { ScreenDim.restore() }
      .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in ScreenDim.restore() }
      .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in if !left { ScreenDim.dim() } }
  }
  // só acende quando PIORA depois de apagar: quem apagou já sabendo do problema não fica sem conseguir apagar
  private var watched: some View {
    face
      .modifier(HUDFeed(live: live, room: $room))
      .onChange(of: recording) { _, on in if !on { leave(nil) } }
      .onChange(of: master) { was, now in if was.on && !now.on { leave("O mestre ProRes parou. A gravação normal segue.") } }
      .onChange(of: room.drops) { was, now in if now > was { leave(now == 1 ? "1 quadro perdido nesta tomada." : "\(now) quadros perdidos nesta tomada.") } }
      .onChange(of: tight) { _, on in if on { leave("Cabe menos de 5 min no iPhone. Pare e libere espaço.") } }
      .onChange(of: device.heat) { _, h in if h >= 3 { leave("O iPhone está quente demais. Pare assim que puder.") } }
      .onChange(of: flat) { _, on in if on { leave("Bateria em \(device.battery)%. Ligue no carregador agora.") } }
  }
  private var face: some View {
    ZStack {
      Color.black
      VStack(spacing: 10) {
        HStack(spacing: 7) {
          Circle().fill(Kit.red.opacity(0.8)).frame(width: 7, height: 7)
          LiveClock(live: live).font(.system(size: 15, weight: .medium, design: .monospaced)).foregroundStyle(.white.opacity(0.4))
        }
        Text("Dois toques pra acender").font(.system(size: 11)).foregroundStyle(.white.opacity(0.28))
      }.rotationEffect(.degrees(angle))
    }
    .ignoresSafeArea().contentShape(Rectangle()).onTapGesture(count: 2) { leave(nil) }
    .accessibilityElement(children: .ignore).accessibilityLabel("Tela apagada, gravando").accessibilityAddTraits(.isButton).accessibilityAction { leave(nil) }
  }
  private func leave(_ why: String?) {
    guard !left else { return }
    left = true; ScreenDim.restore(); close(why)
  }
}

// ---------------------------------------------------------------- 6) botões do aparelho (volume, Controle da Câmera, fone, gimbal)
/// Um toque começa (ao soltar, como a Apple pede). Parar só segurando 0,6 s: esbarrão no volume não acaba com a tomada.
struct HardwareShutter: UIViewRepresentable {
  let enabled: Bool        // câmera pronta, sem fechar tomada e sem outra tela por cima; falso = o volume volta a ser volume
  let recording: Bool
  let start: () -> Void
  let stop: () -> Void
  let hint: () -> Void     // toque curto gravando: mostrar "Segure pra parar"

  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeUIView(context: Context) -> UIView {
    let view = PassTouch(), c = context.coordinator
    let i = AVCaptureEventInteraction { [weak c] event in
      guard let c else { return }
      let phase = event.phase
      DispatchQueue.main.async { c.handle(phase) }
    }
    view.addInteraction(i); c.interaction = i; c.apply()
    return view
  }
  func updateUIView(_ view: UIView, context: Context) { context.coordinator.latest = self; context.coordinator.apply() }
  static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.end() }

  /// não recebe toque nenhum, só os botões
  final class PassTouch: UIView { override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil } }

  @MainActor final class Coordinator {
    var latest: HardwareShutter
    var interaction: AVCaptureEventInteraction?
    private var pressing = false, wasRecording = false, used = false
    private var hold: Task<Void, Never>?
    init(_ s: HardwareShutter) { latest = s }
    /// com o botão ainda apertado não desliga: o iOS passaria a mexer no volume no meio do aperto
    func apply() { let want = latest.enabled || pressing; if let i = interaction, i.isEnabled != want { i.isEnabled = want } }
    func end() { hold?.cancel(); hold = nil; interaction?.isEnabled = false }
    func handle(_ phase: AVCaptureEventPhase) {
      switch phase {
      case .began: press()
      case .ended: release(true)
      case .cancelled: release(false)
      @unknown default: release(false)
      }
    }
    private func press() {
      hold?.cancel(); hold = nil
      pressing = true; wasRecording = latest.recording; used = !latest.enabled
      guard wasRecording, !used else { return }
      hold = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard !Task.isCancelled else { return }
        self?.held()
      }
    }
    private func held() {
      guard pressing, !used, latest.enabled, latest.recording else { return }
      used = true; latest.stop()
    }
    private func release(_ finished: Bool) {
      hold?.cancel(); hold = nil
      if !pressing { wasRecording = latest.recording; used = false }   // acessório que só avisa o fim do toque
      pressing = false
      defer { apply() }
      guard finished, !used, latest.enabled, wasRecording == latest.recording else { return }   // mudou no meio do aperto: não faz nada
      if wasRecording { latest.hint() } else { latest.start() }
    }
  }
}

// ---------------------------------------------------------------- 7) o que o modo mestre não deixa entrar no arquivo
/// mostrar só com o modo mestre ligado (camera.masterMode)
struct LockNote: View {
  let log: Bool         // camera.logEnabled
  let rawScreen: Bool   // camera.rawScreen: a tela mostra a imagem crua, sem LUT, look nem névoa
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "lock.fill").font(.system(size: 12, weight: .bold)).foregroundStyle(HUDInfo.blue)
      Text(text).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.9)).lineLimit(2).minimumScaleFactor(0.85).frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, 12).padding(.vertical, 6).background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
  }
  private var text: String {
    let file = log ? "O arquivo sai em Log limpo." : "O arquivo sai limpo."
    return file + (rawScreen ? " LUT e look valem só pra cópia. Névoa, desfoque e redutor de ruído não entram." : " LUT e look: só na tela e na cópia. Névoa e desfoque: só na tela. Redutor de ruído não entra.")
  }
}

#if targetEnvironment(simulator)
// ---------------------------------------------------------------- fotos do CI (ver Demo.swift)
private struct HUDStage<Content: View>: View {
  let live: CameraLive
  let recording: Bool
  let master: MasterState
  let mic: String
  let content: Content
  init(_ live: CameraLive, recording: Bool, master: MasterState, mic: String = "", @ViewBuilder content: () -> Content) {
    self.live = live; self.recording = recording; self.master = master; self.mic = mic; self.content = content()
  }
  var body: some View {
    ZStack(alignment: .top) {
      LinearGradient(colors: [Color(white: 0.62), Color(white: 0.34)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
      VStack(spacing: 10) {
        VStack(spacing: 8) {
          HStack {
            HStack(spacing: 5) { Text("4K · 30").font(.system(size: 13, weight: .bold)); FormatBadges(log: true, hdr: false, master: master) }
              .padding(.horizontal, 10).padding(.vertical, 6).background(.white.opacity(0.12), in: Capsule())
            Spacer()
            LiveClock(live: live).font(.system(size: 16, weight: .semibold, design: .monospaced)).padding(.horizontal, 10).padding(.vertical, 4)
              .background(recording ? Kit.red : .white.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
          }.foregroundStyle(.white)
          StatusStrip(live: live, recording: recording, ready: true, status: "", master: master, mic: mic, angle: 0) {}
        }.padding(.horizontal, 12).padding(.vertical, 6).background(Color.black.ignoresSafeArea(edges: .top))
        content.padding(.horizontal, 12)
      }
      Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 14)
    }.preferredColorScheme(.dark).statusBarHidden(true)
  }
}

extension Demo {
  /// COWBOY_DEMO=hud-… → tela pronta (nil = não é cena daqui)
  @MainActor static func hud(_ scene: String) -> AnyView? {
    switch scene {
    case "hud-normal": return hudNormal()
    case "hud-ruim": return hudBad()
    case "hud-cartao": return hudCard(angle: 0)
    case "hud-cartao-deitado": return hudCard(angle: 90)
    case "hud-avisos": return hudBanners()
    case "hud-apagada": return hudDark()
    default: return nil
    }
  }
  @MainActor private static func hudLive(_ seconds: Double, drops: Int, minutes: Int, master: Int) -> CameraLive {
    let l = CameraLive(); l.tick(seconds, drops); l.room(minutes, master); return l
  }
  @MainActor private static func hudTrouble() -> CameraLive {
    DeviceStatus.shared.demo(freeGB: 4.7, battery: 9, charging: false, heat: 3, net: .none)
    let kept = CloudStream.Row(id: "demo-presa", title: "iPhone 09/12 16:20", created: Date(timeIntervalSinceNow: -23 * 86_400), ms: 148_000, bytes: 1_240_000_000, sent: 310_000_000, pieces: 148, got: 37,
      phase: .kept, why: "a nuvem recusou um pedaço", meta: CloudStream.Meta(), playable: true, take: nil, first: false)
    CloudStream.shared.demo(health: .offline, line: "Sem internet: 3 tomadas no iPhone, sobe sozinho quando voltar", pendingMB: 12_400, diskMB: 12_400, rows: [kept])
    ProResUploader.shared.pendingGB = 38.2
    return hudLive(3725, drops: 128, minutes: 4, master: 0)
  }
  @MainActor static func hudNormal() -> AnyView {
    DeviceStatus.shared.demo(freeGB: 88.4, battery: 64, charging: false, heat: 1, net: .wifi)
    CloudStream.shared.demo(health: .ok, line: "Gravando no iPhone: sobe ao parar", pendingMB: 412, diskMB: 412)
    return AnyView(HUDStage(hudLive(754, drops: 0, minutes: 171, master: 38), recording: true, master: .recording) { LockNote(log: true, rawScreen: true) })
  }
  @MainActor static func hudBad() -> AnyView {
    AnyView(HUDStage(hudTrouble(), recording: true, master: .stopped("o iPhone ficou com menos de 5 GB livres"), mic: "AirPods Pro") { LockNote(log: true, rawScreen: false) })
  }
  @MainActor static func hudCard(angle: Double) -> AnyView {
    let live = hudTrouble(), master = MasterState.stopped("o iPhone ficou com menos de 5 GB livres")
    return AnyView(HUDStage(live, recording: true, master: master, mic: "AirPods Pro") {
      StatusCard(live: live, recording: true, ready: true, status: "", master: master, mic: "AirPods Pro", format: "4K · 30", stabilization: "Extrema", angle: angle) {}
    })
  }
  @MainActor static func hudBanners() -> AnyView {
    let items: [HUDNotice] = [
      HUDNotice(id: "1", level: .warn, text: "O microfone mudou para AirPods.", close: {}),
      HUDNotice(id: "2", level: .bad, text: "O mestre ProRes parou em 12:34: o iPhone ficou com menos de 5 GB livres. A gravação principal segue com todos os quadros.", close: {}),
      HUDNotice(id: "3", level: .bad, text: "iPhone 09/12 16:20 está só no iPhone: a nuvem recusou um pedaço.", open: {}, close: {}),
      HUDNotice(id: "4", level: .info, text: "A última tomada ficou um pouco escura.", close: {})
    ]
    return AnyView(HUDStage(hudTrouble(), recording: false, master: .noSpace) { BannerStack(items: items) })
  }
  @MainActor static func hudDark() -> AnyView {
    DeviceStatus.shared.demo(freeGB: 88.4, battery: 64, charging: false, heat: 1, net: .wifi)
    return AnyView(DarkScreen(live: hudLive(3725, drops: 0, minutes: 171, master: 38), recording: true, master: .recording, angle: 0) { _ in }.statusBarHidden(true))
  }
}
#endif

import SwiftUI

/// 0.16.0 — PEÇAS IGUAIS EM TODAS AS TELAS: cores, botão redondo (com o valor embaixo), pílula e aviso. Regra da casa: ícone antes
/// de texto, toque de pelo menos 46 pt, nada se mexe sozinho (gravando, cada quadro de tela é calor).
enum Kit {
  static let gold = Color(red: 1, green: 0.8, blue: 0)
  static let red = Color(red: 1, green: 0.23, blue: 0.19)
  static let dim = Color.black.opacity(0.45)
  enum Level: Int { case info, warn, bad
    var color: Color { self == .info ? .white : self == .warn ? Kit.gold : Kit.red }
    var icon: String { self == .info ? "info.circle.fill" : self == .warn ? "exclamationmark.triangle.fill" : "exclamationmark.octagon.fill" }
  }
  /// "340 MB" · "1,2 GB" · "38 GB"
  static func size(_ bytes: Int64) -> String {
    let mb = Double(max(0, bytes)) / 1e6
    if mb < 1000 { return String(format: mb < 10 && mb > 0 ? "%.1f MB" : "%.0f MB", mb).replacingOccurrences(of: ".", with: ",") }
    return String(format: mb < 10_000 ? "%.1f GB" : "%.0f GB", mb / 1000).replacingOccurrences(of: ".", with: ",")
  }
  /// "38 min" · "2 h 51"
  static func span(minutes m: Int) -> String { m < 60 ? "\(max(0, m)) min" : String(format: "%d h %02d", m / 60, m % 60) }
  static func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) { UIImpactFeedbackGenerator(style: style).impactOccurred() }
}

/// botão redondo de 42 pt (toque 58×50), igual ao da coluna de ferramentas; `value` aparece embaixo, pequeno
struct KitRound: View {
  let icon: String
  var on = false
  var value: String? = nil
  var angle: Double = 0
  let label: String
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      VStack(spacing: 1) {
        Image(systemName: icon).font(.system(size: 17, weight: .semibold))
          .frame(width: 42, height: 42).background(on ? Kit.gold : Kit.dim, in: Circle())
          .foregroundStyle(on ? .black : .white)
        if let value { Text(value).font(.system(size: 10, weight: .bold)).monospacedDigit().foregroundStyle(on ? Kit.gold : .white).shadow(color: .black, radius: 2) }
      }
      .rotationEffect(.degrees(angle))
      .frame(width: 58, height: value == nil ? 50 : 60).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel(label).accessibilityValue(value ?? (on ? "ligado" : "desligado"))
  }
}

struct KitPill: View {
  let text: String
  var icon: String? = nil
  var on = false
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) { if let icon { Image(systemName: icon).font(.system(size: 12, weight: .bold)) }; Text(text).font(.system(size: 13, weight: on ? .bold : .medium)) }
        .padding(.horizontal, 13).padding(.vertical, 8).background(on ? Kit.gold : Color.black.opacity(0.55), in: Capsule()).foregroundStyle(on ? .black : .white)
        .frame(minHeight: 46).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }
}

/// aviso que FICA na tela até a pessoa tocar (o que importa numa gravação não pode sumir sozinho)
struct KitBanner: View {
  let level: Kit.Level
  let text: String
  var action: (title: String, run: () -> Void)? = nil
  let close: () -> Void
  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: level.icon).font(.system(size: 16, weight: .bold)).foregroundStyle(level.color)
      Text(text).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).lineLimit(3).minimumScaleFactor(0.85).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading)
      if let action { Button(action.title, action: action.run).font(.system(size: 13, weight: .bold)).foregroundStyle(Kit.gold).frame(minHeight: 44).buttonStyle(.plain) }
      Button(action: close) { Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white.opacity(0.7)).frame(width: 40, height: 44).contentShape(Rectangle()) }
        .buttonStyle(.plain).accessibilityLabel("Fechar aviso")
    }
    .padding(.leading, 12).background(Color(white: 0.11).opacity(0.94), in: RoundedRectangle(cornerRadius: 14))
    .overlay(RoundedRectangle(cornerRadius: 14).stroke(level.color.opacity(0.55), lineWidth: 1))
  }
}

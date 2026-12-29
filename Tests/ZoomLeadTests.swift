import Foundation
import CoreVideo
enum LutBaker { static let tenBit: Set<OSType> = [] }   // só pra compilar ZoomKernel.swift sozinho

// Teste do build (0.15.0): clique de zoom na tela sem atraso com câmera simulada — paralaxe de perto como a medida em 29/12 (25% da
// altura no 5×), principal entrando 0,30 s depois de o zoom cruzar 1×. A cena não pode dar degrau na troca e tem que parar no lugar
// da lente nova. Se não passar, o app não sai.
func check(_ ok: Bool, _ msg: String) { if ok { print("OK   " + msg) } else { print("FALHA " + msg); bad += 1 } }
nonisolated(unsafe) var bad = 0

struct Sim {
  var q = (x: 0.025, y: 0.002)      // paralaxe ÷ zoom
  var fps = 30.0, gap = 0.30        // atraso do iOS pra trocar
  var noMeasure = false
  let half: Float = 0.5 / 1.06
  var z = 1.0, sid = 1, t = 100.0, crossedAt: Double?
  struct Row { let t: Double; let sid: Int; let a: Double; let cx: Double; let cy: Double; let g: SwitchGeometry; let under: Bool; let speed: Double; let bare: Bool }
  // um clique inteiro + folga; devolve o que a tela mostrou em cada quadro
  // arquivo: comandos na hora, quadros 0,45 s depois (estabilização), medida nos próprios quadros
  mutating func clickFile(_ f: FileLead, to: Double, extra: Double = 1.6, lead: Bool = true) -> [Row] {
    f.begin(ClickZoom(from: z, to: to, dur: ClickZoom.refTotal, wideSwitch: 2, lead: lead), at: t)
    return click(f.lead, to: to, extra: extra, file: f, curveLead: lead)
  }
  mutating func click(_ lead: ZoomLead, to: Double, extra: Double = 0.5, stopAt: Double = 99, file: FileLead? = nil, curveLead: Bool = true) -> [Row] {
    let c = ClickZoom(from: z, to: to, dur: ClickZoom.refTotal, wideSwitch: 2, lead: curveLead)
    if file == nil { lead.begin(c) }
    let half: Float = file == nil ? self.half : 0.5
    var rows: [Row] = []; let dt = 1 / fps, t0 = t
    let st = t0 + dt - 1.0 / 60 + ZoomLead.contentLag
    if let file { file.started(at: st) } else { lead.started(at: st) }
    var content = z, prevZ = z, prevSid = sid
    while t - t0 < min(stopAt, c.total + extra) {
      let next = c.device(t - t0 + 1.0 / 60)
      let up = to > c.z0
      if crossedAt == nil && (up ? content > 2 && sid == 1 : content < 2 && sid == 2) { crossedAt = t }
      if let x = crossedAt, t - x >= gap - 1e-6 { sid = up ? 2 : 1; crossedAt = nil }
      let real = sid == 2 ? max(2, content) : content
      let from = prevSid, oldReal = prevZ, now = sid
      let sx = q.x, sy = q.y, nm = noMeasure
      let measure: (SwitchGeometry, Bool) -> LensJump.Result? = { _, _ in
        if nm { return nil }
        // ultra: p = z·X; principal: p = 1,0296·z·(X − q)
        let ja = from == 2 ? 1.0296 : 1, jb = now == 2 ? 1.0296 : 1
        let s = oldReal * ja / (real * jb), d = (from == 2 ? -1.0 : 0) - (now == 2 ? -1.0 : 0)
        return LensJump.Result(g: SwitchGeometry(s: Float(s), tx: Float(oldReal * ja * sx * d), ty: Float(oldReal * ja * sy * d), exact: true), ncc: 0.95, margin: 0.3)
      }
      let ct = t + ZoomLead.contentLag, fl = sid == 2 ? 2.0 : 0
      let out = file?.frame(t: ct, sid: sid, rank: sid - 1, prevRank: from == sid ? nil : from - 1, zoom: content, floor: fl, measure: measure)
        ?? lead.frame(t: ct, sid: sid, rank: sid - 1, prevRank: from - 1, zoom: content, floor: fl, half: half, measure: measure)
      let j = sid == 2 ? 1.0296 : 1, off = sid == 2 ? 1.0 : 0
      let a = Double(out.g.s) * real * j
      let cx = q.x * off - Double(out.g.tx) / a, cy = q.y * off - Double(out.g.ty) / a   // ponto da cena no centro da tela
      rows.append(Row(t: t - t0, sid: sid, a: a, cx: cx, cy: cy, g: out.g, under: out.under != nil, speed: out.speed, bare: !ZoomLead.covers(out.g, half: half - 0.001) && out.under == nil))
      prevZ = real; prevSid = sid; content = next; t += dt
    }
    z = content; return rows
  }
}
func report(_ name: String, _ r: [Sim.Row], maxPos: Double, native: Bool = true, up: Bool, show: Bool = true) {
  print("== " + name)
  var worst = 0.0, atSwitch = 0.0, back = 0.0, kink = 0.0, scaleSwitch = 0.0
  for i in 1..<r.count {
    let d = max(abs(r[i].cx - r[i - 1].cx), abs(r[i].cy - r[i - 1].cy)) * r[i].a
    worst = max(worst, d)
    let sp = log(r[i].a / r[i - 1].a)
    if r[i].sid != r[i - 1].sid { atSwitch = d; scaleSwitch = sp }
    back = max(back, up ? -sp : sp)
    if i > 1 { kink = max(kink, abs(sp - log(r[i - 1].a / r[i - 2].a))) }
  }
  if show { for x in r { print(String(format: "  %3.0f ms L%d zoom %6.2f  centro %+.2f%% %+.2f%%  g %.3f %+.3f %+.3f %@ v %+.1f", x.t * 1000, x.sid, x.a, x.cx * x.a * 100, x.cy * x.a * 100, x.g.s, x.g.tx, x.g.ty, x.under ? "borda da velha" : "", x.speed)) } }
  check(worst <= maxPos, String(format: "%@: maior passo de posição %.1f%% da tela por quadro (limite %.1f%%)", name, worst * 100, maxPos * 100))
  check(atSwitch <= maxPos * 0.75, String(format: "%@: no quadro da troca a cena anda %.1f%%, zoom %+.1f%%", name, atSwitch * 100, scaleSwitch * 100))
  check(back < 0.012, String(format: "%@: zoom nunca volta (%.2f%%)", name, back * 100))
  check(kink < 0.30, String(format: "%@: sem tranco de velocidade (%.2f)", name, kink))
  check(!r.contains { $0.bare }, name + ": nunca falta imagem na borda")
  if native { check(r.last!.g.isIdentity, name + ": termina na lente pura") }
}
func image(_ f: (Double, Double) -> Double) -> [Float] {
  var o = [Float](); for y in 0..<54 { for x in 0..<96 { o.append(Float(f((Double(x) + 0.5) / 96 - 0.5, (Double(y) + 0.5) / 54 - 0.5))) } }; return o
}

@main struct ZoomLeadTests {
  static func main() {
    print("== curva do clique")
    for (n, a, b) in [("0,5→5", 1.0, 10.0), ("5→0,5", 10, 1), ("0,5→1", 1, 2), ("1→5", 2, 10), ("0,5→2", 1, 4), ("2→0,5", 4, 1)] {
      for lead in [true, false] {
        let old = GlideCurve(from: a, to: b, dur: 0.16, switches: [2, 10]).total
        let c = ClickZoom(from: a, to: b, dur: old, wideSwitch: 2, lead: lead)
        var ok = true, ahead = true, pk = 0.0, pkAt = 0.0, prevS = a, prevD = a, k = 0.0
        while k <= c.total + 0.02 {
          let s = c.screen(k), d = c.device(k)
          if b > a ? (s < prevS - 1e-9 || d < prevD - 1e-9) : (s > prevS + 1e-9 || d > prevD + 1e-9) { ok = false }
          if s < d - 1e-6 { ahead = false }
          let v = abs(log(s / prevS)); if v > pk { pk = v; pkAt = k }
          prevS = s; prevD = d; k += 0.005
        }
        check(ok && abs(c.screen(c.total) - b) < 1e-9 && abs(c.device(c.total) - b) < 1e-9, String(format: "%@ %@: tela %.0f ms, aparelho %.0f ms (era %.0f)", n, lead ? "tela sem atraso" : "estabilizada", c.screenT * 1000, c.deviceT * 1000, old * 1000))
        check(pkAt < c.screenT * 0.5 && pk > 0, String(format: "%@: acelera rápido (pico em %.0f ms) e freia longo", n, pkAt * 1000))
        if lead && a < b { check(ahead, n + ": a tela nunca fica atrás do aparelho (não precisa de borda)") }
      }
    }
    for fps in [30.0, 60.0] {
      let lim = fps == 30 ? 0.085 : 0.045, tag = String(format: " (%.0f qps)", fps)
      let l = ZoomLead(); var s = Sim(); s.fps = fps
      report("IDA 0,5→5 de perto, 1ª vez" + tag, s.click(l, to: 10), maxPos: lim, up: true, show: fps == 30)
      report("VOLTA 5→0,5 de perto" + tag, s.click(l, to: 1), maxPos: lim, up: false, show: fps == 30)
      report("IDA 0,5→5 de perto, lembrada" + tag, s.click(l, to: 10), maxPos: lim, up: true, show: fps == 30)
      _ = s.click(l, to: 1)
      s.noMeasure = true; report("IDA lembrada sem conseguir medir" + tag, s.click(l, to: 10), maxPos: lim, up: true, show: false)
      let l2 = ZoomLead(); var far = Sim(); far.q = (0.0005, 0); far.fps = fps
      report("IDA de longe" + tag, far.click(l2, to: 10), maxPos: 0.01, up: true, show: false)
      report("VOLTA de longe" + tag, far.click(l2, to: 1), maxPos: 0.01, up: false, show: false)
      // principal atrasada: entra 0,9 s depois (assunto perto/pouca luz) com o zoom já parado
      let l3 = ZoomLead(); var late = Sim(); late.fps = fps
      _ = late.click(l3, to: 10); _ = late.click(l3, to: 1); late.gap = 0.9
      report("IDA com a lente atrasada" + tag, late.click(l3, to: 10, extra: 1.0), maxPos: lim, native: false, up: true, show: fps == 30)
      late.gap = 0.3
      report("VOLTA depois da atrasada" + tag, late.click(l3, to: 1), maxPos: lim, up: false, show: false)
      // clique interrompido no meio: sem degrau
      let l4 = ZoomLead(); var cut = Sim(); cut.fps = fps
      _ = cut.click(l4, to: 10); _ = cut.click(l4, to: 1)
      let a = cut.click(l4, to: 10, stopAt: 0.25), b = cut.click(l4, to: 1)
      let j = abs(log(b[0].a / a.last!.a)), pj = abs(b[0].cx - a.last!.cx) * b[0].a
      check(j < 0.2 && pj < lim, String(format: "clique no meio de outro%@: degrau de zoom %.1f%%, posição %.1f%%", tag, j * 100, pj * 100))
      check(b.last!.g.isIdentity || b.last!.sid == 2, "clique no meio de outro" + tag + ": termina na lente pura")
    }
    print("== ARQUIVO GRAVADO")
    for fps in [30.0, 60.0] {
      let lim = fps == 30 ? 0.085 : 0.045, tag = String(format: " (%.0f qps)", fps)
      let f = FileLead(); f.reset(on: true); var s = Sim(); s.fps = fps
      f.learn((0.025, 0.002, s.t), crop: 1)   // a saída rápida mediu antes
      report("ARQUIVO ida 0,5→5" + tag, s.clickFile(f, to: 10), maxPos: lim, up: true, show: fps == 30)
      report("ARQUIVO volta 5→0,5" + tag, s.clickFile(f, to: 1), maxPos: lim, up: false, show: fps == 30)
      s.gap = 0.9
      report("ARQUIVO ida com a lente atrasada" + tag, s.clickFile(f, to: 10, extra: 2), maxPos: lim, up: true, show: false)
      s.gap = 0.3
      report("ARQUIVO volta com a tela estabilizada" + tag, s.clickFile(f, to: 1, lead: false), maxPos: lim, up: false, show: false)
      let g = FileLead(); g.reset(on: true); var n = Sim(); n.fps = fps
      report("ARQUIVO 1ª ida sem paralaxe conhecida" + tag, n.clickFile(g, to: 10), maxPos: lim, up: true, show: false)
      var m = Sim(); m.fps = fps; m.z = 4; m.sid = 2
      let h = FileLead(); h.reset(on: true)
      check(m.clickFile(h, to: 8).allSatisfy { $0.g.isIdentity }, "ARQUIVO 2→4 na mesma lente" + tag + ": nenhum quadro mexido")
    }
    let k = FileLead(); k.reset(on: true); k.hint(at: 50)
    check(k.wantsKeep(49.95, late: 0.5) && !k.wantsKeep(49, late: 0.5) && k.wantsKeep(49, late: 0.03), "ARQUIVO: só guarda o quadro da lente velha na hora da troca")
    print("== medida do pulo (imagem sintética)")
    func tex(_ x: Double, _ y: Double) -> Double {
      var v = 0.5
      for i in 0..<14 { let k = Double(i); v += 0.09 * sin((7 + 5.3 * k) * x * cos(k * 1.7) + (6 + 4.1 * k) * y * sin(k * 2.3 + 0.4) + k * k) }
      return v + (abs(x - 0.13) < 0.06 && abs(y + 0.08) < 0.09 ? 0.6 : 0) - (hypot(x + 0.2, y - 0.1) < 0.08 ? 0.5 : 0)
    }
    for (sx, tx, ty) in [(0.82, 0.25, 0.01), (0.82, -0.24, 0.05), (0.95, 0.05, 0.07), (1.0, 0.0, 0.0), (1.9, -0.05, 0.02), (0.97, 0.0, -0.12)] {
      // velha(u) = nova((u − t)/s): nova = janela da cena; velha amostra a mesma cena
      let new = image { tex($0, $1) }, old = image { tex(($0 - tx) / sx, ($1 - ty) / sx) }
      let t0 = DispatchTime.now().uptimeNanoseconds
      let r = LensJump.measure(ref: old, img: new, guess: SwitchGeometry(s: Float(sx * 1.02), tx: 0, ty: 0, exact: true), known: false)
      let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
      let e = r.map { max(abs(Double($0.g.tx) - tx), abs(Double($0.g.ty) - ty)) } ?? 9
      check(r != nil && LensJump.good(r!, up: true) && e < 0.012 && abs(Double(r!.g.s) - sx) < 0.03, String(format: "s %.2f %+.2f %+.2f → %.3f %+.3f %+.3f ncc %.2f margem %.2f em %.1f ms", sx, tx, ty, r?.g.s ?? 0, r?.g.tx ?? 0, r?.g.ty ?? 0, r?.ncc ?? 0, r?.margin ?? 0, ms))
    }
    let flat = LensJump.measure(ref: image { _, _ in 0.5 }, img: image { _, _ in 0.5 }, guess: .identity, known: false)
    check(flat == nil || !LensJump.good(flat!, up: true), "parede lisa: não inventa posição")
    if bad > 0 { print("REPROVADO: \(bad)"); exit(1) }
    print("CLIQUE DE ZOOM OK")
  }
}

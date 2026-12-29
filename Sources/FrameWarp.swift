import CoreMedia
import CoreVideo
import Metal

// Reenquadra UM quadro do arquivo na troca de lente (0.15.0): mesma cor, mesmo formato (Log 10 bits 4:2:2/4:2:0 ou 8 bits), mesmo
// horário — só a posição/tamanho muda. A borda que faltar vem do último quadro da lente velha, com emenda macia.
final class FrameWarp: @unchecked Sendable {
  private let device: MTLDevice, queue: MTLCommandQueue, pipe: MTLComputePipelineState
  private var cache: CVMetalTextureCache?
  private var pool: CVPixelBufferPool?
  private var key: (OSType, Int, Int) = (0, 0, 0)
  private(set) var done = 0, failures = 0, lastError = "", worstMs = 0.0

  static let shader = """
  #include <metal_stdlib>
  using namespace metal;
  kernel void frameWarp(texture2d<float, access::sample> src [[texture(0)]],
                        texture2d<float, access::sample> old [[texture(1)]],
                        texture2d<float, access::write> dst [[texture(2)]],
                        constant float4 *p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float2 a = (uv - 0.5 - p[0].yz) / p[0].x + 0.5;
    float4 v = src.sample(s, a);
    if (p[2].x > 0.5) {
      float2 e = min(a, 1.0 - a) * p[0].x;
      float k = smoothstep(0.0, 0.04, min(e.x, e.y));
      float2 b = (uv - 0.5 - p[1].yz) / p[1].x + 0.5;
      v = mix(old.sample(s, b), v, k);
    }
    if (p[2].y > 0.5) v = round(v * 65535.0 / 64.0) * 64.0 / 65535.0;
    dst.write(v, gid);
  }
  """
  init?() {
    guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(), let lib = try? d.makeLibrary(source: Self.shader, options: nil),
      let f = lib.makeFunction(name: "frameWarp"), let p = try? d.makeComputePipelineState(function: f) else { return nil }
    device = d; queue = q; pipe = p
    CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
    guard cache != nil else { return nil }
  }
  func resetCounters() { done = 0; failures = 0; lastError = ""; worstMs = 0 }
  private func texture(_ b: CVPixelBuffer, _ plane: Int, _ f: MTLPixelFormat, write: Bool) -> CVMetalTexture? {
    let usage: MTLTextureUsage = write ? [.shaderRead, .shaderWrite] : .shaderRead
    var t: CVMetalTexture?
    let ok = CVMetalTextureCacheCreateTextureFromImage(nil, cache!, b, [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary, f,
      CVPixelBufferGetWidthOfPlane(b, plane), CVPixelBufferGetHeightOfPlane(b, plane), plane, &t)
    return ok == kCVReturnSuccess ? t : nil
  }
  // novo → tela por g; old → tela por under (nil = não falta borda)
  func warp(_ src: CVPixelBuffer, g: SwitchGeometry, old: CVPixelBuffer?, under: SwitchGeometry?) -> CVPixelBuffer? {
    let t0 = DispatchTime.now().uptimeNanoseconds
    func fail(_ s: String) -> CVPixelBuffer? { failures += 1; lastError = s; return nil }
    let fmt = CVPixelBufferGetPixelFormatType(src), w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
    let ten = LutBaker.tenBit.contains(fmt)
    guard ten || LutBaker.eightBit.contains(fmt), CVPixelBufferGetPlaneCount(src) == 2, g.s > 0.05 else { return fail("formato \(fmt)") }
    if pool == nil || key != (fmt, w, h) {
      let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: fmt, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
      var p: CVPixelBufferPool?
      CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary, attrs as CFDictionary, &p)
      pool = p; key = (fmt, w, h)
    }
    var out: CVPixelBuffer?
    guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return fail("sem buffer") }
    CVBufferPropagateAttachments(src, out)
    var useOld = false
    if let old, under != nil { useOld = CVPixelBufferGetPixelFormatType(old) == fmt && CVPixelBufferGetWidth(old) == w && CVPixelBufferGetHeight(old) == h }
    let u = under ?? .identity
    var prm: [SIMD4<Float>] = [SIMD4(g.s, g.tx, g.ty, 0), SIMD4(max(0.05, u.s), u.tx, u.ty, 0), SIMD4(useOld ? 1 : 0, ten ? 1 : 0, 0, 0)]
    guard let cb = queue.makeCommandBuffer() else { return fail("comando") }
    var alive: [CVMetalTexture] = []
    for plane in 0..<2 {
      let f: MTLPixelFormat = plane == 0 ? (ten ? .r16Unorm : .r8Unorm) : (ten ? .rg16Unorm : .rg8Unorm)
      guard let a = texture(src, plane, f, write: false), let b = texture(out, plane, f, write: true), let ta = CVMetalTextureGetTexture(a), let tb = CVMetalTextureGetTexture(b),
        let enc = cb.makeComputeCommandEncoder() else { return fail("textura") }
      alive += [a, b]
      var to = ta
      if useOld, let old, let o = texture(old, plane, f, write: false), let t = CVMetalTextureGetTexture(o) { alive.append(o); to = t }
      enc.setComputePipelineState(pipe)
      enc.setTexture(ta, index: 0); enc.setTexture(to, index: 1); enc.setTexture(tb, index: 2)
      enc.setBytes(&prm, length: MemoryLayout<SIMD4<Float>>.stride * prm.count, index: 0)
      enc.dispatchThreads(MTLSize(width: tb.width, height: tb.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
      enc.endEncoding()
    }
    cb.commit(); cb.waitUntilCompleted()
    withExtendedLifetime(alive) {}
    guard cb.status == .completed else { return fail("gpu \(cb.error?.localizedDescription ?? "")") }
    done += 1; worstMs = max(worstMs, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
    return out
  }
  // a mesma amostra (horário, etiquetas) com a imagem reenquadrada; nil = não deu (quem chama grava o original)
  func warp(_ sample: CMSampleBuffer, g: SwitchGeometry, old: CVPixelBuffer?, under: SwitchGeometry?) -> CMSampleBuffer? {
    guard let src = CMSampleBufferGetImageBuffer(sample), let img = warp(src, g: g, old: old, under: under) else { return nil }
    var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample), presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample), decodeTimeStamp: .invalid)
    var fd = CMSampleBufferGetFormatDescription(sample)
    if let d = fd, !CMVideoFormatDescriptionMatchesImageBuffer(d, imageBuffer: img) { fd = nil }
    if fd == nil { CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: img, formatDescriptionOut: &fd) }
    var res: CMSampleBuffer?
    guard let fd, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: img, formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &res) == noErr, let res else { failures += 1; lastError = "amostra"; return nil }
    CMPropagateAttachments(sample, destination: res)
    return res
  }
}

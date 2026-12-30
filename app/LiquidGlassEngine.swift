import SwiftUI
import AppKit
import Metal
import QuartzCore

// MARK: - Damped Harmonic Spring & Gel Physics Engine (ported from bilalgursen/liquid-glass)

struct LiquidSpring {
    var x: Double
    var v: Double = 0

    // Exact spring constants from engine.ts SPRINGS / glass-slide-to-confirm.tsx / glass-input.tsx
    static let pressOmega: Double = 16.0
    static let pressZeta: Double = 0.60
    static let hoverXOmega: Double = 17.0
    static let hoverXZeta: Double = 0.42
    static let hoverYOmega: Double = 12.0
    static let hoverYZeta: Double = 0.34
    static let travelOmega: Double = 15.0
    static let travelZeta: Double = 0.72
    static let dropletOutOmega: Double = 5.5
    static let dropletOutZeta: Double = 0.70
    static let dropletInOmega: Double = 13.0
    static let dropletInZeta: Double = 0.70
    static let budOmega: Double = 9.0
    static let budZeta: Double = 0.60
    static let tailOmega: Double = 17.0
    static let tailZeta: Double = 0.80
    static let pullReleaseOmega: Double = 18.0
    static let pullReleaseZeta: Double = 0.42

    /// Advances the damped harmonic oscillator by `dt` seconds toward `target`. Returns `true` while moving.
    mutating func step(to target: Double, omega: Double, zeta: Double, dt: Double) -> Bool {
        let clampedDt = min(max(dt, 1.0 / 240.0), 1.0 / 20.0)
        let d = x - target
        if zeta > 0.9995 {
            let b = v + omega * d
            let e = exp(-omega * clampedDt)
            x = target + (d + b * clampedDt) * e
            v = (v - omega * b * clampedDt) * e
        } else {
            let wd = omega * sqrt(max(1e-6, 1.0 - zeta * zeta))
            let b = (v + zeta * omega * d) / wd
            let e = exp(-zeta * omega * clampedDt)
            let c = cos(wd * clampedDt)
            let s = sin(wd * clampedDt)
            let disp = (d * c + b * s) * e
            x = target + disp
            v = e * wd * (b * c - d * s) - zeta * omega * disp
        }
        let settled = abs(x - target) < 5e-4 * max(1.0, abs(target)) && abs(v) < 0.005
        if settled {
            x = target
            v = 0
        }
        return !settled
    }
}

// MARK: - Optical Parameters & 16-Byte Aligned Metal Uniforms (256 Bytes = 16 x SIMD4<Float>)

struct LiquidLensUniforms {
    var u0: SIMD4<Float> = .zero  // size.x, size.y, unit, devicePx
    var u1: SIMD4<Float> = .zero  // center.x, center.y, half.x, half.y
    var u2: SIMD4<Float> = .zero  // radius, bevel, refract, mag
    var u3: SIMD4<Float> = .zero  // disp, blurCenter, blurEdge, frost
    var u4: SIMD4<Float> = .zero  // rim, caustic, inner, topRefl
    var u5: SIMD4<Float> = .zero  // lightDir.x, lightDir.y, lightMix, lensOn
    var u6: SIMD4<Float> = .zero  // pointer.x, pointer.y, pointerRadius, pointerAlpha
    var u7: SIMD4<Float> = .zero  // surface.rgb, fgHide
    var u8: SIMD4<Float> = .zero  // frostCenter.rgb, shSoft
    var u9: SIMD4<Float> = .zero  // frostEdge.rgb, shOff
    var u10: SIMD4<Float> = .zero // stretch.x, stretch.y, shOp, bezelShine
    var u11: SIMD4<Float> = .zero // glowX, glowY, glowRadius, glowAmount
    var u12: SIMD4<Float> = .zero // dropX, dropY, dropRadius, dropSoftness (smin metaball!)
    var u13: SIMD4<Float> = .zero // tint.rgb, tintAlpha
    var u14: SIMD4<Float> = .zero // bezelW, bezelPull, bezelSpread, saturation
    var u15: SIMD4<Float> = .zero // bodyOffX, bodyOffY, borderAlpha, outlineAlpha
}

struct LiquidLensState {
    var center: CGPoint
    var halfSize: CGSize
    var bodyOffset: CGPoint = .zero
    var cornerRadius: CGFloat
    var bevel: CGFloat
    var refract: CGFloat
    var magnification: CGFloat = 0.0
    var dispersion: CGFloat
    var blurCenter: CGFloat
    var blurEdge: CGFloat
    var frost: CGFloat
    var rim: CGFloat
    var caustic: CGFloat
    var inner: CGFloat
    var topRefl: CGFloat
    var shadowOpacity: CGFloat
    var shadowSoftness: CGFloat
    var shadowOffset: CGFloat
    var stretch: CGSize = CGSize(width: 1, height: 1)
    var surfaceRGB: SIMD3<Float> = SIMD3(0.06, 0.07, 0.095)
    var frostCenterRGB: SIMD3<Float> = SIMD3(0.97, 0.98, 1.0)
    var frostEdgeRGB: SIMD3<Float> = SIMD3(0.84, 0.88, 0.94)
    var tintRGB: SIMD3<Float> = .zero
    var tintAlpha: CGFloat = 0.0
    var lensOn: CGFloat = 1.0
    var fgHide: CGFloat = 0.0

    // Engine-level GLOW luminance flare: L^(1 / (1 + glow))
    var glowPoint: CGPoint = .zero // relative to lens center
    var glowRadius: CGFloat = 24.0
    var glowAmount: CGFloat = 0.0

    // Engine-level polynomial smooth-union metaball droplet (smin)
    var dropCenter: CGPoint = .zero // relative to lens center
    var dropRadius: CGFloat = 0.0   // <= 0 disables droplet
    var dropSoftness: CGFloat = 0.0 // k in melt(d, body, k)

    // Glisse optical bezel bend + 7-tap spectral dispersion + iOS 26 diagonal bezelShine
    var bezelWidth: CGFloat = 0.0
    var bezelPull: CGFloat = 0.0
    var bezelSpread: CGFloat = 0.36
    var bezelShine: CGFloat = 0.74
    var saturation: CGFloat = 1.42
    var borderAlpha: CGFloat = 0.0
    var outlineAlpha: CGFloat = 0.0
}

enum LiquidOpticsMath {
    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    static func saturate(_ v: Double) -> Double { min(1.0, max(0.0, v)) }

    /// Exact polynomial smooth-minimum (`melt`) matching engine.ts L119–122 & Metal shader.
    static func smoothUnion(_ a: Double, _ b: Double, softness k: Double) -> Double {
        let kk = max(k, 1e-4)
        let h = saturate(0.5 + 0.5 * (a - b) / kk)
        return lerp(a, b, h) - kk * h * (1.0 - h)
    }

    /// Elastic gel pull saturation (`PULL` resistance curve): smooth follow capped cleanly at `reach`.
    static func pullOffset(dx: Double, dy: Double, reach: Double) -> CGPoint {
        let r = max(reach, 0.1)
        let dist = hypot(dx, dy)
        guard dist > 1e-4 else { return .zero }
        let pulled = r * tanh(dist / (r * 1.45))
        return CGPoint(x: dx / dist * pulled, y: dy / dist * pulled)
    }

    static func rgb(from color: Color) -> SIMD3<Float> {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.12, green: 0.88, blue: 0.67, alpha: 1.0)
        return SIMD3(Float(ns.redComponent), Float(ns.greenComponent), Float(ns.blueComponent))
    }

    static func nsColor(from color: Color, alpha: CGFloat? = nil) -> NSColor {
        let base = NSColor(color).usingColorSpace(.sRGB) ?? .white
        if let alpha { return base.withAlphaComponent(alpha) }
        return base
    }

    /// Exact port of `pressedLens()` + `scaleOptics()` from bilalgursen/liquid-glass.
    static func morphLens(
        press: Double,
        center: CGPoint,
        restSize: CGSize,
        lensSize: CGSize,
        frostAtRest: Double,
        refractionOverride: Double? = nil,
        bevelScale: Double = 1.0,
        dispersion: Double = 0.22,
        rimIntensity: Double = 0.72,
        pillCorners: Bool = true,
        cornerRadius: Double = 14
    ) -> LiquidLensState {
        let p = min(1.22, max(-0.12, press))
        let pc = saturate(press)
        let hx = lerp(Double(restSize.width) / 2.0, Double(lensSize.width) / 2.0, p)
        let hy = lerp(Double(restSize.height) / 2.0, Double(lensSize.height) / 2.0, p)
        let frost = frostAtRest * (1.0 - pc)
        let clear = 1.0 - frost
        let k = max(0.12, Double(lensSize.height) / 120.0)
        let targetRefract = refractionOverride ?? (42.0 * k)
        let restRefract = 7.0 * k
        let targetBevel = 62.0 * k * bevelScale
        let radius = pillCorners
            ? max(1.0, min(hx, hy) - 0.5)
            : min(lerp(cornerRadius, cornerRadius * 1.15, pc), max(1.0, min(hx, hy) - 0.5))

        var state = LiquidLensState(
            center: center,
            halfSize: CGSize(width: max(2.0, hx), height: max(2.0, hy)),
            cornerRadius: radius,
            bevel: max(lerp(Double(restSize.height) * 0.44, targetBevel, pc), 2.5),
            refract: lerp(restRefract, targetRefract, pc) * lerp(0.10, 1.0, clear),
            magnification: 0.085 * pc * clear,
            dispersion: dispersion * clear,
            blurCenter: lerp(0.28, 3.0, frost),
            blurEdge: lerp(1.6, 3.0, frost),
            frost: frost,
            rim: rimIntensity * lerp(0.22, 1.0, clear),
            caustic: 0.14 * clear,
            inner: 0.13 * clear,
            topRefl: 0.34 * clear,
            shadowOpacity: 0.24 * lerp(0.45, 1.0, pc) * lerp(0.38, 1.0, clear),
            shadowSoftness: 34.0 * k * lerp(0.6, 1.0, pc),
            shadowOffset: 16.0 * k * lerp(0.5, 1.0, pc)
        )
        // Enable Glisse circular-arc bezel refraction & diagonal iOS 26 crystal rim shine when clear!
        state.bezelWidth = max(4.0, min(hx, hy) * 0.58)
        state.bezelPull = CGFloat(lerp(1.2, (refractionOverride ?? 14.0) * 0.58, pc) * clear)
        state.bezelSpread = CGFloat(0.42 * clear)
        state.bezelShine = CGFloat(0.76 * lerp(0.32, 1.0, clear))
        state.saturation = CGFloat(lerp(1.08, 1.46, clear))
        return state
    }

    /// Draws native Retina Chinese/Latin text cleanly into a flipped top-left CGContext.
    static func drawText(
        _ text: String,
        in ctx: CGContext,
        rect: CGRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .center
    ) {
        let para = NSMutableParagraphStyle()
        para.alignment = alignment
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: para,
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let textSize = attributed.size()
        let drawRect = CGRect(
            x: rect.minX,
            y: rect.midY - textSize.height / 2.0 - 0.5,
            width: rect.width,
            height: ceil(textSize.height + 2)
        )
        ctx.saveGState()
        NSGraphicsContext.saveGraphicsState()
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.current = nsCtx
        attributed.draw(in: drawRect)
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }

    /// Draws a crisp SF Symbol centered at `point` inside a flipped CGContext.
    static func drawSymbol(
        _ name: String,
        in ctx: CGContext,
        center: CGPoint,
        pointSize: CGFloat,
        weight: NSFont.Weight = .semibold,
        color: NSColor,
        scale: CGFloat = 1.0,
        alpha: CGFloat = 1.0
    ) {
        guard alpha > 0.01, scale > 0.05 else { return }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
        let sz = base.size
        let w = sz.width * scale
        let h = sz.height * scale
        let rect = CGRect(x: center.x - w / 2.0, y: center.y - h / 2.0, width: w, height: h)
        ctx.saveGState()
        NSGraphicsContext.saveGraphicsState()
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.current = nsCtx
        let tinted = NSImage(size: sz, flipped: false) { r in
            base.draw(in: r)
            color.withAlphaComponent(alpha * color.alphaComponent).set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }
}

// MARK: - Runtime-Compiled Metal SDF Optical + Metaball Engine (Zero xcrun metal Dependency)

@MainActor
final class LiquidGlassMetalCore {
    static let shared = LiquidGlassMetalCore()

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let pipelineState: MTLRenderPipelineState?
    let samplerState: MTLSamplerState?

    var isAvailable: Bool {
        device != nil && commandQueue != nil && pipelineState != nil && samplerState != nil
    }

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            self.device = nil
            self.commandQueue = nil
            self.pipelineState = nil
            self.samplerState = nil
            return
        }
        self.device = dev
        self.commandQueue = queue

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        self.samplerState = dev.makeSamplerState(descriptor: samplerDesc)

        do {
            let library = try dev.makeLibrary(source: Self.mslSource, options: nil)
            guard let vert = library.makeFunction(name: "liquidGlassVertex"),
                  let frag = library.makeFunction(name: "liquidGlassFragment") else {
                self.pipelineState = nil
                return
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vert
            desc.fragmentFunction = frag
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .one
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            self.pipelineState = nil
        }
    }

    /// Full engine-parity Metal Shading Language port of bilalgursen/liquid-glass `FRAGMENT`:
    /// - `melt()` polynomial smooth-union metaball SDF for droplet budding, bridging & melting
    /// - Glisse circular-arc bezel refraction + 7-tap spectral rainbow chromatic dispersion
    /// - Hue-preserving `GLOW` luminance flare (`L^(1/(1+glow))`)
    /// - Apple iOS 26 dual-diagonal `uBezelShine` razor-sharp crystal rim + cursor Fresnel specular
    /// - Tinted & clear glass modes, 1.45x vibrance boost, warm bottom caustic & dual drop shadow
    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LensUniforms {
        float4 u0;  // size.x, size.y, unit, devicePx
        float4 u1;  // center.x, center.y, half.x, half.y
        float4 u2;  // radius, bevel, refract, mag
        float4 u3;  // disp, blurCenter, blurEdge, frost
        float4 u4;  // rim, caustic, inner, topRefl
        float4 u5;  // lightDir.x, lightDir.y, lightMix, lensOn
        float4 u6;  // pointer.x, pointer.y, pointerRadius, pointerAlpha
        float4 u7;  // surface.rgb, fgHide
        float4 u8;  // frostCenter.rgb, shSoft
        float4 u9;  // frostEdge.rgb, shOff
        float4 u10; // stretch.x, stretch.y, shOp, bezelShine
        float4 u11; // glowX, glowY, glowRadius, glowAmount
        float4 u12; // dropX, dropY, dropRadius, dropSoftness
        float4 u13; // tint.rgb, tintAlpha
        float4 u14; // bezelW, bezelPull, bezelSpread, saturation
        float4 u15; // bodyOffX, bodyOffY, borderAlpha, outlineAlpha
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut liquidGlassVertex(uint vid [[vertex_id]]) {
        float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        float2 uvs[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(positions[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    inline float sdRoundBox(float2 p, float2 halfSz, float r) {
        float2 q = abs(p) - halfSz + float2(r);
        return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    }

    // Exact polynomial smooth-minimum from engine.ts L119-122 (creates gooey liquid necks!)
    inline float melt(float a, float b, float k) {
        float h = clamp(0.5 + 0.5 * (a - b) / max(k, 0.001), 0.0, 1.0);
        return mix(a, b, h) - k * h * (1.0 - h);
    }

    inline float glassShape(float2 local, float2 bodyOff, float2 halfSz, float r, float4 drop) {
        float body = sdRoundBox(local - bodyOff, halfSz, r);
        if (drop.z > 0.001) {
            float d = length(local - drop.xy) - drop.z;
            return melt(d, body, max(drop.w, 0.001));
        }
        return body;
    }

    inline float bevelHeight(float dist, float bevel) {
        float t = clamp(-dist / max(bevel, 0.001), 0.0, 1.0);
        float s = 1.0 - pow(t, 0.71428571);
        return sqrt(max(0.0, 1.0 - s * s));
    }

    inline float3 sampleBackdrop(texture2d<float> tex, sampler samp, float2 uv, float3 surface) {
        float4 c = tex.sample(samp, clamp(uv, float2(0.0005), float2(0.9995)));
        return c.rgb + (1.0 - c.a) * surface;
    }

    inline float3 sampleSoftRGB(texture2d<float> tex, sampler samp, float2 uv, float2 pxStep, float blurPx, float3 surface) {
        float3 c = sampleBackdrop(tex, samp, uv, surface);
        if (blurPx <= 0.45) { return c; }
        float2 r = pxStep * blurPx;
        float3 sum = c * 0.24;
        sum += sampleBackdrop(tex, samp, uv + float2( r.x,  0.0), surface) * 0.11;
        sum += sampleBackdrop(tex, samp, uv + float2(-r.x,  0.0), surface) * 0.11;
        sum += sampleBackdrop(tex, samp, uv + float2( 0.0,  r.y), surface) * 0.11;
        sum += sampleBackdrop(tex, samp, uv + float2( 0.0, -r.y), surface) * 0.11;
        float2 d = r * 0.7071;
        sum += sampleBackdrop(tex, samp, uv + float2( d.x,  d.y), surface) * 0.08;
        sum += sampleBackdrop(tex, samp, uv + float2(-d.x,  d.y), surface) * 0.08;
        sum += sampleBackdrop(tex, samp, uv + float2( d.x, -d.y), surface) * 0.08;
        sum += sampleBackdrop(tex, samp, uv + float2(-d.x, -d.y), surface) * 0.08;
        return sum;
    }

    fragment float4 liquidGlassFragment(
        VertexOut in [[stage_in]],
        constant LensUniforms& u [[buffer(0)]],
        texture2d<float> uBack [[texture(0)]],
        texture2d<float> uFront [[texture(1)]],
        sampler samp [[sampler(0)]]
    ) {
        float2 uSize = u.u0.xy;
        float uUnit = max(u.u0.z, 0.001);
        float uDevicePx = max(u.u0.w, 0.25);
        float2 uCenter = u.u1.xy;
        float2 uHalf = max(u.u1.zw, float2(1.0));
        float uRadius = u.u2.x;
        float uBevel = max(u.u2.y, 1.0);
        float uRefract = u.u2.z;
        float uMag = u.u2.w;
        float uDisp = u.u3.x;
        float uBlurC = u.u3.y;
        float uBlurE = u.u3.z;
        float uFrost = u.u3.w;
        float uRim = u.u4.x;
        float uCaustic = u.u4.y;
        float uInner = u.u4.z;
        float uTopRefl = u.u4.w;
        float2 uLightDir = u.u5.xy;
        float uLightMix = u.u5.z;
        float uLensOn = u.u5.w;
        float4 uPointer = u.u6;
        float3 uSurface = u.u7.xyz;
        float uFgHide = u.u7.w;
        float3 uFrostCenter = u.u8.xyz;
        float uShSoft = max(u.u8.w, 1.0);
        float3 uFrostEdge = u.u9.xyz;
        float uShOff = u.u9.w;
        float2 uStretch = max(u.u10.xy, float2(0.2));
        float uShOp = u.u10.z;
        float uBezelShine = u.u10.w;
        float4 uGlow = u.u11;
        float4 uDrop = u.u12;
        float4 uTint = u.u13;
        float4 uBezel = u.u14; // bezelW, bezelPull, bezelSpread, saturation
        float2 uBodyOff = u.u15.xy;
        float uBorderAlpha = u.u15.z;
        float uOutlineAlpha = u.u15.w;

        float2 uv = in.uv;
        float2 px = uv * uSize;
        float2 p = px / uUnit;
        float2 pxStep = 1.0 / max(uSize, float2(1.0));

        float4 base = uBack.sample(samp, uv);

        // Unified SDF shape (body + optional smooth-unioned droplet)
        float2 local = (p - uCenter) / uStretch;
        float dist = glassShape(local, uBodyOff, uHalf, uRadius, uDrop);
        float aa = max(fwidth(dist), 0.35);
        float mask = smoothstep(aa, -aa, dist) * uLensOn;

        // Dual drop shadow (tight + ambient)
        float dNear = glassShape(local - float2(0.0, uShOff), uBodyOff, uHalf, uRadius, uDrop);
        float dFar = glassShape(local - float2(0.0, uShOff * 1.55), uBodyOff, uHalf, uRadius, uDrop);
        float shN = (1.0 - smoothstep(-3.0, uShSoft, dNear)) * uShOp;
        float shF = (1.0 - smoothstep(-6.0, uShSoft * 1.5, dFar)) * uShOp * 0.65;
        float borderFade = smoothstep(0.0, 9.0, min(min(px.x, px.y), min(uSize.x - px.x, uSize.y - px.y)));
        float shadowAlpha = clamp((shN + shF) * smoothstep(-2.0, 8.0, dist) * borderFade * uLensOn, 0.0, 0.70);
        float4 under = float4(base.rgb * (1.0 - shadowAlpha), base.a + (1.0 - base.a) * shadowAlpha);

        // Fast exit outside lens mask (zero wasted taps outside the glass!)
        if (mask <= 0.0005) {
            float4 fgOut = (uFgHide < -0.5) ? float4(0.0) : uFront.sample(samp, uv);
            float4 outEarly = fgOut + under * (1.0 - fgOut.a);
            return clamp(outEarly, 0.0, 1.0);
        }

        // Bevel height field & SDF gradient normal
        float h = bevelHeight(dist, uBevel);
        float eps = 1.15;
        float distX = glassShape(local + float2(eps, 0.0), uBodyOff, uHalf, uRadius, uDrop);
        float distY = glassShape(local + float2(0.0, eps), uBodyOff, uHalf, uRadius, uDrop);
        float hX = bevelHeight(distX, uBevel);
        float hY = bevelHeight(distY, uBevel);
        float3 normal = normalize(float3(-((float2(hX - h, hY - h) / eps) * 40.0), 1.0));

        float depth = clamp(1.0 - h, 0.0, 1.0);
        float edge = smoothstep(uBevel * 0.48, 0.0, -dist);
        float2 grad = float2(distX - dist, distY - dist);
        float2 sdfDir = length(grad) > 1e-5 ? normalize(grad) : float2(0.0, -1.0);

        // Combined Glisse circular-arc bezel refraction + radial bevel refraction + center magnification
        float2 refr = -sdfDir * uRefract * pow(edge, 1.48);
        if (uBezel.x > 0.01 && uBezel.y > 0.001) {
            float bx = clamp(-dist / uBezel.x, 0.0, 1.0);
            float bPull = uBezel.y * (1.0 - sqrt(max(0.0, (2.0 - bx) * bx)));
            refr -= sdfDir * bPull;
        }
        float2 magnified = local * (1.0 / (uMag * h + 1.0));
        float blurPx = mix(uBlurC, uBlurE, pow(edge, 1.25));
        float2 samplePos = uCenter + magnified + refr;

        // 7-tap spectral rainbow chromatic dispersion when clear (engine.ts L462-476)!
        float3 glass;
        float2 spread = refr * max(uDisp * 0.44, uBezel.z * 0.48);
        float spreadPxSq = dot(spread, spread) * uUnit * uUnit;
        if (uFrost < 0.72 && spreadPxSq > 0.20) {
            float2 uvBase = (samplePos * uUnit) / uSize;
            float2 uvStep = (spread * uUnit) / uSize;
            float3 sA = sampleSoftRGB(uBack, samp, uvBase + uvStep, pxStep, blurPx * 0.7, uSurface);
            float3 sB = sampleSoftRGB(uBack, samp, uvBase + uvStep * 0.6667, pxStep, blurPx * 0.7, uSurface);
            float3 sC = sampleSoftRGB(uBack, samp, uvBase + uvStep * 0.3333, pxStep, blurPx * 0.7, uSurface);
            float3 sD = sampleSoftRGB(uBack, samp, uvBase, pxStep, blurPx * 0.7, uSurface);
            float3 sF = sampleSoftRGB(uBack, samp, uvBase - uvStep * 0.3333, pxStep, blurPx * 0.7, uSurface);
            float3 sG = sampleSoftRGB(uBack, samp, uvBase - uvStep * 0.6667, pxStep, blurPx * 0.7, uSurface);
            float3 sK = sampleSoftRGB(uBack, samp, uvBase - uvStep, pxStep, blurPx * 0.7, uSurface);
            glass = float3(
                (sA.r + sB.r * 0.6667 + sC.r * 0.3333) * 0.5,
                (sB.g * 0.3333 + sC.g * 0.6667 + sD.g + sF.g * 0.6667 + sG.g * 0.3333) / 3.0,
                (sF.b * 0.3333 + sG.b * 0.6667 + sK.b) * 0.5
            );
        } else {
            float2 uvG = (samplePos * uUnit) / uSize;
            float2 uvR = ((samplePos + spread * 0.7) * uUnit) / uSize;
            float2 uvB = ((samplePos - spread * 0.7) * uUnit) / uSize;
            glass = float3(
                sampleSoftRGB(uBack, samp, uvR, pxStep, blurPx, uSurface).r,
                sampleSoftRGB(uBack, samp, uvG, pxStep, blurPx, uSurface).g,
                sampleSoftRGB(uBack, samp, uvB, pxStep, blurPx, uSurface).b
            );
        }

        // Apple Liquid Glass saturation/vibrance boost (1.45x inside clear crystal)
        float luma = dot(glass, float3(0.2126, 0.7152, 0.0722));
        float sat = mix(max(uBezel.w, 1.0), 1.0, uFrost);
        glass = max(mix(float3(luma), glass, sat), 0.0);

        // Optional tinted optical glass fill (e.g., porcelain/gold/cobalt Action Button or smoked Search)
        if (uTint.a > 0.001) {
            // Subtle vertical optical depth gradient inside tinted crystal (luminous top -> slightly richer bottom)
            float nyTint = clamp((local.y - uBodyOff.y) / max(uHalf.y, 1.0), -1.0, 1.0);
            float3 gradTint = uTint.rgb * mix(1.04, 0.90, nyTint * 0.5 + 0.5);
            // Keep refracted bezel rim subtly translucent so edges gleam like sculpted solid crystal
            float tintMix = uTint.a * mix(0.86, 1.0, h);
            glass = mix(glass, gradTint, clamp(tintMix, 0.0, 0.98));
        }

        // Curved overhead dome reflection sheen
        float nx = (local.x - uBodyOff.x) / uHalf.x;
        float ny = (local.y - uBodyOff.y) / uHalf.y;
        float topBand = smoothstep(0.72, -0.08, ny) * (1.0 - clamp(nx, -1.0, 1.0) * 0.10);
        glass += float3(0.95, 0.98, 1.0) * (topBand * uTopRefl * 0.18 * (1.0 - uFrost * 0.55));

        // Frosted resting porcelain pill state
        float3 frostGrad = mix(uFrostCenter, uFrostEdge, pow(depth, 1.45));
        glass = mix(glass, frostGrad, uFrost);

        // 3-band inner bevel thickness shading (attenuated on frosted porcelain knobs so OFF switch thumbs stay snow-white, zero grey smudge!)
        float up = clamp(-sdfDir.y, 0.0, 1.0);
        float left = clamp(-sdfDir.x, 0.0, 1.0);
        float right = clamp(sdfDir.x, 0.0, 1.0);
        float down = clamp(sdfDir.y, 0.0, 1.0);
        float frostAtten = 1.0 - uFrost * 0.92;
        float band1 = smoothstep(-uBevel * 0.22, -uBevel * 0.025, dist) * (up + left * 0.6 + right * 0.3 + down * 0.15) * uInner * 1.42 * frostAtten;
        float band2 = exp(-pow((dist + uBevel * 0.42) / max(uBevel * 0.25, 0.5), 2.0)) * (right * 0.8 + up * 0.45 + left * 0.35 + down * 0.25) * uInner * 1.05 * frostAtten;
        glass *= clamp(1.0 - band1 * 0.46 - band2 * 0.34, 0.56, 1.0);

        // Cursor-leaning Fresnel specular rim with prism cool/warm counterbalance
        float lightCos = dot(sdfDir, uLightDir);
        float facing = clamp(lightCos, 0.0, 1.0);
        float away = clamp(-lightCos, 0.0, 1.0);
        float lean = uLightMix * 0.46;
        float3 rimCol = mix(
            float3(1.0, 1.0, 1.0),
            mix(float3(0.74, 0.90, 1.15), float3(1.18, 0.94, 0.76), smoothstep(0.2, -0.5, nx)),
            down * 0.55
        );
        rimCol = mix(rimCol, float3(0.30, 0.78, 1.22), mix(left, away, lean) * 0.48);
        float rimW = max(uDevicePx * 1.35, 0.62);
        float rimLine = smoothstep(rimW * 1.7, 0.0, abs(dist + rimW * 0.92));
        float studioWeight = pow(up, 2.0) * 0.92 + pow(right, 2.0) * 0.64 + pow(left, 2.0) * 0.54 + pow(down, 2.0) * 0.36;
        float cursorWeight = pow(facing, 2.0) * 0.98 + pow(away, 2.0) * 0.50;
        float fresnel = pow(clamp(1.0 - normal.z, 0.0, 1.0), 4.2);
        glass += rimCol * (rimLine * mix(studioWeight, cursorWeight, lean) * uRim + fresnel * 0.18 * min(1.0, uRim) * (1.0 - uFrost * 0.6));

        // Exact engine.ts GLOW luminance flare: L^(1 / (1 + glow)) (brightens vividly while preserving hue!)
        if (uGlow.w > 0.001) {
            float2 gd = (local - uGlow.xy) / max(uGlow.z, 1.0);
            float glowAt = uGlow.w * exp(-dot(gd, gd));
            if (glowAt > 0.001) {
                float glassL = max(dot(glass, float3(0.2126, 0.7152, 0.0722)), 0.012);
                glass *= pow(glassL, 1.0 / (1.0 + glowAt)) / glassL;
            }
        }

        // Pointer light spot (LIGHT)
        if (uPointer.w > 0.001) {
            float pd = length(local - uPointer.xy);
            float spot = max(1.0 - pd / max(uPointer.z, 0.001), 0.0);
            glass = mix(glass, float3(1.0), min(uPointer.w * spot * spot, 0.55));
        }

        // Warm bottom caustic
        glass += float3(1.0, 0.93, 0.86) * (smoothstep(0.68, 0.98, depth) * down * uCaustic);

        // Dark-mode crisp optical inner hairline + delicate outer silhouette (no chalky double-border split)
        if (uBorderAlpha > 0.001) {
            float bw = max(uDevicePx * 1.25, 0.58);
            glass = mix(glass, float3(1.0), smoothstep(-bw - aa, -bw + aa, dist) * uBorderAlpha);
        }
        if (uOutlineAlpha > 0.001) {
            float ow = max(uDevicePx * 0.45, 0.25);
            glass = mix(glass, float3(0.0), smoothstep(-ow - aa, -ow + aa, dist) * uOutlineAlpha);
        }

        // Exact engine.ts L689-693 iOS 26 dual-diagonal bezel crystal rim shine (razor-thin specular glint)
        if (uBezelShine > 0.001) {
            float toLight = abs(sdfDir.x + sdfDir.y);
            float along = max(-dist, 0.0) / (1.15 * max(uDevicePx * 1.35, 0.62) * sqrt(max(1.0, toLight)));
            if (along < 1.0) {
                float shine = uBezelShine * pow(min(1.0, toLight), 1.55) * (1.0 - pow(along, 1.5));
                glass = mix(glass, float3(1.0), clamp(shine, 0.0, 0.64));
            }
        }

        float4 lensCol = float4(clamp(glass, 0.0, 1.0), 1.0);
        float4 merged = mix(under, lensCol, mask);

        float4 fg = uFront.sample(samp, uv);
        float fgVis = (uFgHide < -0.5) ? mask : (1.0 - (mask * (1.0 - uFrost) * uFgHide));
        fg *= fgVis;
        float4 outCol = fg + merged * (1.0 - fg.a);
        return clamp(outCol, 0.0, 1.0);
    }
    """
}

// MARK: - Reusable On-Demand 60fps Metal Glass Surface View (0% Idle GPU)

@MainActor
final class LiquidGlassMetalNSView: NSView {
    private var metalLayer: CAMetalLayer?
    private var backTexture: MTLTexture?
    private var frontTexture: MTLTexture?
    private var texturePixelSize: (Int, Int) = (0, 0)
    private var timer: Timer?
    private var lastFrameTime: CFTimeInterval = 0
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false

    private(set) var pointerInView: CGPoint? = nil
    private var lightDirSpringX = LiquidSpring(x: 0.45)
    private var lightDirSpringY = LiquidSpring(x: -0.88)
    private var lightMixSpring = LiquidSpring(x: 0.0)

    var unitScale: CGFloat = 1.0
    var cursorLightEnabled: Bool = true
    var reducedMotion: Bool = false
    /// When `false`, mouse events pass cleanly through to SwiftUI siblings beneath/above.
    var acceptsMouseEvents: Bool = true

    /// Called each frame with `dt`. Return `true` while any spring/shimmer is still moving.
    var onStep: ((Double) -> Bool)?
    /// Draws the backdrop (under glass) into `CGContext` (origin top-left in points).
    var onDrawBackdrop: ((CGContext, CGSize) -> Void)?
    /// Draws optional foreground over glass (origin top-left in points).
    var onDrawForeground: ((CGContext, CGSize) -> Void)?
    /// Returns the current lens optical state for this frame.
    var onLensState: ((CGSize) -> LiquidLensState)?

    var onPointerDown: ((CGPoint) -> Void)?
    var onPointerDragged: ((CGPoint) -> Void)?
    var onPointerUp: ((CGPoint) -> Void)?
    var onPointerMoved: ((CGPoint) -> Void)?
    var onHoverChange: ((Bool) -> Void)?

    private var backdropDirty = true
    private var foregroundDirty = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        if LiquidGlassMetalCore.shared.isAvailable {
            let ml = CAMetalLayer()
            ml.device = LiquidGlassMetalCore.shared.device
            ml.pixelFormat = .bgra8Unorm
            ml.framebufferOnly = true
            ml.isOpaque = false
            ml.backgroundColor = NSColor.clear.cgColor
            ml.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
            self.layer = ml
            self.metalLayer = ml
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        timer?.invalidate()
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { acceptsMouseEvents }

    override func hitTest(_ point: NSPoint) -> NSView? {
        acceptsMouseEvents ? super.hitTest(point) : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        guard acceptsMouseEvents else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect, .assumeInside],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
        if let win = window {
            let loc = convert(win.mouseLocationOutsideOfEventStream, from: nil)
            let inside = bounds.contains(loc)
            if inside != isHovered {
                isHovered = inside
                pointerInView = inside ? loc : nil
                onHoverChange?(inside)
                if inside { onPointerMoved?(loc) }
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scale = window?.backingScaleFactor {
            metalLayer?.contentsScale = scale
        }
        invalidateBackdrop(andForeground: true)
    }

    override func layout() {
        super.layout()
        guard let ml = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        ml.contentsScale = scale
        let pw = max(1, Int((bounds.width * scale).rounded()))
        let ph = max(1, Int((bounds.height * scale).rounded()))
        if Int(ml.drawableSize.width) != pw || Int(ml.drawableSize.height) != ph {
            ml.drawableSize = CGSize(width: pw, height: ph)
            backdropDirty = true
            foregroundDirty = true
            renderOneFrame()
        }
    }

    func invalidateBackdrop(andForeground: Bool = false) {
        backdropDirty = true
        if andForeground { foregroundDirty = true }
        wakeLoop()
    }

    func wakeLoop() {
        if timer == nil {
            lastFrameTime = CACurrentMediaTime()
            renderOneFrame()
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.tick()
                }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    private func stopLoop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = max(1.0 / 240.0, min(1.0 / 20.0, now - lastFrameTime))
        lastFrameTime = now

        var active = onStep?(dt) ?? false
        if cursorLightEnabled && !reducedMotion {
            let targetMix = pointerInView != nil ? 1.0 : 0.0
            var targetDX = 0.45
            var targetDY = -0.88
            if let pt = pointerInView, bounds.width > 1, bounds.height > 1 {
                let dx = Double(pt.x - bounds.midX)
                let dy = Double(pt.y - bounds.midY)
                let len = hypot(dx, dy)
                if len > 2.0 {
                    targetDX = dx / len
                    targetDY = dy / len
                }
            }
            let m1 = lightMixSpring.step(to: targetMix, omega: 14, zeta: 0.9, dt: dt)
            let m2 = lightDirSpringX.step(to: targetDX, omega: 16, zeta: 0.85, dt: dt)
            let m3 = lightDirSpringY.step(to: targetDY, omega: 16, zeta: 0.85, dt: dt)
            active = active || m1 || m2 || m3
        } else {
            lightMixSpring.x = 0
            lightMixSpring.v = 0
        }

        renderOneFrame()
        if !active && !backdropDirty && !foregroundDirty {
            stopLoop()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        pointerInView = pt
        isHovered = true
        onHoverChange?(true)
        onPointerMoved?(pt)
        wakeLoop()
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        pointerInView = pt
        let inside = bounds.contains(pt)
        if inside != isHovered {
            isHovered = inside
            onHoverChange?(inside)
            wakeLoop()
        }
        onPointerMoved?(pt)
        if cursorLightEnabled { wakeLoop() }
    }

    override func mouseExited(with event: NSEvent) {
        pointerInView = nil
        isHovered = false
        onHoverChange?(false)
        wakeLoop()
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        pointerInView = pt
        onPointerDown?(pt)
        wakeLoop()
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        pointerInView = pt
        onPointerDragged?(pt)
        wakeLoop()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        onPointerUp?(pt)
        wakeLoop()
    }

    private func ensureTextures(width: Int, height: Int, device: MTLDevice) {
        if texturePixelSize == (width, height), backTexture != nil, frontTexture != nil {
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        // Apple Silicon & Intel integrated GPUs use unified memory (.shared);
        // Intel Macs with discrete AMD GPUs forbid .shared textures and require .managed.
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        backTexture = device.makeTexture(descriptor: desc)
        frontTexture = device.makeTexture(descriptor: desc)
        texturePixelSize = (width, height)
        backdropDirty = true
        foregroundDirty = true
    }

    private func uploadLayer(_ drawFn: ((CGContext, CGSize) -> Void)?, to texture: MTLTexture, scale: CGFloat) {
        let pw = texture.width
        let ph = texture.height
        let bytesPerRow = pw * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * ph)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: pw,
                      height: ph,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return }
            ctx.translateBy(x: 0, y: CGFloat(ph))
            ctx.scaleBy(x: scale, y: -scale)
            drawFn?(ctx, bounds.size)
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, pw, ph),
            mipmapLevel: 0,
            withBytes: buffer,
            bytesPerRow: bytesPerRow
        )
    }

    func renderOneFrame() {
        guard bounds.width > 1, bounds.height > 1,
              let ml = metalLayer,
              let dev = LiquidGlassMetalCore.shared.device,
              let queue = LiquidGlassMetalCore.shared.commandQueue,
              let pipe = LiquidGlassMetalCore.shared.pipelineState,
              let samp = LiquidGlassMetalCore.shared.samplerState,
              let lens = onLensState?(bounds.size) else { return }

        let scale = ml.contentsScale
        let pw = max(1, Int((bounds.width * scale).rounded()))
        let ph = max(1, Int((bounds.height * scale).rounded()))
        if Int(ml.drawableSize.width) != pw || Int(ml.drawableSize.height) != ph {
            ml.drawableSize = CGSize(width: pw, height: ph)
        }
        ensureTextures(width: pw, height: ph, device: dev)
        guard let backTex = backTexture, let frontTex = frontTexture else { return }

        if backdropDirty {
            uploadLayer(onDrawBackdrop, to: backTex, scale: scale)
            backdropDirty = false
        }
        if foregroundDirty {
            uploadLayer(onDrawForeground, to: frontTex, scale: scale)
            foregroundDirty = false
        }

        guard let drawable = ml.nextDrawable(),
              let cmdBuf = queue.makeCommandBuffer() else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipe)

        let pxW = Float(bounds.width * scale)
        let pxH = Float(bounds.height * scale)
        let unitPx = Float(unitScale * scale)
        var uniforms = LiquidLensUniforms()
        uniforms.u0 = SIMD4(pxW, pxH, unitPx, Float(1.0 / max(scale, 1.0)))
        uniforms.u1 = SIMD4(
            Float(lens.center.x / unitScale),
            Float(lens.center.y / unitScale),
            Float(lens.halfSize.width / unitScale),
            Float(lens.halfSize.height / unitScale)
        )
        uniforms.u2 = SIMD4(
            Float(lens.cornerRadius / unitScale),
            Float(lens.bevel / unitScale),
            Float(lens.refract / unitScale),
            Float(lens.magnification)
        )
        uniforms.u3 = SIMD4(
            Float(lens.dispersion),
            Float(lens.blurCenter * scale),
            Float(lens.blurEdge * scale),
            Float(lens.frost)
        )
        uniforms.u4 = SIMD4(Float(lens.rim), Float(lens.caustic), Float(lens.inner), Float(lens.topRefl))
        let lLen = max(1e-4, hypot(lightDirSpringX.x, lightDirSpringY.x))
        uniforms.u5 = SIMD4(
            Float(lightDirSpringX.x / lLen),
            Float(lightDirSpringY.x / lLen),
            Float(lightMixSpring.x),
            Float(lens.lensOn)
        )
        if let pt = pointerInView, cursorLightEnabled, !reducedMotion {
            let pLocalX = Float((pt.x - lens.center.x) / unitScale)
            let pLocalY = Float((pt.y - lens.center.y) / unitScale)
            let pRad = Float(max(lens.halfSize.width, lens.halfSize.height) * 1.45 / unitScale)
            uniforms.u6 = SIMD4(pLocalX, pLocalY, pRad, Float(0.20 * (1.0 - lens.frost * 0.6)))
        } else {
            uniforms.u6 = .zero
        }
        uniforms.u7 = SIMD4(lens.surfaceRGB.x, lens.surfaceRGB.y, lens.surfaceRGB.z, Float(lens.fgHide))
        uniforms.u8 = SIMD4(lens.frostCenterRGB.x, lens.frostCenterRGB.y, lens.frostCenterRGB.z, Float(lens.shadowSoftness / unitScale))
        uniforms.u9 = SIMD4(lens.frostEdgeRGB.x, lens.frostEdgeRGB.y, lens.frostEdgeRGB.z, Float(lens.shadowOffset / unitScale))
        uniforms.u10 = SIMD4(Float(lens.stretch.width), Float(lens.stretch.height), Float(lens.shadowOpacity), Float(lens.bezelShine))
        uniforms.u11 = SIMD4(
            Float(lens.glowPoint.x / unitScale),
            Float(lens.glowPoint.y / unitScale),
            Float(lens.glowRadius / unitScale),
            Float(lens.glowAmount)
        )
        uniforms.u12 = SIMD4(
            Float(lens.dropCenter.x / unitScale),
            Float(lens.dropCenter.y / unitScale),
            Float(lens.dropRadius / unitScale),
            Float(lens.dropSoftness / unitScale)
        )
        uniforms.u13 = SIMD4(lens.tintRGB.x, lens.tintRGB.y, lens.tintRGB.z, Float(lens.tintAlpha))
        uniforms.u14 = SIMD4(
            Float(lens.bezelWidth / unitScale),
            Float(lens.bezelPull / unitScale),
            Float(lens.bezelSpread),
            Float(lens.saturation)
        )
        uniforms.u15 = SIMD4(
            Float(lens.bodyOffset.x / unitScale),
            Float(lens.bodyOffset.y / unitScale),
            Float(lens.borderAlpha),
            Float(lens.outlineAlpha)
        )

        enc.setFragmentBytes(&uniforms, length: MemoryLayout<LiquidLensUniforms>.stride, index: 0)
        enc.setFragmentTexture(backTex, index: 0)
        enc.setFragmentTexture(frontTex, index: 1)
        enc.setFragmentSamplerState(samp, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}

// MARK: - 1. Metal Liquid Glass Toggle Switch (Switch.tsx v2: Full Flick + Hover Wobble + GLOW)

struct LiquidGlassSwitchRepresentable: NSViewRepresentable {
    var isOn: Bool
    var disabled: Bool
    var accent: Color
    var surface: Color
    var reducedMotion: Bool
    /// Optional preview override for Retina visual QA (`nil` in production).
    var previewPress: Double? = nil
    var onToggle: (Bool) -> Void

    static let trackSize = CGSize(width: 40, height: 23)
    static let canvasSize = CGSize(width: 70, height: 50)

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> LiquidGlassMetalNSView {
        let view = LiquidGlassMetalNSView(frame: CGRect(origin: .zero, size: Self.canvasSize))
        view.reducedMotion = reducedMotion
        context.coordinator.bind(to: view)
        return view
    }

    func updateNSView(_ view: LiquidGlassMetalNSView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }

    @MainActor
    final class Coordinator {
        var parent: LiquidGlassSwitchRepresentable
        private var posSpring: LiquidSpring
        private var pressSpring = LiquidSpring(x: 0)
        private var hoverXSpring = LiquidSpring(x: 1.0)
        private var hoverYSpring = LiquidSpring(x: 1.0)
        private var glowSpring = LiquidSpring(x: 0)
        private var pressed = false
        private var hovered = false
        private var dragPos: Double? = nil
        private var dragStartX: CGFloat = 0
        private var dragStartPos: Double = 0
        private var dragMoved = false
        private var lastDragX: CGFloat = 0
        private var lastDragT: CFTimeInterval = 0
        private var flickVelocity: Double = 0
        private var lastRenderedPos: Double = -1

        init(parent: LiquidGlassSwitchRepresentable) {
            self.parent = parent
            self.posSpring = LiquidSpring(x: parent.previewPress != nil ? 0.52 : (parent.isOn ? 1 : 0))
            if let p = parent.previewPress {
                self.pressSpring = LiquidSpring(x: p)
            }
        }

        func update(parent: LiquidGlassSwitchRepresentable, view: LiquidGlassMetalNSView) {
            let flipped = self.parent.isOn != parent.isOn
            let changed = flipped
                || self.parent.disabled != parent.disabled
                || self.parent.reducedMotion != parent.reducedMotion
                || self.parent.previewPress != parent.previewPress
            self.parent = parent
            view.reducedMotion = parent.reducedMotion
            if parent.reducedMotion {
                posSpring = LiquidSpring(x: parent.isOn ? 1 : 0)
                pressSpring = LiquidSpring(x: 0)
                hoverXSpring = LiquidSpring(x: 1)
                hoverYSpring = LiquidSpring(x: 1)
                glowSpring = LiquidSpring(x: 0)
            } else if flipped {
                glowSpring.x = 2.4
                glowSpring.v = 0
            }
            if let p = parent.previewPress {
                posSpring = LiquidSpring(x: 0.52)
                pressSpring = LiquidSpring(x: p)
            }
            if changed {
                view.invalidateBackdrop(andForeground: false)
            }
        }

        func bind(to view: LiquidGlassMetalNSView) {
            let trackW = LiquidGlassSwitchRepresentable.trackSize.width
            let trackH = LiquidGlassSwitchRepresentable.trackSize.height
            let knobW: CGFloat = 22.5
            let knobH: CGFloat = 18.0
            let pad = (trackH - knobH) / 2.0
            let travel = trackW - knobW - pad * 2.0

            view.onStep = { [weak self, weak view] dt in
                guard let self, let view else { return false }
                if let p = self.parent.previewPress {
                    self.pressSpring.x = p
                    return false
                }
                let target = self.dragPos ?? (self.parent.isOn ? 1.0 : 0.0)
                if self.parent.reducedMotion {
                    self.posSpring = LiquidSpring(x: target)
                    self.pressSpring = LiquidSpring(x: self.pressed ? 1 : 0)
                    if abs(self.posSpring.x - self.lastRenderedPos) > 0.002 {
                        view.invalidateBackdrop()
                    }
                    return false
                }
                let travelling = self.dragPos == nil && abs(self.posSpring.x - target) > 0.06
                let a = self.dragPos != nil
                    ? self.posSpring.step(to: target, omega: 40, zeta: 1.0, dt: dt)
                    : self.posSpring.step(to: target, omega: 13.5, zeta: 0.65, dt: dt)
                let b = self.pressSpring.step(
                    to: (self.pressed || travelling) ? 1.0 : 0.0,
                    omega: LiquidSpring.pressOmega,
                    zeta: LiquidSpring.pressZeta,
                    dt: dt
                )
                let hxTarget = (self.hovered && !self.pressed) ? 1.055 : 1.0
                let hyTarget = (self.hovered && !self.pressed) ? 1.038 : 1.0
                let c = self.hoverXSpring.step(to: hxTarget, omega: LiquidSpring.hoverXOmega, zeta: LiquidSpring.hoverXZeta, dt: dt)
                let d = self.hoverYSpring.step(to: hyTarget, omega: LiquidSpring.hoverYOmega, zeta: LiquidSpring.hoverYZeta, dt: dt)
                let e = self.glowSpring.step(to: 0.0, omega: 7.5, zeta: 1.0, dt: dt)
                if abs(self.posSpring.x - self.lastRenderedPos) > 0.004 {
                    view.invalidateBackdrop()
                }
                return a || b || c || d || e
            }

            view.onDrawBackdrop = { [weak self] ctx, size in
                guard let self else { return }
                let p = LiquidOpticsMath.saturate(self.posSpring.x)
                self.lastRenderedPos = p
                let originX = (size.width - trackW) / 2.0
                let originY = (size.height - trackH) / 2.0
                let rect = CGRect(x: originX, y: originY, width: trackW, height: trackH)
                let path = CGPath(roundedRect: rect, cornerWidth: trackH / 2.0, cornerHeight: trackH / 2.0, transform: nil)

                ctx.saveGState()
                ctx.addPath(path)
                ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14).cgColor)
                ctx.fillPath()

                if p > 0.005 {
                    // Lush deep-emerald liquid jade gradient (eliminates plasticky bright white top bar)
                    let baseNS = LiquidOpticsMath.nsColor(from: self.parent.accent)
                    let deepTop = NSColor(
                        srgbRed: baseNS.redComponent * 0.74,
                        green: baseNS.greenComponent * 0.84,
                        blue: baseNS.blueComponent * 0.80,
                        alpha: CGFloat(p)
                    )
                    let richBot = NSColor(
                        srgbRed: baseNS.redComponent * 0.94,
                        green: baseNS.greenComponent * 0.98,
                        blue: baseNS.blueComponent * 0.94,
                        alpha: CGFloat(p)
                    )
                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.clip()
                    if let grad = CGGradient(
                        colorsSpace: CGColorSpaceCreateDeviceRGB(),
                        colors: [deepTop.cgColor, richBot.cgColor] as CFArray,
                        locations: [0, 1]
                    ) {
                        ctx.drawLinearGradient(
                            grad,
                            start: CGPoint(x: originX, y: originY),
                            end: CGPoint(x: originX, y: originY + trackH),
                            options: []
                        )
                    }
                    // Subtle optical inner top gloss for clean mid-flip refraction
                    let sheenRect = CGRect(x: originX + 3.0, y: originY + 1.5, width: trackW - 6, height: trackH * 0.28)
                    let sheenPath = CGPath(roundedRect: sheenRect, cornerWidth: sheenRect.height / 2, cornerHeight: sheenRect.height / 2, transform: nil)
                    ctx.addPath(sheenPath)
                    ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: CGFloat(0.13 * p)).cgColor)
                    ctx.fillPath()
                    ctx.restoreGState()
                }
                // Crisp recessed inner mark on right/left so lens magnifies an actual symbol while sliding across!
                ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: CGFloat(0.46 * p)).cgColor)
                ctx.setLineWidth(1.45)
                ctx.setLineCap(.round)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: originX + 7.2, y: originY + trackH * 0.34))
                ctx.addLine(to: CGPoint(x: originX + 7.2, y: originY + trackH * 0.66))
                ctx.strokePath()

                ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: CGFloat(0.28 * (1.0 - p))).cgColor)
                ctx.setLineWidth(1.25)
                ctx.strokeEllipse(in: CGRect(x: originX + trackW - 11.4, y: originY + trackH / 2 - 3.1, width: 6.2, height: 6.2))

                ctx.addPath(path)
                ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: CGFloat(0.14 + 0.20 * p)).cgColor)
                ctx.setLineWidth(0.8)
                ctx.strokePath()
                ctx.restoreGState()
            }

            view.onLensState = { [weak self] size in
                guard let self else {
                    return LiquidOpticsMath.morphLens(press: 0, center: CGPoint(x: size.width / 2, y: size.height / 2), restSize: CGSize(width: knobW, height: knobH), lensSize: CGSize(width: knobW, height: knobH), frostAtRest: 1)
                }
                let originX = (size.width - trackW) / 2.0
                let cx = originX + pad + knobW / 2.0 + CGFloat(self.posSpring.x) * travel
                let cy = size.height / 2.0
                let lensScale: CGFloat = 1.68
                let activeP = LiquidOpticsMath.saturate(self.pressSpring.x)
                var lens = LiquidOpticsMath.morphLens(
                    press: self.pressSpring.x,
                    center: CGPoint(x: cx, y: cy),
                    restSize: CGSize(width: knobW, height: knobH),
                    lensSize: CGSize(width: knobW * lensScale, height: knobH * lensScale),
                    frostAtRest: 0.99,
                    refractionOverride: 20.0,
                    dispersion: 0.36,
                    rimIntensity: CGFloat(0.54 + 0.36 * activeP),
                    pillCorners: true
                )
                lens.magnification = CGFloat(0.03 + 0.12 * activeP)
                lens.stretch = CGSize(width: self.hoverXSpring.x, height: self.hoverYSpring.x)
                lens.surfaceRGB = LiquidOpticsMath.rgb(from: self.parent.surface)
                lens.frostCenterRGB = SIMD3(1.0, 1.0, 1.0)
                lens.frostEdgeRGB = SIMD3(0.93, 0.95, 0.98)
                lens.bezelShine = CGFloat(0.28 + 0.60 * activeP)
                lens.borderAlpha = CGFloat(0.16 + 0.22 * activeP)
                lens.outlineAlpha = 0.06
                lens.glowRadius = 18.0
                lens.glowAmount = CGFloat(self.glowSpring.x)
                return lens
            }

            view.onHoverChange = { [weak self, weak view] inside in
                self?.hovered = inside
                view?.wakeLoop()
            }

            view.onPointerDown = { [weak self] pt in
                guard let self, !self.parent.disabled else { return }
                self.pressed = true
                self.dragStartX = pt.x
                self.lastDragX = pt.x
                self.lastDragT = CACurrentMediaTime()
                self.flickVelocity = 0
                self.dragStartPos = self.parent.isOn ? 1.0 : 0.0
                self.dragMoved = false
                self.glowSpring.x = 1.8
            }

            view.onPointerDragged = { [weak self] pt in
                guard let self, self.pressed, !self.parent.disabled else { return }
                let now = CACurrentMediaTime()
                let dt = max(0.004, now - self.lastDragT)
                self.flickVelocity = Double(pt.x - self.lastDragX) / dt
                self.lastDragX = pt.x
                self.lastDragT = now
                let dx = pt.x - self.dragStartX
                if abs(dx) > 3 { self.dragMoved = true }
                if self.dragMoved {
                    self.dragPos = LiquidOpticsMath.saturate(self.dragStartPos + Double(dx / max(1, travel)))
                }
            }

            view.onPointerUp = { [weak self] _ in
                guard let self, self.pressed else { return }
                self.pressed = false
                let next: Bool
                if self.dragMoved, let dp = self.dragPos {
                    // Flick detection from Switch.tsx FLICK: fast flick commits in flick direction!
                    if abs(self.flickVelocity) > 110 {
                        next = self.flickVelocity > 0
                    } else {
                        next = dp >= 0.5
                    }
                } else {
                    next = !self.parent.isOn
                }
                self.dragPos = nil
                self.dragMoved = false
                if next != self.parent.isOn {
                    self.glowSpring.x = 2.6
                    self.parent.onToggle(next)
                }
            }
        }
    }
}

// MARK: - 2. Metal Liquid Glass Check Cap (Checkbox.tsx v2)

struct LiquidGlassCheckCapRepresentable: NSViewRepresentable {
    var checked: Bool
    var disabled: Bool
    var accent: Color
    var surface: Color
    var reducedMotion: Bool
    var isPressed: Bool = false
    var isHovered: Bool = false
    var isCircle: Bool = true
    /// Optional QA override (`0.0..1.0` swollen crystal magnifying lens progress).
    var previewPress: Double? = nil

    static let visualSize: CGFloat = 19
    static let canvasSize: CGFloat = 38

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> LiquidGlassMetalNSView {
        let view = LiquidGlassMetalNSView(frame: CGRect(x: 0, y: 0, width: Self.canvasSize, height: Self.canvasSize))
        view.reducedMotion = reducedMotion
        view.acceptsMouseEvents = false
        context.coordinator.bind(to: view)
        return view
    }

    func updateNSView(_ view: LiquidGlassMetalNSView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }

    @MainActor
    final class Coordinator {
        var parent: LiquidGlassCheckCapRepresentable
        private var fillSpring: LiquidSpring
        private var swellSpring: LiquidSpring
        private var glowSpring = LiquidSpring(x: 0)
        private var lastRenderedFill: Double = -1
        private var lastRenderedSwell: Double = -1

        init(parent: LiquidGlassCheckCapRepresentable) {
            self.parent = parent
            self.fillSpring = LiquidSpring(x: parent.checked ? 1 : 0)
            self.swellSpring = LiquidSpring(x: parent.previewPress ?? (parent.isPressed ? 1.0 : 0.0))
        }

        func update(parent: LiquidGlassCheckCapRepresentable, view: LiquidGlassMetalNSView) {
            let toggled = self.parent.checked != parent.checked
            let stateChanged = toggled
                || self.parent.isPressed != parent.isPressed
                || self.parent.isHovered != parent.isHovered
                || self.parent.isCircle != parent.isCircle
                || self.parent.previewPress != parent.previewPress
            self.parent = parent
            view.reducedMotion = parent.reducedMotion
            if let pp = parent.previewPress {
                swellSpring = LiquidSpring(x: pp)
            } else if parent.reducedMotion {
                fillSpring = LiquidSpring(x: parent.checked ? 1 : 0)
                swellSpring = LiquidSpring(x: 0)
                glowSpring = LiquidSpring(x: 0)
            } else if toggled {
                // Exact `Checkbox.tsx`: toggle kicks the overhanging crystal cap outward and flashes a crisp glass glow!
                swellSpring.v = max(swellSpring.v, 8.8)
                glowSpring.x = 1.65
            }
            if stateChanged {
                view.invalidateBackdrop(andForeground: true)
            }
        }

        private func drawTrimmedCheckmark(in ctx: CGContext, box: CGFloat, ox: CGFloat, oy: CGFloat, progress p: Double, alpha: CGFloat) {
            guard p > 0.03 else { return }
            let p0 = CGPoint(x: ox + box * 0.25, y: oy + box * 0.52)
            let p1 = CGPoint(x: ox + box * 0.43, y: oy + box * 0.70)
            let p2 = CGPoint(x: ox + box * 0.76, y: oy + box * 0.33)
            let s1 = hypot(p1.x - p0.x, p1.y - p0.y)
            let s2 = hypot(p2.x - p1.x, p2.y - p1.y)
            let drawn = (s1 + s2) * CGFloat(LiquidOpticsMath.saturate(p))

            ctx.saveGState()
            ctx.setStrokeColor(NSColor(srgbRed: 0.02, green: 0.05, blue: 0.06, alpha: alpha).cgColor)
            ctx.setLineWidth(2.35)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.beginPath()
            ctx.move(to: p0)
            if drawn <= s1 {
                let f = drawn / max(0.01, s1)
                ctx.addLine(to: CGPoint(x: p0.x + (p1.x - p0.x) * f, y: p0.y + (p1.y - p0.y) * f))
            } else {
                ctx.addLine(to: p1)
                let f = min(1.0, (drawn - s1) / max(0.01, s2))
                ctx.addLine(to: CGPoint(x: p1.x + (p2.x - p1.x) * f, y: p1.y + (p2.y - p1.y) * f))
            }
            ctx.strokePath()
            ctx.restoreGState()
        }

        func bind(to view: LiquidGlassMetalNSView) {
            let box = LiquidGlassCheckCapRepresentable.visualSize
            view.onStep = { [weak self, weak view] dt in
                guard let self, let view else { return false }
                if let pp = self.parent.previewPress {
                    self.swellSpring.x = pp
                    return false
                }
                let targetFill = self.parent.checked ? 1.0 : 0.0
                let targetSwell: Double = self.parent.isPressed ? 1.0 : (self.parent.isHovered ? 0.30 : 0.0)
                if self.parent.reducedMotion {
                    self.fillSpring = LiquidSpring(x: targetFill)
                    self.swellSpring = LiquidSpring(x: 0)
                    self.glowSpring = LiquidSpring(x: 0)
                    return false
                }
                // `Checkbox.tsx`: fill draws progressively (`omega = 15, zeta = 0.88`), crystal cap swells with `PRESS` spring!
                let a = self.fillSpring.step(to: targetFill, omega: 15.0, zeta: 0.88, dt: dt)
                let b = self.swellSpring.step(to: targetSwell, omega: LiquidSpring.pressOmega, zeta: LiquidSpring.pressZeta, dt: dt)
                let c = self.glowSpring.step(to: 0.0, omega: 7.5, zeta: 1.0, dt: dt)
                if abs(self.fillSpring.x - self.lastRenderedFill) > 0.004
                    || abs(self.swellSpring.x - self.lastRenderedSwell) > 0.01 {
                    view.invalidateBackdrop(andForeground: true)
                }
                return a || b || c
            }

            view.onDrawBackdrop = { [weak self] ctx, size in
                guard let self else { return }
                let p = LiquidOpticsMath.saturate(self.fillSpring.x)
                self.lastRenderedFill = p
                self.lastRenderedSwell = self.swellSpring.x
                let ox = (size.width - box) / 2.0
                let oy = (size.height - box) / 2.0
                let rect = CGRect(x: ox, y: oy, width: box, height: box)
                let r = self.parent.isCircle ? (box / 2.0) : (box * 0.30)
                let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)

                ctx.saveGState()
                ctx.addPath(path)
                ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.05).cgColor)
                ctx.fillPath()
                ctx.addPath(path)
                ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: self.parent.disabled ? 0.14 : (0.26 * (1.0 - p) + 0.12 * p)).cgColor)
                ctx.setLineWidth(1.15)
                ctx.strokePath()

                if p > 0.01 {
                    let accent = LiquidOpticsMath.nsColor(from: self.parent.accent, alpha: CGFloat(p))
                    ctx.addPath(path)
                    ctx.setFillColor(accent.cgColor)
                    ctx.fillPath()
                    // Draw trimmed checkmark directly in `uBack` so the swollen clear crystal lens PHYSICALLY magnifies & refracts it!
                    self.drawTrimmedCheckmark(in: ctx, box: box, ox: ox, oy: oy, progress: p, alpha: CGFloat(min(1.0, p * 1.15)))
                }
                ctx.restoreGState()
            }

            // Crisp resting checkmark rides cleanly on top at rest, dissolving away (`fgHide`) while swollen crystal lens magnifies uBack!
            view.onDrawForeground = { [weak self] ctx, size in
                guard let self else { return }
                let p = LiquidOpticsMath.saturate(self.fillSpring.x)
                guard p > 0.04 else { return }
                let ox = (size.width - box) / 2.0
                let oy = (size.height - box) / 2.0
                self.drawTrimmedCheckmark(in: ctx, box: box, ox: ox, oy: oy, progress: p, alpha: CGFloat(min(1.0, p * 1.15)))
            }

            view.onLensState = { [weak self] size in
                guard let self else {
                    return LiquidOpticsMath.morphLens(press: 0.0, center: CGPoint(x: size.width / 2, y: size.height / 2), restSize: CGSize(width: box, height: box), lensSize: CGSize(width: box, height: box), frostAtRest: 0)
                }
                // Authentic `Checkbox.tsx`: crisp clean rest, swelling up to `1.44×` crystalline magnifying droplet when pressed or toggling!
                let activeSwell = LiquidOpticsMath.saturate(self.swellSpring.x)
                let restCap = box * 1.06
                let swollenCap = box * 1.44
                let cornerR = self.parent.isCircle
                    ? (LiquidOpticsMath.lerp(Double(restCap), Double(swollenCap), activeSwell) * 0.5)
                    : (LiquidOpticsMath.lerp(Double(restCap), Double(swollenCap), activeSwell) * 0.34)
                var lens = LiquidOpticsMath.morphLens(
                    press: activeSwell,
                    center: CGPoint(x: size.width / 2, y: size.height / 2),
                    restSize: CGSize(width: restCap, height: restCap),
                    lensSize: CGSize(width: swollenCap, height: swollenCap),
                    frostAtRest: 0.0,
                    refractionOverride: CGFloat(1.4 + 11.2 * activeSwell),
                    dispersion: CGFloat(0.06 + 0.28 * activeSwell),
                    rimIntensity: CGFloat(0.16 + 0.72 * activeSwell),
                    pillCorners: self.parent.isCircle
                )
                lens.cornerRadius = CGFloat(cornerR)
                lens.magnification = CGFloat(0.02 + 0.14 * activeSwell)
                lens.blurCenter = 0.0
                lens.bezelWidth = CGFloat(2.4 + 3.2 * activeSwell)
                lens.bezelPull = CGFloat(0.8 + 4.8 * activeSwell)
                lens.topRefl = CGFloat(0.05 + 0.24 * activeSwell)
                lens.bezelShine = CGFloat(0.12 + 0.72 * activeSwell)
                lens.borderAlpha = CGFloat(0.08 + 0.28 * activeSwell)
                lens.outlineAlpha = 0.05
                lens.lensOn = CGFloat(max(0.0, min(1.0, activeSwell * 1.65 + self.glowSpring.x * 0.45)))
                // Hide crisp flat foreground mark whenever the clear magnifying lens swells so uBack refraction shines through!
                lens.fgHide = CGFloat(LiquidOpticsMath.saturate(activeSwell * 2.2))
                lens.surfaceRGB = LiquidOpticsMath.rgb(from: self.parent.surface)
                lens.shadowOpacity = CGFloat(0.04 + 0.24 * activeSwell)
                lens.glowRadius = 16.0
                lens.glowAmount = CGFloat(self.glowSpring.x)
                return lens
            }
        }
    }
}

// MARK: - 3. Metal Liquid Glass Slide-To-Confirm v2 (Refracts Shimmer Text + Velocity Stretch + Liquid Neck)

struct LiquidGlassSlideBackdrop: NSViewRepresentable {
    var title: String = "向右滑动暂停保护"
    var progress: CGFloat
    var velocity: CGFloat = 0
    var overpullLeft: CGFloat = 0
    var active: Bool
    var reachedEnd: Bool
    var isPending: Bool = false
    var hovered: Bool
    var height: CGFloat
    var accent: Color
    var surface: Color
    var reducedMotion: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> LiquidGlassMetalNSView {
        let view = LiquidGlassMetalNSView(frame: .zero)
        view.reducedMotion = reducedMotion
        view.acceptsMouseEvents = false
        context.coordinator.bind(to: view)
        return view
    }

    func updateNSView(_ view: LiquidGlassMetalNSView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }

    @MainActor
    final class Coordinator {
        var parent: LiquidGlassSlideBackdrop
        private var pressSpring = LiquidSpring(x: 0)
        private var tailSpring = LiquidSpring(x: 0)
        private var membraneSpring = LiquidSpring(x: 0)
        private var wallImpactSpring = LiquidSpring(x: 0)
        private var stretchW = LiquidSpring(x: 1.0)
        private var stretchH = LiquidSpring(x: 1.0)
        private var glowSpring = LiquidSpring(x: 0)
        private var collapseSpring = LiquidSpring(x: 0)
        private var spinnerAngle: Double = 0
        private var shimmerPhase: Double = 0
        private var lastProgress: CGFloat = -1
        private var peakProgressSinceHome: CGFloat = 0
        private var lastTitle: String = ""
        private var lastHovered = false
        private var lastReached = false
        private var lastPending = false
        private var lastTailDraw: Double = -1
        private var lastMembraneDraw: Double = -1
        private var lastCollapseDraw: Double = -1

        init(parent: LiquidGlassSlideBackdrop) {
            self.parent = parent
            self.tailSpring = LiquidSpring(x: Double(parent.progress))
            if parent.active || parent.progress > 0.01 {
                self.pressSpring = LiquidSpring(x: 1.0)
                self.membraneSpring = LiquidSpring(x: 1.0)
            }
        }

        func update(parent: LiquidGlassSlideBackdrop, view: LiquidGlassMetalNSView) {
            let justReached = parent.reachedEnd && !self.parent.reachedEnd
            let returnedHome = !parent.active && parent.progress <= 0.005 && peakProgressSinceHome > 0.10
            if parent.progress > peakProgressSinceHome {
                peakProgressSinceHome = parent.progress
            }
            let dirty = abs(parent.progress - lastProgress) > 0.002
                || parent.hovered != lastHovered
                || parent.reachedEnd != lastReached
                || parent.isPending != lastPending
                || parent.active != self.parent.active
                || parent.title != lastTitle
                || abs(parent.overpullLeft) > 0.1
            self.parent = parent
            view.reducedMotion = parent.reducedMotion
            if justReached && !parent.reducedMotion {
                glowSpring.x = 3.2
                glowSpring.v = 0
            }
            if returnedHome && !parent.reducedMotion {
                // `SQUASH` (`glass-slide-to-confirm.tsx` L113): thumb slaps home against left wall, squashing horizontally!
                wallImpactSpring.v = min(8.5, Double(peakProgressSinceHome) * 11.5)
                peakProgressSinceHome = 0
            } else if parent.progress <= 0.005 && !parent.active {
                peakProgressSinceHome = 0
            }
            if dirty {
                view.invalidateBackdrop(andForeground: true)
            }
        }

        private func makeMembraneTrackPath(rect: CGRect, thumbCX: CGFloat, bulgeH: CGFloat, reach: CGFloat) -> CGPath {
            let r = rect.height / 2.0
            guard bulgeH > 0.08, rect.width > rect.height + 4 else {
                return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
            }
            let path = CGMutablePath()
            let leftCX = rect.minX + r
            let rightCX = rect.maxX - r
            let midY = rect.midY
            let steps = 32

            func bump(at x: CGFloat) -> CGFloat {
                let d = (x - thumbCX) / max(12, reach)
                return bulgeH * exp(-d * d)
            }

            // Start at left cap top, trace membrane-bulged top edge to right cap top
            path.addArc(center: CGPoint(x: leftCX, y: midY), radius: r, startAngle: .pi * 0.5, endAngle: .pi * 1.5, clockwise: false)
            for i in 1...steps {
                let f = CGFloat(i) / CGFloat(steps)
                let x = leftCX + (rightCX - leftCX) * f
                // Taper bulge cleanly to 0 at rounded endcaps so semicircular caps stay smooth
                let endFade = sin(f * .pi)
                let y = rect.minY - bump(at: x) * endFade
                path.addLine(to: CGPoint(x: x, y: y))
            }
            // Right cap
            path.addArc(center: CGPoint(x: rightCX, y: midY), radius: r, startAngle: -.pi * 0.5, endAngle: .pi * 0.5, clockwise: false)
            // Trace membrane-bulged bottom edge back to left cap bottom
            for i in stride(from: steps - 1, through: 0, by: -1) {
                let f = CGFloat(i) / CGFloat(steps)
                let x = leftCX + (rightCX - leftCX) * f
                let endFade = sin(f * .pi)
                let y = rect.maxY + bump(at: x) * endFade
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.closeSubpath()
            return path
        }

        func bind(to view: LiquidGlassMetalNSView) {
            view.onStep = { [weak self, weak view] dt in
                guard let self, let view else { return false }
                let isEngaged = self.parent.active || self.parent.progress > 0.01 || self.parent.isPending
                let targetPress = isEngaged ? 1.0 : (self.parent.hovered ? 0.28 : 0.0)
                if self.parent.reducedMotion {
                    self.pressSpring = LiquidSpring(x: targetPress)
                    self.tailSpring = LiquidSpring(x: Double(self.parent.progress))
                    self.collapseSpring = LiquidSpring(x: self.parent.isPending ? 1.0 : 0.0)
                    self.membraneSpring = LiquidSpring(x: 0)
                    self.wallImpactSpring = LiquidSpring(x: 0)
                    self.stretchW = LiquidSpring(x: 1.0)
                    self.stretchH = LiquidSpring(x: 1.0)
                    self.glowSpring = LiquidSpring(x: 0)
                    if self.parent.isPending {
                        self.spinnerAngle = (self.spinnerAngle + dt * 4.5).truncatingRemainder(dividingBy: .pi * 2)
                        view.invalidateBackdrop(andForeground: true)
                        return true
                    }
                    return false
                }

                // Velocity-driven droplet elongation (`STRETCH_W = 0.20`, `STRETCH_H = 0.12`) + left-wall impact `SQUASH`!
                let speedNorm = min(1.0, abs(Double(self.parent.velocity)) / 720.0)
                let overpullSquash = min(0.18, Double(abs(self.parent.overpullLeft)) / 42.0)
                let impactSquash = min(0.20, max(0.0, self.wallImpactSpring.x) * 0.20)
                let totalSquash = min(0.20, overpullSquash + impactSquash)
                let targetSW = 1.0 + 0.20 * speedNorm - totalSquash
                let targetSH = 1.0 - 0.12 * speedNorm + totalSquash * 0.60

                let a = self.pressSpring.step(to: targetPress, omega: LiquidSpring.pressOmega, zeta: LiquidSpring.pressZeta, dt: dt)
                // `TAIL = { omega: 17, zeta: 0.8 }` lags ~90ms behind thumb and overshoots by a hair on landing!
                let b = self.tailSpring.step(to: Double(self.parent.isPending ? 1.0 : self.parent.progress), omega: 17.0, zeta: 0.80, dt: dt)
                // `MEMBRANE = { omega: 24, zeta: 0.32 }` underdamped membrane bell wobble!
                let m = self.membraneSpring.step(to: (isEngaged && !self.parent.isPending) ? 1.0 : 0.0, omega: 24.0, zeta: 0.32, dt: dt)
                // `glass-slide-to-confirm.tsx` pending track collapse (`Sending ((◌))`): draws track inward around thumb!
                let col = self.collapseSpring.step(to: self.parent.isPending ? 1.0 : 0.0, omega: 14.5, zeta: 0.72, dt: dt)
                let wImp = self.wallImpactSpring.step(to: 0.0, omega: 22.0, zeta: 0.45, dt: dt)
                let c = self.stretchW.step(to: targetSW, omega: 20, zeta: 0.62, dt: dt)
                let d = self.stretchH.step(to: targetSH, omega: 20, zeta: 0.62, dt: dt)
                let e = self.glowSpring.step(to: 0.0, omega: 6.2, zeta: 1.0, dt: dt)

                var spinning = false
                if self.parent.isPending {
                    self.spinnerAngle = (self.spinnerAngle + dt * 5.6).truncatingRemainder(dividingBy: .pi * 2)
                    view.invalidateBackdrop(andForeground: true)
                    spinning = true
                }
                var shimmering = false
                if self.parent.hovered && self.parent.progress < 0.05 && !self.parent.isPending {
                    self.shimmerPhase = (self.shimmerPhase + dt / 1.9).truncatingRemainder(dividingBy: 1.0)
                    view.invalidateBackdrop()
                    shimmering = true
                }
                if abs(self.tailSpring.x - self.lastTailDraw) > 0.0025
                    || abs(self.membraneSpring.x - self.lastMembraneDraw) > 0.006
                    || abs(self.collapseSpring.x - self.lastCollapseDraw) > 0.004 {
                    view.invalidateBackdrop()
                }
                return a || b || m || col || wImp || c || d || e || shimmering || spinning
            }

            view.onDrawBackdrop = { [weak self] ctx, size in
                guard let self else { return }
                let h = self.parent.height
                let padX: CGFloat = 12
                let padY: CGFloat = max(0, (size.height - h) / 2.0)
                let fullTrackW = max(1, size.width - padX * 2)
                let collapseP = CGFloat(LiquidOpticsMath.saturate(self.collapseSpring.x))
                let collapsedW = min(fullTrackW, max(h + 112, fullTrackW * 0.48))
                let trackW = CGFloat(LiquidOpticsMath.lerp(Double(fullTrackW), Double(collapsedW), Double(collapseP)))
                let trackLeft = padX + (fullTrackW - trackW)
                let trackRect = CGRect(x: trackLeft, y: padY, width: trackW, height: h)
                let knob = h - 6
                let travel = max(1, fullTrackW - knob - 6)
                let effProg: CGFloat = self.parent.isPending ? 1.0 : self.parent.progress
                let thumbCX = padX + 3 + knob / 2.0 + travel * effProg + self.parent.overpullLeft * 0.45

                // `BULGE` membrane bell around active lens (`~3.2-4.4pt` noticeable organic swell!)
                let speedFactor = min(1.0, abs(self.parent.velocity) / 720.0)
                let bulgeH = max(0, CGFloat(self.membraneSpring.x)) * max(2.9, h * 0.095) * (1.0 - collapseP)
                let bulgeReach = (knob * 0.5) * 1.42 * (1.0 + 0.8 * speedFactor)
                let trackPath = self.makeMembraneTrackPath(rect: trackRect, thumbCX: thumbCX, bulgeH: bulgeH, reach: bulgeReach)

                self.lastProgress = self.parent.progress
                self.lastTitle = self.parent.title
                self.lastHovered = self.parent.hovered
                self.lastReached = self.parent.reachedEnd
                self.lastPending = self.parent.isPending
                self.lastTailDraw = self.tailSpring.x
                self.lastMembraneDraw = self.membraneSpring.x
                self.lastCollapseDraw = self.collapseSpring.x

                ctx.saveGState()
                // Smoked recessed glass track well with live membrane bulge
                ctx.addPath(trackPath)
                ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: self.parent.hovered ? 0.095 : 0.062).cgColor)
                ctx.fillPath()

                ctx.addPath(trackPath)
                ctx.clip()

                // Measure title box first so track ticks NEVER collide with or slice through label text!
                let fontSize: CGFloat = h > 40 ? 12.8 : 11.6
                let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
                let textRect = collapseP > 0.05
                    ? CGRect(x: trackLeft + 14, y: padY, width: max(1, trackW - knob - 20), height: h)
                    : CGRect(x: padX + knob * 0.55, y: padY, width: max(1, fullTrackW - knob * 0.65), height: h)
                let titleW = (self.parent.title as NSString).size(withAttributes: [.font: font]).width
                let textClearMinX = textRect.midX - titleW * 0.5 - 12
                let textClearMaxX = textRect.midX + titleW * 0.5 + 12

                // Precision subtle scale ticks along track (fade away cleanly during pending collapse)
                if collapseP < 0.75 {
                    let tickFade = 1.0 - collapseP / 0.75
                    let tickCount = 18
                    for i in 1..<tickCount {
                        let tx = padX + (fullTrackW * CGFloat(i) / CGFloat(tickCount))
                        if tx < trackLeft + 12 || tx < padX + knob + 8 || (tx >= textClearMinX && tx <= textClearMaxX) {
                            continue
                        }
                        let alpha: CGFloat = ((i % 3 == 0) ? 0.13 : 0.065) * tickFade
                        ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: alpha).cgColor)
                        ctx.fill(CGRect(x: tx, y: padY + h * 0.37, width: 1.0, height: h * 0.26))
                    }
                }

                // Viscous trailing amber fill — exact 1:1 port of `glass-slide-to-confirm.tsx` (L487–519):
                let tailP = CGFloat(LiquidOpticsMath.saturate(self.tailSpring.x))
                let headP = effProg
                let r = knob * 0.5
                let leftCapX = max(trackLeft + 3 + r, padX + 3 + r)
                let headCX = padX + 3 + r + travel * headP
                let tailCX = max(leftCapX, padX + 3 + r + travel * tailP)
                let outReach = max(headCX, tailCX) - leftCapX
                if outReach > 0.4 {
                    let midY = padY + h * 0.5
                    let rim = midY - r
                    let lift = bulgeH * 0.80
                    let safeReach = max(1, bulgeReach)
                    func rise(_ x: CGFloat) -> CGFloat {
                        guard lift > 0.02 else { return 0 }
                        let dx = (x - thumbCX) / safeReach
                        return lift * exp(-(dx * dx))
                    }

                    let a = min(tailCX, headCX)
                    let b = max(tailCX, headCX)
                    let gap = b - a
                    let fillPath = CGMutablePath()
                    let firstRise = rise(leftCapX)
                    fillPath.move(to: CGPoint(x: leftCapX, y: rim - firstRise))

                    // Upper edge along lagging pill (`leftCapX -> a`), rising smoothly with membrane bell
                    let bodySpan = max(0, a - leftCapX)
                    let bodySteps = max(1, Int(round(bodySpan / 6.0)))
                    if bodySpan > 0.5 {
                        for i in 1...bodySteps {
                            let x = leftCapX + bodySpan * CGFloat(i) / CGFloat(bodySteps)
                            fillPath.addLine(to: CGPoint(x: x, y: rim - rise(x)))
                        }
                    }

                    // Pinched concave liquid bridge between lagging pill `a` and thumb center `b`
                    let endX: CGFloat
                    if gap > 0.5 {
                        let waist = min(0.20 * gap, 0.74 * r)
                        let midX = a + gap * 0.5
                        fillPath.addCurve(
                            to: CGPoint(x: b, y: rim - rise(b)),
                            control1: CGPoint(x: midX, y: rim + waist),
                            control2: CGPoint(x: midX, y: rim + waist)
                        )
                        endX = b
                    } else {
                        endX = a
                    }

                    // Right cap seamlessly centered on the thumb disc (`endX`), matching membrane lift
                    let lastRise = rise(endX)
                    let rightRy = r + lastRise
                    let arcSteps = 18
                    for i in 1...arcSteps {
                        let ang = -.pi * 0.5 + .pi * CGFloat(i) / CGFloat(arcSteps)
                        fillPath.addLine(to: CGPoint(x: endX + cos(ang) * r, y: midY + sin(ang) * rightRy))
                    }

                    // Lower pinched concave liquid bridge back from `b` to `a`
                    if gap > 0.5 {
                        let waist = min(0.20 * gap, 0.74 * r)
                        let midX = a + gap * 0.5
                        fillPath.addCurve(
                            to: CGPoint(x: a, y: rim + knob + rise(a)),
                            control1: CGPoint(x: midX, y: rim + knob - waist),
                            control2: CGPoint(x: midX, y: rim + knob - waist)
                        )
                    }

                    // Lower edge back to `leftCapX`
                    if bodySpan > 0.5 {
                        for i in stride(from: bodySteps - 1, through: 0, by: -1) {
                            let x = leftCapX + bodySpan * CGFloat(i) / CGFloat(bodySteps)
                            fillPath.addLine(to: CGPoint(x: x, y: rim + knob + rise(x)))
                        }
                    }

                    // Left rounded cap
                    let leftRy = r + firstRise
                    for i in 1...arcSteps {
                        let ang = .pi * 0.5 + .pi * CGFloat(i) / CGFloat(arcSteps)
                        fillPath.addLine(to: CGPoint(x: leftCapX + cos(ang) * r, y: midY + sin(ang) * leftRy))
                    }
                    fillPath.closeSubpath()

                    let showAlpha = min(1.0, outReach / 8.0)
                    let colors = [
                        NSColor(srgbRed: 0.96, green: 0.46, blue: 0.08, alpha: 0.42 * showAlpha).cgColor,
                        NSColor(srgbRed: 1.00, green: 0.58, blue: 0.14, alpha: 0.90 * showAlpha).cgColor,
                    ] as CFArray
                    if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                        ctx.saveGState()
                        ctx.addPath(fillPath)
                        ctx.clip()
                        ctx.drawLinearGradient(grad, start: CGPoint(x: padX + 3, y: midY), end: CGPoint(x: endX + r, y: midY), options: [])
                        // Soft meniscus sheen across the top curve of the amber liquid (fades smoothly, zero hard strip)
                        let sheenColors = [
                            NSColor(srgbRed: 1.0, green: 0.93, blue: 0.76, alpha: 0.28 * showAlpha).cgColor,
                            NSColor(srgbRed: 1.0, green: 0.85, blue: 0.55, alpha: 0.0).cgColor,
                        ] as CFArray
                        if let sheenGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: sheenColors, locations: [0, 1]) {
                            ctx.drawLinearGradient(
                                sheenGrad,
                                start: CGPoint(x: midY, y: rim - lift),
                                end: CGPoint(x: midY, y: rim + knob * 0.44),
                                options: []
                            )
                        }
                        ctx.restoreGState()
                    }
                }

                // Draw Chinese title DIRECTLY into uBack so the swollen clear Metal crystal lens
                // physically magnifies, bends, and rainbow-disperses the characters underneath!
                let baseAlpha: CGFloat = self.parent.reachedEnd ? 0.96 : max(0.32, 0.84 - self.parent.progress * 0.32)
                LiquidOpticsMath.drawText(
                    self.parent.title,
                    in: ctx,
                    rect: textRect,
                    font: font,
                    color: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: baseAlpha),
                    alignment: .center
                )

                // Shimmer sweep band across the text when hovering at rest (SHIMMER in glass-slide-to-confirm.tsx)
                if self.parent.hovered && !self.parent.reducedMotion && self.parent.progress < 0.05 && !self.parent.isPending {
                    let bandCenterX = padX + CGFloat(self.shimmerPhase) * (fullTrackW + 90) - 45
                    let bandRect = CGRect(x: bandCenterX - 38, y: padY, width: 76, height: h)
                    ctx.saveGState()
                    ctx.clip(to: bandRect)
                    LiquidOpticsMath.drawText(
                        self.parent.title,
                        in: ctx,
                        rect: textRect,
                        font: font,
                        color: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1.0),
                        alignment: .center
                    )
                    ctx.restoreGState()
                }
                ctx.restoreGState()

                // Delicate smoked dark-mode contour (never chalky bright white)
                ctx.saveGState()
                ctx.addPath(trackPath)
                let borderCol = (self.parent.reachedEnd || self.parent.isPending)
                    ? NSColor(srgbRed: 1.0, green: 0.68, blue: 0.24, alpha: 0.82)
                    : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: self.parent.hovered ? 0.24 : 0.13)
                ctx.setStrokeColor(borderCol.cgColor)
                ctx.setLineWidth(0.85)
                ctx.strokePath()
                ctx.restoreGState()
            }

            view.onDrawForeground = { [weak self] ctx, size in
                guard let self, self.parent.isPending else { return }
                let h = self.parent.height
                let padX: CGFloat = 12
                let fullTrackW = max(1, size.width - padX * 2)
                let knob = h - 6
                let travel = max(1, fullTrackW - knob - 6)
                let cx = padX + 3 + knob / 2.0 + travel
                let cy = size.height / 2.0
                let r: CGFloat = 7.2
                ctx.saveGState()
                ctx.setStrokeColor(NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.28).cgColor)
                ctx.setLineWidth(2.0)
                ctx.strokeEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                ctx.setStrokeColor(NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96).cgColor)
                ctx.setLineWidth(2.2)
                ctx.setLineCap(.round)
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: cx, y: cy), radius: r, startAngle: CGFloat(self.spinnerAngle), endAngle: CGFloat(self.spinnerAngle) + .pi * 1.18, clockwise: false)
                ctx.strokePath()
                ctx.restoreGState()
            }

            view.onLensState = { [weak self] size in
                guard let self else {
                    return LiquidOpticsMath.morphLens(press: 0, center: CGPoint(x: 24, y: size.height / 2), restSize: CGSize(width: 30, height: 30), lensSize: CGSize(width: 44, height: 40), frostAtRest: 0.90)
                }
                let h = self.parent.height
                let padX: CGFloat = 12
                let trackW = max(1, size.width - padX * 2)
                let knob = h - 6
                let restKnob = max(22, knob - 2)
                let travel = max(1, trackW - knob - 6)
                let effProg: CGFloat = self.parent.isPending ? 1.0 : self.parent.progress
                let cx = padX + 3 + knob / 2.0 + travel * effProg + self.parent.overpullLeft * 0.45
                let cy = size.height / 2.0
                let restSz = CGSize(width: restKnob, height: restKnob)
                let lensSz = self.parent.isPending
                    ? CGSize(width: knob * 1.24, height: knob * 1.24)
                    : CGSize(width: knob * 1.54, height: knob * 1.34)
                let activeP = LiquidOpticsMath.saturate(self.pressSpring.x)

                var lens = LiquidOpticsMath.morphLens(
                    press: self.pressSpring.x,
                    center: CGPoint(x: cx, y: cy),
                    restSize: restSz,
                    lensSize: lensSz,
                    frostAtRest: 0.94,
                    refractionOverride: 18.5,
                    dispersion: 0.30,
                    rimIntensity: CGFloat(0.42 + 0.44 * activeP),
                    pillCorners: true
                )
                lens.stretch = CGSize(width: self.stretchW.x, height: self.stretchH.x)
                lens.surfaceRGB = LiquidOpticsMath.rgb(from: self.parent.surface)
                lens.frostCenterRGB = SIMD3(0.99, 0.995, 1.0)
                lens.frostEdgeRGB = SIMD3(0.92, 0.94, 0.97)
                lens.glowRadius = max(24, knob * 1.3)
                lens.glowAmount = CGFloat(self.glowSpring.x)
                lens.bezelShine = CGFloat(0.32 + 0.54 * activeP)
                lens.borderAlpha = CGFloat(0.18 + 0.22 * activeP)
                lens.outlineAlpha = 0.06
                return lens
            }
        }
    }
}

// MARK: - 4. Metal Liquid Glass Draggable Magnifying Tabs (GlassTabs + GlassLens 1:1 Port)

struct LiquidGlassTabsRepresentable: NSViewRepresentable {
    let titles: [String]
    let selectedIndex: Int
    var badgeIndex: Int? = nil
    var accent: Color
    var surface: Color
    var reducedMotion: Bool
    /// Optional preview override for Retina QA (`(fractionalIndex, swellProgress)`).
    var previewTravel: (index: Double, swell: Double)? = nil
    let onSelectIndex: (Int) -> Void

    static let verticalPad: CGFloat = 9
    static let horizontalPad: CGFloat = 10
    static let pillHeight: CGFloat = 29

    static func computeWidths(for titles: [String], badgeIndex: Int?) -> [CGFloat] {
        let hPad: CGFloat = titles.count >= 5 ? 7.5 : (titles.count >= 4 ? 10.0 : 12.5)
        let minW: CGFloat = titles.count >= 5 ? 34.0 : 44.0
        let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        return titles.enumerated().map { idx, title in
            let w = ceil((title as NSString).size(withAttributes: [.font: font]).width)
            let badgeW: CGFloat = (badgeIndex == idx) ? 9.0 : 0.0
            return max(minW, w + hPad * 2 + badgeW)
        }
    }

    static func trackWidth(for titles: [String], badgeIndex: Int?) -> CGFloat {
        let widths = computeWidths(for: titles, badgeIndex: badgeIndex)
        let gap: CGFloat = 2
        return widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * gap + 6
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> LiquidGlassMetalNSView {
        let view = LiquidGlassMetalNSView(frame: .zero)
        view.reducedMotion = reducedMotion
        context.coordinator.bind(to: view)
        return view
    }

    func updateNSView(_ view: LiquidGlassMetalNSView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }

    @MainActor
    final class Coordinator {
        var parent: LiquidGlassTabsRepresentable
        private var centerSpring: LiquidSpring
        private var widthSpring: LiquidSpring
        private var pressSpring = LiquidSpring(x: 0)
        private var glowSpring = LiquidSpring(x: 0)
        private var glowPoint = CGPoint.zero
        private var hoveredIndex: Int? = nil
        private var dragging = false
        private var dragX: CGFloat? = nil
        private var dragStartX: CGFloat = 0
        private var dragMoved = false
        private var pressedIndex: Int? = nil
        private var pressStartTime: CFTimeInterval = 0
        private var grewAtPress = false
        private var lastRenderedKey = ""
        private var segmentFrames: [CGRect] = []

        init(parent: LiquidGlassTabsRepresentable) {
            self.parent = parent
            let frames = Self.buildFrames(titles: parent.titles, badgeIndex: parent.badgeIndex)
            self.segmentFrames = frames
            let idx = min(max(0, parent.selectedIndex), max(0, frames.count - 1))
            let initial = frames.indices.contains(idx) ? frames[idx] : CGRect(x: 13, y: 12, width: 52, height: 23)
            self.centerSpring = LiquidSpring(x: Double(initial.midX))
            self.widthSpring = LiquidSpring(x: Double(initial.width))
            if let preview = parent.previewTravel, !frames.isEmpty {
                let lo = min(max(0, Int(floor(preview.index))), frames.count - 1)
                let hi = min(max(0, Int(ceil(preview.index))), frames.count - 1)
                let frac = preview.index - floor(preview.index)
                let cx = LiquidOpticsMath.lerp(Double(frames[lo].midX), Double(frames[hi].midX), frac)
                let cw = LiquidOpticsMath.lerp(Double(frames[lo].width), Double(frames[hi].width), frac)
                self.centerSpring = LiquidSpring(x: cx)
                self.widthSpring = LiquidSpring(x: cw)
                self.pressSpring = LiquidSpring(x: preview.swell)
            }
        }

        private static func buildFrames(titles: [String], badgeIndex: Int?) -> [CGRect] {
            let widths = LiquidGlassTabsRepresentable.computeWidths(for: titles, badgeIndex: badgeIndex)
            let padX = LiquidGlassTabsRepresentable.horizontalPad
            let padY = LiquidGlassTabsRepresentable.verticalPad
            let innerH = LiquidGlassTabsRepresentable.pillHeight - 6
            var x = padX + 3
            var out: [CGRect] = []
            for w in widths {
                out.append(CGRect(x: x, y: padY + 3, width: w, height: innerH))
                x += w + 2
            }
            return out
        }

        func update(parent: LiquidGlassTabsRepresentable, view: LiquidGlassMetalNSView) {
            let changedIndex = self.parent.selectedIndex != parent.selectedIndex
            let changedTitles = self.parent.titles != parent.titles || self.parent.badgeIndex != parent.badgeIndex
            self.parent = parent
            view.reducedMotion = parent.reducedMotion
            segmentFrames = Self.buildFrames(titles: parent.titles, badgeIndex: parent.badgeIndex)

            if let preview = parent.previewTravel, !segmentFrames.isEmpty {
                let lo = min(max(0, Int(floor(preview.index))), segmentFrames.count - 1)
                let hi = min(max(0, Int(ceil(preview.index))), segmentFrames.count - 1)
                let frac = preview.index - floor(preview.index)
                centerSpring = LiquidSpring(x: LiquidOpticsMath.lerp(Double(segmentFrames[lo].midX), Double(segmentFrames[hi].midX), frac))
                widthSpring = LiquidSpring(x: LiquidOpticsMath.lerp(Double(segmentFrames[lo].width), Double(segmentFrames[hi].width), frac))
                pressSpring = LiquidSpring(x: preview.swell)
                view.invalidateBackdrop(andForeground: true)
                return
            }

            if parent.reducedMotion, segmentFrames.indices.contains(parent.selectedIndex) {
                let f = segmentFrames[parent.selectedIndex]
                centerSpring = LiquidSpring(x: Double(f.midX))
                widthSpring = LiquidSpring(x: Double(f.width))
                pressSpring = LiquidSpring(x: 0)
                glowSpring = LiquidSpring(x: 0)
            } else if changedIndex {
                glowSpring.x = 2.4
                glowPoint = .zero
            }
            if changedIndex || changedTitles {
                view.invalidateBackdrop(andForeground: true)
            }
        }

        private func indexNearest(x: CGFloat) -> Int {
            guard !segmentFrames.isEmpty else { return 0 }
            var best = 0
            var bestDist = CGFloat.greatestFiniteMagnitude
            for (i, f) in segmentFrames.enumerated() {
                let d = abs(x - f.midX)
                if d < bestDist { bestDist = d; best = i }
            }
            return best
        }

        func bind(to view: LiquidGlassMetalNSView) {
            view.onStep = { [weak self, weak view] dt in
                guard let self, let view else { return false }
                guard !self.segmentFrames.isEmpty else { return false }
                if self.parent.previewTravel != nil { return false }

                // `glass-lens.tsx`: holding on an unselected tab (>90ms without dragging) blooms lens directly at pressed tab!
                if self.dragging, let pIdx = self.pressedIndex, pIdx != self.parent.selectedIndex,
                   !self.grewAtPress, !self.dragMoved,
                   CACurrentMediaTime() - self.pressStartTime > 0.09,
                   self.segmentFrames.indices.contains(pIdx) {
                    self.grewAtPress = true
                    let pf = self.segmentFrames[pIdx]
                    self.centerSpring = LiquidSpring(x: Double(pf.midX))
                    self.widthSpring = LiquidSpring(x: Double(pf.width))
                    self.dragX = pf.midX
                }

                let targetIdx = self.dragX.map { self.indexNearest(x: $0) } ?? min(max(0, self.parent.selectedIndex), self.segmentFrames.count - 1)
                let targetFrame = self.segmentFrames[targetIdx]
                let minX = Double(self.segmentFrames.first!.midX)
                let maxX = Double(self.segmentFrames.last!.midX)
                let targetCenterX = self.dragX.map { min(maxX, max(minX, Double($0))) } ?? Double(targetFrame.midX)
                let targetWidth = Double(targetFrame.width)

                if self.parent.reducedMotion {
                    self.centerSpring = LiquidSpring(x: targetCenterX)
                    self.widthSpring = LiquidSpring(x: targetWidth)
                    self.pressSpring = LiquidSpring(x: 0)
                    self.glowSpring = LiquidSpring(x: 0)
                    return false
                }

                let moving = abs(self.centerSpring.x - targetCenterX) > 2.2 || abs(self.centerSpring.v) > 35.0
                let holdingOnSelected = self.dragging && (self.pressedIndex == self.parent.selectedIndex || self.grewAtPress || self.dragMoved)
                let targetPress = (holdingOnSelected || moving) ? 1.0 : 0.0

                let a = self.dragging
                    ? self.centerSpring.step(to: targetCenterX, omega: 36, zeta: 0.95, dt: dt)
                    : self.centerSpring.step(to: targetCenterX, omega: LiquidSpring.travelOmega, zeta: LiquidSpring.travelZeta, dt: dt)
                let b = self.widthSpring.step(to: targetWidth, omega: 18, zeta: 0.78, dt: dt)
                let c = self.pressSpring.step(to: targetPress, omega: LiquidSpring.pressOmega, zeta: LiquidSpring.pressZeta, dt: dt)
                let d = self.glowSpring.step(to: 0.0, omega: 7.2, zeta: 1.0, dt: dt)

                let key = "\(targetIdx)-\(self.hoveredIndex ?? -1)-\(self.pressSpring.x > 0.15 ? 1 : 0)"
                if key != self.lastRenderedKey {
                    self.lastRenderedKey = key
                    view.invalidateBackdrop(andForeground: true)
                }
                return a || b || c || d
            }

            view.onDrawBackdrop = { [weak self] ctx, size in
                guard let self, !self.segmentFrames.isEmpty else { return }
                let padX = LiquidGlassTabsRepresentable.horizontalPad
                let padY = LiquidGlassTabsRepresentable.verticalPad
                let trackH = LiquidGlassTabsRepresentable.pillHeight
                let trackW = max(1, size.width - padX * 2)
                let trackRect = CGRect(x: padX, y: padY, width: trackW, height: trackH)
                let trackPath = CGPath(roundedRect: trackRect, cornerWidth: trackH / 2, cornerHeight: trackH / 2, transform: nil)

                ctx.saveGState()
                // Smoked recessed pill trough with whisper theme ambient glow so bevel refracts real depth
                ctx.addPath(trackPath)
                ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.068).cgColor)
                ctx.fillPath()
                ctx.saveGState()
                ctx.addPath(trackPath)
                ctx.clip()
                let ac = LiquidOpticsMath.nsColor(from: self.parent.accent, alpha: 0.08)
                let ambColors = [ac.cgColor, NSColor.clear.cgColor] as CFArray
                if let ambGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: ambColors, locations: [0, 1]) {
                    ctx.drawLinearGradient(ambGrad, start: CGPoint(x: trackRect.midX, y: trackRect.minY), end: CGPoint(x: trackRect.midX, y: trackRect.maxY), options: [])
                }
                ctx.restoreGState()
                ctx.addPath(trackPath)
                ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16).cgColor)
                ctx.setLineWidth(0.85)
                ctx.strokePath()

                // Draw ALL tab labels in muted unselected tone into uBack (refracted & magnified through lens);
                // uFront draws bright white labels strictly clipped to the moving lens SDF (`fgHide = -1.0`, `glass-lens.tsx` L22)!
                let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                for (i, frame) in self.segmentFrames.enumerated() {
                    let isHovered = (i == self.hoveredIndex)
                    let alpha: CGFloat = isHovered ? 0.78 : 0.54
                    let textRect = (self.parent.badgeIndex == i)
                        ? CGRect(x: frame.minX, y: frame.minY, width: frame.width - 7, height: frame.height)
                        : frame
                    LiquidOpticsMath.drawText(
                        self.parent.titles[i],
                        in: ctx,
                        rect: textRect,
                        font: font,
                        color: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: alpha),
                        alignment: .center
                    )
                    if self.parent.badgeIndex == i {
                        let dotR: CGFloat = 2.6
                        ctx.setFillColor(NSColor.systemOrange.withAlphaComponent(0.95).cgColor)
                        ctx.fillEllipse(in: CGRect(x: frame.maxX - 10, y: frame.midY - dotR, width: dotR * 2, height: dotR * 2))
                    }
                }
                ctx.restoreGState()
            }

            // Lens-clipped selected-color label layer: Metal shader masks uFront STRICTLY inside the moving crystal lens SDF!
            view.onDrawForeground = { [weak self] ctx, _ in
                guard let self, !self.segmentFrames.isEmpty else { return }
                let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                for (i, frame) in self.segmentFrames.enumerated() {
                    let textRect = (self.parent.badgeIndex == i)
                        ? CGRect(x: frame.minX, y: frame.minY, width: frame.width - 7, height: frame.height)
                        : frame
                    LiquidOpticsMath.drawText(
                        self.parent.titles[i],
                        in: ctx,
                        rect: textRect,
                        font: font,
                        color: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.99),
                        alignment: .center
                    )
                }
            }

            view.onLensState = { [weak self] size in
                guard let self else {
                    return LiquidOpticsMath.morphLens(press: 0, center: CGPoint(x: size.width / 2, y: size.height / 2), restSize: CGSize(width: 56, height: 23), lensSize: CGSize(width: 64, height: 32), frostAtRest: 0.5)
                }
                let innerH = LiquidGlassTabsRepresentable.pillHeight - 6
                let restW = CGFloat(self.widthSpring.x)
                let restSz = CGSize(width: restW, height: innerH)
                // Exact GlassLens swell ratios from glass-lens.tsx: TRAVEL_W = +14%, TRAVEL_H = +40% crystal magnifying lens!
                let lensSz = CGSize(width: restW * 1.14, height: innerH * 1.40)
                let cx = CGFloat(self.centerSpring.x)
                let cy = size.height / 2.0

                let activeP = LiquidOpticsMath.saturate(self.pressSpring.x)
                var lens = LiquidOpticsMath.morphLens(
                    press: self.pressSpring.x,
                    center: CGPoint(x: cx, y: cy),
                    restSize: restSz,
                    lensSize: lensSz,
                    frostAtRest: 0.18,
                    refractionOverride: 19.5,
                    dispersion: 0.36,
                    rimIntensity: CGFloat(0.22 + 0.72 * activeP),
                    pillCorners: true
                )
                let clear = 1.0 - activeP
                lens.magnification = CGFloat(0.02 + 0.11 * activeP)
                lens.surfaceRGB = LiquidOpticsMath.rgb(from: self.parent.surface)
                // Sleek neutral-700 elevated pill at rest (NO chalky double white ring!); full crystal lens blooms on press & drag!
                lens.frostCenterRGB = SIMD3(0.24, 0.25, 0.28)
                lens.frostEdgeRGB = SIMD3(0.19, 0.20, 0.23)
                lens.tintRGB = SIMD3(0.25, 0.26, 0.29)
                lens.tintAlpha = CGFloat(0.84 * clear)
                lens.topRefl = CGFloat(0.08 + 0.28 * activeP)
                lens.inner = CGFloat(0.06 + 0.18 * activeP)
                // `-1.0` activates lens-clipped dual-color foreground text in Metal shader (`glass-lens.tsx` L22)!
                lens.fgHide = -1.0
                lens.glowPoint = self.glowPoint
                lens.glowRadius = max(22, restW * 0.65)
                lens.glowAmount = CGFloat(self.glowSpring.x)
                lens.bezelShine = CGFloat(0.20 + 0.72 * activeP)
                lens.borderAlpha = CGFloat(0.14 * clear)
                lens.outlineAlpha = CGFloat(0.04 * clear)
                return lens
            }

            view.onPointerMoved = { [weak self, weak view] pt in
                guard let self, let view else { return }
                let idx = self.segmentFrames.firstIndex(where: { $0.insetBy(dx: -2, dy: -4).contains(pt) })
                if idx != self.hoveredIndex {
                    self.hoveredIndex = idx
                    view.invalidateBackdrop()
                }
            }

            view.onHoverChange = { [weak self, weak view] inside in
                guard let self, let view else { return }
                if !inside && self.hoveredIndex != nil {
                    self.hoveredIndex = nil
                    view.invalidateBackdrop()
                }
            }

            view.onPointerDown = { [weak self] pt in
                guard let self else { return }
                let hitIdx = self.indexNearest(x: pt.x)
                self.dragging = true
                self.dragStartX = pt.x
                self.dragMoved = false
                self.pressedIndex = hitIdx
                self.pressStartTime = CACurrentMediaTime()
                self.grewAtPress = false
                // Only grab dragX immediately if pressing the already-selected tab; quick clicks on another tab travel cleanly!
                if hitIdx == self.parent.selectedIndex {
                    self.dragX = pt.x
                } else {
                    self.dragX = nil
                }
                self.glowPoint = CGPoint(x: pt.x - CGFloat(self.centerSpring.x), y: 0)
                self.glowSpring.x = 1.8
            }

            view.onPointerDragged = { [weak self] pt in
                guard let self, self.dragging else { return }
                if abs(pt.x - self.dragStartX) > 3 { self.dragMoved = true }
                self.dragX = pt.x
            }

            view.onPointerUp = { [weak self] pt in
                guard let self, self.dragging else { return }
                self.dragging = false
                let targetIdx = self.indexNearest(x: pt.x)
                self.dragX = nil
                self.dragMoved = false
                self.pressedIndex = nil
                self.grewAtPress = false
                self.glowPoint = .zero
                self.glowSpring.x = 2.6
                if targetIdx != self.parent.selectedIndex {
                    self.parent.onSelectIndex(targetIdx)
                }
            }
        }
    }
}

// MARK: - 5. Metal Liquid Glass Action Button with Gooey Metaball Droplet (GlassActionButton 1:1 Port)

enum LiquidActionButtonPhase: Equatable {
    case idle
    case pending
    case success
    case disabled
}

struct LiquidGlassActionButton: NSViewRepresentable {
    let title: String
    var pendingTitle: String = "正在检查线路与隔离…"
    var successTitle: String = "保护已生效"
    let phase: LiquidActionButtonPhase
    let gradientTop: Color
    let gradientBottom: Color
    let textColor: Color
    let accent: Color
    let surface: Color
    var reducedMotion: Bool
    /// Optional QA override (`0.0` = apart, `0.45` = gooey neck bridge, `1.0` = fully merged).
    var previewMerge: Double? = nil
    let onAction: () -> Void
    var onRejectedTap: (() -> Void)? = nil

    static let padX: CGFloat = 14
    static let padY: CGFloat = 14

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> LiquidGlassMetalNSView {
        let view = LiquidGlassMetalNSView(frame: .zero)
        view.reducedMotion = reducedMotion
        context.coordinator.bind(to: view)
        return view
    }

    func updateNSView(_ view: LiquidGlassMetalNSView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }

    @MainActor
    final class Coordinator {
        var parent: LiquidGlassActionButton
        /// 0 = arrow droplet floating apart (`[ 检查并启用 ]  ( → )`), 1 = melted into body (`[ 检查中 ◌ ]` / `[ 保护已生效 ✓ ]`)
        private var mergeSpring: LiquidSpring
        private var hoverXSpring = LiquidSpring(x: 1.0)
        private var hoverYSpring = LiquidSpring(x: 1.0)
        private var pullXSpring = LiquidSpring(x: 0.0)
        private var pullYSpring = LiquidSpring(x: 0.0)
        private var glowSpring = LiquidSpring(x: 0.0)
        private var pulseSpring = LiquidSpring(x: 0.0)
        private var glowPoint = CGPoint.zero
        private var spinnerAngle: Double = 0.0
        private var checkDrawProgress: Double = 0.0
        private var successAge: Double = 0.0
        private var labelRevealAge: Double = 1.0
        private var hovered = false
        private var pressed = false
        private var clickMergeHoldUntil: CFTimeInterval = 0
        private var pressOrigin = CGPoint.zero
        private var pullTarget = CGPoint.zero
        private var lastKey = ""

        init(parent: LiquidGlassActionButton) {
            self.parent = parent
            let mergedAtStart = parent.phase == .pending || parent.phase == .success
            let initialMerge = parent.previewMerge ?? (mergedAtStart ? 1.0 : 0.0)
            self.mergeSpring = LiquidSpring(x: initialMerge)
            if parent.phase == .success {
                self.checkDrawProgress = 1.0
            }
        }

        func update(parent: LiquidGlassActionButton, view: LiquidGlassMetalNSView) {
            let phaseChanged = self.parent.phase != parent.phase
            let textChanged = self.parent.title != parent.title
                || self.parent.pendingTitle != parent.pendingTitle
                || self.parent.successTitle != parent.successTitle
            let previewChanged = self.parent.previewMerge != parent.previewMerge
            self.parent = parent
            view.reducedMotion = parent.reducedMotion
            if let pm = parent.previewMerge {
                mergeSpring = LiquidSpring(x: pm)
            } else if parent.reducedMotion {
                mergeSpring = LiquidSpring(x: (parent.phase == .pending || parent.phase == .success) ? 1.0 : 0.0)
                checkDrawProgress = parent.phase == .success ? 1.0 : 0.0
                labelRevealAge = 1.0
            } else if phaseChanged {
                glowSpring.x = parent.phase == .success ? 3.55 : 2.8
                glowPoint = .zero
                labelRevealAge = 0.0
                if parent.phase == .success {
                    checkDrawProgress = 0.0
                    successAge = 0.0
                    pulseSpring.x = 0.0
                    pulseSpring.v = 0.0
                }
            }
            if phaseChanged || textChanged || previewChanged {
                view.invalidateBackdrop(andForeground: true)
            }
        }

        func bind(to view: LiquidGlassMetalNSView) {
            view.onStep = { [weak self, weak view] dt in
                guard let self, let view else { return false }
                if let pm = self.parent.previewMerge {
                    self.mergeSpring.x = pm
                    return false
                }
                let isPending = self.parent.phase == .pending
                let isSuccess = self.parent.phase == .success
                let isMerged = isPending || isSuccess
                let isEnabled = self.parent.phase == .idle
                let holdingClickMerge = CACurrentMediaTime() < self.clickMergeHoldUntil
                // Real visible gooey fusion: hovering pulls a gleaming concave liquid meniscus (`0.22`),
                // pressing or clicking surges to `1.0` so the droplet visibly melts completely into the pill!
                let targetMerge = (isMerged || self.pressed || holdingClickMerge)
                    ? 1.0
                    : (self.hovered && isEnabled ? 0.22 : 0.0)

                if self.parent.reducedMotion {
                    self.mergeSpring = LiquidSpring(x: isMerged ? 1.0 : 0.0)
                    self.hoverXSpring = LiquidSpring(x: 1.0)
                    self.hoverYSpring = LiquidSpring(x: 1.0)
                    self.pullXSpring = LiquidSpring(x: 0)
                    self.pullYSpring = LiquidSpring(x: 0)
                    self.glowSpring = LiquidSpring(x: 0)
                    self.pulseSpring = LiquidSpring(x: 0)
                    self.checkDrawProgress = isSuccess ? 1.0 : 0.0
                    self.labelRevealAge = 1.0
                    if isPending {
                        self.spinnerAngle += dt * 4.2
                        view.invalidateBackdrop(andForeground: true)
                        return true
                    }
                    return false
                }

                let mergingIn = targetMerge > self.mergeSpring.x
                let mOmega = mergingIn ? LiquidSpring.dropletInOmega : LiquidSpring.dropletOutOmega
                let mZeta = mergingIn ? LiquidSpring.dropletInZeta : LiquidSpring.dropletOutZeta
                let a = self.mergeSpring.step(to: targetMerge, omega: mOmega, zeta: mZeta, dt: dt)

                // `glass-action-button.tsx`: Success holds a pulse swell (`SUCCESS_WAIT` ~0.62s) while check draws & label enters!
                var successRunning = false
                if isSuccess {
                    self.successAge += dt
                    let drawT = max(0.0, min(1.0, (self.successAge - 0.10) / 0.42))
                    // Cubic ease-in-out stroke-dashoffset curve matching `glass-draw`
                    self.checkDrawProgress = drawT < 0.5
                        ? 4 * drawT * drawT * drawT
                        : 1 - pow(-2 * drawT + 2, 3) / 2
                    let holdPulse = self.successAge < 0.68 ? 1.0 : 0.0
                    let pMoved = self.pulseSpring.step(to: holdPulse, omega: 16.0, zeta: 0.56, dt: dt)
                    successRunning = pMoved || drawT < 1.0 || self.successAge < 0.85
                } else {
                    let pMoved = self.pulseSpring.step(to: 0.0, omega: 16.0, zeta: 0.72, dt: dt)
                    successRunning = pMoved
                }

                // True `PRESS_SCALE = 1.08` & `HOVER_SCALE = 1.04` out-of-phase jelly swell + success `pulse` stretch!
                let pulseBendX = 1.0 + 0.036 * self.pulseSpring.x
                let pulseBendY = 1.0 + 0.056 * self.pulseSpring.x
                let targetHX = (self.pressed ? 1.038 : (self.hovered && isEnabled ? 1.024 : 1.0)) * pulseBendX
                let targetHY = (self.pressed ? 1.062 : (self.hovered && isEnabled ? 1.044 : 1.0)) * pulseBendY
                let b = self.hoverXSpring.step(to: targetHX, omega: LiquidSpring.hoverXOmega, zeta: LiquidSpring.hoverXZeta, dt: dt)
                let c = self.hoverYSpring.step(to: targetHY, omega: LiquidSpring.hoverYOmega, zeta: LiquidSpring.hoverYZeta, dt: dt)

                let pxTarget = self.pressed ? Double(self.pullTarget.x) : 0.0
                let pyTarget = self.pressed ? Double(self.pullTarget.y) : 0.0
                let pOmega = self.pressed ? 34.0 : LiquidSpring.pullReleaseOmega
                let pZeta = self.pressed ? 0.92 : LiquidSpring.pullReleaseZeta
                let d = self.pullXSpring.step(to: pxTarget, omega: pOmega, zeta: pZeta, dt: dt)
                let e = self.pullYSpring.step(to: pyTarget, omega: pOmega, zeta: pZeta, dt: dt)
                let f = self.glowSpring.step(to: self.pressed ? 1.6 : 0.0, omega: self.pressed ? 24.0 : 5.5, zeta: 1.0, dt: dt)

                var revealing = false
                if self.labelRevealAge < 0.62 {
                    self.labelRevealAge = min(0.62, self.labelRevealAge + dt)
                    revealing = true
                }

                var spinning = false
                if isPending {
                    self.spinnerAngle = (self.spinnerAngle + dt * 5.2).truncatingRemainder(dividingBy: .pi * 2)
                    view.invalidateBackdrop(andForeground: true)
                    spinning = true
                } else if successRunning || revealing {
                    view.invalidateBackdrop(andForeground: true)
                } else {
                    let key = "\(Int((self.mergeSpring.x * 100).rounded()))-\(Int((self.pullXSpring.x * 10).rounded()))-\(Int((self.hoverXSpring.x * 100).rounded()))"
                    if key != self.lastKey {
                        self.lastKey = key
                        view.invalidateBackdrop(andForeground: true)
                    }
                }
                return a || b || c || d || e || f || spinning || successRunning || revealing
            }

            view.onDrawBackdrop = { _, _ in
                // Keep backdrop strictly transparent outside the floating SDF pill + droplet so ONLY the
                // refracting crystal shape and its soft dual shadow render — zero rectangular box bleed!
            }

            view.onDrawForeground = { [weak self] ctx, size in
                guard let self else { return }
                let padX = LiquidGlassActionButton.padX
                let padY = LiquidGlassActionButton.padY
                let h = max(1, size.height - padY * 2)
                let totalW = max(1, size.width - padX * 2)
                let m = LiquidOpticsMath.saturate(self.mergeSpring.x)
                let dropD = h
                let gap: CGFloat = 9.0
                let bodyW = totalW - (1.0 - CGFloat(m)) * (dropD + gap)
                let px = CGFloat(self.pullXSpring.x)
                let py = CGFloat(self.pullYSpring.x)

                let isPending = self.parent.phase == .pending
                let isSuccess = self.parent.phase == .success
                let isMerged = isPending || isSuccess
                let isDisabled = self.parent.phase == .disabled
                let fgColor: NSColor = isDisabled
                    ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.42)
                    : (isMerged
                        ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)
                        : LiquidOpticsMath.nsColor(from: self.parent.textColor))

                let labelText = isPending ? self.parent.pendingTitle : (isSuccess ? self.parent.successTitle : self.parent.title)
                let bodyRect = CGRect(
                    x: padX + px,
                    y: padY + py,
                    width: isMerged ? max(1, bodyW - dropD * 0.72) : bodyW,
                    height: h
                )

                // `glass-action-button.tsx` `LETTERS_CSS`: per-character 12ms stagger entrance + `--glass-bend` stretch on success!
                let font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
                let bendScaleX = CGFloat(1.0 + 0.036 * self.pulseSpring.x)
                let bendScaleY = CGFloat(1.0 + 0.056 * self.pulseSpring.x)
                ctx.saveGState()
                if abs(bendScaleX - 1.0) > 0.001 || abs(bendScaleY - 1.0) > 0.001 {
                    ctx.translateBy(x: bodyRect.midX, y: bodyRect.midY)
                    ctx.scaleBy(x: bendScaleX, y: bendScaleY)
                    ctx.translateBy(x: -bodyRect.midX, y: -bodyRect.midY)
                }
                if self.labelRevealAge >= 0.58 || self.parent.reducedMotion {
                    LiquidOpticsMath.drawText(labelText, in: ctx, rect: bodyRect, font: font, color: fgColor, alignment: .center)
                } else {
                    let chars = Array(labelText)
                    let fullAttr: [NSAttributedString.Key: Any] = [.font: font]
                    let totalTextW = (labelText as NSString).size(withAttributes: fullAttr).width
                    var cursorX = bodyRect.midX - totalTextW / 2.0
                    for (idx, ch) in chars.enumerated() {
                        let s = String(ch)
                        let cw = (s as NSString).size(withAttributes: fullAttr).width
                        let t = LiquidOpticsMath.saturate((self.labelRevealAge - Double(idx) * 0.012) / 0.24)
                        let ease = 1.0 - pow(1.0 - t, 3.0)
                        let charRect = CGRect(x: cursorX, y: bodyRect.minY + CGFloat((1.0 - ease) * 4.0), width: cw + 1, height: bodyRect.height)
                        LiquidOpticsMath.drawText(
                            s,
                            in: ctx,
                            rect: charRect,
                            font: font,
                            color: fgColor.withAlphaComponent(fgColor.alphaComponent * CGFloat(ease)),
                            alignment: .left
                        )
                        cursorX += cw
                    }
                }
                ctx.restoreGState()

                // Droplet center rides right along the separating/merging circular droplet!
                let apartDropX = padX + totalW - dropD / 2.0
                let mergedDropX = padX + totalW - dropD * 0.56
                let dropCX = LiquidOpticsMath.lerp(Double(apartDropX), Double(mergedDropX), m) + Double(px)
                let dropCY = Double(size.height / 2.0) + Double(py)

                if isPending {
                    // Crisp rotating Liquid Glass arc spinner inside the merged droplet end!
                    let r: CGFloat = 7.2
                    ctx.saveGState()
                    ctx.setStrokeColor(LiquidOpticsMath.nsColor(from: self.parent.accent, alpha: 0.28).cgColor)
                    ctx.setLineWidth(2.0)
                    ctx.strokeEllipse(in: CGRect(x: CGFloat(dropCX) - r, y: CGFloat(dropCY) - r, width: r * 2, height: r * 2))

                    ctx.setStrokeColor(LiquidOpticsMath.nsColor(from: self.parent.accent, alpha: 0.98).cgColor)
                    ctx.setLineWidth(2.1)
                    ctx.setLineCap(.round)
                    ctx.beginPath()
                    ctx.addArc(center: CGPoint(x: dropCX, y: dropCY), radius: r, startAngle: CGFloat(self.spinnerAngle), endAngle: CGFloat(self.spinnerAngle) + .pi * 1.18, clockwise: false)
                    ctx.strokePath()
                    ctx.restoreGState()
                } else if isSuccess {
                    // `glass-draw` self-drawing checkmark (`stroke-dashoffset` 420ms) inside the merged droplet end!
                    let p = CGFloat(LiquidOpticsMath.saturate(self.checkDrawProgress))
                    if p > 0.01 {
                        let p0 = CGPoint(x: CGFloat(dropCX) - 6.0, y: CGFloat(dropCY) + 0.5)
                        let p1 = CGPoint(x: CGFloat(dropCX) - 1.6, y: CGFloat(dropCY) + 4.8)
                        let p2 = CGPoint(x: CGFloat(dropCX) + 6.4, y: CGFloat(dropCY) - 4.6)
                        let seg1 = hypot(p1.x - p0.x, p1.y - p0.y)
                        let seg2 = hypot(p2.x - p1.x, p2.y - p1.y)
                        let totalLen = seg1 + seg2
                        let drawn = totalLen * p

                        ctx.saveGState()
                        ctx.setStrokeColor(LiquidOpticsMath.nsColor(from: self.parent.accent, alpha: 0.98).cgColor)
                        ctx.setLineWidth(2.3)
                        ctx.setLineCap(.round)
                        ctx.setLineJoin(.round)
                        ctx.beginPath()
                        ctx.move(to: p0)
                        if drawn <= seg1 {
                            let f = drawn / max(0.01, seg1)
                            ctx.addLine(to: CGPoint(x: p0.x + (p1.x - p0.x) * f, y: p0.y + (p1.y - p0.y) * f))
                        } else {
                            ctx.addLine(to: p1)
                            let f = min(1.0, (drawn - seg1) / max(0.01, seg2))
                            ctx.addLine(to: CGPoint(x: p1.x + (p2.x - p1.x) * f, y: p1.y + (p2.y - p1.y) * f))
                        }
                        ctx.strokePath()
                        ctx.restoreGState()
                    }
                } else {
                    // Crisp arrow glyph inside the floating circular glass droplet (`→`)!
                    LiquidOpticsMath.drawSymbol(
                        "arrow.right",
                        in: ctx,
                        center: CGPoint(x: dropCX, y: dropCY),
                        pointSize: 14,
                        weight: .bold,
                        color: fgColor,
                        scale: CGFloat(1.0 + 0.08 * (self.hovered ? 1.0 : 0.0)),
                        alpha: isDisabled ? 0.45 : 0.95
                    )
                }
            }

            view.onLensState = { [weak self] size in
                guard let self else {
                    return LiquidOpticsMath.morphLens(press: 0.4, center: CGPoint(x: size.width / 2, y: size.height / 2), restSize: CGSize(width: 240, height: 46), lensSize: CGSize(width: 240, height: 46), frostAtRest: 0)
                }
                let padX = LiquidGlassActionButton.padX
                let padY = LiquidGlassActionButton.padY
                let h = max(1, size.height - padY * 2)
                let totalW = max(1, size.width - padX * 2)
                let m = LiquidOpticsMath.saturate(self.mergeSpring.x)

                // Exact GlassActionButton metaball geometry:
                let dropR = h / 2.0
                let gap: CGFloat = 10.0
                let bodyGrow = pow(m, 1.15)
                let bodyW = totalW - (1.0 - CGFloat(bodyGrow)) * (h + gap)
                let bodyCenterX = padX + bodyW / 2.0
                let viewCenter = CGPoint(
                    x: size.width / 2.0 + CGFloat(self.pullXSpring.x),
                    y: size.height / 2.0 + CGFloat(self.pullYSpring.x)
                )
                let bodyOffX = bodyCenterX - size.width / 2.0

                let apartDropX = (padX + totalW - dropR) - size.width / 2.0
                let mergedDropX = (padX + totalW - dropR * 1.12) - size.width / 2.0
                let dropX = CGFloat(LiquidOpticsMath.lerp(Double(apartDropX), Double(mergedDropX), m))
                let bridgePeak = sin(min(1.0, max(0.0, m)) * .pi)
                // Guaranteed `0.25 * k > gap / 2` so hovering & pressing form a sculpted `smin` hourglass liquid bridge!
                let softness = CGFloat(0.6 + 24.0 * bridgePeak + (self.hovered && m > 0.03 && m < 0.45 ? 4.5 : 0.0))

                let isPending = self.parent.phase == .pending
                let isSuccess = self.parent.phase == .success
                let isMerged = isPending || isSuccess
                let isDisabled = self.parent.phase == .disabled

                // Volume-conserving PULL stretch combined with HOVER/PRESS/PULSE stretch!
                let pullAX = min(0.11, 0.5 * abs(self.pullXSpring.x) / max(40.0, Double(totalW)))
                let pullAY = min(0.11, 0.5 * abs(self.pullYSpring.x) / max(24.0, Double(h)))
                let stX = self.hoverXSpring.x * (1.0 + pullAX) / sqrt(1.0 + pullAY)
                let stY = self.hoverYSpring.x * (1.0 + pullAY) / sqrt(1.0 + pullAX)

                var lens = LiquidLensState(
                    center: viewCenter,
                    halfSize: CGSize(width: max(8, bodyW / 2.0), height: h / 2.0),
                    bodyOffset: CGPoint(x: bodyOffX, y: 0),
                    cornerRadius: h / 2.0,
                    bevel: h * 0.42,
                    refract: isMerged ? 13.5 : 8.5,
                    magnification: 0.04,
                    dispersion: isMerged ? 0.28 : 0.14,
                    blurCenter: 0.35,
                    blurEdge: 1.2,
                    frost: 0.0,
                    rim: isDisabled ? 0.18 : (isMerged ? 0.72 : (self.hovered ? 0.56 : 0.42)),
                    caustic: isDisabled ? 0.02 : (isMerged ? 0.14 : 0.06),
                    inner: isDisabled ? 0.03 : (isMerged ? 0.10 : 0.035),
                    topRefl: isDisabled ? 0.05 : (isMerged ? 0.28 : 0.18),
                    shadowOpacity: isDisabled ? 0.08 : (self.hovered || isSuccess ? 0.26 : 0.18),
                    shadowSoftness: 12.0,
                    shadowOffset: 4.5,
                    stretch: CGSize(width: stX, height: stY),
                    surfaceRGB: LiquidOpticsMath.rgb(from: self.parent.surface),
                    tintRGB: isDisabled
                        ? SIMD3(0.16, 0.18, 0.22)
                        : (isSuccess
                            ? LiquidOpticsMath.rgb(from: self.parent.accent) * 0.22 + SIMD3(0.08, 0.11, 0.13)
                            : (isPending
                                ? LiquidOpticsMath.rgb(from: self.parent.accent) * 0.20 + SIMD3(0.06, 0.08, 0.11)
                                : LiquidOpticsMath.rgb(from: self.parent.gradientTop))),
                    tintAlpha: isDisabled ? 0.52 : (isMerged ? 0.66 : 0.86),
                    lensOn: 1.0,
                    fgHide: 0.0,
                    glowPoint: self.glowPoint,
                    glowRadius: max(42, totalW * 0.46),
                    glowAmount: CGFloat(self.glowSpring.x),
                    dropCenter: CGPoint(x: dropX, y: 0),
                    dropRadius: dropR,
                    dropSoftness: softness,
                    bezelWidth: h * 0.42,
                    bezelPull: isDisabled ? 1.8 : (isMerged ? 11.0 : 7.8),
                    bezelSpread: isMerged ? 0.38 : 0.28,
                    bezelShine: isDisabled ? 0.16 : (isMerged ? 0.68 : 0.50),
                    saturation: isMerged ? 1.40 : 1.24,
                    borderAlpha: isDisabled ? 0.10 : (isMerged ? 0.28 : 0.24),
                    outlineAlpha: 0.06
                )
                if isSuccess {
                    lens.rim = 0.78
                }
                return lens
            }

            view.onHoverChange = { [weak self, weak view] inside in
                guard let self, let view else { return }
                if !inside {
                    if self.hovered {
                        self.hovered = false
                        view.wakeLoop()
                    }
                } else if let pt = view.pointerInView {
                    let hitRect = view.bounds.insetBy(
                        dx: max(0, LiquidGlassActionButton.padX - 4),
                        dy: max(0, LiquidGlassActionButton.padY - 4)
                    )
                    let overPill = hitRect.contains(pt)
                    if overPill != self.hovered {
                        self.hovered = overPill
                        view.wakeLoop()
                    }
                }
            }

            view.onPointerMoved = { [weak self, weak view] pt in
                guard let self, let view else { return }
                let hitRect = view.bounds.insetBy(
                    dx: max(0, LiquidGlassActionButton.padX - 4),
                    dy: max(0, LiquidGlassActionButton.padY - 4)
                )
                let overPill = hitRect.contains(pt)
                if overPill != self.hovered {
                    self.hovered = overPill
                    view.wakeLoop()
                }
            }

            view.onPointerDown = { [weak self, weak view] pt in
                guard let self, let view else { return }
                guard self.parent.phase != .pending else { return }
                if self.parent.phase == .disabled {
                    self.parent.onRejectedTap?()
                    return
                }
                self.pressed = true
                self.pressOrigin = pt
                self.pullTarget = .zero
                self.glowPoint = CGPoint(x: pt.x - view.bounds.midX, y: pt.y - view.bounds.midY)
                self.glowSpring.x = 3.4
            }

            view.onPointerDragged = { [weak self] pt in
                guard let self, self.pressed else { return }
                // Gel PULL physics from engine.ts!
                self.pullTarget = LiquidOpticsMath.pullOffset(
                    dx: Double(pt.x - self.pressOrigin.x),
                    dy: Double(pt.y - self.pressOrigin.y),
                    reach: 6.5
                )
            }

            view.onPointerUp = { [weak self, weak view] pt in
                guard let self, let view, self.pressed else { return }
                self.pressed = false
                self.pullTarget = .zero
                if view.bounds.insetBy(dx: -16, dy: -16).contains(pt) && self.parent.phase == .idle {
                    self.clickMergeHoldUntil = CACurrentMediaTime() + 0.38
                    self.glowSpring.x = 3.55
                    self.parent.onAction()
                }
            }
        }
    }
}

// MARK: - 5b. Metal Liquid Glass Button Group + Orb with Real GPU COHESION Bridge (`engine.ts` COHESION 1:1 Port)

struct LiquidGlassCohesionBarBackdrop: NSViewRepresentable {
    let orbDiameter: CGFloat
    let gap: CGFloat
    var cohesionActive: Bool
    var glowTrigger: Int
    /// Normalized horizontal slot focus (`0.18` mode, `0.48` health, `0.72` log, `0.94` settings orb) for `COHESION.light` bridge transfer!
    var activeNormX: CGFloat? = nil
    var accent: Color = .cyan
    var surface: Color
    var reducedMotion: Bool
    /// Optional QA override (`0.0` = cleanly apart, `1.0` = live smin liquid cohesion bridge).
    var previewCohesion: Double? = nil

    static let pad: CGFloat = 10

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> LiquidGlassMetalNSView {
        let view = LiquidGlassMetalNSView(frame: .zero)
        view.reducedMotion = reducedMotion
        view.acceptsMouseEvents = false
        context.coordinator.bind(to: view)
        return view
    }

    func updateNSView(_ view: LiquidGlassMetalNSView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }

    @MainActor
    final class Coordinator {
        var parent: LiquidGlassCohesionBarBackdrop
        private var cohesionSpring: LiquidSpring
        private var glowSpring = LiquidSpring(x: 0.0)
        private var lightNormXSpring = LiquidSpring(x: 0.5)
        private var lastTrigger: Int

        init(parent: LiquidGlassCohesionBarBackdrop) {
            self.parent = parent
            self.lastTrigger = parent.glowTrigger
            let initVal = parent.previewCohesion ?? (parent.cohesionActive ? 1.0 : 0.0)
            self.cohesionSpring = LiquidSpring(x: initVal)
        }

        func update(parent: LiquidGlassCohesionBarBackdrop, view: LiquidGlassMetalNSView) {
            let trigChanged = parent.glowTrigger != lastTrigger
            let slotChanged = parent.activeNormX != self.parent.activeNormX
            let stateChanged = parent.cohesionActive != self.parent.cohesionActive || parent.previewCohesion != self.parent.previewCohesion
            self.parent = parent
            view.reducedMotion = parent.reducedMotion
            if let pc = parent.previewCohesion {
                cohesionSpring = LiquidSpring(x: pc)
            } else if parent.reducedMotion {
                cohesionSpring = LiquidSpring(x: 0)
            }
            if trigChanged {
                lastTrigger = parent.glowTrigger
                if !parent.reducedMotion {
                    glowSpring.x = 2.8
                }
            } else if slotChanged, parent.activeNormX != nil, !parent.reducedMotion {
                // Soft `COHESION.light` pulse running across the liquid bridge when gliding across slots & orb!
                glowSpring.x = max(glowSpring.x, 1.05)
            }
            if trigChanged || stateChanged || slotChanged {
                view.wakeLoop()
            }
        }

        func bind(to view: LiquidGlassMetalNSView) {
            view.onStep = { [weak self] dt in
                guard let self else { return false }
                if let pc = self.parent.previewCohesion {
                    self.cohesionSpring.x = pc
                    return false
                }
                if self.parent.reducedMotion {
                    self.cohesionSpring = LiquidSpring(x: 0)
                    self.glowSpring = LiquidSpring(x: 0)
                    return false
                }
                let target = self.parent.cohesionActive ? 1.0 : 0.0
                let targetLX = Double(self.parent.activeNormX ?? 0.78)
                let a = self.cohesionSpring.step(to: target, omega: 14.0, zeta: 0.56, dt: dt)
                let b = self.glowSpring.step(to: 0.0, omega: 6.2, zeta: 1.0, dt: dt)
                let c = self.lightNormXSpring.step(to: targetLX, omega: 16.0, zeta: 0.80, dt: dt)
                return a || b || c
            }

            // Keep uBack 100% transparent outside the capsule + orb SDF (zero rectangular bounding box!),
            // while surfaceRGB carries the subtle deep-sky + accent horizon tint strictly inside the glass bevels.
            view.onDrawBackdrop = { _, _ in }
            view.onDrawForeground = { _, _ in }

            view.onLensState = { [weak self] size in
                guard let self else {
                    return LiquidOpticsMath.morphLens(press: 0.2, center: CGPoint(x: size.width / 2, y: size.height / 2), restSize: CGSize(width: 180, height: 28), lensSize: CGSize(width: 180, height: 28), frostAtRest: 0)
                }
                let pad = LiquidGlassCohesionBarBackdrop.pad
                let h = max(20, size.height - pad * 2)
                let totalW = max(60, size.width - pad * 2)
                let orbD = min(h, self.parent.orbDiameter)
                let c = LiquidOpticsMath.saturate(self.cohesionSpring.x)

                // Exact `COHESION` (`engine.ts` L560): when hovered, facing edges lean together
                // and `0.25 * softness` (`3.7pt`) exceeds the `1.6pt` half-gap to form a crisp visible liquid bridge!
                let bodyW = max(44, totalW - orbD - self.parent.gap)
                let bodyCenterX = pad + bodyW / 2.0 + CGFloat(c * 2.1)
                let orbCenterX = pad + totalW - orbD / 2.0 - CGFloat(c * 2.3)
                let midX = size.width / 2.0
                let softness = CGFloat(0.35 + 15.0 * c)
                let glowX = (pad + totalW * CGFloat(self.lightNormXSpring.x)) - midX
                let baseSurf = LiquidOpticsMath.rgb(from: self.parent.surface)
                let accRGB = LiquidOpticsMath.rgb(from: self.parent.accent)
                let horizonSurf = SIMD3<Float>(
                    min(1, baseSurf.x * 0.76 + 0.03 + accRGB.x * 0.12),
                    min(1, baseSurf.y * 0.76 + 0.06 + accRGB.y * 0.12),
                    min(1, baseSurf.z * 0.76 + 0.12 + accRGB.z * 0.12)
                )

                return LiquidLensState(
                    center: CGPoint(x: midX, y: size.height / 2.0),
                    halfSize: CGSize(width: bodyW / 2.0, height: h / 2.0),
                    bodyOffset: CGPoint(x: bodyCenterX - midX, y: 0),
                    cornerRadius: h / 2.0,
                    bevel: h * 0.42,
                    refract: 10.5,
                    magnification: 0.035,
                    dispersion: 0.22,
                    blurCenter: 0.35,
                    blurEdge: 1.4,
                    frost: 0.0,
                    rim: CGFloat(0.34 + 0.26 * c),
                    caustic: 0.09,
                    inner: 0.08,
                    topRefl: CGFloat(0.15 + 0.11 * c),
                    shadowOpacity: 0.18,
                    shadowSoftness: 10.0,
                    shadowOffset: 3.5,
                    stretch: CGSize(width: 1.0 + 0.012 * c, height: 1.0 + 0.022 * c),
                    surfaceRGB: horizonSurf,
                    tintRGB: SIMD3(0.105, 0.114, 0.128),
                    tintAlpha: 0.68,
                    lensOn: 1.0,
                    fgHide: 0.0,
                    glowPoint: CGPoint(x: glowX, y: 0),
                    glowRadius: max(54, totalW * 0.56),
                    glowAmount: CGFloat(self.glowSpring.x),
                    dropCenter: CGPoint(x: orbCenterX - midX, y: 0),
                    dropRadius: orbD / 2.0 + CGFloat(c * 1.15),
                    dropSoftness: softness,
                    bezelWidth: h * 0.42,
                    bezelPull: 8.2,
                    bezelSpread: 0.36,
                    bezelShine: CGFloat(0.38 + 0.26 * c),
                    saturation: 1.36,
                    borderAlpha: CGFloat(0.18 + 0.10 * c),
                    outlineAlpha: 0.06
                )
            }
        }
    }
}

// MARK: - 6. Metal Liquid Glass Search Input with Budding (×) Clear Droplet (GlassInput 1:1 Port)

struct LiquidGlassSearchBackdrop: NSViewRepresentable {
    var hasText: Bool
    var isFocused: Bool
    var accent: Color
    var surface: Color
    var reducedMotion: Bool
    /// Optional QA override (`0` = merged single bar, `0.48` = budding neck, `1.0` = pinched off clear droplet).
    var previewBud: Double? = nil

    static let padX: CGFloat = 10
    static let padY: CGFloat = 10
    static let dropletGap: CGFloat = 7

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> LiquidGlassMetalNSView {
        let view = LiquidGlassMetalNSView(frame: .zero)
        view.reducedMotion = reducedMotion
        view.acceptsMouseEvents = false
        context.coordinator.bind(to: view)
        return view
    }

    func updateNSView(_ view: LiquidGlassMetalNSView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }

    @MainActor
    final class Coordinator {
        var parent: LiquidGlassSearchBackdrop
        /// 0 = empty single pill, 1 = circular (×) clear droplet fully budded & pinched off!
        private var budSpring: LiquidSpring
        private var focusSpring: LiquidSpring
        private var glowSpring = LiquidSpring(x: 0)

        init(parent: LiquidGlassSearchBackdrop) {
            self.parent = parent
            self.budSpring = LiquidSpring(x: parent.previewBud ?? (parent.hasText ? 1.0 : 0.0))
            self.focusSpring = LiquidSpring(x: parent.isFocused ? 1.0 : 0.0)
        }

        func update(parent: LiquidGlassSearchBackdrop, view: LiquidGlassMetalNSView) {
            let textToggled = self.parent.hasText != parent.hasText
            let focusToggled = self.parent.isFocused != parent.isFocused
            self.parent = parent
            view.reducedMotion = parent.reducedMotion
            if let pb = parent.previewBud {
                budSpring = LiquidSpring(x: pb)
            } else if parent.reducedMotion {
                budSpring = LiquidSpring(x: parent.hasText ? 1.0 : 0.0)
                focusSpring = LiquidSpring(x: parent.isFocused ? 1.0 : 0.0)
                glowSpring = LiquidSpring(x: 0)
            } else if textToggled || focusToggled {
                glowSpring.x = textToggled ? 0.85 : (parent.isFocused ? 0.45 : 0.0)
            }
            view.invalidateBackdrop(andForeground: false)
        }

        func bind(to view: LiquidGlassMetalNSView) {
            view.onStep = { [weak self] dt in
                guard let self else { return false }
                if let pb = self.parent.previewBud {
                    self.budSpring.x = pb
                    return false
                }
                let targetBud = self.parent.hasText ? 1.0 : 0.0
                let targetFocus = self.parent.isFocused ? 1.0 : 0.0
                if self.parent.reducedMotion {
                    self.budSpring = LiquidSpring(x: targetBud)
                    self.focusSpring = LiquidSpring(x: targetFocus)
                    self.glowSpring = LiquidSpring(x: 0)
                    return false
                }
                let buddingOut = targetBud > self.budSpring.x
                let a = self.budSpring.step(
                    to: targetBud,
                    omega: buddingOut ? LiquidSpring.budOmega : LiquidSpring.dropletInOmega,
                    zeta: buddingOut ? LiquidSpring.budZeta : LiquidSpring.dropletInZeta,
                    dt: dt
                )
                let b = self.focusSpring.step(to: targetFocus, omega: 16, zeta: 0.80, dt: dt)
                let c = self.glowSpring.step(to: 0.0, omega: 7.0, zeta: 1.0, dt: dt)
                return a || b || c
            }

            view.onDrawBackdrop = { _, _ in
                // Keep backdrop transparent outside the glass SDF pill + budding (×) droplet — zero rectangular box!
            }

            view.onLensState = { [weak self] size in
                guard let self else {
                    return LiquidOpticsMath.morphLens(press: 0.3, center: CGPoint(x: size.width / 2, y: size.height / 2), restSize: CGSize(width: 220, height: 34), lensSize: CGSize(width: 220, height: 34), frostAtRest: 0)
                }
                let padX = LiquidGlassSearchBackdrop.padX
                let padY = LiquidGlassSearchBackdrop.padY
                let h = max(1, size.height - padY * 2)
                let totalW = max(1, size.width - padX * 2)
                let b = LiquidOpticsMath.saturate(self.budSpring.x)
                let f = LiquidOpticsMath.saturate(self.focusSpring.x)

                let dropR = h / 2.0
                let gap = LiquidGlassSearchBackdrop.dropletGap
                // Body pulls back slightly faster than the droplet separates so mid-bud (b ~ 0.5) shows a sculptural pinched neck!
                let bodyRetract = pow(b, 0.78)
                let bodyW = totalW - CGFloat(bodyRetract) * (h + gap)
                let bodyCenterX = padX + bodyW / 2.0
                let bodyOffX = bodyCenterX - size.width / 2.0

                let hiddenDropX = (padX + totalW - dropR * 1.15) - size.width / 2.0
                let apartDropX = (padX + totalW - dropR) - size.width / 2.0
                let dropX = CGFloat(LiquidOpticsMath.lerp(Double(hiddenDropX), Double(apartDropX), b))
                let dropRadius = dropR * CGFloat(0.68 + 0.32 * min(1.0, b * 1.35))
                let bridgePeak = sin(min(1.0, max(0.0, b)) * .pi)
                let softness = CGFloat(b > 0.01 ? (0.5 + 18.5 * bridgePeak) : 0.0)

                // Sleek obsidian smoked crystal search field (zero overexposed silver-white plastic stripes!)
                let baseTint = SIMD3<Float>(0.092, 0.098, 0.112) + SIMD3<Float>(0.026, 0.030, 0.036) * Float(f)

                return LiquidLensState(
                    center: CGPoint(x: size.width / 2.0, y: size.height / 2.0),
                    halfSize: CGSize(width: max(12, bodyW / 2.0), height: h / 2.0),
                    bodyOffset: CGPoint(x: bodyOffX, y: 0),
                    cornerRadius: h / 2.0,
                    bevel: h * 0.38,
                    refract: 6.5,
                    magnification: 0.02,
                    dispersion: 0.14,
                    blurCenter: 0.7,
                    blurEdge: 1.5,
                    frost: 0.0,
                    rim: CGFloat(0.20 + 0.24 * f),
                    caustic: 0.05,
                    inner: 0.07,
                    topRefl: CGFloat(0.06 + 0.08 * f),
                    shadowOpacity: CGFloat(0.10 + 0.08 * f),
                    shadowSoftness: 8.5,
                    shadowOffset: 2.5,
                    surfaceRGB: LiquidOpticsMath.rgb(from: self.parent.surface),
                    tintRGB: baseTint,
                    tintAlpha: CGFloat(0.84 - 0.06 * f),
                    lensOn: 1.0,
                    fgHide: 0.0,
                    glowPoint: CGPoint(x: b > 0.2 ? dropX * 0.5 : 0, y: 0),
                    glowRadius: max(30, totalW * 0.36),
                    glowAmount: CGFloat(self.glowSpring.x),
                    dropCenter: CGPoint(x: dropX, y: 0),
                    dropRadius: b > 0.01 ? dropRadius : 0,
                    dropSoftness: softness,
                    bezelWidth: h * 0.36,
                    bezelPull: 5.0,
                    bezelSpread: 0.24,
                    bezelShine: CGFloat(0.18 + 0.26 * f),
                    saturation: 1.25,
                    borderAlpha: CGFloat(0.14 + 0.18 * f),
                    outlineAlpha: 0.06
                )
            }
        }
    }
}

// MARK: - 7. Living Jelly Physics Modifier (HOVER_X / HOVER_Y Out-of-Phase Wobble + Click GLOW + Cursor Dome)

/// Brings the website's signature `GlassButton` living droplet feel to every SwiftUI button & interactive key:
/// - Out-of-phase `HOVER_X` / `HOVER_Y` elastic droplet swell on hover
/// Exact 1:1 SwiftUI + CoreGraphics physics port of `glass-layer.tsx` + `engine.ts` (`GlassButton` / `GlassLayer`):
/// - Out-of-phase underdamped hover droplet swell (`HOVER_SCALE = 1.04`, `hoverX ω=17 ζ=0.42`, `hoverY ω=12 ζ=0.34`)
/// - True Liquid Glass press **swell** (`PRESS_SCALE = 1.08` — liquid spreads under finger rather than shrinking!)
/// - Rubber-band gel drag (`PULL`, `engine.ts` L522): hold & drag away pulls button along with volume-conserving stretch (`1/sqrt(s)` perpendicular thinning) and gel spring release (`release = 0.5s, bounce = 0.42`)
/// - Internal press-point `LIGHT` (`strengthDark = 0.16`, stays while held) + stackable `GLOW` (up to `stack = 3` rapid presses)!
struct LiquidJellyButtonModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let isPressed: Bool
    let enabled: Bool
    var tint: Color = .white
    var glowIntensity: Double = 0.20
    var wobbleScale: CGFloat = 1.0
    var pullEnabled: Bool = false

    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false
    @GuardViewState private var pointer: CGPoint? = nil
    @GuardViewState private var pressOrigin = UnitPoint.center
    @GuardViewState private var lightLevel: Double = 0
    @GuardViewState private var glowStack: Double = 0
    @GuardViewState private var glowSpread: CGFloat = 0
    @GuardViewState private var hoverPhaseX: CGFloat = 1.0
    @GuardViewState private var hoverPhaseY: CGFloat = 1.0
    @GuardViewState private var pullOffset = CGSize.zero
    @GuardViewState private var pullStretch = CGSize(width: 1.0, height: 1.0)
    @GuardViewState private var hostSize = CGSize(width: 96, height: 34)
    @GuardViewState private var glowTask: Task<Void, Never>? = nil

    func body(content: Content) -> some View {
        // `HOVER_SCALE = 1.04`, `PRESS_SCALE = 1.08` (scaled cleanly by `wobbleScale` for compact vs wide controls)
        let pressDelta = 0.08 * wobbleScale
        let baseSX: CGFloat = {
            guard motion, enabled else { return 1.0 }
            if isPressed { return 1.0 + pressDelta }
            return 1.0 + (hoverPhaseX - 1.0) * wobbleScale
        }()
        let baseSY: CGFloat = {
            guard motion, enabled else { return 1.0 }
            if isPressed { return 1.0 + pressDelta * 0.94 }
            return 1.0 + (hoverPhaseY - 1.0) * wobbleScale
        }()
        let sx = baseSX * pullStretch.width
        let sy = baseSY * pullStretch.height

        content
            .background(
                GeometryReader { g in
                    Color.clear
                        .onAppear { hostSize = g.size }
                        .onChange(of: g.size) { _, sz in hostSize = sz }
                }
            )
            .overlay {
                if enabled && motion {
                    GeometryReader { geo in
                        let w = max(geo.size.width, 1)
                        let h = max(geo.size.height, 1)
                        let longSide = max(w, h)
                        let lightR = min(180, max(36, longSide * 0.90))
                        ZStack {
                            // Subtle overhead cursor sheen when hovering (keeps surface optically alive)
                            if let pt = pointer, !isPressed {
                                RadialGradient(
                                    colors: [
                                        Color.white.opacity(0.13),
                                        tint.opacity(0.04),
                                        .clear,
                                    ],
                                    center: UnitPoint(x: pt.x / w, y: pt.y / h),
                                    startRadius: 2,
                                    endRadius: longSide * 0.62
                                )
                            }
                            // `LIGHT` (`engine.ts` L475): calibrated screen specular sheen locked at press point (never whites out white text!)
                            if lightLevel > 0.005 {
                                RadialGradient(
                                    colors: [
                                        Color.white.opacity(0.11 * lightLevel),
                                        Color.white.opacity(0.04 * lightLevel),
                                        .clear,
                                    ],
                                    center: pressOrigin,
                                    startRadius: 0,
                                    endRadius: lightR * 0.88
                                )
                                .blendMode(.screen)
                            }
                            // `GLOW` (`engine.ts` L362): calibrated expanding glass flash preserving full label contrast!
                            if glowStack > 0.005 {
                                let strength = min(0.65, glowStack * 0.42)
                                RadialGradient(
                                    colors: [
                                        Color.white.opacity(glowIntensity * strength),
                                        tint.opacity(glowIntensity * 0.35 * strength),
                                        .clear,
                                    ],
                                    center: pressOrigin,
                                    startRadius: 0,
                                    endRadius: max(w, h) * (0.42 + 0.62 * glowSpread)
                                )
                                .blendMode(.screen)
                            }
                        }
                        .clipShape(shape)
                    }
                    .allowsHitTesting(false)
                }
            }
            .scaleEffect(x: sx, y: sy, anchor: .center)
            .offset(pullOffset)
            .animation(motion ? .spring(response: 0.24, dampingFraction: 0.58) : nil, value: isPressed)
            .simultaneousGesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        guard pullEnabled, enabled, motion else { return }
                        let w = max(hostSize.width, 1)
                        let h = max(hostSize.height, 1)
                        let longSide = max(w, h)
                        let isSmall = longSide <= 72
                        let reach: CGFloat = isSmall ? (4.0 + 0.15 * longSide) : min(10.0, 3.0 + 0.04 * longSide)
                        let maxStretch: CGFloat = isSmall ? 0.18 : 0.11
                        let resistance: CGFloat = 0.55

                        func rubber(_ d: CGFloat) -> CGFloat {
                            let ad = abs(d)
                            guard ad > 0.01 else { return 0 }
                            let mag = reach * (1.0 - 1.0 / (1.0 + (ad * resistance) / max(1, reach)))
                            return d >= 0 ? mag : -mag
                        }

                        let px = rubber(value.translation.width)
                        let py = rubber(value.translation.height)
                        // Volume-conserving stretch along pull axis, thinning by 1/sqrt(s) orthogonally (`PULL` in engine.ts)
                        let ax = min(maxStretch, 0.5 * abs(px) / max(24, w))
                        let ay = min(maxStretch, 0.5 * abs(py) / max(24, h))
                        let stX = (1.0 + ax) / sqrt(1.0 + ay)
                        let stY = (1.0 + ay) / sqrt(1.0 + ax)

                        withAnimation(.interactiveSpring(response: 0.18, dampingFraction: 0.92)) {
                            pullOffset = CGSize(width: px, height: py)
                            pullStretch = CGSize(width: stX, height: stY)
                        }
                    }
                    .onEnded { _ in
                        guard pullEnabled, motion else { return }
                        // `PULL.release = 0.5s, releaseBounce = 0.42` gel bounce back!
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.48)) {
                            pullOffset = .zero
                            pullStretch = CGSize(width: 1.0, height: 1.0)
                        }
                    }
            )
            .onContinuousHover { phase in
                guard enabled else { return }
                switch phase {
                case .active(let loc):
                    pointer = loc
                    if !hovered {
                        hovered = true
                        if motion {
                            // `SPRINGS.hoverX (ω=17, ζ=0.42)` & `SPRINGS.hoverY (ω=12, ζ=0.34)`
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.42)) { hoverPhaseX = 1.036 }
                            withAnimation(.spring(response: 0.46, dampingFraction: 0.34)) { hoverPhaseY = 1.046 }
                        }
                    }
                case .ended:
                    hovered = false
                    if motion {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.52)) {
                            hoverPhaseX = 1.0
                            hoverPhaseY = 1.0
                        }
                        withAnimation(GuardTokens.tap) { pointer = nil }
                    } else {
                        pointer = nil
                    }
                }
            }
            .onChange(of: isPressed) { wasPressed, nowPressed in
                guard enabled, motion else { return }
                if nowPressed && !wasPressed {
                    let w = max(hostSize.width, 1)
                    let h = max(hostSize.height, 1)
                    if let pt = pointer {
                        pressOrigin = UnitPoint(x: max(0, min(1, pt.x / w)), y: max(0, min(1, pt.y / h)))
                    } else {
                        pressOrigin = .center
                    }
                    // `LIGHT` rises in ~0.22s and stays while held
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) {
                        lightLevel = 1.0
                    }
                    // `GLOW` stacks up to 3x on rapid clicks (`GLOW.stack = 3`)
                    glowTask?.cancel()
                    glowStack = min(3.0, glowStack + 1.0)
                    glowSpread = 0
                    withAnimation(.easeOut(duration: 0.58)) {
                        glowSpread = 1.0
                    }
                    glowTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 160_000_000)
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.52)) {
                            glowStack = 0
                        }
                    }
                } else if !nowPressed && wasPressed {
                    withAnimation(.easeOut(duration: 0.34)) {
                        lightLevel = 0
                    }
                    if pullOffset != .zero {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.48)) {
                            pullOffset = .zero
                            pullStretch = CGSize(width: 1.0, height: 1.0)
                        }
                    }
                }
            }
            .onDisappear { glowTask?.cancel() }
    }
}

extension View {
    func liquidJelly<S: InsettableShape>(
        in shape: S,
        isPressed: Bool,
        enabled: Bool = true,
        tint: Color = .white,
        glowIntensity: Double = 0.20,
        wobbleScale: CGFloat = 1.0,
        pullEnabled: Bool = false
    ) -> some View {
        modifier(LiquidJellyButtonModifier(
            shape: shape,
            isPressed: isPressed,
            enabled: enabled,
            tint: tint,
            glowIntensity: glowIntensity,
            wobbleScale: wobbleScale,
            pullEnabled: pullEnabled
        ))
    }
}

// MARK: - 8. Toast Arrival Outward Refractive Ripple (GlassToast + gatherPage Port)

struct LiquidToastRippleOverlay: View {
    let trigger: Int
    let tint: Color
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var progress: CGFloat = 0
    @GuardViewState private var visible = false

    var body: some View {
        ZStack {
            if visible && motion {
                // Soft capsule-conformed refractive halo radiating from the toast pill (zero giant white circle across the globe!)
                let crest = 1.0 - pow(max(0, 1.0 - progress), 2.2)
                let fade = pow(max(0, 1.0 - progress), 1.45)
                ZStack {
                    Capsule()
                        .strokeBorder(tint.opacity(0.24 * fade), lineWidth: max(0.8, 1.8 * fade))
                        .scaleEffect(x: 0.96 + 0.36 * crest, y: 0.96 + 0.62 * crest)
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.26 * fade), lineWidth: max(0.7, 1.5 * fade))
                        .scaleEffect(x: 0.98 + 0.32 * crest, y: 0.98 + 0.54 * crest)
                }
                .frame(width: 152, height: 32)
                .blur(radius: 2.8 + 4.8 * progress)
                .opacity(Double(fade))
            }
        }
        .allowsHitTesting(false)
        .onChange(of: trigger) { _, _ in
            guard motion else { return }
            visible = true
            progress = 0
            withAnimation(.easeOut(duration: 0.54)) {
                progress = 1.0
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 580_000_000)
                if progress >= 0.99 { visible = false }
            }
        }
    }
}

// MARK: - 9. Native WindowServer Frosted Backdrop & Calibrated Dark-Glass Modifiers (CARD_OPTICS)

/// Genuine macOS WindowServer hardware-accelerated frosted backdrop (within-window blending).
struct LiquidVisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .withinWindow
    var emphasized: Bool = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = emphasized
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.isEmphasized = emphasized
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
    }
}

enum LiquidGlassTier {
    /// Focal floating glass over rich graphics/globe (AvionicsFMAStrip, DynamicIslandPill, floating badges).
    case clear
    /// Structural smoked liquid glass over ambient color field (Boarding Pass, Drawers, Monolith/Guard Cards).
    case tinted
    /// Tactile interactive controls (buttons, inputs, tiles).
    case control
}

/// Pure neutral Liquid Glass rim aligned to `glass-card.tsx` DARK optics:
/// faint dark outer contour + razor-sharp 45% white dual-diagonal specular inner bevel hairline.
struct LiquidFresnelRim<S: InsettableShape>: View {
    let shape: S
    var tint: Color = .white
    var intensity: Double = 1.0
    var chromatic: Bool = false
    var lineWidth: CGFloat = 0.95

    var body: some View {
        ZStack {
            // 1. Crisp dark outer silhouette separating glass cleanly from dark backdrops
            shape.strokeBorder(Color.black.opacity(0.28 * min(1.0, intensity)), lineWidth: 0.6)

            // 2. Optical inner bevel refraction groove (subtle recessed depth ring giving real iOS 26 thickness)
            shape.inset(by: 1.35).strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(min(0.18, 0.11 * intensity)),
                        .clear,
                        Color.black.opacity(0.18 * min(1.0, intensity)),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.85
            )

            // 3. Razor-sharp iOS 26 dual-diagonal specular crystal rim with restrained corner dispersion
            shape.inset(by: 0.4).strokeBorder(
                LinearGradient(
                    colors: chromatic ? [
                        Color.white.opacity(min(0.84, 0.50 * intensity)),
                        Color.white.opacity(min(0.45, 0.20 * intensity)),
                        tint.opacity(min(0.38, 0.20 * intensity)),
                        Color.white.opacity(min(0.34, 0.14 * intensity)),
                        Color.white.opacity(min(0.60, 0.34 * intensity)),
                    ] : [
                        Color.white.opacity(min(0.84, 0.50 * intensity)),
                        Color(red: 0.78, green: 0.90, blue: 1.0).opacity(min(0.30, 0.16 * intensity)),
                        Color.white.opacity(min(0.16, 0.08 * intensity)),
                        Color(red: 1.0, green: 0.88, blue: 0.80).opacity(min(0.24, 0.12 * intensity)),
                        Color.white.opacity(min(0.52, 0.28 * intensity)),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: lineWidth
            )

            // 4. Ultra-fine overhead dome specular catch
            shape.inset(by: 0.95).strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(min(0.40, 0.22 * intensity)),
                        Color.white.opacity(0.02 * intensity),
                        .clear,
                        Color.white.opacity(0.08 * intensity),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.5
            )
        }
        .allowsHitTesting(false)
    }
}

/// Richer atmospheric light field placed behind Layer 1 so translucent smoked & clear glass surfaces
/// genuinely bend, saturate, and glow with color instead of matte dark grey.
struct LiquidAtmosphereBackdrop: View {
    let accent: Color
    let secondary: Color
    let active: Bool
    let alert: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let r1 = w * 0.72
            let r2 = w * 0.68
            let r3 = w * 0.60
            ZStack {
                // Full-radius Circle blooms guarantee radial gradients hit 0.0 alpha strictly inside their bounds —
                // zero clipped oval/rectangular edges anywhere behind the titlebar or Boarding Pass!
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                (alert ? Color(red: 1.0, green: 0.27, blue: 0.33) : secondary).opacity(active ? 0.30 : 0.18),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 12,
                            endRadius: r1
                        )
                    )
                    .frame(width: r1 * 2, height: r1 * 2)
                    .position(x: w * 0.74, y: h * 0.16)

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                (alert ? Color(red: 1.0, green: 0.30, blue: 0.34) : accent).opacity(active ? 0.32 : 0.17),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 10,
                            endRadius: r2
                        )
                    )
                    .frame(width: r2 * 2, height: r2 * 2)
                    .position(x: w * 0.16, y: h * 0.76)

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                secondary.opacity(active ? 0.24 : 0.14),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 8,
                            endRadius: r3
                        )
                    )
                    .frame(width: r3 * 2, height: r3 * 2)
                    .position(x: w * 0.86, y: h * 0.84)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Reusable Liquid Glass surface modifier calibrated to `glass-card.tsx` DARK optics:
/// WindowServer hardware blur, pure neutral smoked glaze (`rgb(40,40,40)` @ 58%), crisp 45% inner white rim,
/// specular dome glaze, and optional cursor-reactive light reflection.
struct LiquidGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tier: LiquidGlassTier
    var tint: Color? = nil
    var interactive: Bool = false

    @Environment(\.guardMotion) private var motion
    @GuardViewState private var pointer: CGPoint? = nil

    func body(content: Content) -> some View {
        let glazeOpacity: Double = {
            switch tier {
            case .clear: return 0.38
            case .tinted: return 0.60
            case .control: return 0.50
            }
        }()
        let rimIntensity: Double = {
            switch tier {
            case .clear: return pointer != nil ? 1.24 : 1.02
            case .tinted: return pointer != nil ? 1.08 : 0.88
            case .control: return pointer != nil ? 1.16 : 0.82
            }
        }()

        content
            .background {
                ZStack {
                    LiquidVisualEffectBackdrop(
                        material: tier == .clear ? .popover : .hudWindow,
                        blendingMode: .withinWindow,
                        emphasized: tier == .clear
                    )
                    // Pure neutral smoked glass body (`rgb(38, 40, 44)` matching glass-card.tsx DARK)
                    shape.fill(Color(red: 0.145, green: 0.152, blue: 0.168).opacity(glazeOpacity))
                    // Curved upper glass dome reflection sheen (pure neutral optical white)
                    shape.fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(tier == .clear ? 0.17 : 0.095),
                                Color.white.opacity(0.02),
                                .clear,
                                Color.white.opacity(tier == .clear ? 0.04 : 0.015),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    if let tint {
                        shape.fill(
                            LinearGradient(
                                colors: [tint.opacity(tier == .clear ? 0.12 : 0.07), .clear],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }
                    if interactive, motion, let pt = pointer {
                        GeometryReader { geo in
                            let w = max(geo.size.width, 1)
                            let h = max(geo.size.height, 1)
                            RadialGradient(
                                colors: [
                                    Color.white.opacity(tier == .clear ? 0.24 : 0.14),
                                    Color.white.opacity(0.05),
                                    .clear,
                                ],
                                center: UnitPoint(x: pt.x / w, y: pt.y / h),
                                startRadius: 3,
                                endRadius: max(w, h) * 0.70
                            )
                        }
                    }
                }
                .clipShape(shape)
            }
            .overlay(
                LiquidFresnelRim(
                    shape: shape,
                    tint: tint ?? .white,
                    intensity: rimIntensity,
                    chromatic: tint != nil,
                    lineWidth: tier == .clear ? 0.95 : 0.88
                )
            )
            .onContinuousHover { phase in
                guard interactive else { return }
                switch phase {
                case .active(let loc): pointer = loc
                case .ended: withAnimation(GuardTokens.tap) { pointer = nil }
                }
            }
    }
}

extension View {
    func liquidGlass<S: InsettableShape>(
        in shape: S,
        tier: LiquidGlassTier = .tinted,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(LiquidGlassModifier(shape: shape, tier: tier, tint: tint, interactive: interactive))
    }
}

// MARK: - 10. GlassSwap Character-by-Character Blur-from-Dark Morph & LiquidRollingNumber

/// 1:1 port of `glass-layer.tsx` `GlassSwap` + `LETTERS_CSS`:
/// Nothing plays on initial mount; whenever `text` changes, each character enters in a 10ms stagger queue
/// out of `blur(8px) brightness(-0.6)` with generous blur headroom so letters are never hard-clipped!
struct LiquidGlassSwapText: View {
    let text: String
    var font: Font = .callout.weight(.semibold)
    var color: Color = .white

    @Environment(\.guardMotion) private var motion
    @GuardViewState private var shownText: String
    @GuardViewState private var swapTurn: Int = 0
    @GuardViewState private var revealed: Bool = true

    init(_ text: String, font: Font = .callout.weight(.semibold), color: Color = .white) {
        self.text = text
        self.font = font
        self.color = color
        self._shownText = GuardViewState(initialValue: text)
    }

    var body: some View {
        let chars = Array(shownText)
        HStack(spacing: 0) {
            ForEach(Array(chars.enumerated()), id: \.offset) { idx, ch in
                Text(String(ch))
                    .font(font)
                    .foregroundStyle(color)
                    .opacity(revealed ? 1.0 : 0.0)
                    .blur(radius: revealed ? 0.0 : 6.0)
                    .brightness(revealed ? 0.0 : -0.45)
                    .offset(y: revealed ? 0.0 : 2.0)
                    .animation(
                        motion && swapTurn > 0
                            ? .easeOut(duration: 0.24).delay(Double(idx) * 0.014)
                            : nil,
                        value: revealed
                    )
            }
        }
        .id(swapTurn)
        .transition(.identity)
        .fixedSize(horizontal: true, vertical: false)
        .onChange(of: text) { oldVal, newVal in
            guard oldVal != newVal else { return }
            guard motion else {
                shownText = newVal
                revealed = true
                return
            }
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                swapTurn += 1
                shownText = newVal
                revealed = false
            }
            Task { @MainActor in
                await Task.yield()
                revealed = true
            }
        }
    }
}

/// Strictly fixed-width monospaced per-digit vertical rolling number with soft optical blur morph (zero layout jitter!).
struct LiquidRollingNumber: View {
    let text: String
    var font: Font = .caption.monospacedDigit().weight(.semibold)
    var color: Color = .white

    @Environment(\.guardMotion) private var motion

    var body: some View {
        let chars = Array(text)
        HStack(spacing: 0) {
            ForEach(Array(chars.enumerated()), id: \.offset) { _, ch in
                if ch.isNumber {
                    Text(String(ch))
                        .font(font)
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .id(ch)
                        .transition(
                            motion
                                ? .asymmetric(
                                    insertion: .move(edge: .bottom).combined(with: .opacity),
                                    removal: .move(edge: .top).combined(with: .opacity)
                                )
                                : .identity
                        )
                } else {
                    Text(String(ch))
                        .font(font)
                        .foregroundStyle(color)
                }
            }
        }
        .clipped()
        .animation(motion ? .spring(response: 0.28, dampingFraction: 0.82) : nil, value: text)
    }
}

// MARK: - 11. GlassPopup (opening: 'grow') & GlassSelect (In-Place Morphing Liquid Glass Dropdown)

struct LiquidPopupItem: Identifiable, Equatable {
    let id: String
    let title: String
    var subtitle: String? = nil
    var isSelected: Bool = false
    var isDividerBefore: Bool = false
    var isDisabled: Bool = false
    var badgeColor: Color? = nil
}

struct LiquidPopupSession: Equatable {
    let id: String
    let anchorRect: CGRect
    let items: [LiquidPopupItem]
    let width: CGFloat
    let maxHeight: CGFloat
}

@MainActor
final class LiquidPopupController: ObservableObject {
    @Published private(set) var session: LiquidPopupSession? = nil
    /// Optional QA override (`0.42` freezes the live GPU `smin` liquid neck mid-stretch for visual inspection!).
    @Published var previewNeckProgress: Double? = nil
    /// Incremented right when the GPU `smin` liquid neck snaps so the matching trigger capsule takes a crisp recoil jolt (`glass-popup.tsx`).
    @Published private(set) var neckSnapTrigger: Int = 0
    @Published private(set) var lastSnappedID: String? = nil
    private var onSelect: ((String) -> Void)? = nil

    func triggerSnapJolt(for id: String) {
        lastSnappedID = id
        neckSnapTrigger += 1
    }

    func present(
        id: String,
        anchorRect: CGRect,
        items: [LiquidPopupItem],
        width: CGFloat = 210,
        maxHeight: CGFloat = 260,
        onSelect: @escaping (String) -> Void
    ) {
        if session?.id == id {
            dismiss()
            return
        }
        self.onSelect = onSelect
        self.session = LiquidPopupSession(
            id: id,
            anchorRect: anchorRect,
            items: items,
            width: width,
            maxHeight: maxHeight
        )
    }

    func select(_ itemID: String) {
        let handler = onSelect
        dismiss()
        handler?(itemID)
    }

    func dismiss() {
        session = nil
        onSelect = nil
    }
}

private struct LiquidPopupControllerKey: EnvironmentKey {
    static let defaultValue: LiquidPopupController? = nil
}
extension EnvironmentValues {
    var liquidPopupController: LiquidPopupController? {
        get { self[LiquidPopupControllerKey.self] }
        set { self[LiquidPopupControllerKey.self] = newValue }
    }
}

/// Real GPU Metal SDF `smin` liquid neck bridging the anchor capsule and growing popup panel (`glass-popup.tsx`).
/// Swells out of the anchor, pulls a sculpted hourglass neck, thins, and snaps cleanly as the menu separates!
struct LiquidGlassPopupNeckBackdrop: NSViewRepresentable {
    let anchorRect: CGRect
    let panelRect: CGRect
    let isOpen: Bool
    var previewProgress: Double? = nil
    var reducedMotion: Bool
    var onPhaseCrossed: ((Bool, Bool) -> Void)? = nil // (reachedReveal, reachedSnap)

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> LiquidGlassMetalNSView {
        let view = LiquidGlassMetalNSView(frame: .zero)
        view.reducedMotion = reducedMotion
        view.acceptsMouseEvents = false
        context.coordinator.bind(to: view)
        if !reducedMotion {
            view.wakeLoop()
        }
        return view
    }

    func updateNSView(_ view: LiquidGlassMetalNSView, context: Context) {
        context.coordinator.update(parent: self, view: view)
    }

    @MainActor
    final class Coordinator {
        var parent: LiquidGlassPopupNeckBackdrop
        private var progressSpring: LiquidSpring
        private var reportedReveal = false
        private var reportedSnap = false

        init(parent: LiquidGlassPopupNeckBackdrop) {
            self.parent = parent
            // ALWAYS start at `0.0` (inside anchor capsule) unless a QA preview override is supplied!
            self.progressSpring = LiquidSpring(x: parent.previewProgress ?? 0.0)
        }

        func update(parent: LiquidGlassPopupNeckBackdrop, view: LiquidGlassMetalNSView) {
            let changed = parent.isOpen != self.parent.isOpen
                || parent.previewProgress != self.parent.previewProgress
                || parent.panelRect != self.parent.panelRect
            if !parent.isOpen && self.parent.isOpen {
                reportedSnap = false
            }
            self.parent = parent
            view.reducedMotion = parent.reducedMotion
            if let pp = parent.previewProgress {
                progressSpring = LiquidSpring(x: pp)
            }
            if changed { view.wakeLoop() }
        }

        func bind(to view: LiquidGlassMetalNSView) {
            view.onStep = { [weak self] dt in
                guard let self else { return false }
                if let pp = self.parent.previewProgress {
                    self.progressSpring.x = pp
                    return false
                }
                if self.parent.reducedMotion {
                    self.progressSpring = LiquidSpring(x: self.parent.isOpen ? 1.0 : 0.0)
                    return false
                }
                let target = self.parent.isOpen ? 1.0 : 0.0
                let moving = self.progressSpring.step(
                    to: target,
                    omega: self.parent.isOpen ? 16.4 : 21.5,
                    zeta: self.parent.isOpen ? 0.76 : 0.90,
                    dt: dt
                )
                // Single-driver phase milestones so SwiftUI panel reveal & trigger jolt fire in exact lockstep with GPU smin neck!
                if self.parent.isOpen {
                    let p = self.progressSpring.x
                    let nowReveal = p >= 0.46
                    let nowSnap = p >= 0.72
                    if (nowReveal && !self.reportedReveal) || (nowSnap && !self.reportedSnap) {
                        if nowReveal { self.reportedReveal = true }
                        if nowSnap { self.reportedSnap = true }
                        self.parent.onPhaseCrossed?(self.reportedReveal, self.reportedSnap)
                    }
                }
                return moving
            }

            view.onDrawBackdrop = { _, _ in }
            view.onDrawForeground = { _, _ in }

            view.onLensState = { [weak self] size in
                guard let self else {
                    return LiquidOpticsMath.morphLens(press: 0, center: CGPoint(x: size.width / 2, y: size.height / 2), restSize: CGSize(width: 40, height: 20), lensSize: CGSize(width: 40, height: 20), frostAtRest: 0)
                }
                let rawP = self.progressSpring.x
                let p = LiquidOpticsMath.saturate(rawP)
                // Unified Single-Field GPU `smin` Morph + Liquid Neck (`glass-popup.tsx`):
                // The popup glass body swells DIRECTLY out of `anchorRect`, connected to the anchor capsule
                // by a sculpted hourglass liquid neck during `p ∈ 0.02..0.78`, then snaps free cleanly!
                let aRect = self.parent.anchorRect
                let tRect = self.parent.panelRect
                let curX = CGFloat(LiquidOpticsMath.lerp(Double(aRect.minX), Double(tRect.minX), rawP))
                let curY = CGFloat(LiquidOpticsMath.lerp(Double(aRect.minY), Double(tRect.minY), rawP))
                let curW = max(24, CGFloat(LiquidOpticsMath.lerp(Double(max(44, aRect.width)), Double(tRect.width), rawP)))
                let curH = max(20, CGFloat(LiquidOpticsMath.lerp(Double(max(24, aRect.height)), Double(tRect.height), rawP)))
                let bodyCX = curX + curW * 0.5
                let bodyCY = curY + curH * 0.5
                let bodyR = min(min(curW, curH) * 0.5, CGFloat(LiquidOpticsMath.lerp(Double(max(12, aRect.height * 0.5)), 16.0, p)))

                // Anchor droplet stays seated at the trigger capsule while `p < 0.74` and forms a clean `smin` liquid neck!
                let bridgePhase = min(1.0, max(0.0, p / 0.74))
                let bridgeWindow = sin(bridgePhase * .pi)
                let dropActive = p > 0.01 && p < 0.76 && bridgeWindow > 0.015
                let dropOffX = aRect.midX - bodyCX
                let dropOffY = aRect.midY - bodyCY
                let dropR = dropActive ? (min(aRect.height * 0.56, 16.5) * CGFloat(0.72 + 0.28 * bridgeWindow)) : 0.0
                let softness = dropActive ? CGFloat(25.0 * bridgeWindow) : 0.0

                // Cross-fade seamlessly into the frosted SwiftUI menu panel between `p = 0.68..0.90` (zero opaque dark box!)
                let handoffFade = p > 0.68 ? max(0.0, 1.0 - (p - 0.68) / 0.22) : 1.0
                let visible = p > 0.01 && handoffFade > 0.01

                return LiquidLensState(
                    center: CGPoint(x: bodyCX, y: bodyCY),
                    halfSize: CGSize(width: curW * 0.5, height: curH * 0.5),
                    bodyOffset: .zero,
                    cornerRadius: bodyR,
                    bevel: min(14.0, bodyR * 0.82),
                    refract: 12.0,
                    magnification: 0.04,
                    dispersion: 0.26,
                    blurCenter: 0.5,
                    blurEdge: 1.7,
                    frost: 0.0,
                    rim: visible ? CGFloat(0.56 * handoffFade) : 0.0,
                    caustic: visible ? CGFloat(0.11 * handoffFade) : 0.0,
                    inner: visible ? CGFloat(0.08 * handoffFade) : 0.0,
                    topRefl: visible ? CGFloat(0.18 * handoffFade) : 0.0,
                    shadowOpacity: visible ? CGFloat(0.20 * handoffFade) : 0.0,
                    shadowSoftness: 13.0,
                    shadowOffset: 5.0,
                    stretch: CGSize(width: 1.0, height: 1.0),
                    surfaceRGB: SIMD3(0.08, 0.09, 0.11),
                    tintRGB: SIMD3(0.115, 0.122, 0.138),
                    tintAlpha: visible ? CGFloat(0.56 * handoffFade) : 0.0,
                    lensOn: visible ? CGFloat(handoffFade) : 0.0,
                    fgHide: 0.0,
                    glowPoint: CGPoint(x: dropOffX * 0.5, y: dropOffY * 0.5),
                    glowRadius: max(42, curW * 0.42),
                    glowAmount: visible ? CGFloat(0.62 * bridgeWindow) : 0.0,
                    dropCenter: CGPoint(x: dropOffX, y: dropOffY),
                    dropRadius: dropR,
                    dropSoftness: softness,
                    bezelWidth: 10.5,
                    bezelPull: 8.5,
                    bezelSpread: 0.34,
                    bezelShine: visible ? CGFloat(0.46 * handoffFade) : 0.0,
                    saturation: 1.32,
                    borderAlpha: visible ? CGFloat(0.20 * handoffFade) : 0.0,
                    outlineAlpha: visible ? CGFloat(0.06 * handoffFade) : 0.0
                )
            }
        }
    }
}

/// Hosts `GlassPopup` at root window z-layer (zero ScrollView clipping!):
/// - Unified GPU Metal `smin` liquid glass body + neck grows straight out of the anchor capsule, thins, and snaps free
/// - Crisp `NSVisualEffectView` menu list cross-fades cleanly in once the glass expands (zero empty grey box!)
/// - Options cascade in with `--glass-i` 16ms stagger; clicking flashes `GLOW.select` before sucking back through the neck!
struct LiquidPopupHostOverlay: View {
    @ObservedObject var controller: LiquidPopupController
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var grown = false
    @GuardViewState private var isClosing = false
    @GuardViewState private var itemsRevealed = false
    @GuardViewState private var hoveredID: String? = nil
    @GuardViewState private var selectedGlowID: String? = nil

    var body: some View {
        GeometryReader { geo in
            if let s = controller.session {
                let panelW = min(s.width, geo.size.width - 28)
                let estRowH: CGFloat = 32
                let dividerExtra: CGFloat = CGFloat(s.items.filter(\.isDividerBefore).count) * 7
                let subtitleExtra: CGFloat = CGFloat(s.items.filter { !($0.subtitle ?? "").isEmpty }.count) * 13
                let naturalH = CGFloat(s.items.count) * estRowH + dividerExtra + subtitleExtra + 14
                let isScrollable = naturalH > s.maxHeight
                let contentH = min(s.maxHeight, naturalH)
                let spaceBelow = geo.size.height - s.anchorRect.maxY - 16
                let spaceAbove = s.anchorRect.minY - 16
                let opensAbove = (spaceBelow < contentH) && (spaceAbove > spaceBelow)
                let targetX = min(max(14, s.anchorRect.maxX - panelW), geo.size.width - panelW - 14)
                let targetY = opensAbove
                    ? max(14, s.anchorRect.minY - contentH - 7)
                    : min(geo.size.height - contentH - 14, s.anchorRect.maxY + 7)
                let targetRect = CGRect(x: targetX, y: targetY, width: panelW, height: contentH)

                let previewP = controller.previewNeckProgress
                let effOpen: Double = previewP ?? (grown ? 1.0 : 0.0)
                let shape = RoundedRectangle(cornerRadius: 16.0, style: .continuous)
                let useMetalNeck = LiquidGlassMetalCore.shared.isAvailable && motion
                // Anchor the growing frosted panel directly to the trigger capsule's horizontal center (`anchorUnit`)
                // so panel & text ALWAYS stay 100% inside the rising glass silhouette (ZERO ghost text outside!).
                let anchorNormX = min(0.95, max(0.05, (s.anchorRect.midX - targetX) / max(1, panelW)))
                let anchorUnit = UnitPoint(x: anchorNormX, y: opensAbove ? 1.0 : 0.0)
                let swiftUIPanelAlpha: Double = {
                    if let pp = previewP, useMetalNeck {
                        return pp > 0.68 ? min(1.0, (pp - 0.68) / 0.24) : 0.0
                    }
                    return grown ? 1.0 : 0.0
                }()

                ZStack(alignment: .topLeading) {
                    Color.black.opacity(effOpen > 0.15 ? 0.16 * effOpen : 0.001)
                        .ignoresSafeArea()
                        .onTapGesture { closeAnimated() }

                    // Unified GPU Metal `smin` liquid body + hourglass neck bridging anchor capsule ↔ rising popup!
                    if useMetalNeck {
                        LiquidGlassPopupNeckBackdrop(
                            anchorRect: s.anchorRect,
                            panelRect: targetRect,
                            isOpen: !isClosing,
                            previewProgress: previewP,
                            reducedMotion: !motion,
                            onPhaseCrossed: { reveal, snap in
                                guard !isClosing else { return }
                                if reveal && !grown {
                                    withAnimation(.spring(response: 0.24, dampingFraction: 0.76)) { grown = true }
                                }
                                if snap {
                                    if !itemsRevealed { itemsRevealed = true }
                                    controller.triggerSnapJolt(for: s.id)
                                }
                            }
                        )
                        .id(s.id)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .allowsHitTesting(false)
                    }

                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 2) {
                            ForEach(Array(s.items.enumerated()), id: \.element.id) { idx, item in
                                if item.isDividerBefore {
                                    Rectangle()
                                        .fill(Color.white.opacity(0.10))
                                        .frame(height: 0.5)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 3)
                                }
                                let isChosenGlow = selectedGlowID == item.id
                                let rowShown = itemsRevealed || previewP != nil
                                Button {
                                    guard !item.isDisabled else { return }
                                    GuardHaptics.levelChange()
                                    GuardSoundEngine.tick()
                                    let chosen = item.id
                                    if motion {
                                        // `GLOW.select`: wide soft light flashes around chosen row before sucking shut!
                                        withAnimation(.easeOut(duration: 0.10)) { selectedGlowID = chosen }
                                        Task { @MainActor in
                                            try? await Task.sleep(nanoseconds: 110_000_000)
                                            closeAnimated {
                                                controller.select(chosen)
                                            }
                                        }
                                    } else {
                                        closeAnimated {
                                            controller.select(chosen)
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        if let dot = item.badgeColor {
                                            Circle()
                                                .fill(dot)
                                                .frame(width: 6, height: 6)
                                                .shadow(color: dot.opacity(0.65), radius: 3)
                                        }
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.title)
                                                .font(.system(size: 12, weight: item.isSelected ? .semibold : .medium))
                                                .foregroundStyle(item.isDisabled ? .white.opacity(0.35) : .white.opacity(item.isSelected || hoveredID == item.id || isChosenGlow ? 0.99 : 0.86))
                                                .lineLimit(1)
                                            if let sub = item.subtitle, !sub.isEmpty {
                                                Text(sub)
                                                    .font(.system(size: 10, weight: .regular))
                                                    .foregroundStyle(.white.opacity(0.48))
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer(minLength: 4)
                                        if item.isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10.5, weight: .bold))
                                                .foregroundStyle(.white.opacity(0.95))
                                        }
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6.5)
                                    .background {
                                        ZStack {
                                            if isChosenGlow {
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .fill(
                                                        RadialGradient(
                                                            colors: [Color.white.opacity(0.34), Color.white.opacity(0.14), .clear],
                                                            center: .center,
                                                            startRadius: 4,
                                                            endRadius: panelW * 0.72
                                                        )
                                                    )
                                                    .blendMode(.plusLighter)
                                            } else if hoveredID == item.id && !item.isDisabled {
                                                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.15))
                                            } else if item.isSelected {
                                                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.09))
                                            }
                                        }
                                    }
                                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(item.isDisabled)
                                .opacity(rowShown ? 1.0 : 0.0)
                                .offset(y: rowShown ? 0 : (opensAbove ? 5.5 : -5.5))
                                .blur(radius: rowShown ? 0 : 2.5)
                                .animation(
                                    motion ? .easeOut(duration: 0.22).delay(Double(min(idx, 9)) * 0.020) : nil,
                                    value: rowShown
                                )
                                .onHover { inside in
                                    withAnimation(motion ? GuardTokens.tap : nil) {
                                        hoveredID = inside ? item.id : (hoveredID == item.id ? nil : hoveredID)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.top, 6)
                        .padding(.bottom, isScrollable ? 24 : 6)
                    }
                    .mask {
                        if isScrollable {
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: .black, location: 0.04),
                                    .init(color: .black, location: 0.78),
                                    .init(color: .clear, location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        } else {
                            Color.black
                        }
                    }
                    .opacity(swiftUIPanelAlpha)
                    .frame(width: panelW, height: contentH)
                    .background {
                        ZStack {
                            LiquidVisualEffectBackdrop(material: .popover, blendingMode: .withinWindow, emphasized: true)
                            shape.fill(Color(red: 0.115, green: 0.122, blue: 0.138).opacity(0.56))
                            shape.fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.12), Color.white.opacity(0.02), .clear],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        }
                        .opacity(swiftUIPanelAlpha)
                    }
                    .clipShape(shape)
                    .overlay(
                        LiquidFresnelRim(shape: shape, tint: .white, intensity: 0.80, chromatic: false, lineWidth: 0.85)
                            .opacity(swiftUIPanelAlpha)
                    )
                    .shadow(color: .black.opacity(0.54 * swiftUIPanelAlpha), radius: 26, y: 12)
                    .scaleEffect(
                        x: (grown || previewP != nil) ? 1.0 : 0.68,
                        y: (grown || previewP != nil) ? 1.0 : 0.56,
                        anchor: anchorUnit
                    )
                    .offset(x: targetX, y: targetY)
                }
                .id(s.id)
                .onAppear {
                    selectedGlowID = nil
                    isClosing = false
                    grown = false
                    itemsRevealed = false
                    if let _ = controller.previewNeckProgress {
                        grown = true
                        itemsRevealed = true
                    } else if !useMetalNeck || !motion {
                        withAnimation(motion ? .spring(response: 0.24, dampingFraction: 0.78) : nil) {
                            grown = true
                            itemsRevealed = true
                        }
                    } else {
                        // Safety fallback in case Metal callback is throttled (normal path fires from GPU spring at p=0.46/0.72)
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 140_000_000)
                            guard !isClosing else { return }
                            if !grown { withAnimation(.spring(response: 0.24, dampingFraction: 0.76)) { grown = true } }
                            if !itemsRevealed { itemsRevealed = true }
                        }
                    }
                }
                .onExitCommand { closeAnimated() }
            }
        }
        .zIndex(85)
    }

    private func closeAnimated(after: (() -> Void)? = nil) {
        guard !isClosing else { return }
        hoveredID = nil
        if motion {
            withAnimation(.easeOut(duration: 0.06)) { itemsRevealed = false }
            isClosing = true
            withAnimation(.spring(response: 0.20, dampingFraction: 0.88)) { grown = false }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 185_000_000)
                selectedGlowID = nil
                isClosing = false
                if let after { after() } else { controller.dismiss() }
            }
        } else {
            itemsRevealed = false
            isClosing = true
            grown = false
            selectedGlowID = nil
            isClosing = false
            if let after { after() } else { controller.dismiss() }
        }
    }
}

/// Full-Capsule `GlassSelect` trigger button that opens `LiquidPopupHostOverlay` directly from its own frame!
struct LiquidGlassSelectTrigger: View {
    let id: String
    let title: String
    var dotColor: Color? = nil
    var disabled: Bool = false
    var menuWidth: CGFloat = 200
    var maxHeight: CGFloat = 260
    let itemsProvider: () -> [LiquidPopupItem]
    let onSelect: (String) -> Void

    @Environment(\.liquidPopupController) private var popupController
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var anchorRect: CGRect = .zero
    @GuardViewState private var hovered = false
    @GuardViewState private var joltActive = false

    var body: some View {
        let isOpen = popupController?.session?.id == id
        Button {
            guard !disabled else { return }
            GuardHaptics.tap()
            GuardSoundEngine.tick()
            popupController?.present(
                id: id,
                anchorRect: anchorRect,
                items: itemsProvider(),
                width: menuWidth,
                maxHeight: maxHeight,
                onSelect: onSelect
            )
        } label: {
            HStack(spacing: 5.5) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                        .shadow(color: dotColor.opacity(0.65), radius: 3)
                }
                LiquidGlassSwapText(title, font: .caption.weight(.medium), color: .white.opacity(disabled ? 0.42 : 0.92))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white.opacity(hovered || isOpen ? 0.85 : 0.48))
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                    .animation(motion ? .spring(response: 0.26, dampingFraction: 0.74) : nil, value: isOpen)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background {
                ZStack {
                    Capsule().fill(Color.white.opacity(isOpen ? 0.14 : (hovered ? 0.11 : 0.068)))
                    Capsule().fill(
                        LinearGradient(
                            colors: [Color.white.opacity(hovered ? 0.14 : 0.07), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
                .clipShape(Capsule())
            }
            .overlay(
                LiquidFresnelRim(shape: Capsule(), tint: .white, intensity: isOpen ? 1.15 : (hovered ? 0.96 : 0.68), chromatic: false, lineWidth: 0.82)
            )
            .background(
                GeometryReader { g in
                    Color.clear
                        .onAppear { anchorRect = g.frame(in: .named("liquidPopupSpace")) }
                        .onChange(of: g.frame(in: .named("liquidPopupSpace"))) { _, rect in anchorRect = rect }
                }
            )
        }
        .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .white, wobbleScale: 0.85))
        .scaleEffect(x: joltActive ? 0.955 : 1.0, y: joltActive ? 1.055 : 1.0)
        .animation(motion ? .spring(response: 0.24, dampingFraction: 0.48) : nil, value: joltActive)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .onChange(of: popupController?.neckSnapTrigger ?? 0) { _, _ in
            guard motion, popupController?.lastSnappedID == id else { return }
            joltActive = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 75_000_000)
                joltActive = false
            }
        }
    }
}

// MARK: - 12. GlassAccordion (`variant="tiles"` Flush-Slab Parting Physics — `glass-accordion.tsx` 1:1 Port)

struct LiquidGlassAccordion<Header: View, Body: View>: View {
    @Binding var isExpanded: Bool
    var semanticTint: Color? = nil
    /// `variant="tiles"`: when part of a flush slab, collapsed tiles lie flush together with 0pt internal corners;
    /// opening any tile parts it away from its neighbors with buoyant spring overshoot and 14pt independent corners!
    var roundTop: Bool = true
    var roundBottom: Bool = true
    var showBottomHairline: Bool = false
    var partTopGap: CGFloat = 0
    var partBottomGap: CGFloat = 0
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Body

    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false
    @GuardViewState private var glowFlash = false

    var body: some View {
        let topR: CGFloat = (isExpanded || roundTop) ? 14 : 0
        let botR: CGFloat = (isExpanded || roundBottom) ? 14 : 0
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: topR,
            bottomLeadingRadius: botR,
            bottomTrailingRadius: botR,
            topTrailingRadius: topR,
            style: .continuous
        )

        let accordionSpring: Animation? = motion
            ? .interpolatingSpring(mass: 1.0, stiffness: 545.0, damping: 35.0)
            : nil

        VStack(alignment: .leading, spacing: 0) {
            Button {
                GuardHaptics.tap()
                GuardSoundEngine.tick()
                // `glass-accordion.tsx` `TILES_QUICK` (stiffness 545, damping 35, ζ=0.75, ~250ms settle + 3% lift)!
                withAnimation(accordionSpring) {
                    isExpanded.toggle()
                }
                if motion {
                    glowFlash = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 240_000_000)
                        withAnimation(.easeOut(duration: 0.38)) { glowFlash = false }
                    }
                }
            } label: {
                header()
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }

            if isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(height: 0.5)
                        .padding(.horizontal, 14)
                    content()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                }
                .clipped()
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.985, anchor: .top)),
                        removal: .opacity.combined(with: .scale(scale: 0.985, anchor: .top))
                    )
                )
            }
        }
        .background {
            ZStack {
                shape.fill(Color(red: 0.14, green: 0.148, blue: 0.165).opacity(isExpanded ? 0.58 : (hovered ? 0.54 : 0.46)))
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(glowFlash ? 0.18 : (hovered || isExpanded ? 0.095 : 0.055)),
                            Color.white.opacity(0.01),
                            .clear,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                if let semanticTint {
                    shape.fill(
                        LinearGradient(
                            colors: [semanticTint.opacity(0.08), .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
            }
        }
        .clipShape(shape)
        .overlay(
            LiquidFresnelRim(
                shape: shape,
                tint: semanticTint ?? .white,
                intensity: glowFlash ? 1.30 : (isExpanded ? 1.02 : (hovered ? 0.90 : 0.62)),
                chromatic: semanticTint != nil,
                lineWidth: 0.85
            )
        )
        .shadow(color: .black.opacity(isExpanded ? 0.34 : 0.10), radius: isExpanded ? 16 : 6, y: isExpanded ? 6 : 2)
        // Overlap flush adjacent tile borders by 0.85pt so collapsed tiles merge into ONE single crisp hairline (zero double-line!)
        .padding(.top, partTopGap > 0 ? partTopGap : ((!roundTop && !isExpanded) ? -0.85 : 0))
        .padding(.bottom, partBottomGap)
        .animation(accordionSpring, value: isExpanded)
        .animation(accordionSpring, value: topR)
        .animation(accordionSpring, value: botR)
        .animation(motion ? GuardTokens.tap : nil, value: hovered)
    }
}

// MARK: - 13. GlassSweep Metal Prismatic Fluid-Wave Overlay (glass-sweep.ts 1:1 Port — 0% Idle GPU)

@MainActor
private final class LiquidGlassSweepMetalCore {
    static let shared = LiquidGlassSweepMetalCore()
    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let pipeline: MTLRenderPipelineState?

    var isAvailable: Bool { device != nil && commandQueue != nil && pipeline != nil }

    private init() {
        guard let dev = LiquidGlassMetalCore.shared.device,
              let queue = LiquidGlassMetalCore.shared.commandQueue else {
            device = nil; commandQueue = nil; pipeline = nil; return
        }
        device = dev
        commandQueue = queue
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        struct SweepVert { float4 pos [[position]]; float2 uv; };
        struct SweepUniforms {
            float4 p0; // progress, time, aspect, envelope
            float4 c1; // primary rgb, 1
            float4 c2; // secondary rgb, 1
        };
        vertex SweepVert sweepVert(uint vid [[vertex_id]]) {
            const float2 pts[4] = { {-1,-1}, {1,-1}, {-1,1}, {1,1} };
            const float2 uvs[4] = { {0,1}, {1,1}, {0,0}, {1,0} };
            SweepVert o; o.pos = float4(pts[vid], 0, 1); o.uv = uvs[vid]; return o;
        }
        fragment float4 sweepFrag(SweepVert in [[stage_in]], constant SweepUniforms &u [[buffer(0)]]) {
            float prog = u.p0.x;
            float env = u.p0.w;
            if (env <= 0.002) return float4(0.0);
            float2 uv = in.uv;
            float dx = (uv.x - 0.5) * 2.0;
            // Bowed liquid wave crest + subtle fluid caustic ripples (glass-sweep.ts wave front)
            float bow = 0.095 * cos(dx * 1.5708) + 0.014 * sin(uv.x * 13.0 + prog * 9.0) * sin(prog * 3.14159);
            float waveY = mix(-0.18, 1.22, prog) + bow;
            float dist = uv.y - waveY;
            // Leading edge sharp prismatic caustic crest + trailing 4-band aurora wake
            float crest = exp(-pow(dist / 0.014, 2.0));
            float wakeR = exp(-pow((dist + 0.028) / 0.055, 2.0)) * smoothstep(0.06, -0.02, dist);
            float wakeG = exp(-pow((dist + 0.052) / 0.072, 2.0)) * smoothstep(0.05, -0.03, dist);
            float wakeB = exp(-pow((dist + 0.088) / 0.095, 2.0)) * smoothstep(0.04, -0.04, dist);
            float edgeSoft = 1.0 - 0.35 * dx * dx;
            float3 col = float3(0.0);
            col += float3(1.0, 0.99, 1.0) * crest * 0.52;
            col += mix(u.c1.rgb, float3(0.55, 0.94, 1.0), 0.35) * wakeR * 0.44;
            col += u.c1.rgb * wakeG * 0.34;
            col += u.c2.rgb * wakeB * 0.28;
            float alpha = clamp((crest * 0.48 + wakeR * 0.32 + wakeG * 0.24 + wakeB * 0.20) * env * edgeSoft, 0.0, 0.72);
            return float4(col * alpha, alpha);
        }
        """
        do {
            let lib = try dev.makeLibrary(source: src, options: nil)
            guard let vf = lib.makeFunction(name: "sweepVert"),
                  let ff = lib.makeFunction(name: "sweepFrag") else { pipeline = nil; return }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .one
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            pipeline = nil
        }
    }
}

private struct LiquidGlassSweepMetalRepresentable: NSViewRepresentable {
    let primary: Color
    let secondary: Color
    let onFinished: () -> Void

    func makeNSView(context: Context) -> SweepNSView {
        let v = SweepNSView(primary: primary, secondary: secondary, onFinished: onFinished)
        v.start()
        return v
    }

    func updateNSView(_ view: SweepNSView, context: Context) {
        view.primary = primary
        view.secondary = secondary
    }

    @MainActor
    final class SweepNSView: NSView {
        var primary: Color
        var secondary: Color
        let onFinished: () -> Void
        private var metalLayer: CAMetalLayer?
        private var timer: Timer?
        private var startTime: CFTimeInterval = 0
        private let duration: CFTimeInterval = 0.88

        private struct Uniforms {
            var p0: SIMD4<Float>
            var c1: SIMD4<Float>
            var c2: SIMD4<Float>
        }

        init(primary: Color, secondary: Color, onFinished: @escaping () -> Void) {
            self.primary = primary
            self.secondary = secondary
            self.onFinished = onFinished
            super.init(frame: .zero)
            wantsLayer = true
            if LiquidGlassSweepMetalCore.shared.isAvailable {
                let ml = CAMetalLayer()
                ml.device = LiquidGlassSweepMetalCore.shared.device
                ml.pixelFormat = .bgra8Unorm
                ml.framebufferOnly = true
                ml.isOpaque = false
                ml.backgroundColor = NSColor.clear.cgColor
                ml.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
                self.layer = ml
                self.metalLayer = ml
            }
        }

        required init?(coder: NSCoder) { nil }
        deinit { timer?.invalidate() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func start() {
            startTime = CACurrentMediaTime()
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.step() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        private func step() {
            let elapsed = CACurrentMediaTime() - startTime
            let raw = min(1.0, max(0.0, elapsed / duration))
            // Cubic ease-out fluid sweep curve
            let eased = 1.0 - pow(1.0 - raw, 2.3)
            let env = sin(raw * .pi)
            draw(progress: Float(eased), envelope: Float(env))
            if raw >= 1.0 {
                timer?.invalidate()
                timer = nil
                onFinished()
            }
        }

        private func draw(progress: Float, envelope: Float) {
            guard bounds.width > 1, bounds.height > 1,
                  let ml = metalLayer,
                  let queue = LiquidGlassSweepMetalCore.shared.commandQueue,
                  let pipe = LiquidGlassSweepMetalCore.shared.pipeline else { return }
            let scale = window?.backingScaleFactor ?? ml.contentsScale
            let pw = max(1, Int((bounds.width * scale).rounded()))
            let ph = max(1, Int((bounds.height * scale).rounded()))
            if Int(ml.drawableSize.width) != pw || Int(ml.drawableSize.height) != ph {
                ml.contentsScale = scale
                ml.drawableSize = CGSize(width: pw, height: ph)
            }
            guard let drawable = ml.nextDrawable(),
                  let cmd = queue.makeCommandBuffer() else { return }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
            enc.setRenderPipelineState(pipe)
            let p1 = LiquidOpticsMath.rgb(from: primary)
            let p2 = LiquidOpticsMath.rgb(from: secondary)
            var u = Uniforms(
                p0: SIMD4(progress, Float(CACurrentMediaTime().truncatingRemainder(dividingBy: 100.0)), Float(bounds.width / max(1, bounds.height)), envelope),
                c1: SIMD4(p1.x, p1.y, p1.z, 1),
                c2: SIMD4(p2.x, p2.y, p2.z, 1)
            )
            enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}

/// Prismatic fluid-wave overlay mounted strictly during ceremonial moments (theme switch / lock-in) — 0% idle GPU!
struct LiquidGlassSweepOverlay: View {
    let trigger: Int
    let primary: Color
    let secondary: Color
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var progress: CGFloat = 0
    @GuardViewState private var active = false
    @GuardViewState private var runID = 0

    var body: some View {
        ZStack {
            if active && motion {
                if LiquidGlassSweepMetalCore.shared.isAvailable {
                    LiquidGlassSweepMetalRepresentable(
                        primary: primary,
                        secondary: secondary,
                        onFinished: { active = false }
                    )
                    .id(runID)
                    .ignoresSafeArea()
                } else {
                    GeometryReader { geo in
                        let h = geo.size.height
                        let bandH = h * 0.30
                        let yPos = -bandH + (h + bandH * 2.0) * progress
                        let envelope = sin(min(1.0, max(0.0, progress)) * .pi)
                        LinearGradient(
                            colors: [.clear, secondary.opacity(0.16 * envelope), primary.opacity(0.28 * envelope), Color.white.opacity(0.32 * envelope), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: bandH)
                        .blur(radius: 16)
                        .blendMode(.screen)
                        .offset(y: yPos)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onChange(of: trigger) { _, _ in
            guard motion else { return }
            runID += 1
            active = true
            if !LiquidGlassSweepMetalCore.shared.isAvailable {
                progress = 0.0
                withAnimation(.timingCurve(0.22, 0.85, 0.36, 1.0, duration: 0.88)) { progress = 1.0 }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    if progress >= 0.99 { active = false }
                }
            }
        }
    }
}


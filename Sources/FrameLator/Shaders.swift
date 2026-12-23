// Metal shaders, compiled at runtime (no Xcode / metal compiler needed).
let shaderSource = #"""
#include <metal_stdlib>
using namespace metal;

constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
constexpr sampler linN(coord::normalized, address::clamp_to_edge, filter::linear);

// BT.709, video (limited) or full range NV12 -> RGB
inline float3 yuv2rgb(float y, float2 c, bool full) {
    float Y, cb, cr;
    if (full) { Y = y; cb = c.x - 0.5; cr = c.y - 0.5; }
    else {
        Y  = (y   * 255.0 - 16.0)  / 219.0;
        cb = (c.x * 255.0 - 128.0) / 224.0;
        cr = (c.y * 255.0 - 128.0) / 224.0;
    }
    return saturate(float3(Y + 1.5748 * cr, Y - 0.1873 * cb - 0.4681 * cr, Y + 1.8556 * cb));
}
inline float3 nv12(texture2d<float> Y, texture2d<float> UV, float2 p, bool full) {
    return yuv2rgb(Y.sample(lin, p).r, UV.sample(lin, p * 0.5).rg, full);
}

// ---------- pyramid / conversion ----------
kernel void down2(texture2d<float> src [[texture(0)]],
                  texture2d<float, access::write> dst [[texture(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 p = float2(gid) * 2.0 + 1.0;
    dst.write(float4(src.sample(lin, p).r), gid);
}

kernel void toRGB(texture2d<float> Y [[texture(0)]],
                  texture2d<float> UV [[texture(1)]],
                  texture2d<float, access::write> out [[texture(2)]],
                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    out.write(float4(nv12(Y, UV, float2(gid) + 0.5, false), 0.0), gid);
}

// ---------- symmetric block-matching optical flow ----------
// Finds v such that A(p - v/2) ~= B(p + v/2): directly gives the motion
// through the midpoint frame, so there are no holes when warping.
struct FlowP {
    float cell;      // grid cell size in level pixels
    int   radius;    // search radius (in steps)
    float step;      // search step in level pixels
    int   useParent; // 0 = no parent (coarsest level)
    int   pdiv;      // parent grid divisor (2 = coarser parent, 1 = same level refine)
    float pscale;    // parent vector scale (2 = coarser parent, 1 = refine)
    float zeroBias;  // < 1 favours the zero vector (static HUD)
    float lambda;    // smoothness penalty
};

inline float sad8(texture2d<float> A, texture2d<float> B, float2 c, float2 v) {
    float s = 0.0;
    float2 h = v * 0.5;
    for (int y = -4; y < 4; y++) {
        for (int x = -4; x < 4; x++) {
            float2 o = float2(x, y) + 0.5;
            s += fabs(A.sample(lin, c + o - h).r - B.sample(lin, c + o + h).r);
        }
    }
    return s;
}

kernel void flowLevel(texture2d<float> A [[texture(0)]],
                      texture2d<float> B [[texture(1)]],
                      texture2d<float> parent [[texture(2)]],
                      texture2d<float, access::write> out [[texture(3)]],
                      constant FlowP& P [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float2 c = (float2(gid) + 0.5) * P.cell;
    float2 cands[5];
    int nc = 0;
    float2 pv = float2(0.0);
    if (P.useParent != 0) {
        int2 pm = int2(parent.get_width(), parent.get_height()) - 1;
        int2 pg = min(int2(gid) / P.pdiv, pm);
        pv = parent.read(uint2(pg)).rg * P.pscale;
        cands[nc++] = pv;
        cands[nc++] = parent.read(uint2(clamp(pg + int2(-1, 0), int2(0), pm))).rg * P.pscale;
        cands[nc++] = parent.read(uint2(clamp(pg + int2( 1, 0), int2(0), pm))).rg * P.pscale;
        cands[nc++] = parent.read(uint2(clamp(pg + int2(0, -1), int2(0), pm))).rg * P.pscale;
        cands[nc++] = parent.read(uint2(clamp(pg + int2(0,  1), int2(0), pm))).rg * P.pscale;
    } else {
        cands[nc++] = float2(0.0);
    }
    float best = sad8(A, B, c, float2(0.0)) * P.zeroBias;
    float2 bv = float2(0.0);
    for (int i = 0; i < nc; i++) {
        for (int dy = -P.radius; dy <= P.radius; dy++) {
            for (int dx = -P.radius; dx <= P.radius; dx++) {
                float2 v = cands[i] + float2(dx, dy) * P.step;
                float cost = sad8(A, B, c, v) + P.lambda * length(v - pv);
                if (cost < best) { best = cost; bv = v; }
            }
        }
    }
    out.write(float4(bv, best / 64.0, 0.0), gid);
}

kernel void median3(texture2d<float> src [[texture(0)]],
                    texture2d<float, access::write> dst [[texture(1)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int2 m = int2(src.get_width(), src.get_height()) - 1;
    float xs[9], ys[9];
    int k = 0;
    for (int dy = -1; dy <= 1; dy++)
        for (int dx = -1; dx <= 1; dx++) {
            float4 f = src.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), m)));
            xs[k] = f.x; ys[k] = f.y; k++;
        }
    for (int i = 0; i < 5; i++)
        for (int j = i + 1; j < 9; j++) {
            if (xs[j] < xs[i]) { float t = xs[i]; xs[i] = xs[j]; xs[j] = t; }
            if (ys[j] < ys[i]) { float t = ys[i]; ys[i] = ys[j]; ys[j] = t; }
        }
    float4 c = src.read(gid);
    dst.write(float4(xs[4], ys[4], c.z, 0.0), gid);
}

// ---------- VideoToolbox strips -> full frame ----------
struct StripP { float off1; float off2; float seam1; float seam2; int full; };

kernel void stripComposite(texture2d<float> s0Y [[texture(0)]], texture2d<float> s0C [[texture(1)]],
                           texture2d<float> s1Y [[texture(2)]], texture2d<float> s1C [[texture(3)]],
                           texture2d<float> s2Y [[texture(4)]], texture2d<float> s2C [[texture(5)]],
                           texture2d<float, access::write> out [[texture(6)]],
                           constant StripP& P [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    bool full = P.full != 0;
    float2 p = float2(gid) + 0.5;
    float w1 = smoothstep(P.seam1 - 24.0, P.seam1 + 24.0, p.y);
    float w2 = smoothstep(P.seam2 - 24.0, P.seam2 + 24.0, p.y);
    float3 c;
    if (w1 <= 0.0) {
        c = nv12(s0Y, s0C, p, full);
    } else if (w2 <= 0.0) {
        float3 c1 = nv12(s1Y, s1C, p - float2(0.0, P.off1), full);
        c = (w1 < 1.0) ? mix(nv12(s0Y, s0C, p, full), c1, w1) : c1;
    } else {
        float3 c2 = nv12(s2Y, s2C, p - float2(0.0, P.off2), full);
        c = (w2 < 1.0) ? mix(nv12(s1Y, s1C, p - float2(0.0, P.off1), full), c2, w2) : c2;
    }
    out.write(float4(c, 0.0), gid);
}

// ---------- MetalFX motion vectors from our flow ----------
kernel void flowToMotion(texture2d<float> flow [[texture(0)]],
                         texture2d<float, access::write> out [[texture(1)]],
                         constant float2& scale [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float2 sz = float2(out.get_width(), out.get_height());
    float2 v = flow.sample(linN, (float2(gid) + 0.5) / sz).xy * scale.x;
    // current -> previous position, converted with scale.y (1 = pixels, else UV)
    float2 mv = -v;
    if (scale.y > 0.5) mv = mv / sz;
    out.write(float4(mv, 0.0, 0.0), gid);
}

// ---------- static edges: text / HUD glyphs that stay put over a moving background ----------
kernel void staticEdges(texture2d<float> AY [[texture(0)]], texture2d<float> BY [[texture(1)]],
                        texture2d<float> histIn [[texture(2)]],
                        texture2d<float, access::write> histOut [[texture(3)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= histOut.get_width() || gid.y >= histOut.get_height()) return;
    int2 m = int2(histOut.get_width(), histOut.get_height()) - 1;
    float maxd = 0.0, mn = 1.0, mx = 0.0;
    for (int dy = -1; dy <= 1; dy++)
        for (int dx = -1; dx <= 1; dx++) {
            uint2 q = uint2(clamp(int2(gid) + int2(dx, dy), int2(0), m));
            float a = AY.read(q).r, b = BY.read(q).r;
            maxd = max(maxd, fabs(a - b));
            mn = min(mn, b); mx = max(mx, b);
        }
    // unchanged in both frames (beyond capture noise) AND a real edge
    float se = (maxd < 7.0 / 255.0 && (mx - mn) > 40.0 / 255.0) ? 1.0 : 0.0;
    float h = histIn.read(gid).r * 0.6 + se * 0.4;   // must persist >= 2 frame pairs
    histOut.write(float4(h), gid);
}

// ---------- final: warp (flow mode) + text / HUD protection ----------
struct FinP {
    float flowScale;
    float errLo;
    float errHi;
    float staticThr;
    float textErr;
    int   useGen;
    int   protect;
    float t;        // interpolation phase (0 = A, 1 = B)
};

kernel void finalize(texture2d<float> AY [[texture(0)]], texture2d<float> AC [[texture(1)]],
                     texture2d<float> BY [[texture(2)]], texture2d<float> BC [[texture(3)]],
                     texture2d<float> flow [[texture(4)]],
                     texture2d<float> gen [[texture(5)]],
                     texture2d<float, access::write> out [[texture(6)]],
                     texture2d<float> hist [[texture(7)]],
                     constant FinP& P [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float2 p = float2(gid) + 0.5;
    float2 sz = float2(out.get_width(), out.get_height());
    float4 f = flow.sample(linN, p / sz);
    float2 v = f.xy * P.flowScale;
    float t = P.t;
    bool extrap = P.useGen == 3;          // low-latency: predict forward from B
    bool nearA = !extrap && t < 0.5;

    float ws = 0.0, wt = 0.0;
    if (P.protect != 0) {
        float vlen = length(v);
        // 1) static (HUD, minimap, money, subtitles that stay): flow says "not moving"
        //    AND the 5x5 neighbourhood is unchanged (mean, so capture noise averages out)
        if (vlen < 0.75) {
            float md = 0.0;
            int2 m = int2(sz) - 1;
            for (int dy = -2; dy <= 2; dy++)
                for (int dx = -2; dx <= 2; dx++) {
                    uint2 q = uint2(clamp(int2(gid) + int2(dx, dy), int2(0), m));
                    md += fabs(AY.read(q).r - BY.read(q).r);
                }
            md /= 25.0;
            ws = (1.0 - smoothstep(0.25, 0.75, vlen)) * (1.0 - smoothstep(P.staticThr, P.staticThr * 2.5, md));
        }
        // 2) changed without moving (subtitle swap, UI change): take the real frame, never blend two texts
        wt = (1.0 - smoothstep(1.0, 2.0, vlen)) * smoothstep(P.textErr, P.textErr * 1.5, f.z);
    }
    // 3) static edges (subtitle letters, minimap frame & icons), dilated 2 px
    float we = 0.0;
    if (P.protect != 0) {
        float hm = 0.0;
        int2 m = int2(sz) - 1;
        for (int dy = -2; dy <= 2; dy++)
            for (int dx = -2; dx <= 2; dx++)
                hm = max(hm, hist.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), m))).r);
        we = smoothstep(0.45, 0.6, hm);
    }

    float3 res;
    if (P.useGen == 1) {
        res = gen.read(gid).rgb;
    } else if (extrap) {
        res = nv12(BY, BC, p - v * t, false);   // continue the motion for t of the A->B step
    } else {
        float3 a = nv12(AY, AC, p - v * t, false);
        float3 b = nv12(BY, BC, p + v * (1.0 - t), false);
        float e = fabs(dot(a - b, float3(0.299, 0.587, 0.114)));
        // 3x3 max of the warp error so edges of moving objects count as unsure
        if (P.useGen == 2) {
            int2 m = int2(sz) - 1;
            for (int dy = -1; dy <= 1; dy += 2)
                for (int dx = -1; dx <= 1; dx += 2) {
                    float2 q = clamp(p + float2(dx, dy) * 2.0, float2(0.5), float2(m) + 0.5);
                    float3 a2 = nv12(AY, AC, q - v * t, false);
                    float3 b2 = nv12(BY, BC, q + v * (1.0 - t), false);
                    e = max(e, fabs(dot(a2 - b2, float3(0.299, 0.587, 0.114))));
                }
        }
        float w = smoothstep(P.errLo, P.errHi, e);
        // unsure -> Apple ML result (hybrid) or nearest real frame (flow); never a ghost
        float3 fb = (P.useGen == 2) ? gen.read(gid).rgb : (nearA ? a : b);
        res = mix(mix(a, b, t), fb, w);
    }
    float wp = max(max(ws, wt), we);
    if (wp > 0.0) res = mix(res, nearA ? nv12(AY, AC, p, false) : nv12(BY, BC, p, false), wp);
    float mask = wt > 0.5 ? 1.0 : (we > 0.5 ? 0.75 : (ws > 0.5 ? 0.5 : 0.0));
    out.write(float4(res, mask), gid);
}

// ---------- "4K look": FXAA edge smoothing, and 4K supersample downscale ----------
inline float lumaOf(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }
inline float lumAt(texture2d<float> t, float2 p) { return lumaOf(t.sample(lin, p).rgb); }

kernel void fxaa(texture2d<float> src [[texture(0)]],
                 texture2d<float, access::write> dst [[texture(1)]],
                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 p = float2(gid) + 0.5;
    float4 c = src.read(gid);
    float lM = lumaOf(c.rgb);
    float lN = lumAt(src, p + float2(0, -1)), lS = lumAt(src, p + float2(0, 1));
    float lW = lumAt(src, p + float2(-1, 0)), lE = lumAt(src, p + float2(1, 0));
    float mn = min(lM, min(min(lN, lS), min(lW, lE)));
    float mx = max(lM, max(max(lN, lS), max(lW, lE)));
    float range = mx - mn;
    if (range < max(0.0625, mx * 0.125)) { dst.write(c, gid); return; }   // not an edge: untouched
    float lNW = lumAt(src, p + float2(-1, -1)), lNE = lumAt(src, p + float2(1, -1));
    float lSW = lumAt(src, p + float2(-1, 1)),  lSE = lumAt(src, p + float2(1, 1));
    float edgeH = fabs(lNW + lNE - 2.0 * lN) + 2.0 * fabs(lW + lE - 2.0 * lM) + fabs(lSW + lSE - 2.0 * lS);
    float edgeV = fabs(lNW + lSW - 2.0 * lW) + 2.0 * fabs(lN + lS - 2.0 * lM) + fabs(lNE + lSE - 2.0 * lE);
    bool horz = edgeH >= edgeV;
    float l1 = horz ? lN : lW, l2 = horz ? lS : lE;
    float g1 = fabs(l1 - lM), g2 = fabs(l2 - lM);
    bool steep1 = g1 >= g2;
    float stepLen = steep1 ? -1.0 : 1.0;
    float lumaLocal = 0.5 * ((steep1 ? l1 : l2) + lM);
    float gradScaled = 0.25 * max(g1, g2);
    float2 off = horz ? float2(1, 0) : float2(0, 1);
    float2 pe = p + (horz ? float2(0, stepLen * 0.5) : float2(stepLen * 0.5, 0));
    float2 p1 = pe - off, p2 = pe + off;
    float e1 = lumAt(src, p1) - lumaLocal, e2 = lumAt(src, p2) - lumaLocal;
    bool d1 = fabs(e1) >= gradScaled, d2 = fabs(e2) >= gradScaled;
    for (int i = 0; i < 10 && !(d1 && d2); i++) {
        float st = i < 4 ? 1.0 : (i < 7 ? 2.0 : 4.0);
        if (!d1) { p1 -= off * st; e1 = lumAt(src, p1) - lumaLocal; d1 = fabs(e1) >= gradScaled; }
        if (!d2) { p2 += off * st; e2 = lumAt(src, p2) - lumaLocal; d2 = fabs(e2) >= gradScaled; }
    }
    float dist1 = horz ? (p.x - p1.x) : (p.y - p1.y);
    float dist2 = horz ? (p2.x - p.x) : (p2.y - p.y);
    bool dir1 = dist1 < dist2;
    float pixOff = -min(dist1, dist2) / (dist1 + dist2) + 0.5;
    bool centerSmaller = lM < lumaLocal;
    float finalOff = (((dir1 ? e1 : e2) < 0.0) != centerSmaller) ? pixOff : 0.0;
    // light sub-pixel smoothing only (keeps text crisp)
    float lAvg = (2.0 * (lN + lS + lE + lW) + lNW + lNE + lSW + lSE) / 12.0;
    float sub1 = saturate(fabs(lAvg - lM) / range);
    float sub2 = (-2.0 * sub1 + 3.0) * sub1 * sub1;
    finalOff = max(finalOff, sub2 * sub2 * 0.25);
    float2 fp = p + (horz ? float2(0, finalOff * stepLen) : float2(finalOff * stepLen, 0));
    dst.write(float4(src.sample(lin, fp).rgb, c.a), gid);
}

kernel void downFrom4K(texture2d<float> big [[texture(0)]],
                       texture2d<float> orig [[texture(1)]],
                       texture2d<float, access::write> dst [[texture(2)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    uint2 q = gid * 2;
    float3 c = (big.read(q).rgb + big.read(q + uint2(1, 0)).rgb + big.read(q + uint2(0, 1)).rgb + big.read(q + uint2(1, 1)).rgb) * 0.25;
    dst.write(float4(saturate(c), orig.read(gid).a), gid);
}

// ---------- a real frame as RGBA8 for the text reader ----------
kernel void toRGBA8(texture2d<float> src [[texture(0)]],
                    texture2d<float, access::write> dst [[texture(1)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    dst.write(float4(saturate(src.read(gid).rgb), 1.0), gid);
}

// ---------- display: 1:1 pixels + AMD CAS sharpening ----------
struct VOut { float4 pos [[position]]; };

vertex VOut fsTri(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return o;
}

struct DispP { float sharp; int enable; int showMask; float bright; float contrast; float sat; float vib; float gamma; };

fragment float4 casFrag(VOut in [[stage_in]],
                        texture2d<float> t [[texture(0)]],
                        constant DispP& P [[buffer(0)]]) {
    int2 m = int2(t.get_width(), t.get_height()) - 1;
    int2 p = clamp(int2(in.pos.xy), int2(0), m);
    float4 E = t.read(uint2(p));
    float3 e = E.rgb;
    float3 r = e;
    if (P.enable != 0) {
        float3 a = t.read(uint2(clamp(p + int2(-1, -1), int2(0), m))).rgb;
        float3 b = t.read(uint2(clamp(p + int2( 0, -1), int2(0), m))).rgb;
        float3 c = t.read(uint2(clamp(p + int2( 1, -1), int2(0), m))).rgb;
        float3 d = t.read(uint2(clamp(p + int2(-1,  0), int2(0), m))).rgb;
        float3 f = t.read(uint2(clamp(p + int2( 1,  0), int2(0), m))).rgb;
        float3 g = t.read(uint2(clamp(p + int2(-1,  1), int2(0), m))).rgb;
        float3 h = t.read(uint2(clamp(p + int2( 0,  1), int2(0), m))).rgb;
        float3 i = t.read(uint2(clamp(p + int2( 1,  1), int2(0), m))).rgb;
        float3 mn = min(min(min(d, e), min(f, b)), h);
        float3 mn2 = min(mn, min(min(a, c), min(g, i)));
        mn += mn2;
        float3 mx = max(max(max(d, e), max(f, b)), h);
        float3 mx2 = max(mx, max(max(a, c), max(g, i)));
        mx += mx2;
        float3 amp = sqrt(saturate(min(mn, 2.0 - mx) / max(mx, float3(1e-5))));
        float peak = -1.0 / mix(8.0, 5.0, saturate(P.sharp));
        float3 w = amp * peak;
        r = saturate((b * w + d * w + f * w + h * w + e) / (1.0 + 4.0 * w));
    }
    // colour filters
    r = pow(max(r, float3(0.0)), float3(1.0 / P.gamma));
    r = (r - 0.5) * P.contrast + 0.5 + P.bright;
    float luma = dot(r, float3(0.2126, 0.7152, 0.0722));
    float chroma = max(r.r, max(r.g, r.b)) - min(r.r, min(r.g, r.b));
    float s = P.sat * (1.0 + P.vib * (1.0 - saturate(chroma * 2.0)));
    r = saturate(mix(float3(luma), r, s));
    if (P.showMask != 0) {
        if (E.a > 0.875)     r = mix(r, float3(1.0, 0.0, 0.0), 0.45);  // text change -> real frame
        else if (E.a > 0.6)  r = mix(r, float3(0.0, 0.6, 1.0), 0.55);  // static edges (text, map icons)
        else if (E.a > 0.25) r = mix(r, float3(0.0, 1.0, 0.0), 0.30);  // static HUD -> real frame
    }
    return float4(r, 1.0);
}
"""#

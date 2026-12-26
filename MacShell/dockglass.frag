#version 440
// Liquid Glass for the Dock, tuned toward macOS Tahoe.
//
// Build:  qsb --qt6 -o dockglass.frag.qsb dockglass.frag
// (MacDock.qml runs this automatically and caches the result in ~/.config/macdock/. If the build fails the Dock keeps
//  using the shared liquidglass.frag, so nothing else in the shell depends on this file.)
//
// This is liquidglass.frag's refraction model (rounded-rect SDF -> convex bezel -> Snell's law -> dispersion) with the
// parts that make the Dock read as Tahoe glass reworked:
//   * edge: a crisp ~1 px specular line that is strong where the edge faces the light (top-left) and weaker on the far side,
//           a soft pooled glow just inside it, and a ~1 px dark line hugging the OUTSIDE of the edge so the glass stays
//           separated from bright wallpapers. Replaces the QML Canvas border, which repainted every frame while icons magnified.
//   * tint: adaptive - bright backdrops get more dark tint (so white icons / labels stay legible), dark backdrops get less,
//           instead of one flat tint amount.
//   * depth: the heavy dark inner edge is gone (Tahoe glass is clear, not smoked); only a faint absorption toward the edge stays.
//   * shadow: a wide ambient layer plus a tight contact layer, offset down, instead of one short 9 px falloff.
//
// Item padding (`pad`) must be >= 30 px so the ambient shadow is not clipped.

layout(location = 0) in vec2 qt_TexCoord0;
layout(location = 0) out vec4 fragColor;

layout(std140, binding = 0) uniform buf {
    mat4 qt_Matrix;
    float qt_Opacity;
    vec2 itemSize;      // whole shader item in px (glass + pad on every side)
    vec2 glassSize;     // the Dock rectangle in px
    vec2 srcSize;       // backdrop texture size in px
    vec2 srcOffset;     // where the item's top-left sits inside the backdrop texture, px
    float pad;          // item padding around the glass (room for the drop shadow)
    float radius;       // corner radius, px
    float bezel;        // width of the refracting rim, px
    float thickness;    // how far the rim shifts the backdrop, px
    float dispersion;   // chromatic split (0 = none)
    float blurPx;       // residual backdrop smoothing, px
    float tintMix;      // 0..1 base amount of flat tint (adapted to the backdrop below)
    float saturation;   // backdrop saturation boost
    float dark;         // 0 = light mode, 1 = dark mode
    float debug;        // 1 = show the raw backdrop texture (magenta = texture is empty)
    float rim;          // specular edge highlight strength
    float grain;        // fine noise amplitude over the whole glass
    float magnify;      // vertical lens magnification of the whole slab
    float shadowAmt;    // drop-shadow strength (1 = default, 0 = none)
    vec4 edgeTint;      // rgb = wallpaper's dominant colour (leans the edge light toward it), a = how strongly
};

layout(binding = 1) uniform sampler2D src;

const int   TAPS   = 24;

// Same natural blur as liquidglass.frag: every tap reads a pre-blurred mip level sized to the gap between taps, Gaussian
// weights, and a per-pixel rotated pattern so leftover gaps turn into grain rather than ghost copies.
// Needs `mipmap: true` on the ShaderEffectSource.
vec3 backdropLod(vec2 pItem, float lod)
{
    vec2 uv = (pItem + srcOffset) / srcSize;
    return textureLod(src, clamp(uv, vec2(0.001), vec2(0.999)), lod).rgb;
}

float ign(vec2 p)
{
    return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
}

// The 24 taps, worked out once instead of per pixel: T(x, y, weight), with r = sqrt((i + 0.5) / TAPS), angle = (i + 0.5) * golden angle
// (2.39996323), (x, y) = r * (cos, sin) and weight = exp(-2.2 * r * r). GLASS_WSUM is the sum of the weights.
#define GLASS_TAPS(T) \
    T(+0.0523043, +0.1345273, 0.9552011) T(-0.2241957, -0.1106177, 0.8715343) \
    T(+0.3098853, -0.0902095, 0.7951960) T(-0.1982646, +0.3263809, 0.7255442) \
    T(-0.0842176, -0.4247439, 0.6619932) T(+0.3858449, +0.2833556, 0.6040087) \
    T(-0.5173730, +0.0562004, 0.5511031) T(+0.3690125, -0.4199164, 0.5028316) \
    T(+0.0122971, +0.5949920, 0.4587882) T(-0.4344820, -0.4550371, 0.4186026) \
    T(+0.6599594, +0.0441992, 0.3819368) T(-0.5405251, +0.4324341, 0.3484827) \
    T(+0.1109936, -0.7131015, 0.3179588) T(+0.4155362, +0.6243634, 0.2901086) \
    T(-0.7546418, -0.1862320, 0.2646978) T(+0.7053809, -0.3850599, 0.2415127) \
    T(-0.2682784, +0.7845551, 0.2203584) T(-0.3420560, -0.7824093, 0.2010570) \
    T(+0.8027281, +0.3556135, 0.1834463) T(-0.8543139, +0.2874852, 0.1673781) \
    T(+0.4467845, -0.8090428, 0.1527173) T(+0.2222866, +0.9200120, 0.1393407) \
    T(-0.8034231, -0.5403807, 0.1271357) T(+0.9784863, -0.1474152, 0.1159998)
#define GLASS_WSUM 9.6969338
vec3 blurredDisp(vec2 pItem, vec2 disp, float disperse, float rad)
{
    float R   = max(rad, 0.5) * 1.5;                       // Gaussian reaches further than a flat disk
    float gap = R * sqrt(3.14159265 / float(TAPS));        // spacing between neighbouring taps, px
    float lod = clamp(log2(max(gap, 1.0)) + 0.35, 0.0, 6.0);
    float rot = ign(gl_FragCoord.xy) * 6.2831853;
    // the whole disk is turned by `rot`, so one sin / cos per pixel is enough
    vec2  u = vec2(cos(rot), sin(rot)) * R, v = vec2(-u.y, u.x);
    vec3  acc = vec3(0.0);
    if (disp == vec2(0.0)) {
        // flat part of the pane: nothing is refracted, the three colours fall on the same texel, so one read per tap does
        #define GLASS_TAP1(x, y, w) acc += backdropLod(pItem + u * (x) + v * (y), lod) * (w);
        GLASS_TAPS(GLASS_TAP1)
    } else {
        vec2 pR = pItem + disp * (1.0 + disperse), pG = pItem + disp, pB = pItem + disp * (1.0 - disperse), o;
        #define GLASS_TAP3(x, y, w) o = u * (x) + v * (y); acc += vec3(backdropLod(pR + o, lod).r, backdropLod(pG + o, lod).g, backdropLod(pB + o, lod).b) * (w);
        GLASS_TAPS(GLASS_TAP3)
    }
    return acc / GLASS_WSUM;
}

float hash12(vec2 p)
{
    vec3 p3 = fract(vec3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

float roundBox(vec2 q, vec2 hs, float r)
{
    vec2 d = abs(q) - (hs - r);
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
}

void main()
{
    vec2 p  = qt_TexCoord0 * itemSize;
    vec2 hs = glassSize * 0.5;
    vec2 q  = p - vec2(pad) - hs;
    float r = min(radius, min(hs.x, hs.y));

    float sd  = roundBox(q, hs, r);               // < 0 inside the glass
    float cov = clamp(0.5 - sd, 0.0, 1.0);        // anti-aliased coverage

    if (debug > 0.5) {
        vec4 s = texture(src, clamp((p + srcOffset) / srcSize, vec2(0.001), vec2(0.999)));
        fragColor = (s.a < 0.01 ? vec4(1.0, 0.0, 1.0, 1.0) : vec4(s.rgb / max(s.a, 1e-3), 1.0)) * cov * qt_Opacity;
        return;
    }

    // ── outside the glass: nothing at all (no shadow, no dark outline) ──
    if (cov <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }

    // ── distance to edge + outward edge direction ──
    float t = max(-sd, 0.0);
    vec2 d2 = abs(q) - (hs - r);
    vec2 sg = vec2(q.x >= 0.0 ? 1.0 : -1.0, q.y >= 0.0 ? 1.0 : -1.0);
    vec2 m  = max(d2, 0.0);
    vec2 g  = (length(m) > 1e-4) ? normalize(m) * sg
                                 : ((d2.x > d2.y) ? vec2(sg.x, 0.0) : vec2(0.0, sg.y));

    // ── convex squircle bezel -> surface normal ──
    float bz   = max(bezel, 1.0) * 1.45;
    float u    = clamp(t / bz, 0.0, 1.0);
    float om   = 1.0 - u;
    float om4  = om * om * om * om;
    float slope = (om * om * om) / pow(max(1.0 - om4, 1e-3), 0.75);
    slope = min(slope, 7.0);
    vec3 n = normalize(vec3(g * slope, 1.0));

    // ── refraction: glass n~1.5, ray enters straight down ──
    vec3 rd   = refract(vec3(0.0, 0.0, -1.0), n, 1.0 / 1.5);
    vec2 disp = rd.xy / max(-rd.z, 0.2) * thickness * 1.35;

    vec2 ps = vec2(p.x, (p.y - pad - hs.y) * (1.0 - magnify * 1.5) + pad + hs.y);
    float rad = blurPx * mix(0.45, 1.0, smoothstep(0.0, bz, t));

    vec3 col = blurredDisp(ps, disp, dispersion * 0.6, rad);

    // ── colour: vibrancy, then an ADAPTIVE tint ──
    float l = dot(col, vec3(0.2126, 0.7152, 0.0722));
    col = mix(vec3(l), col, saturation);
    vec3 behind = col;                                            // the colour right behind this pixel, kept for the border below
    float lw    = smoothstep(0.30, 0.80, l);
    float adapt = mix(0.78, 1.28, mix(1.0 - lw, lw, dark));       // more tint where the backdrop would fight the icons
    vec3 tintC  = mix(vec3(1.0), vec3(0.09, 0.09, 0.10), dark);
    col = mix(col, tintC, clamp(tintMix * adapt, 0.0, 1.0));
    col += mix(0.055, 0.020, dark);

    // ── depth: soft light from above, faint absorption toward the edge (clear glass, not smoked) ──
    float ty = clamp((q.y + hs.y) / glassSize.y, 0.0, 1.0);
    col += (1.0 - ty) * mix(0.040, 0.034, dark);

    // ── edge light, measured from the real macOS Dock ──
    // a thin bright line along the top (+18%) and bottom (+30%) that fades out around the corners, only a whisper on the straight
    // sides (+2.5%), and a short glow just inside the top / bottom edge. All of it scales from the glass's own colour (which is the
    // blurred wallpaper behind the Dock), so the border takes the colour of what is behind it. The dark hairline on the sides is
    // drawn by the QML Canvas around the Dock (the shader draws nothing outside the glass).
    vec3 rimCol = clamp(col * 1.2, 0.0, 1.0);
    float rs    = clamp(rim * 11.111111, 0.0, 3.0);                 // 1.0 at the default glass rim (0.45 * 0.20)
    float aY    = pow(abs(g.y), 1.5);                               // 0 on the sides, 1 on the top / bottom
    float wT    = smoothstep(-0.3, 0.3, -g.y);                      // 1 on the top, 0 on the bottom
    float lineA = 0.025 + aY * mix(0.275, 0.155, wT);
    float poolA = aY * mix(0.10, 0.055, wT);
    float kk    = (t - 0.7) / 0.55;
    float fE    = (lineA * exp(-(kk * kk)) + poolA * exp(-t / mix(3.0, 4.5, wT))) * rs;
    col = col * (1.0 + fE) + vec3(fE * 0.10);

    // fine triangular-distribution grain, same on every channel so it reads as texture, not colour noise
    float gn = hash12(gl_FragCoord.xy) + hash12(gl_FragCoord.xy * 1.7 + 17.0) - 1.0;
    col += gn * grain;

    col = clamp(col, 0.0, 1.0);

    // premultiplied: the glass over its own outer line / shadow (they only differ from zero in the 1 px anti-aliased band)
    fragColor = vec4(col * cov, cov) * qt_Opacity;
}

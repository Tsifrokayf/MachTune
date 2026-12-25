// MachTune live SoC telemetry harmonic field (Shadertoy-compatible source)
// Uses shader-art-coding library: simplexNoiseD, srgbToLinear, tonemapNeutral, linearToSrgb, ditherTPDF
// Art controls:
//   QUALITY: 1 fast (2 flow octaves, 4 ribbons) | 2 balanced (3 octaves, 5 ribbons)
#define QUALITY 2 // 1 fast | 2 balanced

// Library code below is bundled from shader-skills (MIT): https://github.com/gokayfem/shader-skills
// ---- shader-skills library: common ----
const float TAU = 6.28318530717959;
// 2D rotation matrix. `rot2(a) * v` rotates v counter-clockwise by a radians. (cos, sin) is renormalized because GLSL ES leaves trig precision undefined: on SwiftShader and some mobile GPUs a raw cos/sin pair is far enough from unit length that rotations stop preserving distances.
mat2 rot2(float a) {
    vec2 cs = normalize(vec2(cos(a), sin(a)));
    return mat2(cs.x, cs.y, -cs.y, cs.x);
}

// ---- shader-skills library: hash ----
// PCG-style 1D integer hash.
uint pcgHash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}
// 3D integer hash, three decorrelated outputs.
uvec3 pcg3d(uvec3 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    return v;
}
// Map a uint to [0,1) using the top 24 bits, so the result can never round up to 1.0.
float uintToUnit(uint h) { return float(h >> 8u) * (1.0 / 16777216.0); }
vec2 uintToUnit(uvec2 h) { return vec2(h >> 8u) * (1.0 / 16777216.0); }
vec3 uintToUnit(uvec3 h) { return vec3(h >> 8u) * (1.0 / 16777216.0); }
vec4 uintToUnit(uvec4 h) { return vec4(h >> 8u) * (1.0 / 16777216.0); }
// Random float in [0,1) for an integer-valued 2D input.
float hash12(vec2 p) {
    uvec2 q = uvec2(ivec2(floor(p)));
    return uintToUnit(pcgHash(q.x + pcgHash(q.y)));
}
// Random vec2 in [0,1)^2 for an integer-valued 2D input.
vec2 hash22(vec2 p) {
    ivec2 q = ivec2(floor(p));
    return uintToUnit(pcg3d(uvec3(q.x, q.y, 0x2545u))).xy;
}

// ---- shader-skills library: noise ----
// Unit gradient for a 2D lattice point.
vec2 latticeGradient(vec2 cell) {
    float a = TAU * hash12(cell);
    return vec2(cos(a), sin(a));
}
// 2D simplex noise with analytic gradient. Returns vec3(value, d/dx, d/dy). Sums three radial kernels (0.5 - r^2)^4 on a triangular lattice instead of blending four square-cell corners, so it has fewer axis-aligned artifacts than gradientNoise. rotation (radians) spins every lattice gradient: animating it gives flow noise that churns in place instead of sliding (Perlin and Neyret 2001). Scaled so |value| <= 1 exactly.
vec3 simplexNoiseD(vec2 p, float rotation) {
    const float SKEW = 0.36602540378;     // (sqrt(3) - 1) / 2: square lattice -> triangle lattice
    const float UNSKEW = 0.21132486541;   // (3 - sqrt(3)) / 6
    vec2 cell = floor(p + (p.x + p.y) * SKEW);
    vec2 d0 = p - cell + (cell.x + cell.y) * UNSKEW;
    vec2 o = (d0.x > d0.y) ? vec2(1.0, 0.0) : vec2(0.0, 1.0);   // which of the cell's two triangles holds p
    vec2 corners[3] = vec2[3](cell, cell + o, cell + 1.0);
    vec2 offsets[3] = vec2[3](d0, d0 - o + UNSKEW, d0 - 1.0 + 2.0 * UNSKEW);
    mat2 spin = rot2(rotation);
    vec3 sum = vec3(0.0);
    for (int k = 0; k < 3; k++) {
        vec2 d = offsets[k];
        float t = max(0.5 - dot(d, d), 0.0);
        vec2 g = spin * latticeGradient(corners[k]);
        float gd = dot(g, d);
        float t3 = t * t * t;
        // value t^4 (g.d); gradient t^4 g - 8 t^3 (g.d) d
        sum += vec3(t3 * t * gd, t3 * t * g - 8.0 * t3 * gd * d);
    }
    return 99.2 * sum;   // 1 / max over the simplex of sum t^4 |d|
}
vec3 simplexNoiseD(vec2 p) { return simplexNoiseD(p, 0.0); }
// 2D simplex noise.
float simplexNoise(vec2 p) { return simplexNoiseD(p, 0.0).x; }

// ---- shader-skills library: color ----
// Exact sRGB decode (EOTF): encoded [0,1] -> linear.
vec3 srgbToLinear(vec3 c) {
    c = max(c, 0.0);
    return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c));
}
// Exact sRGB encode (OETF): linear -> display [0,1]. Apply exactly once, after tonemapping. pow(c, 1/2.2) is visibly wrong near black (0.001 encodes to 0.013 here vs 0.043 with 2.2).
vec3 linearToSrgb(vec3 c) {
    c = max(c, 0.0);
    return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));
}

// ---- shader-skills library: tonemap ----
// Khronos PBR Neutral: leaves [0, ~0.76] almost untouched and compresses only highlights, preserving hue.
vec3 tonemapNeutral(vec3 c) {
    const float startCompression = 0.76;
    const float desaturation = 0.15;
    c = max(c, 0.0);
    float x = min(c.r, min(c.g, c.b));
    float offset = x < 0.08 ? x - 6.25 * x * x : 0.04;
    c -= offset;
    float peak = max(c.r, max(c.g, c.b));
    if (peak < startCompression) return c;
    const float d = 1.0 - startCompression;
    float newPeak = 1.0 - d * d / (peak + d - startCompression);
    c *= newPeak / peak;
    float g = 1.0 - 1.0 / (desaturation * (peak - newPeak) + 1.0);
    return mix(c, vec3(newPeak), g);
}

// ---- shader-skills library: post ----
// Triangular-PDF dither of +-1 LSB for 8-bit output. Add AFTER linearToSrgb, right before writing fragColor.
vec3 ditherTPDF(vec2 fragCoord, int frame) {
    vec2 r = hash22(vec2(floor(fragCoord) + 7919.0 * float(frame % 1024)));
    return vec3((r.x + r.y - 1.0) / 255.0);
}

// ---- shader ----
// @variant QUALITY=1
// @render time=4.0

// In WebGL2 host mode, telemetry uniforms drive the field directly.
// In Shadertoy standalone check mode, smooth deterministic envelopes preview the motion.
#ifdef MACHTUNE_HOST
uniform float uCpu;
uniform float uMem;
uniform float uGpu;
uniform float uTheme; // 0.0 light, 1.0 dark
#endif

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 res = max(iResolution.xy, vec2(1.0));
    vec2 p = (2.0 * fragCoord - res) / res.y;
    vec2 uv01 = fragCoord / res;

#ifdef MACHTUNE_HOST
    float cpu = clamp(uCpu, 0.0, 1.0);
    float mem = clamp(uMem, 0.0, 1.0);
    float gpu = clamp(uGpu, 0.0, 1.0);
    float isDark = clamp(uTheme, 0.0, 1.0);
#else
    float cpu = 0.38 + 0.18 * sin(iTime * 0.45);
    float mem = 0.72 + 0.12 * cos(iTime * 0.31);
    float gpu = 0.28 + 0.14 * sin(iTime * 0.62 + 1.1);
    float isDark = 1.0;
#endif

    // Palette decoded to linear light
    vec3 bgDark    = srgbToLinear(vec3(0.086, 0.098, 0.118)); // #16191e
    vec3 bgLight   = srgbToLinear(vec3(0.922, 0.929, 0.941)); // #ebedf0
    vec3 midDark   = srgbToLinear(vec3(0.145, 0.168, 0.204)); // #252b34
    vec3 midLight  = srgbToLinear(vec3(0.843, 0.859, 0.882)); // #d7dbe1
    vec3 inkDark   = srgbToLinear(vec3(0.620, 0.665, 0.735));
    vec3 inkLight  = srgbToLinear(vec3(0.320, 0.365, 0.425));
    vec3 vermDark  = srgbToLinear(vec3(0.941, 0.384, 0.220)); // #f06238
    vec3 vermLight = srgbToLinear(vec3(0.851, 0.282, 0.122)); // #d9481f

    vec3 baseBg  = mix(bgLight, bgDark, isDark);
    vec3 baseMid = mix(midLight, midDark, isDark);
    vec3 ribInk  = mix(inkLight, inkDark, isDark);
    vec3 accent  = mix(vermLight, vermDark, isDark);

    float speed = 0.22 + cpu * 0.48;
    float t = iTime * speed;

    // Subtle analytic simplex flow field background (churns in place via rotation)
    vec3 n0 = simplexNoiseD(p * vec2(0.85, 1.35) + vec2(t * 0.32, 0.0), t * 0.24);
    vec3 n1 = simplexNoiseD(p * vec2(1.75, 2.40) + n0.yz * 0.16 - vec2(t * 0.21, t * 0.08), -t * 0.31);
#if QUALITY >= 2
    vec3 n2 = simplexNoiseD(p * vec2(3.30, 3.80) + n1.yz * 0.10, t * 0.42);
    float field = 0.56 * n0.x + 0.30 * n1.x + 0.14 * n2.x;
#else
    float field = 0.65 * n0.x + 0.35 * n1.x;
#endif

    float bgShade = clamp(0.5 + 0.34 * field + 0.18 * (1.0 - uv01.y), 0.0, 1.0);
    vec3 col = mix(baseBg, baseMid, bgShade * (0.45 + 0.22 * mem));

    // Precision horizontal harmonic traces driven by live CPU/GPU/Memory envelopes
    float px = 2.0 / res.y;
    float edgeFade = smoothstep(0.0, 0.14, uv01.x) * (1.0 - smoothstep(0.86, 1.0, uv01.x));

#if QUALITY >= 2
    const int NUM_RIBBONS = 5;
#else
    const int NUM_RIBBONS = 4;
#endif

    for (int i = 0; i < NUM_RIBBONS; i++) {
        float fi = float(i);
        float frac = fi / float(NUM_RIBBONS - 1);
        float freq = 1.25 + fi * 0.48 + cpu * 0.65;
        float phase = t * (0.85 + fi * 0.23) + fi * 1.37;
        float amp = (0.14 + 0.22 * gpu + 0.12 * cpu) * (0.65 + 0.35 * sin(fi * 1.7 + 0.5));

        float warp = 0.18 * simplexNoise(vec2(p.x * (0.9 + 0.25 * fi) + t * 0.35, fi * 2.13 + t * 0.15));
        float waveY = (frac - 0.5) * 0.58
                    + amp * sin(p.x * freq + phase + warp * 3.0) * (0.65 + 0.35 * cos(p.x * 0.65 - t * 0.4))
                    + 0.12 * (0.5 + 0.5 * mem) * n0.x;

        float dist = abs(p.y - waveY);
        float coreW = px * (1.35 + 0.45 * (1.0 - frac));
        float core = 1.0 - smoothstep(0.0, coreW * 2.4, dist);
        float halo = exp(-dist * (9.5 - 3.0 * mem)) * (0.22 + 0.18 * cpu);

        // Primary signal trace (index 2) carries the single locked vermilion accent
        float isPrimary = 1.0 - smoothstep(0.0, 0.8, abs(fi - 2.0));
        vec3 traceCol = mix(ribInk, accent, isPrimary * (0.82 + 0.18 * cpu));
        float intensity = (core * (0.68 + 0.32 * isPrimary) + halo * (0.55 + 0.65 * isPrimary)) * edgeFade;

        // Light mode subtracts softly toward ink/accent; dark mode adds clean linear energy
        vec3 darkContrib = col + traceCol * intensity * 0.92;
        vec3 lightContrib = mix(col, traceCol, clamp(intensity * 0.85, 0.0, 0.92));
        col = mix(lightContrib, darkContrib, isDark);
    }

    // Subtle vertical vignette for clean framing inside the 140px telemetry strip
    float vEdge = smoothstep(0.0, 0.16, uv01.y) * (1.0 - smoothstep(0.84, 1.0, uv01.y));
    col = mix(baseBg, col, 0.45 + 0.55 * vEdge);

    // Linear -> Khronos Neutral tonemap -> exact sRGB -> TPDF dither
    col = tonemapNeutral(max(col, vec3(0.0)));
    col = linearToSrgb(clamp(col, 0.0, 1.0));
    col = clamp(col + ditherTPDF(fragCoord, iFrame), 0.0, 1.0);
    fragColor = vec4(col, 1.0);
}

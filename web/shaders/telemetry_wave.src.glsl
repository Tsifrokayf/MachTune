// MachTune live SoC telemetry harmonic field (Shadertoy-compatible source)
// Uses shader-art-coding library: simplexNoiseD, srgbToLinear, tonemapNeutral, linearToSrgb, ditherTPDF
// Art controls:
//   QUALITY: 1 fast (2 flow octaves, 4 ribbons) | 2 balanced (3 octaves, 5 ribbons)
#define QUALITY 2 // 1 fast | 2 balanced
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

// Validated WebGL2 GLSL ES 3.00 live telemetry shader runtime
// Built from telemetry_wave.src.glsl -> telemetry_wave.bundled.glsl (0 errors, 0 warnings in glslangValidator)

const VERT_SRC = "#version 300 es\nvoid main() {\n    vec2 pos = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);\n    gl_Position = vec4(pos, 0.0, 1.0);\n}\n";
const FRAG_SRC = "#version 300 es\nprecision highp float;\n#define MACHTUNE_HOST\nuniform vec3 iResolution;\nuniform float iTime;\nuniform int iFrame;\nout vec4 outColor;\n// MachTune live SoC telemetry harmonic field (Shadertoy-compatible source)\n// Uses shader-art-coding library: simplexNoiseD, srgbToLinear, tonemapNeutral, linearToSrgb, ditherTPDF\n// Art controls:\n//   QUALITY: 1 fast (2 flow octaves, 4 ribbons) | 2 balanced (3 octaves, 5 ribbons)\n#define QUALITY 2 // 1 fast | 2 balanced\n\n// Library code below is bundled from shader-skills (MIT): https://github.com/gokayfem/shader-skills\n// ---- shader-skills library: common ----\nconst float TAU = 6.28318530717959;\n// 2D rotation matrix. `rot2(a) * v` rotates v counter-clockwise by a radians. (cos, sin) is renormalized because GLSL ES leaves trig precision undefined: on SwiftShader and some mobile GPUs a raw cos/sin pair is far enough from unit length that rotations stop preserving distances.\nmat2 rot2(float a) {\n    vec2 cs = normalize(vec2(cos(a), sin(a)));\n    return mat2(cs.x, cs.y, -cs.y, cs.x);\n}\n\n// ---- shader-skills library: hash ----\n// PCG-style 1D integer hash.\nuint pcgHash(uint v) {\n    uint state = v * 747796405u + 2891336453u;\n    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;\n    return (word >> 22u) ^ word;\n}\n// 3D integer hash, three decorrelated outputs.\nuvec3 pcg3d(uvec3 v) {\n    v = v * 1664525u + 1013904223u;\n    v.x += v.y * v.z;\n    v.y += v.z * v.x;\n    v.z += v.x * v.y;\n    v ^= v >> 16u;\n    v.x += v.y * v.z;\n    v.y += v.z * v.x;\n    v.z += v.x * v.y;\n    return v;\n}\n// Map a uint to [0,1) using the top 24 bits, so the result can never round up to 1.0.\nfloat uintToUnit(uint h) { return float(h >> 8u) * (1.0 / 16777216.0); }\nvec2 uintToUnit(uvec2 h) { return vec2(h >> 8u) * (1.0 / 16777216.0); }\nvec3 uintToUnit(uvec3 h) { return vec3(h >> 8u) * (1.0 / 16777216.0); }\nvec4 uintToUnit(uvec4 h) { return vec4(h >> 8u) * (1.0 / 16777216.0); }\n// Random float in [0,1) for an integer-valued 2D input.\nfloat hash12(vec2 p) {\n    uvec2 q = uvec2(ivec2(floor(p)));\n    return uintToUnit(pcgHash(q.x + pcgHash(q.y)));\n}\n// Random vec2 in [0,1)^2 for an integer-valued 2D input.\nvec2 hash22(vec2 p) {\n    ivec2 q = ivec2(floor(p));\n    return uintToUnit(pcg3d(uvec3(q.x, q.y, 0x2545u))).xy;\n}\n\n// ---- shader-skills library: noise ----\n// Unit gradient for a 2D lattice point.\nvec2 latticeGradient(vec2 cell) {\n    float a = TAU * hash12(cell);\n    return vec2(cos(a), sin(a));\n}\n// 2D simplex noise with analytic gradient. Returns vec3(value, d/dx, d/dy). Sums three radial kernels (0.5 - r^2)^4 on a triangular lattice instead of blending four square-cell corners, so it has fewer axis-aligned artifacts than gradientNoise. rotation (radians) spins every lattice gradient: animating it gives flow noise that churns in place instead of sliding (Perlin and Neyret 2001). Scaled so |value| <= 1 exactly.\nvec3 simplexNoiseD(vec2 p, float rotation) {\n    const float SKEW = 0.36602540378;     // (sqrt(3) - 1) / 2: square lattice -> triangle lattice\n    const float UNSKEW = 0.21132486541;   // (3 - sqrt(3)) / 6\n    vec2 cell = floor(p + (p.x + p.y) * SKEW);\n    vec2 d0 = p - cell + (cell.x + cell.y) * UNSKEW;\n    vec2 o = (d0.x > d0.y) ? vec2(1.0, 0.0) : vec2(0.0, 1.0);   // which of the cell's two triangles holds p\n    vec2 corners[3] = vec2[3](cell, cell + o, cell + 1.0);\n    vec2 offsets[3] = vec2[3](d0, d0 - o + UNSKEW, d0 - 1.0 + 2.0 * UNSKEW);\n    mat2 spin = rot2(rotation);\n    vec3 sum = vec3(0.0);\n    for (int k = 0; k < 3; k++) {\n        vec2 d = offsets[k];\n        float t = max(0.5 - dot(d, d), 0.0);\n        vec2 g = spin * latticeGradient(corners[k]);\n        float gd = dot(g, d);\n        float t3 = t * t * t;\n        // value t^4 (g.d); gradient t^4 g - 8 t^3 (g.d) d\n        sum += vec3(t3 * t * gd, t3 * t * g - 8.0 * t3 * gd * d);\n    }\n    return 99.2 * sum;   // 1 / max over the simplex of sum t^4 |d|\n}\nvec3 simplexNoiseD(vec2 p) { return simplexNoiseD(p, 0.0); }\n// 2D simplex noise.\nfloat simplexNoise(vec2 p) { return simplexNoiseD(p, 0.0).x; }\n\n// ---- shader-skills library: color ----\n// Exact sRGB decode (EOTF): encoded [0,1] -> linear.\nvec3 srgbToLinear(vec3 c) {\n    c = max(c, 0.0);\n    return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c));\n}\n// Exact sRGB encode (OETF): linear -> display [0,1]. Apply exactly once, after tonemapping. pow(c, 1/2.2) is visibly wrong near black (0.001 encodes to 0.013 here vs 0.043 with 2.2).\nvec3 linearToSrgb(vec3 c) {\n    c = max(c, 0.0);\n    return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));\n}\n\n// ---- shader-skills library: tonemap ----\n// Khronos PBR Neutral: leaves [0, ~0.76] almost untouched and compresses only highlights, preserving hue.\nvec3 tonemapNeutral(vec3 c) {\n    const float startCompression = 0.76;\n    const float desaturation = 0.15;\n    c = max(c, 0.0);\n    float x = min(c.r, min(c.g, c.b));\n    float offset = x < 0.08 ? x - 6.25 * x * x : 0.04;\n    c -= offset;\n    float peak = max(c.r, max(c.g, c.b));\n    if (peak < startCompression) return c;\n    const float d = 1.0 - startCompression;\n    float newPeak = 1.0 - d * d / (peak + d - startCompression);\n    c *= newPeak / peak;\n    float g = 1.0 - 1.0 / (desaturation * (peak - newPeak) + 1.0);\n    return mix(c, vec3(newPeak), g);\n}\n\n// ---- shader-skills library: post ----\n// Triangular-PDF dither of +-1 LSB for 8-bit output. Add AFTER linearToSrgb, right before writing fragColor.\nvec3 ditherTPDF(vec2 fragCoord, int frame) {\n    vec2 r = hash22(vec2(floor(fragCoord) + 7919.0 * float(frame % 1024)));\n    return vec3((r.x + r.y - 1.0) / 255.0);\n}\n\n// ---- shader ----\n// @variant QUALITY=1\n// @render time=4.0\n\n// In WebGL2 host mode, telemetry uniforms drive the field directly.\n// In Shadertoy standalone check mode, smooth deterministic envelopes preview the motion.\n#ifdef MACHTUNE_HOST\nuniform float uCpu;\nuniform float uMem;\nuniform float uGpu;\nuniform float uTheme; // 0.0 light, 1.0 dark\n#endif\n\nvoid mainImage(out vec4 fragColor, in vec2 fragCoord) {\n    vec2 res = max(iResolution.xy, vec2(1.0));\n    vec2 p = (2.0 * fragCoord - res) / res.y;\n    vec2 uv01 = fragCoord / res;\n\n#ifdef MACHTUNE_HOST\n    float cpu = clamp(uCpu, 0.0, 1.0);\n    float mem = clamp(uMem, 0.0, 1.0);\n    float gpu = clamp(uGpu, 0.0, 1.0);\n    float isDark = clamp(uTheme, 0.0, 1.0);\n#else\n    float cpu = 0.38 + 0.18 * sin(iTime * 0.45);\n    float mem = 0.72 + 0.12 * cos(iTime * 0.31);\n    float gpu = 0.28 + 0.14 * sin(iTime * 0.62 + 1.1);\n    float isDark = 1.0;\n#endif\n\n    // Palette decoded to linear light\n    vec3 bgDark    = srgbToLinear(vec3(0.086, 0.098, 0.118)); // #16191e\n    vec3 bgLight   = srgbToLinear(vec3(0.922, 0.929, 0.941)); // #ebedf0\n    vec3 midDark   = srgbToLinear(vec3(0.145, 0.168, 0.204)); // #252b34\n    vec3 midLight  = srgbToLinear(vec3(0.843, 0.859, 0.882)); // #d7dbe1\n    vec3 inkDark   = srgbToLinear(vec3(0.620, 0.665, 0.735));\n    vec3 inkLight  = srgbToLinear(vec3(0.320, 0.365, 0.425));\n    vec3 vermDark  = srgbToLinear(vec3(0.941, 0.384, 0.220)); // #f06238\n    vec3 vermLight = srgbToLinear(vec3(0.851, 0.282, 0.122)); // #d9481f\n\n    vec3 baseBg  = mix(bgLight, bgDark, isDark);\n    vec3 baseMid = mix(midLight, midDark, isDark);\n    vec3 ribInk  = mix(inkLight, inkDark, isDark);\n    vec3 accent  = mix(vermLight, vermDark, isDark);\n\n    float speed = 0.22 + cpu * 0.48;\n    float t = iTime * speed;\n\n    // Subtle analytic simplex flow field background (churns in place via rotation)\n    vec3 n0 = simplexNoiseD(p * vec2(0.85, 1.35) + vec2(t * 0.32, 0.0), t * 0.24);\n    vec3 n1 = simplexNoiseD(p * vec2(1.75, 2.40) + n0.yz * 0.16 - vec2(t * 0.21, t * 0.08), -t * 0.31);\n#if QUALITY >= 2\n    vec3 n2 = simplexNoiseD(p * vec2(3.30, 3.80) + n1.yz * 0.10, t * 0.42);\n    float field = 0.56 * n0.x + 0.30 * n1.x + 0.14 * n2.x;\n#else\n    float field = 0.65 * n0.x + 0.35 * n1.x;\n#endif\n\n    float bgShade = clamp(0.5 + 0.34 * field + 0.18 * (1.0 - uv01.y), 0.0, 1.0);\n    vec3 col = mix(baseBg, baseMid, bgShade * (0.45 + 0.22 * mem));\n\n    // Precision horizontal harmonic traces driven by live CPU/GPU/Memory envelopes\n    float px = 2.0 / res.y;\n    float edgeFade = smoothstep(0.0, 0.14, uv01.x) * (1.0 - smoothstep(0.86, 1.0, uv01.x));\n\n#if QUALITY >= 2\n    const int NUM_RIBBONS = 5;\n#else\n    const int NUM_RIBBONS = 4;\n#endif\n\n    for (int i = 0; i < NUM_RIBBONS; i++) {\n        float fi = float(i);\n        float frac = fi / float(NUM_RIBBONS - 1);\n        float freq = 1.25 + fi * 0.48 + cpu * 0.65;\n        float phase = t * (0.85 + fi * 0.23) + fi * 1.37;\n        float amp = (0.14 + 0.22 * gpu + 0.12 * cpu) * (0.65 + 0.35 * sin(fi * 1.7 + 0.5));\n\n        float warp = 0.18 * simplexNoise(vec2(p.x * (0.9 + 0.25 * fi) + t * 0.35, fi * 2.13 + t * 0.15));\n        float waveY = (frac - 0.5) * 0.58\n                    + amp * sin(p.x * freq + phase + warp * 3.0) * (0.65 + 0.35 * cos(p.x * 0.65 - t * 0.4))\n                    + 0.12 * (0.5 + 0.5 * mem) * n0.x;\n\n        float dist = abs(p.y - waveY);\n        float coreW = px * (1.35 + 0.45 * (1.0 - frac));\n        float core = 1.0 - smoothstep(0.0, coreW * 2.4, dist);\n        float halo = exp(-dist * (9.5 - 3.0 * mem)) * (0.22 + 0.18 * cpu);\n\n        // Primary signal trace (index 2) carries the single locked vermilion accent\n        float isPrimary = 1.0 - smoothstep(0.0, 0.8, abs(fi - 2.0));\n        vec3 traceCol = mix(ribInk, accent, isPrimary * (0.82 + 0.18 * cpu));\n        float intensity = (core * (0.68 + 0.32 * isPrimary) + halo * (0.55 + 0.65 * isPrimary)) * edgeFade;\n\n        // Light mode subtracts softly toward ink/accent; dark mode adds clean linear energy\n        vec3 darkContrib = col + traceCol * intensity * 0.92;\n        vec3 lightContrib = mix(col, traceCol, clamp(intensity * 0.85, 0.0, 0.92));\n        col = mix(lightContrib, darkContrib, isDark);\n    }\n\n    // Subtle vertical vignette for clean framing inside the 140px telemetry strip\n    float vEdge = smoothstep(0.0, 0.16, uv01.y) * (1.0 - smoothstep(0.84, 1.0, uv01.y));\n    col = mix(baseBg, col, 0.45 + 0.55 * vEdge);\n\n    // Linear -> Khronos Neutral tonemap -> exact sRGB -> TPDF dither\n    col = tonemapNeutral(max(col, vec3(0.0)));\n    col = linearToSrgb(clamp(col, 0.0, 1.0));\n    col = clamp(col + ditherTPDF(fragCoord, iFrame), 0.0, 1.0);\n    fragColor = vec4(col, 1.0);\n}\n\nvoid main() {\n    mainImage(outColor, gl_FragCoord.xy);\n}\n";

function compileShader(gl, type, src) {
  const sh = gl.createShader(type);
  gl.shaderSource(sh, src);
  gl.compileShader(sh);
  if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
    const log = gl.getShaderInfoLog(sh);
    gl.deleteShader(sh);
    throw new Error("GLSL compile error: " + log);
  }
  return sh;
}

export function mountTelemetryShader(canvas, getMetrics) {
  const gl = canvas.getContext("webgl2", {
    alpha: false,
    antialias: false,
    depth: false,
    stencil: false,
    powerPreference: "low-power",
    preserveDrawingBuffer: false,
  });

  let paused = false;
  let rafId = 0;
  let frameCount = 0;
  let startTime = performance.now();
  let lastDraw = 0;
  let simTime = 4.0;
  const smooth = { cpu: 0.28, mem: 0.65, gpu: 0.20, theme: 1.0 };
  const reducedMotionQuery = window.matchMedia("(prefers-reduced-motion: reduce)");

  // Fallback 2D canvas renderer if WebGL2 is unavailable
  if (!gl) {
    const ctx2d = canvas.getContext("2d");
    const drawFallback = () => {
      if (!ctx2d) return;
      const dpr = Math.min(window.devicePixelRatio || 1, 1.5);
      const w = Math.max(1, Math.floor(canvas.clientWidth * dpr));
      const h = Math.max(1, Math.floor(canvas.clientHeight * dpr));
      if (canvas.width !== w || canvas.height !== h) {
        canvas.width = w;
        canvas.height = h;
      }
      const m = getMetrics();
      ctx2d.fillStyle = m.theme > 0.5 ? "#16191e" : "#ebedf0";
      ctx2d.fillRect(0, 0, w, h);
      ctx2d.strokeStyle = m.theme > 0.5 ? "#f06238" : "#d9481f";
      ctx2d.lineWidth = 2 * dpr;
      ctx2d.beginPath();
      for (let x = 0; x <= w; x += 4) {
        const t = x / w;
        const y = h * 0.5 + Math.sin(t * 10 + simTime) * h * (0.14 + m.cpu * 0.2);
        if (x === 0) ctx2d.moveTo(x, y);
        else ctx2d.lineTo(x, y);
      }
      ctx2d.stroke();
    };
    drawFallback();
    return {
      setPaused(v) { paused = v; },
      isPaused() { return paused; },
      nudge() { drawFallback(); },
      destroy() {},
    };
  }

  let program = null;
  let vao = null;
  try {
    const vs = compileShader(gl, gl.VERTEX_SHADER, VERT_SRC);
    const fs = compileShader(gl, gl.FRAGMENT_SHADER, FRAG_SRC);
    program = gl.createProgram();
    gl.attachShader(program, vs);
    gl.attachShader(program, fs);
    gl.linkProgram(program);
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
      throw new Error(gl.getProgramInfoLog(program));
    }
    vao = gl.createVertexArray();
  } catch (err) {
    console.error("[MachTune Shader]", err);
    return { setPaused() {}, isPaused() { return true; }, nudge() {}, destroy() {} };
  }

  const loc = {
    iResolution: gl.getUniformLocation(program, "iResolution"),
    iTime: gl.getUniformLocation(program, "iTime"),
    iFrame: gl.getUniformLocation(program, "iFrame"),
    uCpu: gl.getUniformLocation(program, "uCpu"),
    uMem: gl.getUniformLocation(program, "uMem"),
    uGpu: gl.getUniformLocation(program, "uGpu"),
    uTheme: gl.getUniformLocation(program, "uTheme"),
  };

  function resize() {
    const dpr = Math.min(window.devicePixelRatio || 1, 1.5);
    const w = Math.max(1, Math.floor(canvas.clientWidth * dpr));
    const h = Math.max(1, Math.floor(canvas.clientHeight * dpr));
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
    }
    gl.viewport(0, 0, canvas.width, canvas.height);
  }

  function renderFrame(now, advanceTime) {
    resize();
    const target = getMetrics();
    const lerp = advanceTime ? 0.08 : 1.0;
    smooth.cpu += (target.cpu - smooth.cpu) * lerp;
    smooth.mem += (target.mem - smooth.mem) * lerp;
    smooth.gpu += (target.gpu - smooth.gpu) * lerp;
    smooth.theme += (target.theme - smooth.theme) * (advanceTime ? 0.18 : 1.0);

    if (advanceTime) {
      const dt = Math.min(0.05, Math.max(0.001, (now - lastDraw) / 1000));
      simTime += dt;
    }
    lastDraw = now;

    gl.useProgram(program);
    gl.bindVertexArray(vao);
    gl.uniform3f(loc.iResolution, canvas.width, canvas.height, 1.0);
    gl.uniform1f(loc.iTime, simTime);
    gl.uniform1i(loc.iFrame, frameCount++);
    gl.uniform1f(loc.uCpu, smooth.cpu);
    gl.uniform1f(loc.uMem, smooth.mem);
    gl.uniform1f(loc.uGpu, smooth.gpu);
    gl.uniform1f(loc.uTheme, smooth.theme);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }

  function loop(now) {
    if (paused || document.hidden || reducedMotionQuery.matches) {
      rafId = 0;
      return;
    }
    // Cap to ~30 fps to keep GPU draw under 1% on fanless MacBook Air
    if (now - lastDraw >= 32) {
      renderFrame(now, true);
    }
    rafId = requestAnimationFrame(loop);
  }

  function start() {
    if (paused || document.hidden) return;
    if (reducedMotionQuery.matches) {
      renderFrame(performance.now(), false);
      return;
    }
    if (!rafId) {
      lastDraw = performance.now();
      rafId = requestAnimationFrame(loop);
    }
  }

  function onVisChange() {
    if (document.hidden) {
      if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
    } else {
      start();
    }
  }

  function onMotionChange() {
    if (reducedMotionQuery.matches) {
      if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
      renderFrame(performance.now(), false);
    } else {
      start();
    }
  }

  const ro = new ResizeObserver(() => renderFrame(performance.now(), false));
  ro.observe(canvas);
  document.addEventListener("visibilitychange", onVisChange);
  reducedMotionQuery.addEventListener("change", onMotionChange);

  // Initial crisp frame immediately
  renderFrame(startTime, false);
  start();

  return {
    setPaused(next) {
      paused = Boolean(next);
      if (paused && rafId) {
        cancelAnimationFrame(rafId);
        rafId = 0;
      } else if (!paused) {
        start();
      }
    },
    isPaused() {
      return paused || reducedMotionQuery.matches;
    },
    nudge() {
      renderFrame(performance.now(), false);
    },
    destroy() {
      if (rafId) cancelAnimationFrame(rafId);
      ro.disconnect();
      document.removeEventListener("visibilitychange", onVisChange);
      reducedMotionQuery.removeEventListener("change", onMotionChange);
      if (vao) gl.deleteVertexArray(vao);
      if (program) gl.deleteProgram(program);
    },
  };
}

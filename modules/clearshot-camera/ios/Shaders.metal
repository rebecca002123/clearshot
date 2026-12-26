#include <metal_stdlib>
using namespace metal;

struct V { float4 pos [[position]]; float2 uv; };
constexpr sampler lin(filter::linear, address::clamp_to_edge);
constant float3 LUMA = float3(0.299, 0.587, 0.114);

vertex V cs_vertex(uint id [[vertex_id]]) {
  float2 p = float2(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0);
  V o; o.pos = float4(p, 0, 1); o.uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5); return o;
}

static float3 toRGB(float y, float2 c, float is709) {
  c -= 0.5;
  float3 a = float3(y + 1.402 * c.y, y - 0.344136 * c.x - 0.714136 * c.y, y + 1.772 * c.x);
  float3 b = float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x);
  return saturate(is709 > 0.5 ? b : a);
}

// Catmull-Rom in 9 bilinear taps: keeps edges crisp when enlarging.
static float sharpLuma(texture2d<float> t, float2 uv, float2 size) {
  float2 p = uv * size, c = floor(p - 0.5) + 0.5, f = p - c;
  float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f)), w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
  float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f), w12 = w1 + w2;
  float2 a = (c - 1.0) / size, b = (c + w2 / w12) / size, d = (c + 2.0) / size;
  float r = 0;
  r += t.sample(lin, float2(a.x, a.y)).r * w0.x * w0.y + t.sample(lin, float2(b.x, a.y)).r * w12.x * w0.y + t.sample(lin, float2(d.x, a.y)).r * w3.x * w0.y;
  r += t.sample(lin, float2(a.x, b.y)).r * w0.x * w12.y + t.sample(lin, float2(b.x, b.y)).r * w12.x * w12.y + t.sample(lin, float2(d.x, b.y)).r * w3.x * w12.y;
  r += t.sample(lin, float2(a.x, d.y)).r * w0.x * w3.y + t.sample(lin, float2(b.x, d.y)).r * w12.x * w3.y + t.sample(lin, float2(d.x, d.y)).r * w3.x * w3.y;
  return saturate(r);
}

// u0: crop centre, crop size   u1: scene motion, previous centre
// u2: previous size, max frames, fresh   u3: source size, 709 flag, motion tolerance
fragment float4 cs_stack(V in [[stage_in]], texture2d<float> Y [[texture(0)]], texture2d<float> C [[texture(1)]],
                         texture2d<float> H [[texture(2)]], constant float4 *u [[buffer(0)]]) {
  float2 s = u[0].xy + (in.uv - 0.5) * u[0].zw, size = u[3].xy;
  float y = u[0].z > 0.999 ? Y.sample(lin, s).r : sharpLuma(Y, s, size);
  float3 c = toRGB(y, C.sample(lin, s).rg, u[3].z);
  float2 q = (s - u[1].xy - u[1].zw) / u[2].xy + 0.5;
  if (u[2].w > 0.5 || any(q < 0.0) || any(q > 1.0)) return float4(c, 1.0 / 32.0);
  float4 h = H.sample(lin, q);
  float2 e = 1.5 / size;
  float m = (y + Y.sample(lin, s + float2(e.x, 0)).r + Y.sample(lin, s - float2(e.x, 0)).r
               + Y.sample(lin, s + float2(0, e.y)).r + Y.sample(lin, s - float2(0, e.y)).r) * 0.2;
  float d = abs(m - dot(h.rgb, LUMA));
  float n = min(h.a * 32.0 + 1.0, u[2].z);
  n = max(1.0, mix(n, 1.0, smoothstep(0.035 * u[3].w, 0.12 * u[3].w, d)));
  return float4(mix(h.rgb, c, 1.0 / n), n / 32.0);
}

// u0: radius, noise amount, sharpen, saturation   u1: black, white, gamma, green view
fragment float4 cs_finish(V in [[stage_in]], texture2d<float> T [[texture(0)]], constant float4 *u [[buffer(0)]]) {
  float2 px = 1.0 / float2(T.get_width(), T.get_height());
  float4 c0 = T.sample(lin, in.uv);
  float3 c = c0.rgb;
  float range = max(u[1].y - u[1].x, 0.02), gain = clamp(range * 1.5, 0.12, 1.0);
  float sg = gain * u[0].y * (0.012 + 0.06 / sqrt(max(c0.a * 32.0, 1.0)));
  float3 keep = c, wide = c; float kw = 1.0, ww = 1.0;
  for (int i = 1; i <= 14; i++) {
    float r = sqrt(float(i) / 14.0) * u[0].x, a = float(i) * 2.39996;
    float3 t = T.sample(lin, in.uv + float2(cos(a), sin(a)) * r * px).rgb;
    float3 d = t - c; float l = dot(d, LUMA);
    float g = exp(-float(i) / 12.0), k = g * exp(-(l * l * 2.0 + dot(d, d) * 0.3) / (sg * sg));
    keep += t * k; kw += k; wide += t * g; ww += g;
  }
  keep /= kw; wide /= ww;
  float d = dot(keep - wide, LUMA);
  d = sign(d) * max(abs(d) - 0.003 * gain, 0.0);
  float3 o = keep + clamp(d * u[0].z, -0.09 * gain, 0.09 * gain);
  o = saturate((o - u[1].x) / range);
  o = pow(o, float3(u[1].z));
  float y = dot(o, LUMA);
  if (u[1].w > 0.5) return float4(saturate(float3(0.10, 1.0, 0.28) * y + float3(0.55, 0.0, 0.45) * smoothstep(0.7, 1.0, y)), 1.0);
  return float4(saturate(mix(float3(y), o, u[0].w)), 1.0);
}

fragment float4 cs_raw(V in [[stage_in]], texture2d<float> Y [[texture(0)]], texture2d<float> C [[texture(1)]], constant float4 *u [[buffer(0)]]) {
  float2 s = u[0].xy + (in.uv - 0.5) * u[0].zw;
  return float4(toRGB(Y.sample(lin, s).r, C.sample(lin, s).rg, u[3].z), 1.0);
}

// Depth from LiDAR, lit from the side so shapes read as solid. u0: zoom, landscape sensor flag
static float metres(texture2d<float> D, float2 uv, float turned) {
  float2 s = turned > 0.5 ? float2(uv.y, 1.0 - uv.x) : uv;
  float v = D.sample(lin, s).r;
  return isfinite(v) && v > 0.02 ? min(v, 8.0) : 8.0;
}
fragment float4 cs_depth(V in [[stage_in]], texture2d<float> D [[texture(0)]], constant float4 *u [[buffer(0)]]) {
  float2 uv = (in.uv - 0.5) / u[0].x + 0.5, e = float2(0.006, 0.0045);
  float c = metres(D, uv, u[0].y), l = metres(D, uv - float2(e.x, 0), u[0].y), r = metres(D, uv + float2(e.x, 0), u[0].y);
  float a = metres(D, uv - float2(0, e.y), u[0].y), b = metres(D, uv + float2(0, e.y), u[0].y);
  float z = (c * 2.0 + l + r + a + b) / 6.0;
  float3 n = normalize(float3((l - r) / z, (a - b) / z, 0.05));
  float lit = 0.3 + 0.7 * saturate(dot(n, normalize(float3(-0.5, -0.6, 0.75))));
  float edge = smoothstep(0.06, 0.25, (abs(l - r) + abs(a - b)) / z);
  float t = saturate(log2(max(z, 0.25) * 4.0) / 5.0);
  float3 near = float3(1.0, 0.86, 0.55), mid = float3(0.95, 0.25, 0.38), far = float3(0.10, 0.12, 0.42);
  float3 o = t < 0.5 ? mix(near, mid, t * 2.0) : mix(mid, far, t * 2.0 - 1.0);
  o = o * lit * (1.0 - 0.6 * edge);
  return float4(z > 7.5 ? float3(0.02) : o, 1.0);
}

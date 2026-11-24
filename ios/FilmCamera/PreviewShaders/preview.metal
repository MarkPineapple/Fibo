#include <metal_stdlib>
using namespace metal;

struct PreviewUniforms {
    float exposureEV;
    float grainStrength;
    float halationStrength;
    float halationThreshold;
    uint seed;
    uint transferMode;
    uint flags;
    uint halationRadius;
};

struct PreviewVertexInput {
    packed_float2 position;
    packed_float2 uv;
};

struct PreviewVertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex PreviewVertexOut previewVertex(
    const device PreviewVertexInput *vertices [[buffer(0)]],
    uint vertexID [[vertex_id]])
{
    PreviewVertexOut out;
    out.position = float4(float2(vertices[vertexID].position), 0.0f, 1.0f);
    out.uv = float2(vertices[vertexID].uv);
    return out;
}

inline float spow(float v, float p) {
    float s = v < 0.0f ? -1.0f : (v > 0.0f ? 1.0f : 0.0f);
    return s * pow(fabs(v), p);
}

inline float cctf_decode_mode(float v, uint mode) {
    switch (mode) {
        case 0u: return (0.040449936f >= v) ? v / 12.92f : spow((v + 0.055f) / 1.055f, 2.4f);
        case 1u: return (v < 16.0f * (1.0f / 512.0f)) ? v / 16.0f : pow(v, 1.8f);
        case 2u: return pow(v, 563.0f / 256.0f);
        case 3u: {
            const float alpha = 1.099f, beta = 0.018f;
            const float bp = alpha * pow(beta, 0.45f) - (alpha - 1.0f);
            return (bp > v) ? v / 4.5f : spow((v + (alpha - 1.0f)) / alpha, 1.0f / 0.45f);
        }
        default: return v;
    }
}

inline float cctf_encode_mode(float v, uint mode) {
    switch (mode) {
        // Transferred verbatim from `spk_srgb_oetf` in
        // backends/metal/kernels.py -- the one expression on the hot path, so
        // it lives inside the switch rather than in a second kernel that could
        // drift from this one.
        case 0u: return (v <= 0.0031308f) ? 12.92f * v : 1.055f * spow(v, 1.0f / 2.4f) - 0.055f;
        case 1u: return (v < 1.0f / 512.0f) ? v * 16.0f : pow(v, 1.0f / 1.8f);
        case 2u: return pow(v, 256.0f / 563.0f);
        case 3u: {
            const float alpha = 1.099f, beta = 0.018f;
            return (beta > v) ? v * 4.5f : alpha * spow(v, 0.45f) - (alpha - 1.0f);
        }
        default: return v;
    }
}

constant float kFullRange709[9] = {
    1.0f,  0.0f,       1.5748f,
    1.0f, -0.187324f, -0.468124f,
    1.0f,  1.8556f,    0.0f
};

fragment float4 previewFragment(
    PreviewVertexOut in [[stage_in]],
    texture2d<float> lumaTexture [[texture(0)]],
    texture2d<float> chromaTexture [[texture(1)]],
    texture3d<float> lut [[texture(2)]],
    constant PreviewUniforms &uniforms [[buffer(0)]])
{
    constexpr sampler planeSampler(coord::normalized,
                                   address::clamp_to_edge,
                                   filter::linear);
    constexpr sampler lutSampler(coord::normalized,
                                 address::clamp_to_edge,
                                 filter::linear);

    float y = lumaTexture.sample(planeSampler, in.uv).r;
    float2 chroma = chromaTexture.sample(planeSampler, in.uv).rg;
    float3 ycc = float3(y, chroma.x - 0.5f, chroma.y - 0.5f);
    float3 rgb;
    rgb.r = ycc.x + kFullRange709[2] * ycc.z;
    rgb.g = ycc.x + kFullRange709[4] * ycc.y + kFullRange709[5] * ycc.z;
    rgb.b = ycc.x + kFullRange709[7] * ycc.y;

    float3 linear = float3(
        cctf_decode_mode(rgb.r, uniforms.transferMode),
        cctf_decode_mode(rgb.g, uniforms.transferMode),
        cctf_decode_mode(rgb.b, uniforms.transferMode)
    );
    linear = max(linear, 0.0f) * exp2(uniforms.exposureEV);

    float3 encoded = clamp(float3(
        cctf_encode_mode(linear.r, 0u),
        cctf_encode_mode(linear.g, 0u),
        cctf_encode_mode(linear.b, 0u)
    ), 0.0f, 1.0f);

    float size = float(lut.get_width());
    float3 coordinate = (encoded * (size - 1.0f) + 0.5f) / size;
    float3 graded = lut.sample(lutSampler, coordinate).rgb;
    return float4(graded, 1.0f);
}

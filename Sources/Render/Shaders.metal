#include <metal_stdlib>
using namespace metal;

struct VOut {
	float4 position [[position]];
	float2 uv;
};

// One oversized triangle covers the viewport; no vertex buffer needed.
vertex VOut fullscreen_vertex(uint vid [[vertex_id]]) {
	float2 uv = float2((vid << 1) & 2, vid & 2);
	VOut out;
	out.position = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
	out.uv = uv;
	return out;
}

// Must match ColorParams in MetalPresenter.swift (80 bytes).
struct ColorParams {
	float4 r0;
	float4 r1;
	float4 r2;
	float yOffset;
	float cOffset;
	float yScale;
	float cScale;
	float2 chromaOffset; // left-sited 4:2:0: chroma sampled half a luma pixel to the right
	float2 padding;
};

// Biplanar 4:2:0 (NV12 / P010) → R'G'B'. Output stays in the source transfer function
// (BT.709 gamma for SDR, PQ for HDR), which is what the layer's colour space and MetalFX's
// perceptual mode expect.
fragment float4 yuv_fragment(VOut in [[stage_in]],
                             texture2d<float> luma [[texture(0)]],
                             texture2d<float> chroma [[texture(1)]],
                             constant ColorParams &p [[buffer(0)]]) {
	constexpr sampler s(filter::linear, address::clamp_to_edge);
	float y = (luma.sample(s, in.uv).r - p.yOffset) * p.yScale;
	float2 c = (chroma.sample(s, in.uv + p.chromaOffset).rg - p.cOffset) * p.cScale;
	float3 yuv = float3(y, c);
	float3 rgb = float3(dot(p.r0.xyz, yuv), dot(p.r1.xyz, yuv), dot(p.r2.xyz, yuv));
	return float4(saturate(rgb), 1.0);
}

// Copies the upscaled image to the drawable.
fragment float4 copy_fragment(VOut in [[stage_in]], texture2d<float> source [[texture(0)]]) {
	constexpr sampler s(filter::linear, address::clamp_to_edge);
	return float4(source.sample(s, in.uv).rgb, 1.0);
}

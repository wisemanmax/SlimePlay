#include <metal_stdlib>
using namespace metal;

struct VOut {
	float4 position [[position]];
	float2 uv;
};

// One oversized triangle covers the viewport; no vertex buffer needed.
// crop: the part of the source to draw, as texture-coordinate scale (xy) and offset (zw). (1, 1, 0, 0) is all
// of it; Fill mode cuts off what overhangs the screen.
vertex VOut fullscreen_vertex(uint vid [[vertex_id]], constant float4 &crop [[buffer(0)]]) {
	float2 uv = float2((vid << 1) & 2, vid & 2);
	VOut out;
	out.position = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
	out.uv = crop.zw + uv * crop.xy;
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

// Contrast-adaptive sharpening on the way to the drawable: the RCAS pass of AMD FidelityFX Super Resolution 1.0
// (robust contrast-adaptive sharpening), reimplemented for Metal. It sharpens as much as each pixel's
// neighbourhood allows without ringing, and backs off on noisy areas so compression artefacts in the stream
// aren't amplified. Works on the gamma- or PQ-encoded image, like the rest of the pipeline.
//
// FidelityFX Super Resolution 1.0 is
// Copyright (c) 2021 Advanced Micro Devices, Inc. All rights reserved.
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
// documentation files (the "Software"), to deal in the Software without restriction, including without limitation
// the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software,
// and to permit persons to whom the Software is furnished to do so, subject to the following conditions:
// The above copyright notice and this permission notice shall be included in all copies or substantial portions
// of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
// TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
// THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
// CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
// DEALINGS IN THE SOFTWARE.
//
// params.x: strength, 0…1 (RCAS's exp2(-stops))
fragment float4 sharpen_fragment(VOut in [[stage_in]], texture2d<float> source [[texture(0)]],
                                 constant float4 &params [[buffer(0)]]) {
	constexpr sampler s(filter::linear, address::clamp_to_edge);
	float2 texel = 1.0 / float2(source.get_width(), source.get_height());
	// The pixel and its four neighbours:
	//    b
	//  d e f
	//    h
	float3 e = saturate(source.sample(s, in.uv).rgb);
	float3 b = saturate(source.sample(s, in.uv + float2(0.0, -texel.y)).rgb);
	float3 d = saturate(source.sample(s, in.uv + float2(-texel.x, 0.0)).rgb);
	float3 f = saturate(source.sample(s, in.uv + float2(texel.x, 0.0)).rgb);
	float3 h = saturate(source.sample(s, in.uv + float2(0.0, texel.y)).rgb);

	// Noise detection on (twice the) luma: a pixel that stands apart from all its neighbours is likely noise
	const float3 lumaWeights = float3(0.5, 1.0, 0.5);
	float bL = dot(b, lumaWeights), dL = dot(d, lumaWeights), eL = dot(e, lumaWeights);
	float fL = dot(f, lumaWeights), hL = dot(h, lumaWeights);
	float range = max(max(max(bL, dL), max(eL, fL)), hL) - min(min(min(bL, dL), min(eL, fL)), hL);
	float noise = saturate(abs(0.25 * (bL + dL + fL + hL) - eL) / max(range, 1.0e-5));
	noise = 1.0 - 0.5 * noise;

	// The most sharpening that keeps the result inside the neighbourhood's range (no clipping, no ringing)
	float3 ringMin = min(min(b, d), min(f, h));
	float3 ringMax = max(max(b, d), max(f, h));
	float3 hitMin = min(ringMin, e) / (4.0 * ringMax + 1.0e-5);
	float3 hitMax = (1.0 - max(ringMax, e)) / min(4.0 * ringMin - 4.0, -1.0e-5);
	float3 lobeRGB = max(-hitMin, hitMax);
	const float limit = 0.25 - 1.0 / 16.0;
	float lobe = max(-limit, min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * params.x * noise;

	float3 rgb = (lobe * (b + d + f + h) + e) / (4.0 * lobe + 1.0);
	return float4(saturate(rgb), 1.0);
}

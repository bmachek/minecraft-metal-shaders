// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// mcopt native shading, the Realistic style: ground-truth ambient occlusion (GTAO, shader bible E10; mcopt.shade.ao). Our
// own implementation of the public technique (Jimenez, Wu, Pesce, Jarabo: "Practical Real-Time Strategies for Accurate
// Indirect Occlusion", 2016): per pixel, a few slices through the view direction; in each, the highest horizon on either
// side within a world radius, and the cosine-weighted visibility between the two horizons around the projected normal.
//
// Two passes at half the world target's size (mcao.m), after the world is drawn (ShadeAo, a before-tonemap hook), from the
// main depth (reversed Z; its live sub-rect under TAAU dynamic resolution):
//   ao_gtao      raw AO (noisy: 2 slices x 4 steps, the slices turned per pixel and frame), the pixel's view depth and its
//                contact shadow (a short march toward the sun through the depth: aoContact)
//   ao_temporal  a depth-aware 5-tap spatial filter of those, blended into last frame's result reprojected (alpha 0.15)
// (realistic, phase 4: mcopt.shade.rt.sun) Before them, where path tracing's near scene exists (ShadeRtScene) and the variant
// with SHADE_AO_RT is compiled (mcao.m):
//   ao_rt_sun    one hardware shadow ray per pixel toward a point of the sun's (or moon's) disc, against the near scene's
//                acceleration structure (its cut-outs alpha-tested as path tracing does), into an R16F target: 1 lit, 0
//                shadowed, 2 no answer (sky, the point outside the scene's cube, a face turned from the light). ao_gtao folds
//                it into the contact shadow, so the filter, the history and the terrain's use stay phase C's.
// Output, RGBA16F: x AO (1 = open), y the view depth (blocks along the unjittered view axis: ShadeLook.viewProjNoJitter's w),
// z the contact shadow (1 = lit; with the traced sun, the sun's visibility in the near scene too), w 0.
// The forward lighting of the NEXT frame reads it (terrain_own.metal: ShadeResources.aoHist at the point's reprojected uv,
// accepted where its view depth matches) and darkens the ambient terms only (shade_m2.metal shadeLit2's aoAmb).
// Part of ShadeMsl.prelude() + this file (AoConfig.source). UNITS: as shade_common.metal (camera-relative world, blocks).
#ifndef MCOPT_SHADE_AO
#define MCOPT_SHADE_AO

struct AoParams {
	float4 size;     //  0 xy the AO targets' live size (px: TAAU dynamic resolution draws a sub-rect of them), zw the depth's live size (px)
	float4 shape;    // 16 x world radius (blocks), y slices, z steps per side, w thickness: how far a horizon sample may rise above the receiver (blocks)
	float4 temporal; // 32 x frame index (noise), y the current frame's weight, z 1 = the history is valid, w max view depth with AO (blocks)
	float4 maxRadius;// 48 x the radius' cap in depth pixels, yz the history's live part (last frame's live size / the targets' size), w 0
	float4 contact;  // 64 x the march's length toward the light (blocks; 0 = off), y its steps, z how thick a depth sample counts
	                 //    (blocks behind the visible surface), w the farthest view depth with contact shadows (blocks)
	float4 rt;       // 80 (phase 4) xyz the near scene's corner relative to the camera (blocks), w its side (blocks; 0 = no traced sun)
	float4 rtShape;  // 96 x the sun disc's angular radius (radians), y the farthest view depth traced (blocks), zw 0
};

struct AoOut { float4 position [[position]]; };

vertex AoOut ao_vs(uint vid [[vertex_id]]) {
	AoOut o;
	o.position = float4(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0, 0.0, 1.0);
	return o;
}

constexpr sampler aoLinear(filter::linear, address::clamp_to_edge, coord::normalized);

// Camera-relative position of the depth pixel at fpos (pixel coordinates of the depth's live area, centre = +0.5) with depth d.
static inline float3 aoPos(float2 fpos, float d, float2 live, constant ShadeFrame &f) {
	float2 ndc = fpos / live * 2.0 - 1.0;
	float4 h = f.invViewProj * float4(ndc, d, 1.0);
	return h.xyz / h.w;
}

static inline float aoDepthAt(depth2d<float> depth, float2 fpos, float2 live) {
	uint2 px = uint2(clamp(floor(fpos), float2(0.0), live - 1.0));
	return depth.read(px);
}

static inline float aoIgn(float2 p) {
	return fract(52.9829189 * fract(0.06711056 * p.x + 0.00583715 * p.y));
}

// The surface normal at the depth pixel fpos (camera-relative position P) from the depth: the smaller of the left/right and
// up/down differences, so no halo across an edge; turned toward the camera.
static float3 aoNormal(float2 fpos, float3 P, float2 live, constant ShadeFrame &f, depth2d<float> depth) {
	float3 Pr = aoPos(fpos + float2(1.0, 0.0), aoDepthAt(depth, fpos + float2(1.0, 0.0), live), live, f);
	float3 Pl = aoPos(fpos - float2(1.0, 0.0), aoDepthAt(depth, fpos - float2(1.0, 0.0), live), live, f);
	float3 Pu = aoPos(fpos + float2(0.0, 1.0), aoDepthAt(depth, fpos + float2(0.0, 1.0), live), live, f);
	float3 Pd = aoPos(fpos - float2(0.0, 1.0), aoDepthAt(depth, fpos - float2(0.0, 1.0), live), live, f);
	float3 dx = length_squared(Pr - P) < length_squared(P - Pl) ? Pr - P : P - Pl;
	float3 dy = length_squared(Pu - P) < length_squared(P - Pd) ? Pu - P : P - Pd;
	float3 N = normalize(cross(dx, dy));
	return dot(N, shadeEye(f.invViewProj) - P) < 0.0 ? -N : N;
}

// (realistic, phase C: mcopt.shade.contactShadows) Screen-space contact shadow at the camera-relative point P (normal N, view
// depth vz): a short march toward the sun or moon through this frame's depth. A sample whose visible surface lies in front of
// the ray point by less than the thickness occludes it. It finds the small occluders the shadow map's texels are too coarse
// for (grass blades and flowers on the ground, a step's lip, a mob's feet, a block's edge in a low sun). Our own code; the
// technique is the usual one (screen-space shadows, as in Photon, Sildur's and most engines). 1 = lit.
static float aoContact(float3 P, float3 N, float vz, float2 live, float jit, constant ShadeFrame &f, constant AoParams &p,
                       depth2d<float> depth) {
	float len = p.contact.x;
	float3 L = f.lightDirWorld.xyz;
	if (len <= 0.0 || vz > p.contact.w || dot(N, L) <= 0.02) return 1.0; // (facing away: the shadow map's own terminator)
	float3 eye = shadeEye(f.invViewProj);
	float3 o = P + N * (0.02 + 0.004 * vz); // off the surface, more with distance (the depth's precision)
	int steps = int(p.contact.y);
	for (int k = 0; k < steps; k++) {
		float t = (float(k) + jit) / float(steps);
		float3 Q = o + L * (t * len);
		float4 c = f.viewProj * float4(Q, 1.0);
		if (c.w <= 0.05) break;
		float2 spos = (c.xy / c.w + 1.0) * 0.5 * live;
		if (any(spos < float2(0.0)) || any(spos >= live)) break;
		float ds = aoDepthAt(depth, spos, live);
		if (ds <= c.z / c.w) continue; // (reversed Z: the visible surface there is behind the ray point, or the sky)
		float3 S = aoPos(floor(spos) + 0.5, ds, live, f);
		float behind = length(Q - eye) - length(S - eye);
		if (behind > 0.0 && behind < p.contact.z) return t * t; // (an occluder right at the receiver darkens fully)
	}
	return 1.0;
}

fragment float4 ao_gtao(AoOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &sl [[buffer(17)]],
                        constant AoParams &p [[buffer(0)]], depth2d<float> depth [[texture(0)]],
                        texture2d<float> rtSun [[texture(1)]]) {
	float2 live = p.size.zw;
	float2 uv = in.position.xy / p.size.xy;
	float2 fpos = floor(uv * live) + 0.5;
	float d = aoDepthAt(depth, fpos, live);
	if (d <= 0.0) return float4(1.0, 65000.0, 1.0, 0.0); // sky
	float3 P = aoPos(fpos, d, live, f);
	float vz = (sl.viewProjNoJitter * float4(P, 1.0)).w;
	if (vz > p.temporal.w) return float4(1.0, vz, 1.0, 0.0);
	float3 eye = shadeEye(f.invViewProj);
	float3 V = normalize(eye - P);
	float3 N = aoNormal(fpos, P, live, f, depth);
	float frame = p.temporal.x;
	float rot = fract(aoIgn(in.position.xy) + frame * 0.6180339887);
	float jit = fract(aoIgn(in.position.xy + float2(5.3, 11.7)) + frame * 0.7548776662);
	float contact = aoContact(P, N, vz, live, jit, f, p, depth);
	// (phase 4) the traced sun where ao_rt_sun had an answer: the march still finds what the near scene lacks (grass, mobs)
	if (p.rt.w > 0.0) {
		float traced = rtSun.read(uint2(in.position.xy)).x;
		if (traced <= 1.0) contact = min(contact, traced);
	}
	// the world radius on screen (depth pixels), capped (very near surfaces would march across the screen)
	float R = p.shape.x;
	float rpx = min(R * abs(sl.viewProjNoJitter[1][1]) * live.y * 0.5 / max(vz, 0.05), p.maxRadius.x);
	if (rpx < 1.5) return float4(1.0, vz, contact, 0.0);
	int slices = int(p.shape.y), steps = int(p.shape.z);
	float thick = p.shape.w;
	float vis = 0.0, wsum = 0.0;
	for (int s = 0; s < slices; s++) {
		float phi = (float(s) + rot) * (M_PI_F / float(slices));
		float2 dir = float2(cos(phi), sin(phi));
		// the slice's direction in the world: a point a few pixels along dir at the same depth, made orthogonal to V
		float3 T = aoPos(fpos + dir * 4.0, d, live, f) - P;
		float3 ortho = T - V * dot(T, V);
		float ol = length(ortho);
		if (ol < 1e-6) continue;
		ortho /= ol;
		float3 axis = cross(V, ortho);
		float3 nP = N - axis * dot(N, axis);
		float nPLen = length(nP);
		if (nPLen < 1e-4) continue;
		float cosN = clamp(dot(nP / nPLen, V), -1.0, 1.0);
		float n = (dot(nP, ortho) >= 0.0 ? 1.0 : -1.0) * acos(cosN);
		float h[2];
		for (int side = 0; side < 2; side++) {
			float sgn = side == 0 ? -1.0 : 1.0;
			float maxCos = -1.0;
			for (int k = 0; k < steps; k++) {
				float t = (float(k) + jit) / float(steps);
				float2 spos = fpos + sgn * dir * max(t * t * rpx, 1.0 + float(k));
				if (any(spos < float2(0.0)) || any(spos >= live)) break;
				float ds = aoDepthAt(depth, spos, live);
				if (ds <= 0.0) continue;
				float3 S = aoPos(floor(spos) + 0.5, ds, live, f) - P;
				float len2 = dot(S, S);
				// a sample far above the receiver (a thin pole, a fence in front) is not a wall around it: skip it
				if (dot(S, N) > thick) continue;
				float c = dot(S, V) * rsqrt(max(len2, 1e-8));
				float fall = saturate(1.0 - len2 / (R * R));
				maxCos = max(maxCos, mix(-1.0, c, fall));
			}
			h[side] = sgn * acos(clamp(maxCos, -1.0, 1.0));
		}
		float h0 = n + max(h[0] - n, -M_PI_2_F), h1 = n + min(h[1] - n, M_PI_2_F);
		float sn = sin(n);
		vis += nPLen * 0.25 * ((-cos(2.0 * h0 - n) + cosN + 2.0 * h0 * sn) + (-cos(2.0 * h1 - n) + cosN + 2.0 * h1 * sn));
		wsum += nPLen;
	}
	float ao = wsum > 0.0 ? saturate(vis / wsum) : 1.0;
	return float4(ao, vz, contact, 0.0);
}

fragment float4 ao_temporal(AoOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &sl [[buffer(17)]],
                            constant AoParams &p [[buffer(0)]], texture2d<float> raw [[texture(0)]], texture2d<float> hist [[texture(1)]],
                            depth2d<float> depth [[texture(2)]]) {
	int2 px = int2(in.position.xy);
	int2 hi = int2(p.size.xy) - 1; // (the live part)
	float3 c0 = raw.read(uint2(px)).xyz;
	if (c0.y > 60000.0) return float4(1.0, c0.y, 1.0, 0.0);
	// depth-aware cross filter of the raw AO (its slice noise) and of the contact shadow (its step jitter)
	float2 sum = c0.xz;
	float w = 1.0;
	const int2 offs[4] = {int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1)};
	for (int i = 0; i < 4; i++) {
		float3 c = raw.read(uint2(clamp(px + offs[i], int2(0), hi))).xyz;
		float wi = exp(-abs(c.y - c0.y) / (0.03 * c0.y + 0.05));
		sum += c.xz * wi;
		w += wi;
	}
	float ao = sum.x / w, contact = sum.y / w;
	if (p.temporal.z > 0.5) {
		// where this pixel's surface was last frame: its position from the depth, through last frame's view-projection
		float2 live = p.size.zw;
		float2 fpos = floor(in.position.xy / p.size.xy * live) + 0.5;
		float d = aoDepthAt(depth, fpos, live);
		float3 P = aoPos(fpos, d, live, f);
		float4 pc = sl.prevViewProjNoJitter * float4(P, 1.0);
		if (pc.w > 0.05) {
			float2 puv = pc.xy / pc.w * 0.5 + 0.5;
			if (all(puv > float2(0.0)) && all(puv < float2(1.0))) {
				float3 h = hist.sample(aoLinear, puv * p.maxRadius.yz).xyz; // (its live part)
				if (abs(h.y - pc.w) < 0.04 * pc.w + 0.1) {
					ao = mix(h.x, ao, p.temporal.y);
					contact = mix(h.z, contact, p.temporal.y);
				}
			}
		}
	}
	return float4(ao, c0.y, contact, 0.0);
}

#ifdef SHADE_AO_RT
// (realistic, phase 4: mcopt.shade.rt.sun) The traced sun. Only in the library mcao.m compiles with SHADE_AO_RT, so the plain
// pass needs no ray tracing support.
#include <metal_raytracing>
using namespace metal::raytracing;

// A cut-out face of the near scene (leaves, fences, pane frames, trapdoors...), the primitive data path tracing stores in its
// section structures (mcgi.h GiCutout, 32 bytes). The same test as path tracing's (ptgi_transport_types.metal gi_cutout),
// kept here so this pass compiles without the path tracer's sources: the texel's alpha at the hit's UV, a one-sided face
// seen from behind passes, a mirrored back face reads its texture mirrored.
struct AoRtCutout {
	float2 uv[3];
	uint offset;
	ushort width, height;
};

[[intersection(triangle, triangle_data, instancing)]]
bool ao_rt_cutout(float2 bary [[barycentric_coord]], bool front [[front_facing]], device const AoRtCutout *data [[primitive_data]],
                  device const uint *texels [[buffer(0)]]) {
	AoRtCutout q = *data;
	if ((q.offset & 0x80000000u) != 0 && !front) return false;
	bool mirrorBack = !front && (q.offset & 0x40000000u) != 0;
	q.offset &= 0x3fffffffu;
	float2 uv = q.uv[0] * (1.0 - bary.x - bary.y) + q.uv[1] * bary.x + q.uv[2] * bary.y;
	if (mirrorBack) uv.x = 1.0 - uv.x;
	uint2 px = min(uint2(clamp(uv, 0.0, 1.0) * float2(q.width, q.height)), uint2(q.width, q.height) - 1);
	return (texels[q.offset + px.x + px.y * q.width] >> 24) >= 128u;
}

// One thread per pixel of the AO targets' live part, the pixel ao_gtao shades: a shadow ray from its surface toward a point of
// the light's disc (angular radius rtShape.x; a different point each pixel and frame, so the history averages a penumbra),
// any hit ends it. The ray stops where it leaves the near scene's cube: what lies past it is the shadow map's.
kernel void ao_rt_sun(constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &sl [[buffer(17)]], constant AoParams &p [[buffer(0)]],
                      instance_acceleration_structure scene [[buffer(1)]],
                      intersection_function_table<triangle_data, instancing> alpha [[buffer(2)]],
                      depth2d<float> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
	if (any(gid >= uint2(p.size.xy))) return;
	float2 live = p.size.zw;
	float2 fpos = floor((float2(gid) + 0.5) / p.size.xy * live) + 0.5;
	float d = aoDepthAt(depth, fpos, live);
	float vis = 2.0; // no answer: ao_gtao keeps its march alone
	if (d > 0.0) {
		float3 P = aoPos(fpos, d, live, f);
		float vz = (sl.viewProjNoJitter * float4(P, 1.0)).w;
		float3 L = f.lightDirWorld.xyz;
		float3 N = aoNormal(fpos, P, live, f, depth);
		float side = p.rt.w;
		// off the surface along the depth's normal, more with distance (the depth's precision), in the scene's own frame
		float3 o = P + N * (0.03 + 0.003 * vz) - p.rt.xyz;
		if (vz <= p.rtShape.y && dot(N, L) > 0.02 && all(o > 0.0) && all(o < float3(side))) {
			float frame = p.temporal.x;
			float u1 = fract(aoIgn(float2(gid) + float2(17.1, 3.7)) + frame * 0.6180339887);
			float u2 = fract(aoIgn(float2(gid) + float2(41.3, 29.9)) + frame * 0.7548776662);
			float3 T = normalize(cross(L, abs(L.y) < 0.99 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0)));
			float3 B = cross(L, T);
			float r = sqrt(u1) * p.rtShape.x, a = 2.0 * M_PI_F * u2;
			float3 dir = normalize(L + (T * cos(a) + B * sin(a)) * r);
			float3 toBoundary = select(o, float3(side) - o, dir >= 0.0);
			float3 dist = max(toBoundary, 0.0) / max(abs(dir), 1e-7);
			float exitT = min(dist.x, min(dist.y, dist.z));
			intersector<triangle_data, instancing> shadow;
			shadow.assume_geometry_type(geometry_type::triangle);
			shadow.accept_any_intersection(true);
			vis = shadow.intersect(ray(o, dir, 0.001, exitT), scene, alpha).type == intersection_type::none ? 1.0 : 0.0;
		}
	}
	out.write(float4(vis), gid);
}
#endif

#endif

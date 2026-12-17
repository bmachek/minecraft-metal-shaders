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
// (realistic, phase 4: ShadeRtScene) Before them, where path tracing's near scene exists and the variant with SHADE_AO_RT is
// compiled (mcao.m), hardware shadow rays against the near scene's acceleration structure (its cut-outs alpha-tested as path
// tracing does), into an RG16F target (2 in a channel: no answer there; 3 in g: held near a block edit, see aoRtHeld):
//   ao_rt_light_tiles  (4b, on a new scene only) each 8-block tile of the scene keeps the 8 placed lights that could give it
//                the most vanilla block light (their level less the blocks between, aoRtLevel), and a bound for the rest
//   ao_rt_trace  r (4a, mcopt.shade.rt.sun) one ray toward a point of the sun's (or moon's) disc: 1 lit, 0 shadowed; no answer
//                for the sky, a point outside the scene's cube, a face turned from the light
//                g (4b, mcopt.shade.rt.lights) the block light the lights this point sees could give it: the tile's lights,
//                the most promising first, until one is seen (aoRtSeenLight); vanilla's curve of that level (shadeBlockCurve),
//                which the terrain compares with its own block light; no answer without lights near, nor near a block
//                edit the scene may not hold yet (aoRtHeld)
// ao_gtao folds r into the contact shadow (the filter, the history and the terrain's use stay phase C's) and passes g on.
// Output, RGBA16F: x AO (1 = open), y the view depth (blocks along the unjittered view axis: ShadeLook.viewProjNoJitter's w),
// z the contact shadow (1 = lit; with the traced sun, the sun's visibility in the near scene too), w the traced block light:
// vanilla's curve of the level the seen lights explain, 2 wherever nothing was traced (shade_m2.metal shadeLit2's blockVis).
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
	float4 rtShape;  // 96 x the sun disc's angular radius (radians), y the farthest view depth traced (blocks), z 1 = trace the sun, w 0
	float4 rtLights; //112 (4b) x rays per pixel at most (0 = no traced block light), y the brightest channel of a level-15
	                 //    light's emission (aoRtLevel; 0: take every light as level 15), z the levels a seen light's estimate is
	                 //    raised by (vanilla's smooth lighting, the estimate's own error), w the flame's radius (blocks: the penumbra)
	float4 rtHold[8];//128 (4b) up to 4 boxes of block edits the near scene may not hold yet (ShadeRtEdits): [2i] xyz the low
	                 //    corner relative to the camera (blocks), w how far the edits can change block light (blocks, L1; 0 =
	                 //    unused), [2i+1] xyz the high corner (the far side of the last block), w 0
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
                        texture2d<float> traced [[texture(1)]]) {
	float2 live = p.size.zw;
	float2 uv = in.position.xy / p.size.xy;
	float2 fpos = floor(uv * live) + 0.5;
	float d = aoDepthAt(depth, fpos, live);
	if (d <= 0.0) return float4(1.0, 65000.0, 1.0, 2.0); // sky
	float3 P = aoPos(fpos, d, live, f);
	float vz = (sl.viewProjNoJitter * float4(P, 1.0)).w;
	if (vz > p.temporal.w) return float4(1.0, vz, 1.0, 2.0);
	float3 eye = shadeEye(f.invViewProj);
	float3 V = normalize(eye - P);
	float3 N = aoNormal(fpos, P, live, f, depth);
	float frame = p.temporal.x;
	float rot = fract(aoIgn(in.position.xy) + frame * 0.6180339887);
	float jit = fract(aoIgn(in.position.xy + float2(5.3, 11.7)) + frame * 0.7548776662);
	float contact = aoContact(P, N, vz, live, jit, f, p, depth);
	// (phase 4) the traced sun where ao_rt_trace had an answer: the march still finds what the near scene lacks (grass, mobs);
	// the traced block light passes on as it is (2: nothing traced, 3: held near a block edit)
	float blockSeen = 2.0;
	if (p.rt.w > 0.0) {
		float2 t = traced.read(uint2(in.position.xy)).xy;
		if (t.x <= 1.0) contact = min(contact, t.x);
		if (t.y <= 1.0) blockSeen = t.y;
		else if (t.y > 2.5) blockSeen = 3.0;
	}
	// the world radius on screen (depth pixels), capped (very near surfaces would march across the screen)
	float R = p.shape.x;
	float rpx = min(R * abs(sl.viewProjNoJitter[1][1]) * live.y * 0.5 / max(vz, 0.05), p.maxRadius.x);
	if (rpx < 1.5) return float4(1.0, vz, contact, blockSeen);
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
	return float4(ao, vz, contact, blockSeen);
}

fragment float4 ao_temporal(AoOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &sl [[buffer(17)]],
                            constant AoParams &p [[buffer(0)]], texture2d<float> raw [[texture(0)]], texture2d<float> hist [[texture(1)]],
                            depth2d<float> depth [[texture(2)]]) {
	int2 px = int2(in.position.xy);
	int2 hi = int2(p.size.xy) - 1; // (the live part)
	float4 c0 = raw.read(uint2(px));
	if (c0.y > 60000.0) return float4(1.0, c0.y, 1.0, 2.0);
	// depth-aware cross filter of the raw AO (its slice noise), the contact shadow (its step jitter, the traced sun's disc) and
	// the traced block light (its flames' jitter; a held pixel, 3, counts as untraced, 2)
	bool held = c0.w > 2.5;
	float3 sum = float3(c0.xz, min(c0.w, 2.0));
	float w = 1.0;
	const int2 offs[4] = {int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1)};
	for (int i = 0; i < 4; i++) {
		float4 c = raw.read(uint2(clamp(px + offs[i], int2(0), hi)));
		c.w = min(c.w, 2.0);
		float wi = exp(-abs(c.y - c0.y) / (0.03 * c0.y + 0.05));
		sum += c.xzw * wi;
		w += wi;
	}
	float ao = sum.x / w, contact = sum.y / w, blockSeen = sum.z / w;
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
				float4 h = hist.sample(aoLinear, puv * p.maxRadius.yz); // (its live part)
				if (abs(h.y - pc.w) < 0.04 * pc.w + 0.1) {
					ao = mix(h.x, ao, p.temporal.y);
					contact = mix(h.z, contact, p.temporal.y);
					blockSeen = mix(h.w, blockSeen, p.temporal.y);
				}
			}
		}
	}
	// (4b) held near a block edit the near scene may not hold yet (aoRtHeld): the history's answers predate the edit, and the
	// terrain may already show it (a new torch's light, darkened by the lights the scene had): untraced at once
	if (held) blockSeen = 2.0;
	return float4(ao, c0.y, contact, blockSeen);
}

#ifdef SHADE_AO_RT
// (realistic, phase 4: ShadeRtScene) The traced sun and block light. Only in the library mcao.m compiles with SHADE_AO_RT, so
// the plain pass needs no ray tracing support.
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

// (4b) A placed light of the near scene: path tracing's emitter record (mcgi.h GiLight, 64 bytes). position.xyz its centre in
// the scene's frame, a point light's at its flame (a torch's or lantern's, mcgi.m giFlameOffset; still inside its block),
// position.w a glowing block's height (0: a point light), power.rgb its emission, power.w bit 16 a pack's emission map; the
// rest is path tracing's sampling data.
struct AoRtLight {
	float4 position, power, distribution, areaDistribution;
};

// (4b) Where vanilla's flood fill starts a light's level: its block's centre (a flame sits off it), a glowing block's centre.
static float3 aoRtSource(AoRtLight l) {
	return l.position.w > 0.0 ? l.position.xyz : floor(l.position.xyz) + 0.5;
}

constant uint AO_RT_TILE_SLOTS = 8;  // the lights a tile keeps, the most promising first
constant uint AO_RT_TILE_STRIDE = 9; // and after them the bound for the lights it could not keep

static uint aoRtTiles(float side) {
	return (uint(side) + 7u) >> 3;
}

// (4b) A light's vanilla level. Path tracing's uniform emission is the light's palette colour (brightest channel 1) times the
// level-15 power ref times (level / 15)^2 (ShadeGiMaterials.uniformEmission, GiLampLight.plain), so its brightest channel gives
// the level back. A pack's emission map (power.w bit 16) or no ref (a test look's lamps): 15, which can only miss a shadow.
static float aoRtLevel(AoRtLight l, float ref) {
	if (ref <= 0.0 || (uint(l.power.w) & 65536u) != 0u) return 15.0;
	return min(15.0, 15.0 * sqrt(max(l.power.r, max(l.power.g, l.power.b)) / ref) + 0.25);
}

// (4b) The block light a light of that level could give at q, as vanilla's flood fill does where nothing is in the way: its
// level less the blocks between them (L1, to its centre).
static float aoRtReach(float level, float3 c, float3 q) {
	float3 d = abs(c - q);
	return level - (d.x + d.y + d.z);
}

// (4b) Each 8-block tile of the scene keeps the AO_RT_TILE_SLOTS lights that could give its nearest point the most block light
// (aoRtReach > 0; one-based, 0 ends the list) and, in its last slot, the most any light it could not keep could give (float
// bits; 0: it kept them all). Run when a new scene is published (mcao.m).
kernel void ao_rt_light_tiles(constant AoParams &p [[buffer(0)]], device const AoRtLight *lights [[buffer(3)]],
                              constant uint &count [[buffer(4)]], device uint *tiles [[buffer(5)]],
                              uint3 t [[thread_position_in_grid]]) {
	uint n = aoRtTiles(p.rt.w);
	if (any(t >= uint3(n))) return;
	float3 lo = float3(t * 8u), hi = min(lo + 8.0, float3(p.rt.w));
	uint best[AO_RT_TILE_SLOTS];
	float score[AO_RT_TILE_SLOTS];
	for (uint k = 0; k < AO_RT_TILE_SLOTS; k++) {
		best[k] = 0;
		score[k] = 0.0;
	}
	float dropped = 0.0;
	for (uint i = 0; i < count; i++) {
		AoRtLight l = lights[i];
		float3 c = aoRtSource(l);
		float s = aoRtReach(aoRtLevel(l, p.rtLights.y), c, clamp(c, lo, hi));
		if (s <= score[AO_RT_TILE_SLOTS - 1]) {
			dropped = max(dropped, s);
			continue;
		}
		dropped = max(dropped, score[AO_RT_TILE_SLOTS - 1]);
		uint k = AO_RT_TILE_SLOTS - 1;
		for (; k > 0 && score[k - 1] < s; k--) {
			score[k] = score[k - 1];
			best[k] = best[k - 1];
		}
		score[k] = s;
		best[k] = i + 1;
	}
	uint base = ((t.z * n + t.y) * n + t.x) * AO_RT_TILE_STRIDE;
	for (uint k = 0; k < AO_RT_TILE_SLOTS; k++) tiles[base + k] = best[k];
	tiles[base + AO_RT_TILE_SLOTS] = as_type<uint>(dropped);
}

// 1 if nothing of the scene lies on the ray from o along dir up to tmax (any hit ends it), else 0.
static float aoRtVisible(float3 o, float3 dir, float tmax, instance_acceleration_structure scene,
                         intersection_function_table<triangle_data, instancing> alpha) {
	intersector<triangle_data, instancing> shadow;
	shadow.assume_geometry_type(geometry_type::triangle);
	shadow.accept_any_intersection(true);
	return shadow.intersect(ray(o, dir, 0.001, tmax), scene, alpha).type == intersection_type::none ? 1.0 : 0.0;
}

// A number in [0, 1) for this pixel, stream k and frame: interleaved gradient noise moved on by a golden-ratio step a frame.
static float aoRtRandom(uint2 gid, float k, float frame, float step) {
	return fract(aoIgn(float2(gid) + float2(13.7 * k + 3.1, 7.3 * k + 19.9)) + frame * step);
}

// (4b) The most block light (levels) the lights this point sees could give it, or -1 when no light is near. o: the ray origin
// (off the surface), q: the air in front of it (whose light vanilla gives the face), N the surface's normal, in the scene's
// frame. Only lights the tile kept that could give more than what is already known are looked at, the most promising first:
// one behind the face's plane counts as seen (vanilla lights the face from the air in front, the rays can't tell), one in front
// gets a ray to a point of its flame (radius rtLights.w) or of its glowing block's box; the first seen one ends the search. What
// no ray can say counts as seen: the lights past the tile's list (its bound), those past the scene's cube (15 less the blocks
// to its face) and those left when rtLights.x rays are spent. So a shadow is found only where the light it hides was traced.
static float aoRtSeenLight(float3 o, float3 q, float3 N, uint2 gid, float frame, float side, constant AoParams &p,
                           instance_acceleration_structure scene, intersection_function_table<triangle_data, instancing> alpha,
                           device const AoRtLight *lights, device const uint *tiles) {
	uint n = aoRtTiles(side);
	uint3 t = min(uint3(clamp(q, 0.0, side - 0.001)) >> 3, uint3(n - 1));
	uint base = ((t.z * n + t.y) * n + t.x) * AO_RT_TILE_STRIDE;
	float3 edge = min(q, float3(side) - q);
	float seen = max(as_type<float>(tiles[base + AO_RT_TILE_SLOTS]), 15.0 - min(edge.x, min(edge.y, edge.z)));
	uint ids[AO_RT_TILE_SLOTS];
	float reach[AO_RT_TILE_SLOTS];
	uint m = 0;
	for (; m < AO_RT_TILE_SLOTS; m++) {
		ids[m] = tiles[base + m];
		if (ids[m] == 0) break;
		AoRtLight l = lights[ids[m] - 1];
		reach[m] = aoRtReach(aoRtLevel(l, p.rtLights.y), aoRtSource(l), q);
	}
	if (m == 0) return -1.0;
	uint rays = uint(p.rtLights.x);
	for (uint step = 0; step < m; step++) {
		uint k = 0;
		for (uint j = 1; j < m; j++) if (reach[j] > reach[k]) k = j;
		float r = reach[k];
		if (r <= seen) break; // (nothing left could give more)
		reach[k] = -100.0;
		if (rays == 0) {
			seen = r;
			break;
		}
		AoRtLight l = lights[ids[k] - 1];
		float h = l.position.w;
		float3 u = float3(aoRtRandom(gid, 2.0 + 3.0 * float(step), frame, 0.6180339887),
		                  aoRtRandom(gid, 3.0 + 3.0 * float(step), frame, 0.7548776662),
		                  aoRtRandom(gid, 4.0 + 3.0 * float(step), frame, 0.5698402910)) * 2.0 - 1.0;
		float3 ext = h > 0.0 ? float3(0.5, 0.5 * h, 0.5) : float3(p.rtLights.w);
		float3 v = l.position.xyz + u * (h > 0.0 ? ext * 0.9 : ext) - o;
		float dist = length(v);
		float3 dir = v / max(dist, 1e-4);
		if (dist < 0.6 || dot(N, dir) <= 0.0) {
			seen = r;
			break;
		}
		float tmax = dist - 0.5; // (a point light: half a block short of it, so its own torch or lantern can't hide it)
		if (h > 0.0) { // (a glowing block: where the ray enters its box)
			float3 inv = 1.0 / copysign(max(abs(dir), float3(1e-7)), dir);
			float3 a = (l.position.xyz - ext - o) * inv, b = (l.position.xyz + ext - o) * inv;
			float3 near = min(a, b);
			tmax = max(near.x, max(near.y, near.z)) - 0.01;
		}
		rays--;
		if (tmax <= 0.05 || aoRtVisible(o, dir, tmax, scene, alpha) > 0.5) {
			seen = r;
			break;
		}
	}
	return seen;
}

// (4b) q (the air in front of the surface, in the scene's frame) lies where a block edit the near scene may not hold yet can
// change block light: within the edit's reach of its box (L1, vanilla's metric) plus one block (smooth lighting reads the
// neighbours). The terrain may show such an edit (a new torch, a wall broken between a lamp and it) before the scene does, and
// its light would then be darkened as light that came around an occluder: no answer there until the scene has it.
static bool aoRtHeld(float3 q, constant AoParams &p) {
	for (uint i = 0; i < 4; i++) {
		float4 lo = p.rtHold[2 * i], hi = p.rtHold[2 * i + 1];
		if (lo.w <= 0.0) continue;
		float3 d = max(max(lo.xyz - p.rt.xyz - q, q - (hi.xyz - p.rt.xyz)), 0.0);
		if (d.x + d.y + d.z < lo.w + 1.0) return true;
	}
	return false;
}

// One thread per pixel of the AO targets' live part, the pixel ao_gtao shades, from its surface (off it along the depth's
// normal, more with distance: the depth's precision) in the scene's own frame; only inside the near scene's cube and the view
// depth rtShape.y. Writes r, g as the header says.
//   r (4a) one ray toward a point of the light's disc (angular radius rtShape.x; a different point each pixel and frame, so the
//     history averages a penumbra), stopped where it leaves the cube: what lies past it is the shadow map's.
//   g (4b) vanilla's curve (shadeBlockCurve, as the terrain's) of the level aoRtSeenLight finds, raised by rtLights.z: the
//     terrain keeps its block light where that is at least its own curve's value and darkens it toward a floor where it isn't.
//     The curve, not the level, so the history averages a penumbra in light.
kernel void ao_rt_trace(constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &sl [[buffer(17)]], constant AoParams &p [[buffer(0)]],
                        instance_acceleration_structure scene [[buffer(1)]],
                        intersection_function_table<triangle_data, instancing> alpha [[buffer(2)]],
                        device const AoRtLight *lights [[buffer(3)]], device const uint *tiles [[buffer(5)]],
                        depth2d<float> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
	if (any(gid >= uint2(p.size.xy))) return;
	float2 live = p.size.zw;
	float2 fpos = floor((float2(gid) + 0.5) / p.size.xy * live) + 0.5;
	float d = aoDepthAt(depth, fpos, live);
	float2 res = float2(2.0); // no answer in either channel
	if (d > 0.0) {
		float3 P = aoPos(fpos, d, live, f);
		float vz = (sl.viewProjNoJitter * float4(P, 1.0)).w;
		float3 N = aoNormal(fpos, P, live, f, depth);
		float side = p.rt.w;
		float3 o = P + N * (0.03 + 0.003 * vz) - p.rt.xyz;
		bool inside = vz <= p.rtShape.y && all(o > 0.0) && all(o < float3(side));
		float frame = p.temporal.x;
		float3 L = f.lightDirWorld.xyz;
		if (inside && p.rtShape.z > 0.0 && dot(N, L) > 0.02) {
			float u1 = aoRtRandom(gid, 0.0, frame, 0.6180339887), u2 = aoRtRandom(gid, 1.0, frame, 0.7548776662);
			float3 T = normalize(cross(L, abs(L.y) < 0.99 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0)));
			float3 B = cross(L, T);
			float r = sqrt(u1) * p.rtShape.x, a = 2.0 * M_PI_F * u2;
			float3 dir = normalize(L + (T * cos(a) + B * sin(a)) * r);
			float3 toBoundary = select(o, float3(side) - o, dir >= 0.0);
			float3 dist = max(toBoundary, 0.0) / max(abs(dir), 1e-7);
			res.x = aoRtVisible(o, dir, min(dist.x, min(dist.y, dist.z)), scene, alpha);
		}
		float3 q = P + N * 0.47 - p.rt.xyz;
		if (inside && p.rtLights.x > 0.0) {
			if (aoRtHeld(q, p)) {
				res.y = 3.0; // (held: ao_temporal drops the history's answers too, they predate the edit)
			} else {
				float seen = aoRtSeenLight(o, q, N, gid, frame, side, p, scene, alpha, lights, tiles);
				if (seen >= -0.5) res.y = float(shadeBlockCurve(half(saturate((seen + p.rtLights.z) / 15.0)), sl.fantasy.z));
			}
		}
	}
	out.write(float4(res, 0.0, 0.0), gid);
}
#endif

#endif

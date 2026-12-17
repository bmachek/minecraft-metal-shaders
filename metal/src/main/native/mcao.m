// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Ground-truth ambient occlusion (mcopt.metal.shade.ao, resources/mcopt/shade/ao.metal): the two passes' pipelines, their
// targets and the per-frame encoding, on the frame's command buffer (mc_frame_cmd ends whatever the backend had open) after
// the world is drawn:
//   ao_gtao (raw AO + view depth + contact shadow) -> ao_temporal (filtered, blended with last frame's, into the history ping-pong).
// Targets: private RenderTarget|ShaderRead RGBA16Float (compressible; AO, view depth, contact shadow) at the size the caller asks for (half the world target).
// The history written this frame is what the next frame's terrain reads (ShadeAo.frame sets ShadeResources.aoHist to it).
// (realistic, phase 4: ShadeRtScene) With path tracing's near scene given (GiState, mcgi.h; ShadeRtScene keeps it without the
// path tracer) and AoParams.rt.w > 0: ao_rt_trace first, a compute pass of hardware shadow rays per pixel (4a the sun, 4b the
// placed lights, whose per-tile lists ao_rt_light_tiles makes when a new scene is published) into an RG16F target that ao_gtao
// reads. Its pipelines (the library again with SHADE_AO_RT, the cut-out test linked in) are compiled on their first use, so a
// game that never traces pays nothing for them.
// Manual retain/release (the dylib builds with -fno-objc-arc).
#import "mcmetal.h"
#import "mcgi.h"

int mc_shade_bind_render(id<MTLRenderCommandEncoder> r);
int mc_shade_bind_compute(id<MTLComputeCommandEncoder> c);

typedef struct {
	id<MTLLibrary> lib;
	id<MTLRenderPipelineState> gtao, temporal;
	id<MTLTexture> raw, hist[2];
	int width, height, cur;
	// (phase 4) the traced passes: the source kept for their variant, the trace pipeline and its cut-out handle, the
	// intersection table bound to the texels it was made for, the light tiles' pipeline and buffer (for the scene serial and
	// side and level reference they were made for), the target; rtFailed: the compile failed (logged once, never tried again); rtTraced:
	// what the last frame traced (1 the sun, 2 the lights)
	NSString *source;
	id<MTLComputePipelineState> rtTrace, rtTilesPso;
	id<MTLFunctionHandle> rtCutout;
	id<MTLIntersectionFunctionTable> rtTable;
	id<MTLBuffer> rtTexels, rtNoBuffer, rtTiles;
	uint64_t rtTilesSerial;
	float rtTilesSide, rtTilesRef;
	id<MTLTexture> rtOut;
	int rtFailed, rtTraced;
	// (test: 4b's cost, mc_ao_rt_times) GPU timer of ao_rt_trace: its compute pass's start and end timestamps, a ring of
	// AO_TIME_RING frames; on from the first mc_ao_rt_times call
	id<MTLCounterSampleBuffer> times;
	int timesOn, timesTried, timeFrame, timeCount;
	uint64_t timeLast[4];
	MTLTimestamp cpu0, gpu0;
	double timeSum;
} AoState;
#define AO_TIME_RING 4

static id<MTLRenderPipelineState> aoPso(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *fragment, char *err, int errCap) {
	NSError *e = nil;
	id<MTLFunction> fs = [lib newFunctionWithName:fragment];
	id<MTLFunction> vs = [lib newFunctionWithName:@"ao_vs"];
	if (!fs || !vs) {
		snprintf(err, errCap, "%s: missing function", fragment.UTF8String);
		[fs release];
		[vs release];
		return nil;
	}
	MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
	pd.label = fragment;
	pd.vertexFunction = [vs autorelease];
	pd.fragmentFunction = [fs autorelease];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
	if (!p) snprintf(err, errCap, "%s pipeline: %s", fragment.UTF8String, e.localizedDescription.UTF8String);
	return p;
}

// Compiles the passes (source = ShadeMsl.prelude + ao.metal). NULL with the message in err on failure.
AoState *mc_ao_new(Ctx *ctx, const char *source, char *err, int errCap) {
	@autoreleasepool {
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = mc_math();
		NSError *e = nil;
		id<MTLLibrary> lib = [ctx->device newLibraryWithSource:[NSString stringWithUTF8String:source] options:o error:&e];
		if (!lib) {
			snprintf(err, errCap, "%s", e.localizedDescription.UTF8String);
			return NULL;
		}
		AoState *s = calloc(1, sizeof(AoState));
		s->lib = lib;
		s->source = [[NSString alloc] initWithUTF8String:source];
		s->gtao = aoPso(ctx->device, lib, @"ao_gtao", err, errCap);
		s->temporal = s->gtao ? aoPso(ctx->device, lib, @"ao_temporal", err, errCap) : nil;
		if (!s->gtao || !s->temporal) {
			[s->gtao release];
			[s->temporal release];
			[s->source release];
			[lib release];
			free(s);
			return NULL;
		}
		return s;
	}
}

void mc_ao_free(AoState *s) {
	if (!s) return;
	[s->gtao release];
	[s->temporal release];
	[s->raw release];
	[s->hist[0] release];
	[s->hist[1] release];
	[s->lib release];
	[s->source release];
	[s->rtTrace release];
	[s->rtTilesPso release];
	[s->rtCutout release];
	[s->rtTable release];
	[s->rtTexels release];
	[s->rtNoBuffer release];
	[s->rtTiles release];
	[s->rtOut release];
	[s->times release];
	free(s);
}

// (phase 4) The traced passes' pipelines: the AO library again with SHADE_AO_RT; ao_rt_trace with ao_rt_cutout linked in, and
// ao_rt_light_tiles. On failure the reason is logged once and the pass keeps its march alone from then on.
static int aoRtPrepare(AoState *s, id<MTLDevice> dev) {
	if (s->rtTrace) return 1;
	if (s->rtFailed) return 0;
	@autoreleasepool {
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = mc_math();
		NSError *e = nil;
		NSString *src = [@"#define SHADE_AO_RT 1\n" stringByAppendingString:s->source];
		id<MTLLibrary> lib = [[dev newLibraryWithSource:src options:o error:&e] autorelease];
		id<MTLFunction> kernel = lib ? [[lib newFunctionWithName:@"ao_rt_trace"] autorelease] : nil;
		id<MTLFunction> cutout = lib ? [[lib newFunctionWithName:@"ao_rt_cutout"] autorelease] : nil;
		id<MTLFunction> tiles = lib ? [[lib newFunctionWithName:@"ao_rt_light_tiles"] autorelease] : nil;
		if (kernel && cutout && tiles) {
			MTLComputePipelineDescriptor *d = [[MTLComputePipelineDescriptor new] autorelease];
			d.label = @"mcopt shade: AO traced shadows";
			d.computeFunction = kernel;
			MTLLinkedFunctions *linked = [[MTLLinkedFunctions new] autorelease];
			linked.functions = @[cutout];
			d.linkedFunctions = linked;
			s->rtTrace = [dev newComputePipelineStateWithDescriptor:d options:0 reflection:nil error:&e];
			if (s->rtTrace) s->rtCutout = [[s->rtTrace functionHandleWithFunction:cutout] retain];
			if (s->rtTrace) s->rtTilesPso = [dev newComputePipelineStateWithFunction:tiles error:&e];
		}
		if (!s->rtTrace || !s->rtCutout || !s->rtTilesPso) {
			fprintf(stderr, "[mcopt] shade: traced shadows unavailable: %s\n", e ? e.localizedDescription.UTF8String : "missing function");
			[s->rtTrace release];
			[s->rtCutout release];
			[s->rtTilesPso release];
			s->rtTrace = nil;
			s->rtCutout = nil;
			s->rtTilesPso = nil;
			s->rtFailed = 1;
			return 0;
		}
		s->rtNoBuffer = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
		return 1;
	}
}

// (test) The trace pass's timer: a timestamp sample buffer, if the device samples at stage boundaries.
static void aoTimesInit(AoState *s, id<MTLDevice> device) {
	s->timesTried = 1;
	if (![device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) return;
	for (id<MTLCounterSet> set in device.counterSets) {
		if (![set.name isEqualToString:MTLCommonCounterSetTimestamp]) continue;
		MTLCounterSampleBufferDescriptor *d = [[MTLCounterSampleBufferDescriptor new] autorelease];
		d.counterSet = set;
		d.storageMode = MTLStorageModeShared;
		d.sampleCount = AO_TIME_RING * 2;
		s->times = [device newCounterSampleBufferWithDescriptor:d error:nil];
		[device sampleTimestamps:&s->cpu0 gpuTimestamp:&s->gpu0];
		break;
	}
}

// (test) Adds ring slot r's trace time (ms) to the sum once its frame completed (its samples are new).
static void aoTimesCollect(AoState *s, id<MTLDevice> device, int r) {
	MTLTimestamp cpu1, gpu1;
	[device sampleTimestamps:&cpu1 gpuTimestamp:&gpu1];
	if (gpu1 <= s->gpu0 || cpu1 <= s->cpu0) return;
	double nsPerTick = (double) (cpu1 - s->cpu0) / (double) (gpu1 - s->gpu0);
	NSData *data = [s->times resolveCounterRange:NSMakeRange((NSUInteger) (2 * r), 2)];
	if (data.length < 2 * sizeof(MTLCounterResultTimestamp)) return;
	const MTLCounterResultTimestamp *ts = data.bytes;
	uint64_t a = ts[0].timestamp, b = ts[1].timestamp;
	if (a == MTLCounterErrorValue || b == MTLCounterErrorValue || a == 0 || b <= a || a == s->timeLast[r]) return;
	s->timeLast[r] = a;
	s->timeSum += (double) (b - a) * nsPerTick / 1e6;
	s->timeCount++;
}

// (test: 4b's cost) The trace pass's mean GPU ms (out[0]) over the frames timed since the last call (out[1]); the first call
// turns the timer on. Zeros without timestamp support.
void mc_ao_rt_times(AoState *s, float *out) {
	s->timesOn = 1;
	out[0] = s->timeCount > 0 ? (float) (s->timeSum / s->timeCount) : 0.0f;
	out[1] = (float) s->timeCount;
	s->timeSum = 0;
	s->timeCount = 0;
}

// (phase 4) Encodes the traced passes on cb against gi's published scene: (4b, lights asked for) ao_rt_light_tiles when the
// scene, its side or the level reference changed, then ao_rt_trace. Returns its target, or nil (nothing traced: no scene yet,
// the pipelines failed). p: the AoParams (rt.w the side, rtShape.z the sun, rtLights.x the rays per pixel, rtLights.y the
// level reference).
// The scene, its section structures, texels and lights stay alive until cb completes: a later publication releases them on the
// render thread while this frame may still be on the GPU.
static id<MTLTexture> aoRtTrace(AoState *s, id<MTLCommandBuffer> cb, id<MTLDevice> dev, GiState *gi, id<MTLTexture> depth,
	const float *p, int paramBytes, int width, int height, int liveW, int liveH) {
	GiScene *g = &gi->current;
	if (!g->scene || !aoRtPrepare(s, dev)) return nil;
	if (!s->rtOut || (int) s->rtOut.width != width || (int) s->rtOut.height != height) {
		[s->rtOut release];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:width height:height mipmapped:NO];
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
		s->rtOut = [dev newTextureWithDescriptor:td];
		s->rtOut.label = @"mcopt shade: AO traced shadows";
		if (!s->rtOut) return nil;
	}
	id<MTLBuffer> texels = g->texels ? g->texels : s->rtNoBuffer;
	if (!s->rtTable || s->rtTexels != texels) {
		MTLIntersectionFunctionTableDescriptor *td = [[MTLIntersectionFunctionTableDescriptor new] autorelease];
		td.functionCount = 1;
		id<MTLIntersectionFunctionTable> table = [s->rtTrace newIntersectionFunctionTableWithDescriptor:td];
		if (!table) return nil;
		[table setFunction:s->rtCutout atIndex:0];
		[table setBuffer:texels offset:0 atIndex:0];
		[s->rtTable release];
		[s->rtTexels release];
		s->rtTable = table;
		s->rtTexels = [texels retain];
	}
	// (4b) the light tiles: (side/8)^3 tiles of 8 one-based light indices and a bound (ao.metal AO_RT_TILE_STRIDE), remade for
	// a new scene, side or level reference
	float side = p[23], ref = p[29];
	bool lights = p[28] > 0.0f && g->lights && g->lightCount > 0;
	id<MTLBuffer> lightBuffer = g->lights ? g->lights : s->rtNoBuffer;
	if (lights) {
		NSUInteger n = ((NSUInteger) side + 7) / 8, bytes = n * n * n * 9 * sizeof(uint32_t);
		if (!s->rtTiles || s->rtTiles.length < bytes) {
			[s->rtTiles release];
			s->rtTiles = [dev newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
			s->rtTiles.label = @"mcopt shade: AO traced light tiles";
			s->rtTilesSerial = 0;
			if (!s->rtTiles) return nil;
		}
		if (s->rtTilesSerial != g->serial || s->rtTilesSide != side || s->rtTilesRef != ref) {
			uint32_t count = g->lightCount;
			id<MTLComputeCommandEncoder> t = [cb computeCommandEncoder];
			t.label = @"mcopt shade: AO traced light tiles";
			[t setComputePipelineState:s->rtTilesPso];
			[t setBytes:p length:paramBytes atIndex:0];
			[t setBuffer:lightBuffer offset:0 atIndex:3];
			[t setBytes:&count length:sizeof(count) atIndex:4];
			[t setBuffer:s->rtTiles offset:0 atIndex:5];
			[t dispatchThreads:MTLSizeMake(n, n, n) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
			[t endEncoding];
			s->rtTilesSerial = g->serial;
			s->rtTilesSide = side;
			s->rtTilesRef = ref;
		}
	}
	float q[64];
	memcpy(q, p, (size_t) paramBytes);
	if (!lights) q[28] = 0.0f; // (no lights in this scene: none traced)
	int w = liveW > 0 ? MIN(liveW, width) : width, h = liveH > 0 ? MIN(liveH, height) : height;
	if (s->timesOn && !s->timesTried) aoTimesInit(s, dev);
	id<MTLComputeCommandEncoder> c;
	if (s->timesOn && s->times) {
		int r = s->timeFrame++ % AO_TIME_RING;
		aoTimesCollect(s, dev, r);
		MTLComputePassDescriptor *cp = [MTLComputePassDescriptor computePassDescriptor];
		cp.sampleBufferAttachments[0].sampleBuffer = s->times;
		cp.sampleBufferAttachments[0].startOfEncoderSampleIndex = (NSUInteger) (2 * r);
		cp.sampleBufferAttachments[0].endOfEncoderSampleIndex = (NSUInteger) (2 * r + 1);
		c = [cb computeCommandEncoderWithDescriptor:cp];
	} else {
		c = [cb computeCommandEncoder];
	}
	c.label = @"mcopt shade: AO traced shadows";
	[c setComputePipelineState:s->rtTrace];
	mc_shade_bind_compute(c);
	[c setBytes:q length:paramBytes atIndex:0];
	[c setAccelerationStructure:g->scene atBufferIndex:1];
	[c setIntersectionFunctionTable:s->rtTable atBufferIndex:2];
	[c setBuffer:lightBuffer offset:0 atIndex:3];
	[c setBuffer:lights ? s->rtTiles : s->rtNoBuffer offset:0 atIndex:5];
	[c setTexture:depth atIndex:0];
	[c setTexture:s->rtOut atIndex:1];
	for (id<MTLAccelerationStructure> leaf in g->leaves) [c useResource:leaf usage:MTLResourceUsageRead];
	[c useResource:texels usage:MTLResourceUsageRead];
	[c dispatchThreads:MTLSizeMake((NSUInteger) w, (NSUInteger) h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	NSArray *keep = [[NSArray alloc] initWithObjects:g->scene, g->leaves ? g->leaves : @[], texels, lightBuffer, s->rtTrace, s->rtTable, nil];
	[cb addCompletedHandler:^(id<MTLCommandBuffer> done) { [keep release]; }];
	s->rtTraced = (p[26] > 0.0f ? 1 : 0) | (lights ? 2 : 0);
	return s->rtOut;
}

// (phase 4) What the last mc_ao_render traced: 1 the sun (ShadeAo: the terrain then takes the contact channel at full
// strength), 2 the placed lights; 0 nothing.
int mc_ao_traced(AoState *s) {
	return s ? s->rtTraced : 0;
}

static id<MTLTexture> aoTarget(id<MTLDevice> dev, int w, int h, NSString *label) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:w height:h mipmapped:NO];
	td.storageMode = MTLStorageModePrivate;
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	id<MTLTexture> t = [dev newTextureWithDescriptor:td];
	t.label = label;
	return t;
}

static void aoPass(id<MTLCommandBuffer> cb, id<MTLTexture> out, id<MTLRenderPipelineState> p, NSString *label, const void *params,
	int paramBytes, id<MTLTexture> t0, id<MTLTexture> t1, id<MTLTexture> t2, int liveW, int liveH) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = out;
	rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	// the live part only (TAAU dynamic resolution), as the render area and the viewport: the tiles past it cost nothing
	int sub = liveW > 0 && liveH > 0 && (liveW < (int) out.width || liveH < (int) out.height);
	if (sub) {
		rp.renderTargetWidth = (NSUInteger) MIN(liveW, (int) out.width);
		rp.renderTargetHeight = (NSUInteger) MIN(liveH, (int) out.height);
	}
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	r.label = label;
	[r setRenderPipelineState:p];
	if (sub) [r setViewport:(MTLViewport) {0, 0, MIN(liveW, (int) out.width), MIN(liveH, (int) out.height), 0, 1}];
	mc_shade_bind_render(r);
	[r setFragmentBytes:params length:paramBytes atIndex:0];
	if (t0) [r setFragmentTexture:t0 atIndex:0];
	if (t1) [r setFragmentTexture:t1 atIndex:1];
	if (t2) [r setFragmentTexture:t2 atIndex:2];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
}

// One frame of AO from depth (the main depth) into the next history target, width x height (the AO targets' size; they are
// remade when it changes, and the history is then invalid: AoParams.temporal.z must be 0 that frame). Returns the history
// texture written (an MTLTexture*, owned by the state: valid until the size changes or mc_ao_free), or 0.
// gi: path tracing's near scene for the traced shadows (phase 4), or NULL; params' rt.w (byte 92) asks for them (128 bytes of
// AoParams: rtShape.z the sun, rtLights.x the lights).
uint64_t mc_ao_render(Enc *enc, AoState *s, id<MTLTexture> depth, const void *params, int paramBytes, int width, int height, int liveW,
	int liveH, GiState *gi) {
	if (!enc || !s || !depth || width <= 0 || height <= 0 || paramBytes > 256) return 0;
	s->rtTraced = 0;
	@autoreleasepool {
		id<MTLDevice> dev = enc->ctx->device;
		if (!s->raw || s->width != width || s->height != height) {
			[s->raw release];
			[s->hist[0] release];
			[s->hist[1] release];
			s->raw = aoTarget(dev, width, height, @"mcopt shade: AO raw");
			s->hist[0] = aoTarget(dev, width, height, @"mcopt shade: AO history 0");
			s->hist[1] = aoTarget(dev, width, height, @"mcopt shade: AO history 1");
			s->width = width;
			s->height = height;
			s->cur = 0;
		}
		if (!s->raw || !s->hist[0] || !s->hist[1]) return 0;
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		if (!cb) return 0;
		int prev = s->cur, next = 1 - s->cur;
		// (phase 4) the traced sun first; without it ao_gtao must not read its slot (rt.w = 0), which gets a texture of the
		// right type that this frame does not write
		float p[64];
		memcpy(p, params, (size_t) paramBytes);
		id<MTLTexture> traced = nil;
		if (gi && paramBytes >= 128 && p[23] > 0.0f) traced = aoRtTrace(s, cb, dev, gi, depth, p, paramBytes, width, height, liveW, liveH);
		if (!traced && paramBytes >= 128) p[23] = 0.0f;
		params = p;
		aoPass(cb, s->raw, s->gtao, @"mcopt shade: AO (GTAO)", params, paramBytes, depth, traced ? traced : s->hist[prev], nil, liveW, liveH);
		aoPass(cb, s->hist[next], s->temporal, @"mcopt shade: AO temporal", params, paramBytes, s->raw, s->hist[prev], depth, liveW, liveH);
		s->cur = next;
		return (uint64_t) s->hist[next];
	}
}

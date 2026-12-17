# Realistic style (`mcopt.shade.look=realistic`)

The photographic end of the engine, for play with a labPBR resource pack. It is built in phases, one branch each:

| Phase | What | State |
|---|---|---|
| 0 | `mcbench-run --resourcepack <zip\|dir>\|none`, `mcbench-setup-official` (no Prism) | done, used in the runs below |
| 1 | the style, the rest of labPBR, SSR on glossy blocks | done, seen and timed in the game |
| 2 | soft block edges (shading from the block occupancy) | done, seen and timed in the game |
| 3 | GTAO (quality, ultra, Realistic) | done, seen and timed in the game (no bent normals yet) |
| 3b | natural terrain in the mesher (slopes for steps; render only, collision stays blocky) | done, seen in the game (user's choice 2026-12-07: this rather than full marching cubes); off in `profile=realistic` since 2026-12-08 (user's choice: cubes with rounded edges, phase 2) |
| 3c | smooth shading of the natural terrain (corner normals in the quad records, vanilla's cube AO out on the slopes) | done, seen and timed in the game; only with 3b, so off with it |
| 3d | parallax occlusion mapping with the labPBR height, with its own shadows | done, seen and timed in the game |
| 4 | hardware ray tracing on Ultra (spike first; branch `realistic/rt`) | spike done (full path tracing measured); 4a traced sun and 4b block-light shadows in (off by default); path tracing made affordable: the cutout's depth pre-pass under path tracing (route 64.5 -> 29.6 ms at Balanced, off 30.3; forest 55 -> 28, off 23) |
| B | built-in materials: vanilla blocks shine without a pack (branch `realistic/builtin-materials`) | done, seen and timed in the game |
| C | contact shadows and specular occlusion from the GTAO pass (branch `realistic/light`) | done, seen and timed in the game |
| land | the phases above merged onto `main` (branch `realistic/land`, 2026-12-13) | done, seen and timed in the game, path tracing checked |

## Landing on `main` (branch `realistic/land`, 2026-12-13)

The phase branches started from 2.0.2 (`0e44a746`); `main` had moved 164 commits on (PTGI, #110's labPBR SSR, the ore
masks, the lava emissives). One merge of `realistic/phase3d-pom` instead of 14 cherry-picks (the same ShadeLook conflict in
nearly every commit), with these decisions:

- **ShadeLook layout.** `main`'s fields keep their offsets (lava 1216 / 1232, GI 1248 / 1264, `pbrSsr` 1280). The realistic
  fields follow: `pbr2` 1296, `pbr3` 1312, `occOrigin` 1328, `ao` 1344, `pom` 1360. `SIZE` is 1376 in every variant:
  `shade_look.metal` pads the GI slots without `MCOPT_GI` (`_giPad`) and `pbrSsr` without `SHADE_PBR_SSR` (`_ssrPad`), so
  the realistic fields sit at the same place in every terrain library. The ring slot (`ShadeBindings`, 2560 bytes from
  1024) leaves 1536. The offline tools with a copy of the size (`gipixelcheck/look.h`, `lookcost.h`, `skystrokecheck`) moved
  to 1376.
- **One SSR on glossy blocks.** `main`'s `pbr_ssr.metal` (#110: a ray per pixel, blurred hits, off while a traced scene
  runs) stays; phase 1's `shadeSsrGlossy` is gone, and `pbr2.w` is reserved. Phase 1's measured gate moved into #110's
  weight: no plants or leaves (`!thin && !foliage`; short grass in Optimum Realism has smoothness 0.49 and cost 4.8 ms at
  native before the gate) and the visibility times the material's AO. `mcopt.shade.pbr.ssr` is #110's startup key:
  `profile=realistic` sets it; every other profile keeps #110's default (off). `shade_ssr.metal` keeps only the puddles'
  shared march.
- **roughFresnel.** `main`'s specular (#102) already damps the environment Fresnel by roughness (Lagarde 2011) in every
  style, so `mcopt.shade.pbr.roughFresnel` is gone and `pbr3.x` is reserved. Phase 1's two optimisations were carried
  into `main`'s model: the hard-coded metals (`pbr2.x`, default off) and the sky LUT skipped where the ambient colour
  replaces it (perceptual roughness past 1/1.4); the cloud dome's early-out uses `main`'s cloud weight (gone past
  perceptual roughness 0.55).
- **AO history slot.** `ShadeResources` slot 16 is `main`'s `oreMask`: the AO history (`aoHist`) is slot 17
  (`ShadeAo.RESOURCE`), `SHADE_RESOURCES` 18.
- **POM's variant bit.** `ShadeMsl.GI` took bit 9; `PBR_POM` is bit 10, and the stage key marks POM with bit 30 (29 is the
  traced variant's).
- **Path tracing.** GTAO is off while a traced scene runs (`ShadeAo.strength`: the traced light replaces the ambient terms
  the AO would darken); the GI branch of `shadeLit2`'s call passes no AO. The soft edges and POM stay (they shape the
  surface, not its light); `OwnDump` writes the GI + POM variant too.
- **Grade.** `main`'s outdoor- and cave-dependent Purkinje and black floor stay; the Realistic style's vibrance (0.04) and
  bloom spectrum (0.2) come on top.

Checks (M4 Pro, no game): `validate.sh` ALL OK; `lightingcheck` OK (ShadeLook at 1376 bytes);
`tools/lang/check.py` 883 texts, 0 problems; `pbrcheck` 6/6; `tools/shade/smooth/run.sh` ALL OK. `own/check.sh`: plain OK, and
each of the 66 shaded fragment variants OK in an owncheck process of its own (the one-process run stalled twice in
MTLCompilerService, at 0 % CPU, after many uncached compiles; each variant alone compiles in under a second).

**Timed in the game** (run `land-ab1`, 2026-12-14: M4 Pro, AC, `profile=realistic`, ultra, 3024x1964, DRS off, Optimum
Realism R4.2.2 64x, the route, 15 phases of 20 s: each feature off between full phases, three rounds; GPU ms per frame):

| Phases | Round 1 | Round 2 | Round 3 | Median | The feature costs |
|---|---|---|---|---|---|
| all on | 30.40 | 30.56 | 30.65 | **30.56** | |
| GTAO off (`mcopt.shade.ao=0`) | 29.75 | 29.66 | 29.74 | 29.74 | **0.82** (phase 3: 1.1) |
| POM off (`mcopt.shade.pbr.pom=false`) | 28.50 | 28.55 | 28.27 | 28.50 | **2.06** (phase 3d: 0.85-1.14, ground pose / spin) |
| glossy-block SSR off (`ssrStrength=0`) | 29.30 | 29.30 | 28.89 | 29.30 | **1.26** (#110's march, 24 steps + 10 taps at ultra, with the gate; phase 1's 12 steps: 0.75) |
| soft edges off (`mcopt.shade.edges=0`) | 30.34 | 30.34 | 29.79 | 30.34 | **0.22** (phase 2: 0.2) |

The whole frame is ~3 ms above phase 3d's route (26.4-27.2 ms then): `main`'s 164 commits in between (path-tracing
plumbing, ore masks, clouds) and #110's longer march; not split further. POM on the route (2.06 ms) is the largest item;
its earlier 0.85-1.14 ms were the ground pose and the spin, and phase 3d's own route number priced the execution only.

**Seen in the game** (run `land-look1`, same setup, variant shots inside one run; a test wall of bricks, stone bricks,
cobblestone and oak log with a stone-brick floor built over the torch field and taken down afterwards): POM gives the cobbles
and the bark real relief with their own shadows (flat paint without it); GTAO darkens the plants' feet, step edges and the
ground under trees (amplified diff of `ground_all` / `ground_noao`).

**Path tracing on** (run `ptgi-check2`: `-Dmcopt.shade.experimental=true -Dmcopt.shade.ptgi=true`, the same wall): the GTAO pass
never starts (no "ambient occlusion on" in the log), the shots with and without `mcopt.shade.ao=0` differ only by the noise of
two identical shots (PSNR 41.7 vs 41.5 dB), the wall with POM renders as without path tracing. (Without
`mcopt.shade.experimental` the path tracing is not compiled in at all: run `ptgi-check1` measured nothing.)

## Phase 4: hardware ray tracing (branch `realistic/rt`)

### The spike: `main`'s path tracing on top of the Realistic profile (run `rt-spike1`, 2026-12-14)

Run `rt-spike1`: M4 Pro, AC, `profile=realistic`, ultra, 3024x1964, DRS off, Optimum Realism R4.2.2 64x,
`-Dmcopt.shade.experimental=true`, the route. Path tracing switched live (`mcopt.shade.ptgi`, the level by
`mcopt.shade.ptgi.test.preset`); each group starts with its path-traced phase, so the scene's first build and the GI terrain
variant fall in the group's unrecorded warm-up. GPU ms per frame:

| Phases | Round 1 | Round 2 | Round 3 | Median | Over raster |
|---|---|---|---|---|---|
| raster (6 phases) | 32.21 / 31.12 | 31.00 / 31.06 | 31.60 / 32.27 | **31.36** | |
| path tracing, Balanced (40 %: 1210x786 trace grid, 2 bounces, 64 blocks) | 69.90 | 69.60 | 71.46 | **69.90** | **+38.5** (14.5 fps) |
| path tracing, Ultra (50 %: 1512x982, 3 bounces, 96 blocks) | 92.69 | 80.67 | 85.18 | **85.18** | **+53.8** (11.8 fps) |

The trace grid follows the world raster: at 3024x1964 Balanced traces about 0.95 million locations, three times the 12
December playtest's (1728x1084, about 45 fps there). `PTGI.md` measured 10-13 ms of trace at 864x542 (0.47 million); twice the
locations explain most of the 38 ms. The diag line's GI stage times are 60 s means across path-traced and raster phases and
were not used.

Seen (same run, variant shots in a test room built for it: white concrete walls, a red west wall, an oak floor, a window in
the east wall and a 2x2 hole in the roof, floating over the torch field; taken down afterwards):

- **Morning sun (1500)**: the raster lights the room with the sky's blue ambient; path tracing fills it with the warm light the
  sunlit oak floor bounces onto the ceiling and walls, and the red wall tints its corner. The largest visual difference
  Realistic can get.
- **Midnight with a lantern**: path tracing darkens the far corners and gives the lantern's light a real falloff; the raster is
  plausible here too, the difference is smaller.
- **Outdoors at 10500**: no visible difference.
- **Ultra in the sunlit room is grainy** after the 8 s hold (speckles on the ceiling and walls; Balanced and the night shots are
  clean): three bounces and the 96-block scene in strong sun bounce.

Decision (user, 2026-12-14): first hybrid ray tracing that every M3 or later can afford, shadows from the sun (4a) and the
block lights (4b) traced in the raster path against path tracing's near scene; then make full path tracing affordable for
Realistic.

### 4a: the traced sun (`mcopt.shade.rt.sun`, `.radius`, `.maxDist`; live, off by default for now)

- **The near scene without the path tracer** (`ShadeRtScene`, `ShadePathGi.sceneOnlyFrame`): while a raster pass asks for it and
  path tracing is off, `ShadeChunkGi` keeps building and publishing path tracing's near scene (the blocks within the scene
  cube, 64 blocks by default, one bottom-level structure per section under an instance structure, cut-outs alpha-tested), and
  nothing else of the path tracer runs: no pixel passes, no quality knobs, no GI terrain variant. Needs what the scene needs:
  experimental features (read at startup: their hooks keep the scene current with block edits), an M3 or later, HDR; not
  Improved lighting.
- **The ray** (`ao.metal ao_rt_sun`, compiled only into the AO library's `SHADE_AO_RT` variant, `mcao.m aoRtPrepare`, on its
  first use): in the GTAO pass at half resolution, before `ao_gtao`, a compute pass shoots one shadow ray per pixel from the
  depth's surface (off it along the depth normal) toward a point of the sun's or moon's disc (angular radius `.radius`,
  0.008 rad; a different point each pixel and frame, the AO history averages the penumbra), any hit ends it, the cut-out faces
  run path tracing's alpha test (a copy, `ao_rt_cutout`), the ray stops where it leaves the scene cube. `ao_gtao` takes the
  smaller of it and phase C's screen-space march (the march still finds the grass and mobs the scene lacks); the filter, the
  history and the terrain's use are phase C's, at full strength while traced. The scene, its section structures and texels
  are retained until the frame's command buffer completes (a publication releases the previous scene at once).
- **Cost** (run `rt-sun1`, same setup as `rt-spike1`, 3 alternated rounds, each group starting with the traced phase): traced
  30.93 / 31.01 / 31.27 ms, not traced 31.12 / 31.03 / 30.75: medians **31.01 vs 31.03 ms**, nothing measurable on the route
  (the noise there is about 0.3 ms). The scene's upkeep (CPU snapshots, section builds on the GPU) is inside that too: without
  the traced sun the scene is not built.
- **Seen** (same run, the test room in the morning sun, the ground pose at 11300 and 7000; amplified diffs of on / off): in the
  room the sun patches through the window and the roof hole get sharp, physically sized edges where the shadow map's penumbra
  was wide (the patch on the red wall shrinks by its blurred rim); no acne, no noise in a held view, no light leaks. Outdoors
  the difference is within the shots' own noise: the traced sun can only darken what the shadow map lights, and the shadow map
  already finds the trees and hills there. A hard disc (`.radius` 0) and the default differ little (PSNR 47 dB).
- **Not yet:** replacing the shadow map inside the scene cube instead of darkening it (a coverage channel in the AO history;
  occluders past the cube stay the shadow map's), a menu entry, a default.

### 4b: the traced block light (`mcopt.shade.rt.lights`, `.count`, `.margin`, `.bounce`, `.radius`; live, off by default for now)

Torches, lanterns and glowing blocks cast shadows: the same compute pass as 4a, against the same near scene, before `ao_gtao`.

- **What vanilla's block light already says.** Vanilla floods each light's level outward, one level less per block, around
  whatever is in the way, and a point gets the brightest light that reaches it. Where an occluder stands between a light and a
  point, the flood still arrives around it: there is no shadow, only a longer way. The traced block light asks, per pixel, how
  much block light the lights the point *sees* could give it (their level less the blocks between, L1 to the light's centre:
  what the flood gives where nothing is in the way). Where that is less than the terrain's own block light, the rest came around
  an occluder, and the terrain darkens it to `.bounce` (0.25) of that rest (what bounces around the corner).
- **The lights** (`ao_rt_light_tiles`, run when a new scene is published or the level reference changes): path tracing's
  emitter records (`GiLight`: every light source of the scene cube, with its emission). A light's vanilla level is read back from
  its emission: path tracing's uniform emission is a palette colour with its brightest channel 1 times a level-15 power times
  (level / 15)^2 (`ShadeGiMaterials.uniformEmission`), and `ShadeGiMaterials.levelReference` gives that power; a pack's emission
  map, or a test look's lamp power (`look.lamps`, `look.lampPower`), counts as level 15. Each 8-block tile keeps the 8 lights
  that could give its nearest point the most, and a bound for the ones it could not keep.
- **The rays** (`aoRtSeenLight`): from the pixel's surface, the tile's lights the most promising first, until one is seen: a
  ray to a point of its flame (`.radius`, 0.12 blocks: the penumbra, averaged by the AO history) or of its glowing block's box,
  stopped half a block before a point light (its own torch or lantern can't hide it). Usually one ray: the first light is
  seen. A light behind the face's plane counts as seen (vanilla lights the face from the air in front; the ray can't tell),
  and so does everything no ray answered for: the lights past the tile's list, those past the scene cube (15 less the blocks to
  its face), those left when `.count` (4) rays are spent. So an error can miss a shadow, never make one. The result is vanilla's
  curve (`shadeBlockCurve`, as the terrain's) of that level raised by `.margin` (1 level), into the AO history's w (2 where
  nothing was traced); the curve and not the level, so the history averages a penumbra in light.
- **The terrain** (`shade_m2.metal shadeLit2`): where the history's value is below its own block light's curve, the block light
  keeps `mix(bounce, 1, seen / F(block))`; the floor comes in `ShadeLook.pbr3.x` (was reserved). The held light is
  `SHADE_DYNLIGHT`'s and is never darkened.

**The first model, rejected (run `rt-lights1`, M4 Pro, AC, `profile=realistic`, ultra, 3024x1964, DRS off, Optimum Realism
64x).** It multiplied the block light by the share of its tile's 4 strongest lights' light (luminance x N.L / d^2) that the rays
found arriving. Shots in rt-spike1's test room at midnight with its lantern, an oak pillar in front of it, a torch behind a
2-high stone-brick block: walls, ceiling and the pillar's faces darkened where nothing stood in the way (mean luma 85.5,
-9.3 with it, half the pixels more than 8 darker). The bench's torch field lies under the floating room: its torches, which no
flood fill brings through the floor, counted in the share and were found hidden. Cost (the torch field at midnight from
`spot.night`, held still, 3 alternated rounds): off 19.17 ms, 4 lights 19.84 (+0.67), 8 lights 20.15 (+0.98).

**The model above (run `rt-lights2`, same setup, but the game came up as a 3024x1382 window: the Dell U4320Q was connected,
see `bench/HARNESS.md`).**

| Torch field, still, midnight | Round 1 | Round 2 | Round 3 | Median |
|---|---|---|---|---|
| off | 15.637 | 15.615 | 15.556 | **15.615** |
| at most 4 rays per pixel | 15.865 | 15.852 | 15.783 | **15.852** (+0.24) |
| at most 1 ray per pixel | 15.890 | 15.841 | 15.785 | **15.841** (+0.23) |

1 and 4 rays cost the same: most pixels stop at their first light. At 3024x1964 fullscreen (runs `rt-holdcost2-n1..n3`
below, the build before the hold): +0.39 ms (19.31 -> 19.70 ms, medians of 3 runs), the trace pass 0.37 ms of it.

Seen (same run; diffs against off in one run):

- **The test room from the floor's corner**: the stone-brick block's shadow from the torch behind it, a wedge on the floor
  (0.58 % of the pixels more than 8 darker, 0.87 % with `.bounce` 0). No change where nothing is in the way.
- **The test room, view to the north**: PSNR 46.2 dB against off, mean luma unchanged. The lantern's shadow behind the oak pillar
  hardly shows: the torch lights the same floor to about the same level, and vanilla takes the brightest light, not the sum.
- **The torch field**: the terraces' steps shadow the lower terrace next to them from the torches above (PSNR 42.8 dB, 0.77 %
  more than 8 darker); flat ground and the torches themselves unchanged (rt-lights1 had darkened them).
- **`.margin` 0**: block-sized patterns on the walls (vanilla's smooth lighting between blocks rises above the estimate): 1 is
  the default.

**Not yet:** two lights that both reach a point add in reality, and shadowing one of them halves the light; here the other
explains the level and nothing darkens (the AO history has no channel left for a second value). A light on the other side of
a floor or wall counts as seen for the faces turned away from it, so it can hide a shadow near it. A menu entry, a default (the
cost at 3024x1964 fullscreen: below, with the hold's).

### 4b: block edits the near scene doesn't hold yet (2026-12-17, issue #171)

Liam's note on #171: the scene is published at most every 100 ms, so the terrain can show a new torch's light before the scene
has the torch. Where the tile's other lights can't explain that light, the pass darkens it as light that came around an
occluder: a false shadow, against 4b's rule (an error may miss a shadow, never make one). The same for a wall broken between a
lamp and the terrain (the terrain's light rises, the scene still has the wall). Its two other points: lamps past the cube's
edge are bounded already (`aoRtSeenLight` starts from 15 less the distance to the cube's face); lamps stored at their block's
centre, not at the flame: below, "flames" (Liam: on our branch, its own commit).

**The hold** (`ShadeRtEdits`, `mcopt.shade.rt.lights.hold`, 200 ms; test switch `.test.editHold`):
- `PathGiLevelMixin` (sendBlockUpdated) → `ShadePathGi.lightEdit`: before the light engine has taken the edit, how far it can
  change block light (L1): the largest of the new emission, the old level at the block and its brightest neighbour's less one.
  0 (dark and giving no light: most mining) keeps nothing.
- One entry per section: the box of its edited blocks, that reach, the section's version after the edit. A build holds it once
  it was submitted after a read of the section at that version (`Section.read`, set in `uploadSection`; a read that changed
  nothing counts for the build submitted last), or once the section left the window. Dropped when that build is accepted and
  `.hold` has passed since the edit (the terrain's own catch-up: the light engine, the section's rebuild).
- Up to 4 boxes go to the AO pass (`AoParams.rtHold`, 128 → 256 bytes; more are merged where they grow least). `ao.metal
  aoRtHeld`: no block light is traced within reach + 1 of a box (smooth lighting reads the neighbours); such a pixel writes 3,
  and `ao_temporal` sets it untraced at once: the history's answers predate the edit (blended at 0.15 a frame they kept the
  darkening for several frames).
- Test switch `mcopt.shade.ptgi.test.publishMs` (live, 100) in `ShadeChunkGi.publish`: a longer wait between publications, so
  a bench can make the scene lag behind an edit.

**Measured** (run `rt-hold2`, M4 Pro, AC, `profile=realistic`, 3024x1382 window (Dell connected), rt-lights2's test room at
midnight; a torch placed on the floor in view, shot every frame; hold off and on alternated in one run; 1/4-scale luma over
the 35k pixels the torch brightens by more than 6: `tools/shade/rthold/holdcmp.py`):
- **The scene held back** (`publishMs` 400, a dark block set 0.15 s before the torch): off, the torch's light arrives at
  73 % of its rise and creeps to 77 % over the 24 frames shot (0.3 s): 30 % of those pixels more than 8 levels below settled, 5.3
  darker on average than on. On: 95 % in the first frame, 99 % at the 24th, 0.2 % more than 8 below. Pixels elsewhere brighter
  than settled (shadows given up while held): 0.21 % throughout, as before the edit.
- **As it happens** (100 ms, no block before): off, 73 % for 3 frames, then 86, 93, 96 %; on, 95 % in the frame the light
  arrives. (The light arrived 3 frames later in the on sequence, so this pair alone doesn't prove it.)

Not covered: an edit whose new light reaches the terrain in the frame of the edit (the terrain reads the AO history of the
frame before); edits while 4b is off are not kept, so switching it on next to one can show it once.

**Its cost** (runs `rt-holdcost2-n1..n3` / `-g1..g3`, M4 Pro, AC, `profile=realistic`, 3024x1964 fullscreen, Optimum Realism
64x, rt-lights2's torch field at midnight held still; the build before the hold (9f053a1c) and with it alternated, n1 g1 n2 g2
n3 g3, each with the same timer; in each run 4 phases of 12 s in 3 rounds, their order rotated; `tools/shade/rthold/costcmp.py`).
Test switches: `mcopt.shade.rt.test.gpuTimer` (live: the trace pass's GPU time from its compute pass's timestamps, printed
every second), `mcopt.shade.rt.lights.test.holdBoxes` 0..4 and `.test.holdNear` (live: made-up boxes, reach 15, 300 blocks
below the camera, every pixel tests them and none is held; or around the camera, the pixels near it held),
`.test.editTime` (live: the client thread's time in `lightEdit` and `lightHolds`, printed every 2 s).

| Trace pass, ms (median of the 3 rounds) | n / g 1 | n / g 2 | n / g 3 |
|---|---|---|---|
| without the hold (9f053a1c) | 0.365 | 0.393 | 0.366 |
| with it, nothing held | 0.382 | 0.390 | 0.432 |
| with it, 4 boxes tested by every pixel | 0.384 | 0.386 | 0.441 |
| with it, the pixels near the camera held | 0.223 | 0.233 | 0.277 |

- **Always (nothing held):** not resolved. With - without: +0.016, -0.003, +0.067 ms by pair, +0.025 between the medians, while
  one build's runs differ by up to 0.03 (without) and 0.05 ms (with; g3 was slower throughout, 4b off included: 20.05 against
  19.26 and 19.36 ms). By frame (4b on - off in the same run): +0.40 ms without, +0.43 with. So at most a few hundredths of a
  ms of a 19.6 ms frame.
- **While edits are held** (same run, so this one is resolved): 4 boxes cost nothing measurable, +0.002, -0.004, +0.009 ms
  against nothing held; held pixels don't trace, so the pass gets cheaper (-0.16 ms with the pixels within about 24 blocks
  held).
- **Client thread** (run `rt-holdcost-g1`, a 16x4x16 fill near the camera, 1024 blocks in one update, 3 times each way;
  `.test.editTime`): placing or removing glowstone 0.15 to 0.39 us an edit once warm (0.16 to 0.40 ms per fill), the first
  fill 1.27 us an edit and one edit 0.47 ms (JIT or the scene's lock); dark edits (stone set and removed in the air at y 150,
  reach 0) 0.09 to 0.18 us, the first 0.52. `lightHolds` 0.5 to 3 us a frame. The rest of the frame's edit work (the chunk rebuild,
  the light engine) is far larger.
- `gputimes.csv`'s `busyUs` is no frame cost here: in g1 and in a run with Instruments attached it rose from 21 to 57 ms for
  phases at an unchanged 50 fps (the command buffers' spans overlapping; HARNESS.md, gpu.gpuMsPerFrame). Instruments'
  Metal System Trace without the shader timeline wrote 15 GB for 200 s of this scene and didn't finish writing in 25 min.

### 4b: flames, point lights where the flame is (2026-12-17, issue #171)

Liam's third point on #171: torches and lanterns were point lights at their block's centre. His answer: on our branch, its own
commit, path tracing can use it too; offset lamps must stay out of the point groups (`giGroupLight` takes members at the cells'
centres).

- **Where** (`ShadeGiMaterials.flame`): a non-solid emitter's cell writes `emission.w` = 4 plus its offset from the centre, 5 bits
  an axis in 1/32 block (16: none); 1 stays the centre (the only readers of `emission.w` test 2, 3 and < 0). Torches as their
  particles in 26.3 (`TorchBlock`, `RedstoneTorchBlock`: 0.7 up; `WallTorchBlock`, `RedstoneWallTorchBlock`: 0.92 up and 0.27
  toward the wall, as 6/32, 13/32 and 9/32), a lantern the middle of its body (`template_lantern` 0 to 7/16,
  `template_hanging_lantern` 1/16 to 8/16). Soul and copper torches are the same two classes (26.3's `Blocks`), copper lanterns a `LanternBlock`
  (`WeatheringLanternBlock`). Candles, campfires, end
  rods and the like stay at their centres.
- **Native** (`mcgi.m giFlameOffset`): the point light's `position` takes the offset, still inside its block, so the native and
  shader code that finds a light's cell by truncating its position is unchanged. `mcgi.h giOffCentre` keeps such a light out of
  `giFindPointGroups`; a moved flame (a wall torch turned) counts as a light edit.
- **4b** (`ao.metal aoRtSource`): the vanilla level is still estimated from the block's centre (the flood fill starts there);
  the rays aim at the flame.
- Test switch `mcopt.shade.ptgi.test.flame` (live, default true; false: the centres, as before; a change rescans the sections).
- Offline: `tools/shade/gipixelcheck/placed_light_groups.h` decodes a torch's code and checks that an off-centre light breaks a
  3x3 group and a centred one restores it. `run.sh --quick` passes but for `layouts.py`'s ShadeLook check, which fails on this
  branch since 5ef19b69 (`SIZE` is a plain constant here; it passes on main), not from this change.

**Seen** (runs `rt-flame1..3`, M4 Pro, AC, `profile=realistic`, 3024x1964 fullscreen, vanilla textures, rt-lights2's test room at
midnight with a wall torch beside a 2-high stone-brick block on the north wall, a hanging lantern, and a lantern behind a row
of bottom slabs; flame off and on alternated in one run, and the same setting shot twice for the noise):

| | off -> on: mean abs diff | > 8 darker | > 8 brighter | same setting twice |
|---|---|---|---|---|
| path tracing (Balanced), the wall torch | 5.57 | 10.8 % | 6.6 % | 0.64, 0 % |
| path tracing, the lantern behind the slabs | 2.82 | 7.0 % | 0.1 % | 0.67, 0 % |
| 4b, the room and the wall (all lights) | 0.40 to 0.67 | 0 to 0.04 % | 0 to 0.01 % | 0.11, 0.66, 0 % |
| 4b, the lantern behind the slabs as the only light | 0.36, 0.69 | 0.57 % | 0 % | 0.33, 0.67, 0 % |

- Path tracing: the wall torch's glow gathers on the wall around its head, the stone-brick block's shadow edges on the ceiling
  move (the flame 0.4 higher); with the lantern's flame below the slabs' top, the slabs shade more of the wall and floor
  beyond them; mean luma 1.2 to 1.3 lower.
- 4b: with the room's other lights a seen one explains the level (vanilla takes the brightest light), so nothing changes there.
  With the lantern alone, the slabs now shadow the wall beside their end and the oak pillar's side: the flame (0.22 high) is
  below their top (0.5), the centre was level with it.

### 4a and 4b onto CORTAO: on hold (2026-12-15)

Upstream took CORTAO (#136) as the one AO pass; 4a and 4b live in #140's GTAO pass and lean on phase C (#142). Porting them
into CORTAO now would collide twice: andreaselias' open #145 (screen-space bounce light, issue #139) changes the same places
the traced shadows need (`ShadeAo.java`'s allocation and render, `mcshade.m mc_shade_ao`, the AO blocks of `shade_m2.metal
shadeLit2`, `terrain_own.metal shadeOwnOther` and `shade_look.metal ShadeResources`), and Gael plans to port phase C onto
CORTAO, which 4a builds on (its filter, history and terrain use are phase C's). CORTAO's history is RG16F (visibility, linear
depth) with no channel for the traced sun or block light; 4a and 4b used GTAO's RGBA history's z and w. What they show is
modest besides (4a: rooms' sun patches get sharp edges, outdoors within the noise; 4b: 0.6 to 0.8 % of the pixels).

When #145 has landed and phase C is on CORTAO: give the traced shadows a target and history of their own (their own pass
after the depth, not inside the AO pass), so they need nothing of the AO pass's format; that also gives 4b its second
channel (two lights that both reach a point) and 4a the coverage it needs to replace the shadow map inside the scene cube.

### Path tracing made affordable, step 0: where its cost under Realistic is (2026-12-14)

All runs: M4 Pro 16-core GPU, AC, `profile=realistic`, ultra, 3024x1964 fullscreen, DRS off, Optimum Realism R4.2.2 64x,
`-Dmcopt.shade.experimental=true`, path tracing at Balanced (`mcopt.shade.ptgi.test.preset=balanced`) unless said. GPU ms per
frame (`gpu.gpuMsPerFrame`); phases with the same settings in one run differ by up to 15 ms at the still pose, so only
differences well above that count.

**Not the trace.** Run `pt-cost1` (the route, 3 alternated rounds, medians): off 32.79; Balanced at its 40 % grid 71.01, at 33 %
72.63, at 25 % 70.17; at 25 % with bounce on a quarter of the texels (`test.bounceScale=25`) 66.99, with one bounce 70.52. The
grid took effect (1210x786, 1008x655, 756x491 in the log). The diag line's GI stages over those phases: trace 1.3 to 1.5 ms,
denoise 0.1 to 0.4, compose 0.8, refits 0.3 to 1.0, scene builds 0 to 0.9: about 5 ms of path tracing's own work, while the
frame grows by 38.

**The opaque world pass in path tracing's capture layout.** The per-encoder GPU profile (`-Dmcopt.metal.trace=AB1+N`,
`profileEncoders=80`, 100 frames; runs `ptprof-off`, `ptprof-on2`, `ptprof-on-nopbr`) at a still pose (the bench overview at
noon): the opaque terrain's encoders (before `own frag cull`, the split's parts) take 14 ms of fragment time without path
tracing, 31 ms with it and the pack's maps off (`mcopt.shade.pbr=false`), and 74 ms with both (one encoder alone 58 to 64 ms);
the whole frame 37, 56 and 90 to 108 ms. While path tracing runs, the world pass draws into four targets (the scene, the
material and the replaced light in RGBA16F, the raster depth in R32F) with the terrain's GI variant (`ShadeMsl.GI`, function
constant 42 `SO_GI`).

Narrowed down, each by phases switched in one run (still pose, path tracing on unless said):

- Realistic's features (runs `ptfeat1`): POM off 123.6, soft edges off 103.0, built-in materials off 105.8, SSR off 121.1,
  contact shadows off 110.7, against 109.7 / 107.0; labPBR off 54.8; path tracing off 37.8.
- labPBR's parts (`ptfeat2`): normal strength 0 105.3, specular 0 119.7, emission 0 109.6, single tap 93.5, against 95.4 / 98.2;
  all three at 0 (no pack map read at all) 55.2; labPBR off 53.1; path tracing and labPBR off 27.6.
- Path tracing's own switches (`ptfeat3`): highlights off 92.0, reflections off 92.2, the Performance level 93.2, the player
  off 89.8, light cache and block models off 90.1, look switches off 95.3, against 94.7 / 119.1; off 39.4.
- Four targets alone (a stand-alone Metal program, `mrt.m` in the session's scratchpad): a fragment shader of 2, 12 or 24
  mipmapped taps into a 4096^2 atlas at 3024x1964 costs the same writing one RGBA16F target or the four capture targets
  (ratio 1.00 at each).
- The receiver's guide (`SoGiReceiver`, handed down by pointer) compiled to nullptr (experiment build X1, run `ptprof-x1`): the
  big encoder 53.1 ms against 57.8 (`ptprof-ptcost1`). `shadeLit2` always inlined (X2, `ptprof-x2`): the encoder splits in two,
  27.7 + 32.0 ms. Neither is the cause.

So the terrain's fragment shader costs about four times as much per pixel in the GI variant with a pack's maps as without
path tracing, and twice as much without the maps; not through its outputs, the receiver code, a feature or path tracing's
switches. Inference: the GI variant's code (the MCOPT_GI blocks of the shared shaders on top of Realistic's PBR shading)
crosses a register limit, and the pack's texture taps, which the occupancy hid before, now wait. What would tell: an Xcode GPU
frame capture of one path-traced frame (the terrain pipelines' registers, spills, occupancy and time per draw, GI variant
against plain). This is the lever for affordable path tracing under Realistic: the world pass is 60 of the 70 ms it adds.

### Path tracing made affordable, step 1: Instruments on the game (2026-12-14)

**How.** `xcrun xctrace record` (Xcode 27.2) attached to one bench run (the still pose; ab1 without path tracing 35 s, ab2
Balanced 35 s; 784 and 287 frames in the windows read, 27 and 9.9 fps), with the Metal System Trace template patched: its
recording state (an `XRInstrumentControlState` in the template's keyed archive) takes `shaderprofiler=true` (the trace's
summary then says "Shader Timeline: Enabled") and `counterprofile=3` ("Counter Set: Performance Limiters"; 2 Raw Limiters, 4
Performance Utilizations, 5 Render Basic, 8 Memory 1); `tools/gputrace/template.py` writes it, `tools/gputrace/shaders.py`
reads the recording per time window. Exported tables: `metal-gpu-intervals` (GPU time per encoder),
`metal-shader-profiler-shader-list` (each compiled shader's code range, so its size in bytes, and when it was loaded),
`gpu-shader-profiler-interval` (shader profiler samples: a PC and a duration), `graphics-compiler-spill-events` (per encoder,
the bytes its pipelines spill). What it doesn't give on this M4 Pro under macOS 27.2: the hardware counters (only "RT Unit
Active" is recorded, whatever counter set the template names, with or without the shader timeline, also with the counter
device set to this GPU's registry ID), and the samples carry one PC per shader (its entry), so no time per line.

**Results.**

- Fragment time of the terrain's encoders: about 20 ms per frame without path tracing, 77 with it (27.0 + 42.7 + 7.6).
- The samples, attributed to shaders by code range and load time (the driver reuses addresses): two of the terrain's GI
  pipelines take the growth, `shade_own_fs` (5) and (6) with 60.7 and 47.6 sample-ms per frame, against the plain pair (36)
  and (37) with 13.9 and 10.7; all `shade_own_fs` 164 against 49 (3.3 times).
- The GI pipelines are smaller: 58.5 and 55.3 KB of code against 64.6 and 61.4 KB.
- They spill less: the terrain's encoders carry pipelines spilling 224, 240, 176 and 112 bytes (and 64) without path tracing,
  96 and 80 (and 64) with it.
- The opaque pipelines' attachments (`ownAttachments`, `mcown.m`): every target written in full, no blending, so nothing that
  would switch hidden surface removal off.

So step 0's inference doesn't hold as written: the GI variant neither spills more nor has more code. Still open are
occupancy (registers used without spilling) and the memory side of the pack's taps, which only the counters or Xcode's
pipeline statistics show. For those, the mod can now write one frame as a `.gputrace`:
`-Dmcopt.metal.gpuCapture=PATH` with `-Dmcopt.metal.trace=PHASE+N` (the first submit it captures) and `MTL_CAPTURE_ENABLED=1`
in the game's environment (`mcbench-run --env MTL_CAPTURE_ENABLED=1`). It takes `-Dmcopt.metal.gpuCaptureSubmits` submits
(2): a frame is more than one submit, and the first captures took one, which held only the culling and the present, no
world pass (Xcode: 0.36 ms of GPU time, `frag_cull_s8` and `xdr_present_fs`). With two the path-traced capture at the still
pose is 1.7 GB, and its command stream has every pass (`own solid`, `own cutout`, the GI passes, ...; `strings` on the
bundle's `capture` file lists the encoder labels without Xcode). Xcode's Metal debugger replays it: Performance lists each
pipeline's cost, SIMD groups, allocated registers and spilled bytes.

### Path tracing made affordable, step 2: Xcode's replay of one frame (2026-12-14)

The two captures of step 1 (still pose, M4 Pro, 3024x1964, 64x pack, path tracing at Balanced against off), replayed in
Xcode 27.2's Metal debugger (Performance, Shaders). Its GPU time for the two submits is 129.5 ms with path tracing, 54.6 ms
without (the profiled replay, slower than the game; compare the rows). The world pass's own pipelines:

| pipeline | off ms | on ms | off ns per SIMD group | on ns per SIMD group | registers off / on | spilled off / on |
|---|---|---|---|---|---|---|
| own cutout | 15.5 | 61.8 | 20 | 97 | 192 / 192 | 176 B / 80 B |
| own cutout (2) | 3.7 | 28.4 | 10 | 103 | 192 / 192 | 112 B / 80 B |
| own solid | 4.9 | 4.7 | 42 | 40 | 192 / 192 | 224 B / 96 B |
| own solid (2) | 1.2 | 1.5 | 26 | 32 | 192 / 192 | 240 B / 96 B |
| own translucent (3) | 9.1 | 8.7 | 129 | 124 | 192 / 192 | 1.08 / 1.06 KiB |
| own translucent (4) | 2.3 | 3.8 | 86 | 141 | 192 / 192 | 1.06 / 1.06 KiB |

71 of the 75 ms path tracing adds are the two cutout pipelines (leaves, grass, plants: the alpha-tested ones); solid and
translucent cost the same with it. Their SIMD groups are fewer with path tracing (0.91 M against 1.12 M), each costs 5 to 10
times as much. Every terrain pipeline allocates 192 registers in both, so occupancy is not the difference either. The source
shows no heavy code that only cutout runs with path tracing: the alpha test (`discard_fragment`, terrain_own.metal) comes as
early in both, and the capture variant's extra outputs (three guides) are cheap and are written by solid too. Open: where the
time of a cutout fragment goes with the capture pass (Xcode's cost per source line, per-draw limiters).

Xcode's counters (exported per encoder; the world pass's encoder, off against on): the same work goes in, the GPU runs it
at lower occupancy and waits.

| counter | off | on |
|---|---|---|
| pixels rasterized, texture samples, vertex invocations | 39.9 M, 242 M, 6.0 M | the same |
| FS invocations / helper invocations | 18.7 M / 12.4 M | 22.7 M / 9.5 M |
| FS ALU instructions | 23.2 G | 38.3 G (1.65x; 1.35x per invocation) |
| pixels stored | 5.9 M | 23.8 M (the four targets) |
| L1 residency: imageblock / registers / total | 5.8 / 15.4 / 53 % | 18.7 / 30.4 / 68 % |
| occupancy manager target / FS occupancy | 92 / 41 % | 62 / 30 % |
| ALU, instruction throughput limiter | 22, 37 % | 10, 16 % |
| texture read / filtering / L1 cache / last level cache limiters | 8 / 8 / 4 / 1.5 % | 2 / 2 / 1.6 / 1.5 % |

No limiter is near full: the pass is latency-bound, with the occupancy the hardware allows cut by a third (the four targets'
imageblock takes three times the L1). Solid shades after hidden-surface removal, one fragment a pixel, and absorbs that;
cutout is alpha-tested, so each of its fragments (3.8 per pixel here) is shaded in order before the next can be tested, and
the longer, less overlapped shader shows in full. Xcode's cost graph puts all of `shade_own_fs (3)` in the inlined
`shadeLit2`, which samples nothing: the samples fall on the instructions that wait, not on what they wait for.

The usual answer on a tile-based GPU is a depth pre-pass for cutout (alpha-tested depth only, then the colour with depth
EQUAL and no alpha test, shaded once a pixel like solid). The frag path has one as an order (`-Dmcopt.own.frag.order=bpre`,
OwnFrag), but not for this: its colour pass keeps the alpha test (so it stays alpha-tested), its pre-pass (kind 6) takes the
base library's `own_fs_alpha`, whose alpha is not the shaded stage's (its own sampling without the gradients' mip scale,
no parallax, the chunk fade mixed in), and uocc (on in every shaded profile up to 6 MP on this GPU) forces the vanilla
order.

### Path tracing made affordable, step 3: the cutout's depth pre-pass (2026-12-14)

While path tracing's capture pass runs (`ShadeTerrain.giVariant`), OwnFrag draws each cutout list twice: its depth with the
alpha test and no colour (terrain_own.metal `shade_own_cpre_fs`, mcown.m `OWN_K_CPRE`), then its colour with depth EQUAL
and no alpha test (`OWN_K_CEQ`, function constant 60 `SO_CEQ`), both with a one-unit depth bias. The bias keeps cutout
winning its depth ties with solid (also with a solid unit uocc's phase B draws after it) and lets the colour meet its
pre-pass's depth exactly. The pre-pass stage repeats `shade_own_fs`'s alpha decision (texture coordinates, parallax, RGSS or
the gradients with the mip scale, the vertex colour's alpha), so the coverage is unchanged. It covers every place the frag
path draws cutout in the vanilla order: uocc's phase A (each bank after splitNear's test), phase B, and the order without
uocc. A pre-pass that can't be drawn (no stage in the library, no pipeline) is said once, and the colour draws are then the
plain alpha-tested ones. The pipelines are prewarmed with path tracing's layouts (`mco_shade_prewarm_gi`).
`mcopt.shade.ptgi.test.cutoutPre` (true, live) switches it; without path tracing nothing changes.

Runs `ptpre1` to `ptpre3` (M4 Pro, 3024x1964, as step 0; GPU ms a frame, alternated in one run):

| where | without (as before) | with | path tracing off |
|---|---|---|---|
| the overview, still (`ptpre1`) | 92.7, 90.4, 90.4 | 34.3, 33.9, 34.2 | 35.5 |
| the forest close-up, still (`ptpre2`) | 55.0, 54.2, 54.7 | 28.0, 27.7, 27.8 | 22.8 |
| the route, moving (`ptpre3`, final build, medians of 3) | 64.5 | 29.6 | 30.3 |
| the forest close-up, final build (`ptpre3`) | 53.4 | 27.5 | |

The picture, shots in the same runs, PSNR against "without": the overview with 41.9 dB, "without" again 41.6; the forest
close-up 40.6 against 40.9 (path tracing off: 28.9, so the traced light is there); the shore 34.1 against 33.3 (off 32.8).
The differences are in the water and a swaying plant; the alpha edges of leaves and crossed grass are the same.

So path tracing at Balanced costs about 5 ms over the plain frame at the forest close-up instead of 32, and about nothing at
the overview and on the route. There the plain frame's own alpha-tested cutout costs about what path tracing does, because
the plain frame draws its cutout alpha-tested as before; the pre-pass would help it too, but it is left to path tracing.

### Path tracing at Ultra, step 1: what each level costs now, and Ultra's knobs (2026-12-14)

With the cutout pre-pass in (410ff4b6), the levels against path tracing off (run `ptult1`, as step 0; GPU ms a frame):

| where | Ultra | Quality | Balanced | off |
|---|---|---|---|---|
| the route, moving (medians of 3, alternated) | 39.3 | 33.9 | 29.9 | 29.8 |
| the forest close-up, still | 45.6 | | 29.2 | 22.8 |

`rt-spike1`'s route, before the pre-pass: Ultra +53.8 ms over the raster, Balanced +38.5; now +9.5 and +0.1. The forest close-up
is where Ultra still costs: 22.8 ms over the plain frame, 16.4 over Balanced.

Ultra's knobs one at a time at Quality's value (run `ptult2`, the forest close-up held still, 2 rounds, the second in reverse
order; Ultra 45.6 in four phases, 45.2 to 46.0):

| Ultra with | ms | against Ultra |
|---|---|---|
| range 64 (Ultra: 96 blocks) | 39.5 | -6.1 |
| the trace grid at 40 % (Ultra: 50) | 40.4 | -5.2 |
| many lights off | 43.5 | -2.1 |
| grass and flowers out of the traced scene (`meadow`) | 43.9 | -1.6 |
| catch-up rays 10 % (Ultra: 20) | 45.1 | -0.5 |
| far range off / distant terrain off / bounce reuse off | 45.3 / 45.5 / 45.5 | -0.3 / -0.1 / -0.1 |
| 2 bounces (Ultra: 3) | 47.1 | +1.5 |
| Quality (all of them) | 37.7 | -7.9 |

The 96-block scene is the single largest part of Ultra over Quality; the grid is the largest part of Quality over Balanced.
Two bounces costing more than three is not explained yet.

### Path tracing at Ultra, step 2: where Ultra's time goes, Instruments (2026-12-14)

xctrace (`tools/gputrace/`, now up to four windows) attached to one run at the forest close-up, 20 s phases: Ultra, Ultra at
range 64, Quality, Balanced (run `xtult`, trace `ult1.trace` in the session's scratchpad). GPU ms a frame by encoder, the
first 2 to 3 s after each switch left out:

| encoder | Ultra | Ultra, range 64 | Quality | Balanced |
|---|---|---|---|---|
| GI light cache resolve, per-pixel paths (the trace), bounce passes (one merged encoder) | 14.07 | 13.24 | 12.06 | 6.10 |
| GI per-pixel hardware paths (a second one) | 2.97 | 0 | 2.24 | 0.94 |
| GI composite | 2.89 | 2.72 | 1.77 | 1.66 |
| GI rough metal reflections | 0.64 | 0.64 | 0.64 | 0 |
| GI traced water mirror and light cache feed | 0.71 | 0 | 0.66 | 0.56 |
| the world pass's encoders (render commands 11, 12, 14, 15) | 9.0 | 9.1 | 8.9 | 8.7 |

Ultra's 16 ms over Balanced at this pose are path tracing's own passes (about 12 ms of the encoders above, the trace the
most); the raster's world pass costs the same at every level (the cutout pre-pass and colour, step 3). The trace kernel
(`gi_pixel_trace`, 338 KB of code at Balanced, 452 to 474 KB at Quality and Ultra) spills 1.06 KiB a thread at Balanced,
1.41 KiB at Quality and 1.50 KiB at Ultra (`graphics-compiler-spill-events`), and unlabeled compute encoders that only Quality
and Ultra run spill 0.5 to 1.3 KiB. PTGI.md (11 December) found the trace bound by memory latency at low occupancy and named
fewer registers in the trace kernel as worth trying; each level's features add to the spill. That work is in the path
tracer's kernels, not in Realistic's code: left to them, with these numbers. The cutout pre-pass itself
(`shade_own_cpre_fs`) takes as many shader samples as the cutout colour draw (each of its 3.8 fragments a pixel marches the
parallax before the alpha test), but the world pass with it costs what the plain frame's alpha-tested one does.

The pre-pass alone (410ff4b6's code, no Realistic) on upstream main 31fb744b (2026-12-15, CORTAO merged): two conflicts in
`mcown.m` with the waterfall commit's `ownFlowNormals` (both kept; the prewarm's vertex stage takes `ownFlowNormals` as main
does), +159/-24 lines. `validate.sh` ALL OK; `own/check.sh` the same 280 FAIL and 66 OK lines with and without it (main's own).
Run `mainpre3` (M4 Pro, AC, 3024x1964, `profile=indie` with `mcopt.shade=true`, ultra, vanilla textures, DRS off, path tracing
at Balanced, alternated in one run; GPU ms a frame):

| where | old way | pre-pass | path tracing off |
|---|---|---|---|
| the forest close-up, still (3 rounds) | 32.97 / 29.09 / 28.88, median **29.09** | 29.09 / 28.00 / 27.03, median **28.00** | 13.05 |
| the route, moving (2 rounds) | 22.23 / 21.26, **21.74** | 20.31 / 20.33, **20.32** | 16.37 / 16.41 |

-1.1 ms at the forest, -1.4 ms on the route (a quarter of path tracing's 5.4 ms there); the picture is the old way's (PSNR
pre-pass against old way 41.3 dB, old way against old way 40.7 dB). Small next to Realistic's -35 ms: there the cutout's
colour draw marches POM and samples a 64x labPBR pack, here it samples vanilla's 16x atlas. Runs `mainpre1` and `mainpre2`
do not count: `profile=indie` leaves the shaders off on main (`mcopt.shade` is not part of it; Realistic's profile sets it),
so they measured plain mcopt at 1.4 to 1.8 ms a frame (`mainpre1` also had a locked screen). Offered to Liam Huth on #126
(2026-12-15) with the Ultra numbers of steps 1 and 2; the rebased change is the local branch `pt/cutout-pre-main`.

## Phase B: built-in materials (`mcopt.shade.pbr.builtin`; live)

- **Why.** Complementary's signature (shader bible E12; pack comparison, tier 1 item 2): without a labPBR pack the whole PBR
  path stayed off, so polished stone, metal blocks and gems were as matte as dirt. Most players have no labPBR pack.
- **What.** When the block atlas' PBR maps are built (`ShadePbr.frame`), every sprite of a block whose surface class should
  shine gets a specular map made from its own texture, wherever the pack has none (a pack's map wins, sprite by sprite).
  The classes are `ShadeGiSurfaces`' table, the one path tracing reads: polished stones, quartz, glazed terracotta, iron,
  gold, copper with its oxidation stages and wax, netherite, diamond, emerald, obsidian, amethyst. Water, ice and glass get
  none (translucent, reflections of their own); terracotta, concrete and mud stay matte, as the table says.
- **The bake** (`BuiltinSpecular`, game-free): R smoothness = the class' 1 - roughness, moved by each texel's luminance against
  the sprite's mean (at most +0.08 for brighter texels, -0.20 for cracks, seams and rivets); G linear F0 x 255, labPBR's ids
  for iron 230 / gold 231 / copper 234 (the albedo as F0 unless `mcopt.shade.pbr.metals`), 255 for netherite and weathered
  copper; B porosity 8 / 64 for the polished dielectrics (they barely darken in the rain), 0 for metals; A no emission.
  Without a pack: 117 sprites in 67 ms on the render thread at the atlas' (re)load.
- **Downstream, unchanged:** the GGX sun highlight, environment and cloud reflections, #110's SSR where compiled in, the
  Realistic style's porosity. Without the pack's normal maps the normal strength is 0 (no taps) and the specular map takes
  one tap (`ShadePbr.builtinOnly`, `ShadeLook.pbr3.w`); POM needs the pack's normals (`ShadePbr.packNormals`).
- **Default:** from the quality preset up (`ShadePbr.builtinDefault`). Off while path tracing is enabled: its own built-in
  materials and highlights read the same table, and a raster highlight on top would count the sun twice. Menu: "Built-in
  materials" under PBR.
- **Seen** (run `builtin2`, vanilla textures, ultra: a wall of ten materials and a polished andesite floor built over the
  torch field and taken down afterwards; noon, 10500, a grazing view along the wall): the floor takes the sky's sheen
  toward the horizon, obsidian a glassy sheen, glazed terracotta and diamond a bright gloss; iron, gold and copper turn darker
  and reflect the sky instead of showing a diffuse colour (metals have none). Seen straight on in side light the difference is
  small; at grazing angles it is the look.
- **Cost** (M4 Pro, AC, ultra, 3024x1964, DRS off, vanilla textures, the route, 3 alternated phases each, against
  `mcopt.shade.pbr=false`): run `builtin2` 18.78 / 18.79 / 18.82 vs 17.35 / 17.33 / 17.32 ms, **+1.46 ms**: the PBR variant
  took the normal atlas' four RGSS taps on a flat 1x1 default and four for the specular map. Without any pack map the normal
  strength is now 0 and the specular map takes one tap: run `light1` **0.88 ms** (18.39 vs 17.51 ms medians).

## Phase C: contact shadows and specular occlusion (`mcopt.shade.contactShadows`; with GTAO)

- **Contact shadows** (`ao.metal aoContact`, in the GTAO pass at half resolution): from each depth pixel a short march toward
  the sun or moon (`.length` 0.75 blocks, `.steps` 8 on ultra / 6 below, linear with the AO's per-pixel jitter) through this
  frame's depth; a sample whose visible surface lies in front of the ray point by less than `.thickness` (0.35 blocks)
  occludes it, darker the nearer the occluder (t^2). Off past `.maxDist` (48 blocks) and on faces turned from the light (the
  shadow map's terminator). Filtered and accumulated with the AO (the history is RGBA16F now: AO, view depth, contact), read by
  the next frame's terrain where the AO is accepted and multiplied into the sun's shadow (`ShadeLook.ao.y` = strength,
  live 0..1, default as the AO's: Realistic or the quality preset up). What it adds: the small occluders the shadow map's
  texels are too coarse for, grass blades and flowers on each other and on the ground, plants' feet, step lips.
- **Specular occlusion** (`terrain_own.metal`, the labPBR / built-in specular): the environment reflection times Lagarde &
  de Rousiers' fit, saturate((n.v + ao)^(2^(-16 alpha - 1)) - 1 + ao), with GTAO's ao; 1 without AO. Corners, caves and the
  ground under trees reflect less sky. The screen reflections replace part of it afterwards with what is really there, so they
  are not occluded twice. No key of its own: it is the AO's.
- **Checks.** `validate.sh` now compiles `ao.metal` as `ShadeAo` assembles it (it was not covered: the first build of this
  phase had a function used before its definition, and only the new line found it); `own/check` per variant; lightingcheck.
- **Cost** (run `light1`, M4 Pro, AC, ultra, 3024x1964, DRS off, vanilla textures, the route, 3 alternated phases each): all on
  18.75 / 18.39 / 18.35 ms, contact shadows off 18.43 / 18.37 / 18.30: **~0.02 ms**, within the noise. (Same run: the
  built-in materials, now without normal-map taps and with one specular tap, 17.46 / 17.51 / 17.53 ms with
  `mcopt.shade.pbr=false`: **0.88 ms**, down from 1.46.)
- **Seen** (same run, `wxground` at 6000 and 11000, contact shadows on / off): the difference sits on the grass and flower
  sprites (blades shading each other toward the low sun) and at plants' feet; subtle at full view, no streaks or halos.

## What phase 1 changed

- **Style.** `Realistic.java` (`LOOK = 4`), the fifth entry of every per-style table in `ShadeLook`:
  - chroma gamma 0.9, saturation +0, contrast 1.0, bloom ×0.6, auto-exposure share 0.75, inset 0.24, VL ×0.8;
  - bloom spectrum 0.2, evening rose 0.5, vibrance 0.04.
  These are starting values (Natural's restraint with less art), not tuned in the game yet.
- **Profile** `profile=realistic`: `include=indie` (Profile.java now lets a profile start from another one), then the
  style, the ultra preset, `mcopt.shade.lighting=natural` and the labPBR maps. `fantasy.properties` does not include
  indie, so a `profile=fantasy` game runs without indie's own-renderer settings (unchanged here; worth a look).
- **labPBR** (`terrain_own.metal`, `ShadeLook.pbr2`, keys `mcopt.shade.pbr.{metals,porosity,sss,ssr}`, live, each `true`,
  `false` or 0..2; all 0 without a pack, see `ShadePbr.extra`):
  - `metals` (default **off**, any style): green 230-237 as conductors with labPBR 1.3's n, k. The colour comes from
    n, k; the texture gives only the detail (the texel's luminance over its sprite's mean). Tried in the game with Optimum
    Realism R4.2 and left off:
    - ab2, albedo as a full multiply (the standard's "the albedo tints the reflection"): gold coloured twice (orange),
      iron at a third of its reflectance. The pack paints each metal's colour into its albedo (gold 231,162,0).
    - ab3, n, k's colour with the texture's detail only: physically plausible but read wrong: gold pale green under a
      blue sky, copper near white (linear F0 1.0/0.77/0.34 is a pale yellow in sRGB).
    - Off = "albedo = F0" for all of 230-255, which the labPBR page says many shaders do; the pack is made for that. The closed form gives F0 iron 0.53/0.51/0.50, gold 0.94/0.78/0.37, silver 0.96/0.95/0.92 (checked in
    Python against the table). 238-255 keep "albedo = F0".
  - `porosity` (default: Realistic only): blue 1-64 scales the wet darkening (`ShadeWet.por`). Blue 0 counts as "not
    given" (darkens as before): Optimum Realism R4.2 ships blue 0 on sand, stone and snow, and the standard's reading
    (0 % porous) would have kept them dry in the rain. Metals (green >= 230) never soak. A sprite without `_s` reads
    B = 64 (`ShadePbr.empty`).
  - `sss` (default: Realistic only): blue 65-255 wraps the sun's light past the terminator (`soPbrSss`), on blocks that
    are not leaves or plants (those keep shadeLit2's foliage terms).
  - `ssr` (default: Realistic, or the quality preset up with any style): reflections of last frame's image on glossy
    blocks (`shadeSsrGlossy`, 12 steps per pixel, the ray spread by roughness for the TAA to blur, faded out by
    roughness 0.35, 48 blocks). Not in the translucent stage.
- **Shared march.** `shadeWxHistMarch` moved unchanged into `shade_ssr.metal` (prelude) as `shadeSsrMarch`; the puddles
  call it under that name.
- Not done from the plan: the two copies of the labPBR sampling in `terrain_own.metal` were left in place (both got the
  same new condition) rather than merged into one helper.

## Phase 2: soft block edges (`mcopt.shade.edges`, `.width`)

- `shade_edges.metal` (prelude), called in `shade_own_fs` after the labPBR normal, opaque stages only, not on plants,
  leaves or water: on a face of a full cube, within `width` (default 1/8 block since 2026-12-08, 1/16 before) of an edge whose in-plane neighbour is
  not a full cube, the shading normal turns toward that neighbour along a circular fillet (45 degrees at the edge, where
  the neighbouring face's band meets it). Inside edges are left to vanilla's AO. Fades where the band is under ~2 pixels
  wide and past 32-48 blocks. Silhouettes stay straight (shading only); slabs, stairs and other partial blocks get none.
- Input: the dynamic lights' block occupancy (`Occupancy`, `isSolidRender`, 128^3 around the camera), now also kept and
  uploaded when no light needs it but the edges do (`DynLights.uploadOccupancy`), bound at fragment buffer 22 by
  `mc_dl_bind`. `ShadeLook.occOrigin` (int4 at 1248, SIZE 1264) is the window of the copy on the GPU; w 0 = off. The
  code compiles under `SHADE_DL_OCC` (set with the module and its occlusion), which unlike `SHADE_DYNLIGHT` stays in the
  `SHADE_LEAN_NODL` variants. Without the dynamic lights module the edges are off.
- Default: strength 1 with the Realistic style, 0 with the others.

## Phase 3: GTAO (`mcopt.shade.ao`, `.radius`, `.slices`, `.steps`, `.thickness`, `.blend`, `.maxDist`)

- `ao.metal` + `mcao.m` + `shade/ao/` (ShadeAo, AoNative, AoLook): a before-tonemap hook (order 50) computes GTAO
  (Jimenez et al. 2016, our own code) at half the world target from the main depth (normals from depth, 2 slices x 4
  steps on ultra / 3 below, radius 1.75 blocks, thickness 1.5), a depth-aware cross filter and a temporal blend (0.15)
  into an RG16F history (AO, view depth). Drawn in the live part only (TAAU dynamic resolution).
- The next frame's terrain reads it (`ShadeResources.aoHist`, slot 16, SHADE_RESOURCES 17; `ShadeLook.ao` at 1264:
  strength, live fraction; SIZE 1280 = the ring slot's room) at the point's reprojection where the view depth agrees,
  and `shadeLit2(..., aoAmb)` darkens sky, bounce, block light and minimum only, with GTAO's multi-bounce fit.
- Default: strength 1 with Realistic or from the quality preset up. Offline: a compile of the library as ShadeAo builds
  it (prelude + ao.metal) and both pipelines (scratch tool, not in tools/).

## Phase 3b: natural terrain (`mcopt.own.mesh.smooth`, `.amount`, `.passes`; live: a change remeshes everything)

- `OwnSmooth` (own/), called from `OwnMesher`'s block loop and `OwnQuads.put` (section-relative float positions, before
  encoding; sloped quads land in the any-facing bucket on their own). Per section, the cells -3..18 are classified:
  natural ground (`isSolidRender` and `#substrate_overworld`, `#sand`, `#base_stone_*`, `#terracotta`, `#snow`, `#ores`,
  gravel, clay, sandstone...; 26.3's `#dirt` no longer holds grass blocks), open (air, liquids), decoration (no collision,
  and snow layers) and blocking (everything else). A corner's offset is (n/8 - 1/2) x 2 blocks for n ground cells of its 8,
  0 if any is blocking or the corner is not on the surface: flat ground stays, a step's edge drops 1/2 and its foot rises
  1/2 so they meet. Ground quads take the trilinear offset of their cell, decorations the ground's offset under them.
- Smoothing passes (default 2) move each moved corner halfway to the mean of its moved neighbours of the same sign at the
  same height. Averaging with flat corners too (first try, run smooth3) brought half steps back; same-sign only (smooth4)
  keeps the ramps. The field is computed 2 corners past the section from cells 3 past it, so shared corners agree.
- Seen (runs smooth1-smooth4): grass terraces become rolling slopes, cliff tops rounded, plants and torches follow the
  ground. Left: steps that run diagonally to the grid keep a zigzag in their shading (the former risers become slopes of
  another orientation with their own vanilla AO): phase 3c below removes it.
- Under Fabric API every block goes through `OwnFrapi.emitted`, which never called `OwnSmooth.apply`: the terrain stayed
  cubic there until phase 3c (fixed: both paths go through `OwnQuads.smoothQuad`).
- Frame cost: none measurable (run smooth-cost, route, ultra native, DRS off: 28.20 ms on / 28.24 ms off, 2 phases each),
  though the sloped quads land in the any-facing bucket the facing cull can't skip. Not measured: the meshing cost on the
  compile threads (22^3 cells and 21^3 corners per section). Collision stays blocky (up to 3/4 block).
- Default off everywhere. It was on in `profile=realistic` from 2026-12-07 to 2026-12-08; then the user chose cubes with
  rounded edges (phase 2's soft edges, which skip the smooth quads) over flattened blocks. The key and its code stay, opt-in.

## Phase 3c: smooth shading of the natural terrain (`mcopt.own.mesh.smooth.normals`, `.vanillaAo`; live, remesh)

- **Why.** After 3b the slopes were drawn as their triangles (the face normal comes from the position's screen derivatives)
  and kept vanilla's AO, which was computed for the cubes: a former step's foot stayed dark on the ramp it became. That AO
  was most of the zigzag of diagonal terraces (run smooth5: normals alone, `terr_nrm`, keep the stripes; normals with the
  AO out, `terr_full`, lose them). Also, every slope steeper than the face snap (~26 degrees) fell under `thin` in
  `shade_own_fs` and was lit as a two-sided plant (wrap, plant glow, no side-face darkening).
- **Normals (CPU).** `OwnSmooth.cornerNormal`: per section corner, the area-weighted sum of the moved faces of the ground's
  surface meeting there (the 12 unit squares around a corner, those with ground on one side and an open cell or a
  decoration on the other, oriented out of the ground; a collapsed riser adds nothing). Cached per corner, computed on
  demand. `face()` interpolates the face's 4 corner normals bilinearly at each vertex. A quad gets them if it moved, or if a
  corner's normal is not its own (flat ground beside a slope): flat ground far from slopes keeps its compact record and the
  shader's exact face normal. Refused only where a vertex normal is more than 120 degrees from the quad's own plane (first
  try 78 degrees left 15 % of the moved faces of a hilly world without normals, slivers of the slope whose corners point up;
  `tools/shade/smooth` now counts them: 0). Snow layers' tops take the ground's normals under them.
- **Field range.** The normals read the neighbours' offsets, so the field is now computed 3 corners past the section
  (cells 4 past it: 24^3 instead of 22^3); the smoothing passes stay at most 2. Shared corners agree to the bit (offline
  check, two neighbouring sections of a hilly world with trunks).
- **Transport.** The compact vertex has no free bit. The moved quads are quad-record stubs anyway (their positions take more
  than two codes per axis), and a stub uses 2 of its 10 words: `OwnQrec.stubNormals` sets bit 30 and puts the 4 corner
  normals in words 2..5, octahedral 16+16 bits (round trip within 0.004 degrees). `own/terrain.metal ownQrecNormal` decodes
  them, `ownVertex` writes them to a new varying `shadeNrm` (0 for every other record and without quad records:
  `mcopt.own.mesh.qrec`, on in indie and so in realistic).
- **Shading.** `shade_own_fs`: where `shadeNrm` is set it replaces the face normal for everything downstream (lighting,
  labPBR's TBN, the shadow lookup's offset, dynamic lights), `thin` is false, and the soft edges skip the quad.
- **Vanilla's AO out** (`.vanillaAo=false`, the default): at a smooth quad's corners that touch only ground, open cells and
  decorations, the vertex colour becomes the tint times the face's shade (`OwnBlockRenderer`'s hint: exact); without the
  hint (vanilla's or Fabric API's renderer) the quad's brightest vertex's colour stands in. Corners touching anything else
  (a trunk's foot) keep vanilla's AO. GTAO (on with Realistic) shades the slopes as they are drawn.
- **Seen** (runs smooth5, smooth6; Optimum Realism, ultra; `p3b` = `.normals=false`, same run): the sand terraces and the
  beach lose their stripes and sawtooth and read as dunes; at 10000 and 11500 the dune's form shows as soft light gradients.
  Left: on steep diagonal slopes the geometry still has small bumps (a diagonal stair's outer corners) that cast real
  shadows in a low sun (`terreve_*`: the same dark spots in both variants) and faint lines on gentle ones; grass blocks'
  side texture (a grass fringe over dirt) reads as scales on smoothed grass cliffs (`ground_*`, 3b already). Both need the
  geometry or the texture to change, not the normals.
- **Cost.** Frame: none measurable (run smooth6, route, ultra, 3024x1964, DRS off, 3 alternated phases each: p3b 26.81 /
  26.24 / 26.41 ms, smooth shading 25.67 / 26.55 / 26.36 ms; medians 26.41 / 26.36). Meshing, offline on the M4 Pro: the
  field 41 us a section; every one of a section's 4913 corner normals 0.27 ms more (with reflection's overhead; a compile
  asks only for the corners of its moved quads). The classification of the 2 extra cell layers was not timed. Memory: each
  smooth quad is a stub, 40 + 64 bytes instead of a 40-byte record (most of the moved ones were stubs already in 3b: more than two position codes an axis).
- **Fabric API.** Its path (`OwnFrapi`) now smooths too (see 3b), but was not run: the dev instance has no Fabric API.
- Offline check: `tools/shade/smooth/run.sh` (flat ground, a straight step, a diagonal terrace, section borders, coverage of
  every moved face, a trunk's foot, the octahedral code).

## Phase 3d: parallax occlusion mapping (`mcopt.shade.pbr.pom`, `.pomDepth`, `.pomSteps`, `.pomDistance`, `.pomShadow`; live)

- **What.** `terrain_own.metal soPom`, before every atlas read of `shade_own_fs` (solid and cutout layers; not translucent,
  not crossed plants): a linear search along the view ray through the labPBR height field (normal map alpha, 1 = surface,
  0 = `pomDepth` blocks down, default 0.25), then one secant step; every later read (colour, labPBR maps, wetness) takes the
  shifted uv. Steps: `pomSteps` (32) at a grazing view, a quarter of them looking straight on; one tap where the field is at
  its surface (a flat sprite costs one sample). Faded out over the last quarter of `pomDistance` (24 blocks). No depth
  written: silhouettes and the shadow map stay the geometry's, and the opaque pass keeps the GPU's hidden-surface removal.
- **Self-shadow** (`pomShadow`, 0..1, default 1): 8 taps from the hit up toward `lightDirWorld`; fully dark a tenth of the
  depth under the field. It multiplies the sun / moon shadow.
- **Mapping.** World to atlas from the screen derivatives (dp/du, dp/dv, the Jacobian labPBR's TBN already used; least
  squares, so a natural-terrain slope's skewed quad inverts too). The sprite's rectangle comes from own_vs: `ownQuadRect`,
  the quad's 4 corners' uv (a record's two u and two v codes; a stub's or a compact quad's vertices), a new flat varying
  `shadeRect`. A square rectangle (a whole sprite) wraps as block textures tile; any other (a slab's side) is clamped.
- **Uniforms.** `ShadeLook.pom` at 1280 (SIZE 1296); the ring slot grew from 2304 to 2560 bytes (`ShadeBindings`).
- **Default.** On with the ultra preset or the Realistic style (`ShadePbr.pomDefault`), off below; nothing without a labPBR
  pack or with the normal strength at 0. Menu: "Depth (POM)" under PBR (Spanish / English, zh_cn / zh_tw entries).
- **The pack.** Optimum Realism R4.2.2 has a height in 537 of its 725 normal maps (alpha < 250 somewhere): cobblestone
  133-255, bricks 159-255, oak log 114-255, stone bricks 151-255, sand 224-255; the grass side overlay is flat (255) while
  the grass side under it is not (180-255), so on grass sides the overlay stays at the surface over a shifted base (not
  looked at yet).
- **Seen** (run pom1: a test wall and floor of oak log, stone bricks, bricks and cobblestone built in the air over the torch
  field with `variantSetup`, `replace air`, and taken down with `variantTeardown`; `pomA` 6000 and 10500, `pomB` grazing
  along the wall): bricks stand out of their mortar, cobbles out of their gaps, stone bricks get chiselled edges; with the
  shadows the gaps darken. The march's layers show as small steps on the stone bricks' edges up close (32 steps, nearest
  height texels). The noon pair's floor differs in brightness by a cloud's shadow, not by POM (the 10500 pair matches).
- **Cost** (run pom1, M4 Pro, ultra, 3024x1964, DRS off, 3 alternated phases each, POM with its shadows on vs off; the
  execution only: the code itself cost ~0.9 ms more until it got a variant of its own, see "Where the part that doesn't
  scale goes"):
  route 26.51 / 26.38 / 26.38 -> 27.20 / 27.16 / 27.28 ms (+0.82 ms median); the ground pose `wxdry` (2.6 blocks over
  grass, panning) 14.11 / 14.11 / 14.10 -> 14.71 / 14.73 / 14.73 ms (+0.62 ms). Shadows alone not timed apart.
- **Not done / not checked.** Pixel depth (silhouettes, contact with other geometry); TAA in motion over POM surfaces; the
  grass side overlay (above); Fabric API's path (no Fabric API in the dev instance; it feeds the same quads).

## Optimising Ultra with the pack (after phase 3)

Same-run A/B on the route (ultra, 3024x1964, DRS off; runs opt2, ao1, opt3):

| Block | Cost |
|---|---|
| labPBR maps (normal 1.1, specular 2.0-2.3, glossy SSR 0.75) | 4.5 ms |
| water SSR (ultra: 32 steps, 512 blocks) | 2.6 ms |
| volumetric clouds | 2.3 ms |
| VL scale 0.5 -> 0.25 saves | 1.0 ms |
| GTAO | 1.1 ms (3 instead of 4 steps: no measurable difference) |
| dynamic lights | ~0 |
| PBR maps with one tap instead of RGSS (`mcopt.shade.pbr.singleTap`) | 0.07 ms: not the bottleneck (key kept, default off) |
| specular: skip the sky LUT past roughness 0.625 and the cloud dome past 0.75 (exact) | 2.25 -> 2.0 ms (noise level) |

Dynamic resolution (`mcopt.shade.scaleMin=0.67`, now in `profile=realistic`): ultra 20 ms (~50 fps), quality 19 ms
(~52 fps) at scale 0.67 (runs drs1, drs2). 27 -> 20 ms for 0.45x the pixels: most of the frame does not scale with the
render scale here. Runs final-a/final-b could not enter fullscreen (CGDisplaySwitchToMode error: the Mac was
probably locked) and benched at 3024x1382: not comparable.

### Where the part that doesn't scale goes (2026-12-08)

`profile=realistic`, ultra, Optimum Realism 64x, M4 Pro, 3024x1964, AC; the perf spin (overview point over the lake), render
scale held with `mcopt.shade.drs.pause` 1.0 / 0.6 in alternated phases. Whole frame: 22.9 / 15.3 ms (run scale1, 3 phases
each) -> t(s) = F + V s^2 with **F ~ 11 ms that no render scale removes**, V ~ 12 ms.

Per pass from Metal System Trace (`xcrun xctrace record --template 'Metal System Trace' --all-processes`, 6 s inside each
phase, run scale3; encoder intervals summed per label and frame, so passes that overlap others read high; the scratch
parser is not in tools/): fixed part per pass, ms a frame:

| Pass | 1.0 | 0.6 | fixed |
|---|---|---|---|
| main opaque pass (`game Sky + Main`, fragment + vertex) | 7.1 | 5.2 | ~4.1: geometry (HSR / rasterising many small far triangles), not pixels |
| `mcopt shadow tint cull (own)` (compute) | 2.1 | 1.7 | 1.5 in the trace, but **0.46 ms** of frame by A/B (`tintDev=2`, run fixed1): mostly overlap |
| clouds (march + resolve + dome) | 1.7 | 1.8 | all of it: sized by the output, not the render scale; **1.65 ms** by A/B (`clouds.pause`) |
| TAAU + final (XDR) + XDR compose | 2.5 | 2.4 | ~2.3: output size, by design |
| own cull + frag cull (compute) | 1.3 | 0.8 | ~0.6 |
| VL, GTAO, water SSR / translucent pass | | | scale with the pixels |

Clouds at `clouds.scale` 0.5 instead of ultra's 0.67 (live, runs vary-*): -0.5 to -1.0 ms (median ~0.75) at scale 1.0.
User's choice 2026-12-08: the clouds stay at 0.67 (not lowered); clouds following DRS not tried.

**POM's code** (runs vary-*, v2-*: two scratch jars, alternated with the base jar, 2 runs each): with the fragment's POM
and smooth-normal code compiled out (`in.shadeRect` / `in.shadeNrm` read as 0) the frame is 21.2 ms instead of 22.6, and
F drops 11.0 -> 10.1 ms; also dropping the two varyings from own_vs changes nothing more (21.22 / 21.27 vs 21.24 / 21.23):
**the vertex outputs cost nothing, the code does**. POM switched off live in the base jar saved only 0.45 ms of the 1.35:
code that a uniform skips still costs every opaque pixel its registers (the far terrain's many small triangles too, hence
the fixed part). Phase 3d's +0.82 ms (pom1) priced only the execution.

Fix (`ShadeMsl.PBR_POM`, `SHADE_POM`): POM's code is in an opaque variant of its own, taken while POM is on
(`ShadePbr.pomActive`; ShadeTerrain.frame, stage key bit 29); without it the code is compiled out. Run pomvar1 (same
setup, 3 / 2 alternated phases): spin POM on 22.58 / off 21.44 ms (**1.14 ms**, was 0.45 by the live switch), ground pose
`wxdry` 14.47 / 13.62 ms (**0.85 ms**, was 0.62). The first switch builds the other variant on the render thread (~0.6 s
once, as PBR on / off does). Look: the POM test wall (pomA, pomAeve) unchanged on and off. User's choice 2026-12-08: POM
stays on by default with Realistic / ultra (its ~0.85-1.14 ms at native kept for the look).

## Checks run (M4 Pro, no game)

`validate.sh` ALL OK; `own/check.sh` (every own fragment variant, PBR and puddle-SSR ones included) OK; `lightingcheck`
OK; `pbrcheck` 6/6; `tools/lang/check.py` 517 texts, 0 problems.

Phase 3d: `validate.sh` ALL OK; `own/check.sh` OK (`shadeRect` linked with every shade_own_fs variant, the PBR ones
with soPom); `lightingcheck` OK (ShadeLook at 1296 bytes packed and read back); `tools/lang/check.py` 519 texts, 0
problems; `pbrcheck` 6/6; `tools/shade/smooth/run.sh` ALL OK.

Phase 3c: `validate.sh` ALL OK; `own/check.sh` OK (own_vs with the new varying linked with every shade_own_fs variant);
`lightingcheck` OK; `tools/lang/check.py` 517 texts, 0 problems; `tools/shade/smooth/run.sh` ALL OK.

## In the game (M4 Pro 16-core GPU, 3024x1964, ultra, DRS off, AC; Optimum Realism R4.2.2 64x)

Runs in `bench/bench-results/` (git-ignored): pictures by `-Dmcbench.variantShots` inside one run, timings by
`-Dmcbench.ab` on the perf route, phases alternated, GPU ms per frame, median of 2-3 phases each.

| Run | Compared | GPU ms | Note |
|---|---|---|---|
| ab5 | natural / realistic | 30.5 / 28.9 | the style itself: noise |
| ab5 | realistic with / without glossy-block SSR | 28.2 / 23.4 | 4.8 ms: the first gate let short grass (pack smoothness 0.49) and F0 0.04 at normal incidence through |
| ab5 | realistic with / without the labPBR maps | 28.7 / 20.7 | the maps' sampling (RGSS on normal and specular) ~3 ms + that SSR |
| ab6 | realistic with / without glossy-block SSR, gate fixed | 24.6 / 23.8 | 0.75 ms (no plants or leaves; Fresnel x roughness fade > 0.08) |
| ab6 | realistic with / without soft edges | 24.2 / 24.0 | 0.2 ms |

Looks:
- ab1/ab2: the frost-like speckle on leaves and wet grass came from the labPBR specular's plain Schlick (also with the
  Natural style); `mcopt.shade.pbr.roughFresnel` (Lagarde 2011, default with Realistic) removes it.
- ab2/ab3: hard-coded metals, see `metals` above (left off).
- ab1: porosity with this pack changes nothing visible (its blue is 0 nearly everywhere: "not given").
- ab6: the soft edges at 1/16 block read as worn stone (a light catch on the top edges, the vertical edges softened);
  1/8 reads clearly rounded. 1/16 kept as the default then.
- edges2 (2026-12-08, natural terrain off, ticks frozen, variants off / 1/16 / 3/32 / 1/8 / 1/16 again at four poses: the
  stone-brick steps with a polished andesite pillar at 4500 and 10500, the sand terraces at 6000, the beach at 10000): 1/8
  became the default, the user having chosen rounded edges over the natural terrain's slopes. At 1/16 the rounding shows
  only up close: past ~20 blocks the band is under ~2 pixels and fades out (by design), so the sand terraces look nearly
  as with the edges off. At 3/32 and 1/8 the pillar's edges read as rounded and its vertical edge catches the low sun;
  the terraces' top edges soften. No artefacts seen. The stone bricks' own dark border hides most of their rounding.
  Shots of the same variant differ (PSNR 21-30 dB: water, clouds, exposure), so only the edges themselves were compared.
  Cost not timed (the whole effect was 0.2 ms at 1/16 in ab6; a wider band only sends more pixels down the same path).

The ultra preset at native Retina with this 64x pack runs at ~24 ms (~41 fps) on the route, not the 60 fps the plan
aimed at; without the labPBR maps 20.7 ms.

## Not measured yet

- balanced on the perf route (≥ 120 fps expected: nothing new is on there by default except with the Realistic style);
- a puddle close-up in rain for the moved march (the rain groups of ab1/ab2 show wet ground, not a puddle mirror).

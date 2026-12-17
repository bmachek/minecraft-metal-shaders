// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.ByteBuffer;

/**
 * (realistic, phase 4) Hardware ray tracing in the raster path: path tracing's near scene (ShadeChunkGi, the acceleration
 * structure of the blocks within 32 to 96 blocks of the camera) kept without the path tracer, for passes that trace a few rays of
 * their own. ShadePathGi builds it while one of them asks (sceneOnly) and path tracing itself is off; with path tracing on they
 * read the same scene.
 * <ul>
 * <li>mcopt.shade.rt.sun (live, default off while it is a spike): the AO pass (ShadeAo, ao.metal ao_rt_sun) traces one shadow ray
 * per pixel at half resolution toward the sun's or moon's disc and folds it into the contact shadow the terrain multiplies into
 * the sun's shadow. .radius (radians, 0.008: the disc the penumbra comes from), .maxDist (blocks of view depth, 64, also the
 * block light's).</li>
 * <li>mcopt.shade.rt.lights (live, default off while it is a spike): the same pass traces rays toward the placed lights near
 * each pixel (path tracing's emitters, 8 kept per 8-block tile) and finds the block light the seen ones could give it (their
 * vanilla level less the blocks between); where the terrain's own block light is more, the rest came around an occluder and is
 * darkened: torches and lanterns cast shadows. .count (4 rays per pixel at most), .margin (1 level), .bounce (0.25: what is
 * kept of the light that came around), .radius (0.12 blocks: the flame), .hold (200 ms: near a block edit nothing is traced
 * until the scene has it and this long has passed, ShadeRtEdits).</li>
 * </ul>
 * Needs what the near scene needs: experimental features (their hooks keep the scene current with block edits; read at
 * startup), an M3 or later (hardware ray tracing) and the HDR pipeline.
 */
public final class ShadeRtScene {
	static final String SUN = "mcopt.shade.rt.sun";
	static final String LIGHTS = "mcopt.shade.rt.lights";

	private ShadeRtScene() {}

	/** The traced sun is asked for (live) and its scene can exist in this game (experimental features on). */
	public static boolean sunWanted() {
		return ShadeExperimental.PTGI && Live.b(SUN, false);
	}

	/** (4b) The traced block light is asked for (live) and its scene can exist in this game. */
	public static boolean lightsWanted() {
		return ShadeExperimental.PTGI && Live.b(LIGHTS, false);
	}

	/** Some raster pass wants the near scene (ShadePathGi keeps it while path tracing is off). */
	static boolean wanted() {
		return sunWanted() || lightsWanted();
	}

	/** (4b) The most shadow rays a pixel traces toward the lights near it, the most promising first (1..8). */
	public static int lightsPerPixel() {
		return Math.max(1, Math.min(8, Live.i(LIGHTS + ".count", 4)));
	}

	/**
	 * (4b) The levels a seen light's estimate of the block light is raised by before the terrain compares it with its own: vanilla's
	 * smooth lighting between blocks and the estimate's own error. Larger: fewer, only the clearer shadows.
	 */
	public static float lightsMargin() {
		return Live.f(LIGHTS + ".margin", 1f, 0f, 4f);
	}

	/**
	 * (4b) What a point keeps of the block light that reached it around an occluder: vanilla's flood fill carries light around
	 * corners, the rays don't see what bounces there (ShadeLook pbr3.x).
	 */
	public static float lightsBounce() {
		return Live.f(LIGHTS + ".bounce", 0.25f, 0f, 1f);
	}

	/** (4b) ShadeChunkGi.levelReference: a light's vanilla level from its emission (ao.metal aoRtLevel; 0: take 15). */
	public static float lightsLevelReference() {
		return ShadeChunkGi.levelReference();
	}

	/** (4b) The flame's radius the rays aim into (blocks): the penumbra's width. */
	public static float lightsRadius() {
		return Live.f(LIGHTS + ".radius", 0.12f, 0f, 0.5f);
	}

	/**
	 * (4b) The block edits the scene may not hold yet, as ShadeRtEdits.write gives them, into b at at (ShadeRtEdits.HOLDS boxes of
	 * two float4: ao.metal AoParams rtHold). The hold (.hold, ms) is the terrain's catch-up after the scene has the edit. Test
	 * switch .test.editHold (live, default true; false: no box, the false shadows come back, for a bench's comparison).
	 * Test switches for its cost (live): .test.holdBoxes n (0..4) made-up boxes in place of the first n, reach 15, 16 blocks wide,
	 * 300 blocks below the camera: every pixel tests them, none is held; with .test.holdNear around the camera instead: the pixels
	 * near it are held. .test.editTime: the client thread's time in lightEdit and here, printed every 2 s.
	 */
	public static void lightHolds(ByteBuffer b, int at) {
		long t0 = editTimed() ? System.nanoTime() : 0L;
		long hold = Live.b(LIGHTS + ".test.editHold", true) ? (long) (Live.f(LIGHTS + ".hold", 200f, 0f, 2000f) * 1e6) : -1L;
		ShadeChunkGi.lightHolds(b, at, hold);
		int boxes = Math.max(0, Math.min(4, Live.i(LIGHTS + ".test.holdBoxes", 0)));
		float y = Live.b(LIGHTS + ".test.holdNear", false) ? -8f : -300f;
		for (int i = 0; i < boxes; i++, at += 32) {
			b.putFloat(at, -8f).putFloat(at + 4, y).putFloat(at + 8, -8f).putFloat(at + 12, 15f);
			b.putFloat(at + 16, 8f).putFloat(at + 20, y + 16f).putFloat(at + 24, 8f).putFloat(at + 28, 0f);
		}
		if (t0 != 0L) timed(System.nanoTime() - t0, false);
	}

	// (test, .test.editTime) the client thread's time in ShadePathGi.lightEdit and lightHolds since the last print
	private static long editNs, editMaxNs, holdsNs, holdsMaxNs, timedSince;
	private static int edits, holds;

	static boolean editTimed() {
		return Live.b(LIGHTS + ".test.editTime", false);
	}

	/** (test) Adds ns to lightEdit's (edit) or lightHolds' time; prints and restarts every 2 s. Client thread only. */
	static void timed(long ns, boolean edit) {
		if (edit) { edits++; editNs += ns; editMaxNs = Math.max(editMaxNs, ns); }
		else { holds++; holdsNs += ns; holdsMaxNs = Math.max(holdsMaxNs, ns); }
		long now = System.nanoTime();
		if (timedSince == 0L) timedSince = now;
		if (now - timedSince < 2_000_000_000L) return;
		System.out.println(String.format(java.util.Locale.ROOT,
			"[mcopt] rt.lights edit time: %d edits %.1f us (%.2f us each, max %.1f), %d frames' holds %.1f us (%.2f us each, max %.1f)",
			edits, editNs / 1e3, edits > 0 ? editNs / 1e3 / edits : 0.0, editMaxNs / 1e3,
			holds, holdsNs / 1e3, holds > 0 ? holdsNs / 1e3 / holds : 0.0, holdsMaxNs / 1e3));
		editNs = editMaxNs = holdsNs = holdsMaxNs = 0L;
		edits = holds = 0;
		timedSince = now;
	}

	/** The traced sun's disc: its angular radius (radians). */
	public static float sunRadius() {
		return Live.f(SUN + ".radius", 0.008f, 0f, 0.05f);
	}

	/** The farthest view depth the traced sun covers (blocks); past it the screen-space march alone. */
	public static float sunMaxDist() {
		return Live.f(SUN + ".maxDist", 64f, 4f, 256f);
	}

	/**
	 * The near scene's native handle (GiState*) and its corner relative to this frame's camera and side (out[0..3]), or 0 while no
	 * published scene covers the camera (the first build after entering a world or a jump; path tracing failed).
	 */
	public static long scene(float[] out) {
		if (!ShadeExperimental.PTGI || !ShadePathGi.sceneThisFrame() || !ShadeChunkGi.corner(out)) return 0;
		return ShadeChunkGi.handle();
	}
}

// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

/**
 * (realistic, phase 4) Hardware ray tracing in the raster path: path tracing's near scene (ShadeChunkGi, the acceleration
 * structure of the blocks within 32 to 96 blocks of the camera) kept without the path tracer, for passes that trace a few rays of
 * their own. ShadePathGi builds it while one of them asks (sceneOnly) and path tracing itself is off; with path tracing on they
 * read the same scene.
 * <ul>
 * <li>mcopt.shade.rt.sun (live, default off while it is a spike): the AO pass (ShadeAo, ao.metal ao_rt_sun) traces one shadow ray
 * per pixel at half resolution toward the sun's or moon's disc and folds it into the contact shadow the terrain multiplies into
 * the sun's shadow. .radius (radians, 0.008: the disc the penumbra comes from), .maxDist (blocks of view depth, 64).</li>
 * </ul>
 * Needs what the near scene needs: experimental features (their hooks keep the scene current with block edits; read at
 * startup), an M3 or later (hardware ray tracing) and the HDR pipeline.
 */
public final class ShadeRtScene {
	static final String SUN = "mcopt.shade.rt.sun";

	private ShadeRtScene() {}

	/** The traced sun is asked for (live) and its scene can exist in this game (experimental features on). */
	public static boolean sunWanted() {
		return ShadeExperimental.PTGI && Live.b(SUN, false);
	}

	/** Some raster pass wants the near scene (ShadePathGi keeps it while path tracing is off). */
	static boolean wanted() {
		return sunWanted();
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

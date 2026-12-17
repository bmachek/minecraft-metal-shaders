/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.shade.ao;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.MetalBridge;
import mcopt.metal.shade.Live;
import mcopt.metal.shade.Realistic;
import mcopt.metal.shade.Shade;
import mcopt.metal.shade.ShadeConfig;
import mcopt.metal.shade.ShadeMsl;
import mcopt.metal.shade.ShadePost;
import mcopt.metal.shade.ShadeRender;
import mcopt.metal.shade.ShadeRtScene;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

/**
 * Ground-truth ambient occlusion (shader bible E10; ao.metal, mcao.m), the Realistic style's contact shading: the corners,
 * the ground under trees and the foot of every wall darken as the sky's light really can't reach there.
 * <ul>
 * <li>A before-tonemap hook ({@link #HOOK_ORDER}: the world drawn, its depth intact) computes it at half the world target's
 * size from the depth, filtered and accumulated over frames.</li>
 * <li>The next frame's forward lighting reads it ({@link #frame}: ShadeResources.aoHist, {@link AoLook}), at each point's
 * position in last frame's image where the depth agrees, and darkens the ambient terms only (shade_m2.metal shadeLit2).</li>
 * </ul>
 * mcopt.shade.ao (live, 0..2; default 1 with the Realistic style or from the quality preset up, 0 otherwise),
 * mcopt.shade.ao.radius (blocks, 1.75), .slices (2), .steps (4 on ultra, 3 below), .maxDist (blocks, 96).
 * <p>(phase C) The same pass marches a short ray toward the sun through the depth: contact shadows (ao.metal aoContact) for
 * what the shadow map's texels are too coarse for. mcopt.shade.contactShadows (live, 0..1, the strength on the sun's shadow;
 * default as the AO's; needs the AO on), .length (blocks, 0.75), .steps (8 on ultra, 6 below), .thickness (blocks, 0.35),
 * .maxDist (blocks, 48). The terrain reads it with the AO, so it lags a frame as the AO does.
 * <p>(phase 4) With mcopt.shade.rt.sun (ShadeRtScene) and path tracing's near scene: one hardware shadow ray per pixel toward the
 * sun's disc first (ao.metal ao_rt_sun), folded into the contact shadow, which the terrain then takes at full strength.
 */
public final class ShadeAo {
	public static final int HOOK_ORDER = 50;
	/** ShadeResources entry of the history the terrain reads (shade_look.metal aoHist). */
	public static final int RESOURCE = 17;
	private static final int PARAM_BYTES = 256, ERR = 2048;
	private static final ByteBuffer PARAMS = MemoryUtil.memAlloc(PARAM_BYTES).order(ByteOrder.nativeOrder());
	/** (phase 4) The near scene's corner relative to the camera and side, as ShadeRtScene.scene gives them. */
	private static final float[] RT_CORNER = new float[4];
	private static long state, lastHist;
	private static boolean failed, hooked, ranThisFrame, ranLastFrame, lastContact, lastTraced;
	/** (phase 4) Log lines said once: 1 the sun traced, 2 the lights traced, 4 asked for but nothing traced. */
	private static int frame, lastW, lastH, told;
	/** The live part of the history written last (live size / texture size). */
	private static float lastFracX = 1f, lastFracY = 1f;

	private ShadeAo() {
	}

	/**
	 * The strength (mcopt.shade.ao, live). 0 while a path-traced scene runs: its terrain variant takes the traced light in place
	 * of the ambient terms the AO would darken, so the pass would cost its time for nothing.
	 */
	public static float strength() {
		if (mcopt.metal.shade.ShadeExperimental.PTGI && mcopt.metal.shade.ShadePathGi.running()) return 0f;
		return Live.f("mcopt.shade.ao", Realistic.byDefault() ? 1f : 0f, 0f, 2f);
	}

	/** (phase C) The contact shadows' strength (mcopt.shade.contactShadows, live, 0..1; default as the AO's). */
	public static float contactStrength() {
		return Live.f("mcopt.shade.contactShadows", Realistic.byDefault() ? 1f : 0f, 0f, 1f);
	}

	/**
	 * Once a frame, after the shade resource ring advanced and before ShadeLook is packed: registers the hook, and gives the
	 * terrain last frame's AO (or none).
	 */
	public static void frame() {
		frame++;
		ranLastFrame = ranThisFrame;
		ranThisFrame = false;
		if (failed || !ShadeConfig.HDR) {
			AoLook.strength = 0f;
			return;
		}
		if (!hooked && ShadePost.active()) {
			hooked = true;
			ShadePost.addBeforeTonemap(HOOK_ORDER, ShadeAo::beforeTonemap);
		}
		float k = strength();
		boolean valid = k > 0f && ranLastFrame && lastHist != 0;
		ShadeRender.resource(RESOURCE, valid ? lastHist : 0);
		AoLook.strength = valid ? k : 0f;
		// (phase 4) a traced sun is the sun's visibility, not a refinement: always at full strength
		AoLook.contact = valid && lastTraced ? 1f : valid && lastContact ? contactStrength() : 0f;
		AoLook.fracX = lastFracX;
		AoLook.fracY = lastFracY;
	}

	private static void beforeTonemap(ShadePost.Context c) {
		if (failed || c.depth() == 0 || strength() <= 0f) return;
		try {
			if (state == 0 && !init(MetalBridge.ctx(c.encoder()))) return;
			// targets at half the world texture (allocated once for the preset's largest render scale), drawn in the part the
			// live render covers: the pass costs what the frame's resolution costs (TAAU dynamic resolution)
			int w = Math.max(1, c.texWidth() / 2), h = Math.max(1, c.texHeight() / 2);
			int lw = Math.min(w, Math.max(1, (c.width() + 1) / 2)), lh = Math.min(h, Math.max(1, (c.height() + 1) / 2));
			boolean history = ranLastFrame && w == lastW && h == lastH;
			boolean ultra = Shade.TIER >= 3;
			ByteBuffer b = PARAMS;
			put(b, 0, lw, lh, c.width(), c.height());
			put(b, 16, Live.f("mcopt.shade.ao.radius", 1.75f, 0.5f, 6f), Live.i("mcopt.shade.ao.slices", 2),
				Live.i("mcopt.shade.ao.steps", ultra ? 4 : 3), Live.f("mcopt.shade.ao.thickness", 1.5f, 0.25f, 8f));
			put(b, 32, frame & 1023, Live.f("mcopt.shade.ao.blend", 0.15f, 0.02f, 1f), history ? 1f : 0f, Live.f("mcopt.shade.ao.maxDist", 96f, 8f, 512f));
			// the radius' cap: 48 pixels of the AO target, in depth pixels
			put(b, 48, 48f * c.width() / (float) lw, lastFracX, lastFracY, 0f);
			// (phase C) the contact shadows' march: length (0 = off), steps, thickness, farthest view depth
			boolean contact = contactStrength() > 0f;
			put(b, 64, contact ? Live.f("mcopt.shade.contactShadows.length", 0.75f, 0.1f, 4f) : 0f,
				Live.i("mcopt.shade.contactShadows.steps", ultra ? 8 : 6), Live.f("mcopt.shade.contactShadows.thickness", 0.35f, 0.05f, 2f),
				Live.f("mcopt.shade.contactShadows.maxDist", 48f, 4f, 256f));
			// (phase 4, ShadeRtScene) the near scene for the traced sun and block light: its corner relative to the camera and
			// side (0: none), the sun's disc, the farthest view depth traced, whether the sun is; the rays per pixel toward the
			// lights (0: none), a level-15 light's emission (its vanilla level from path tracing's), the margin, the flame's radius
			// (the bounce floor is the terrain's: ShadeLook pbr3.x)
			boolean sun = ShadeRtScene.sunWanted(), lights = ShadeRtScene.lightsWanted();
			long scene = sun || lights ? ShadeRtScene.scene(RT_CORNER) : 0L;
			put(b, 80, RT_CORNER[0], RT_CORNER[1], RT_CORNER[2], scene != 0 ? RT_CORNER[3] : 0f);
			put(b, 96, ShadeRtScene.sunRadius(), ShadeRtScene.sunMaxDist(), sun ? 1f : 0f, 0f);
			put(b, 112, lights ? ShadeRtScene.lightsPerPixel() : 0f, lights ? ShadeRtScene.lightsLevelReference() : 0f,
				ShadeRtScene.lightsMargin(), ShadeRtScene.lightsRadius());
			// (4b) the block edits the scene may not hold yet: no block light is traced near them (ShadeRtEdits)
			if (lights && scene != 0) ShadeRtScene.lightHolds(b, 128);
			else for (int at = 128; at < PARAM_BYTES; at += 16) put(b, at, 0f, 0f, 0f, 0f);
			long out = AoNative.render(c.enc(), state, c.depth(), MemoryUtil.memAddress(b), PARAM_BYTES, w, h, lw, lh, scene);
			if (out != 0) {
				lastHist = out;
				lastW = w;
				lastH = h;
				lastFracX = lw / (float) w;
				lastFracY = lh / (float) h;
				lastContact = contact;
				int traced = scene != 0 ? AoNative.traced(state) : 0;
				if (traced != 0 && Live.b("mcopt.shade.rt.test.gpuTimer", false)) rtTimes();
				lastTraced = (traced & 1) != 0;
				ranThisFrame = true;
				// (phase 4) said once each, so a run's log shows whether the rays ran (the native side's reasons go to stderr)
				if ((traced & 1) != 0 && (told & 1) == 0) {
					told |= 1;
					System.out.println("[mcopt] shade: traced sun active (hardware shadow rays at half resolution, near scene "
						+ (int) RT_CORNER[3] + " blocks)");
				}
				if ((traced & 2) != 0 && (told & 2) == 0) {
					told |= 2;
					System.out.println("[mcopt] shade: traced block light active (at most " + ShadeRtScene.lightsPerPixel()
						+ " shadow rays per pixel at half resolution)");
				}
				if (scene != 0 && traced == 0 && (sun || lights) && (told & 4) == 0) {
					told |= 4;
					System.out.println("[mcopt] shade: traced shadows asked for but none traced (pipeline unavailable, see stderr)");
				}
			}
		} catch (Throwable t) {
			failed = true;
			System.out.println("[mcopt] shade: ambient occlusion failed, off from now on: " + t);
			t.printStackTrace();
		}
	}

	private static boolean init(long ctx) {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			ByteBuffer source = MemoryUtil.memUTF8(ShadeMsl.prelude() + "\n" + ShadeMsl.resource("ao.metal"));
			try {
				long err = stack.ncalloc(1, ERR, 1);
				long s = AoNative.create(ctx, MemoryUtil.memAddress(source), err, ERR);
				if (s == 0) throw new IllegalStateException("ambient occlusion setup: " + MemoryUtil.memUTF8(err));
				state = s;
				System.out.println("[mcopt] shade: ambient occlusion on (GTAO, half resolution)");
				return true;
			} finally {
				MemoryUtil.memFree(source);
			}
		} catch (Throwable t) {
			failed = true;
			System.out.println("[mcopt] shade: ambient occlusion off: " + t);
			return false;
		}
	}

	// (test: 4b's cost, -Dmcopt.shade.rt.test.gpuTimer, live) the trace pass's GPU time (its compute pass's timestamps), printed
	// every second
	private static final long RT_TIMES = MemoryUtil.nmemCalloc(2, 4);
	private static long rtTimesAt;

	private static void rtTimes() {
		long now = System.nanoTime();
		if (rtTimesAt != 0L && now - rtTimesAt < 1_000_000_000L) return;
		AoNative.rtTimes(state, RT_TIMES);
		if (rtTimesAt != 0L) System.out.println(String.format(java.util.Locale.ROOT, "[mcopt] shade: rt trace gpu %.4f ms (%.0f frames)",
			MemoryUtil.memGetFloat(RT_TIMES), MemoryUtil.memGetFloat(RT_TIMES + 4)));
		rtTimesAt = now;
	}

	private static void put(ByteBuffer b, int at, float x, float y, float z, float w) {
		b.putFloat(at, x).putFloat(at + 4, y).putFloat(at + 8, z).putFloat(at + 12, w);
	}
}

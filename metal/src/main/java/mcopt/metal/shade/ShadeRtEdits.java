// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.Iterator;
import java.util.Map;

/**
 * (realistic 4b, ShadeRtScene) The block edits the near scene the traced block light reads may not hold yet. The terrain's block
 * light shows an edit within a frame or so; the scene only once a read of its section that came after it is in a build that has
 * been accepted, which ShadeChunkGi publishes at most every 100 ms. Meanwhile a new torch, or a wall broken between a lamp and
 * the terrain, would be light the scene's lights can't explain, and the pass would darken it as light that came around an
 * occluder. So no block light is traced near such an edit (ao.metal aoRtHeld: the terrain keeps its own) until the scene has
 * it and mcopt.shade.rt.lights.hold ms have passed since it (the terrain's own catch-up: the light engine, the section's
 * rebuild). A shadow is missed for a moment there, none is made.
 * <p>One entry per section, the box of its edited blocks and how far they can change block light (ShadePathGi.lightEdit);
 * an edit that can change none (dark, giving no light) is not kept. The pass gets up to HOLDS boxes, merged where there are
 * more. Kept only while the traced block light is asked for.
 */
final class ShadeRtEdits {
	/** The boxes the AO pass gets (ao.metal AoParams rtHold: two float4 each). */
	static final int HOLDS = 4;

	private static final class Edit {
		ShadeGiSections.Section section; // null: outside the scene's window when it came
		long version, time, job;         // the section's version after it, when (ns), the build that holds it (0: none yet)
		int x0, y0, z0, x1, y1, z1, reach;
	}

	private static final Map<ShadeGiSections.Key, Edit> edits = new HashMap<>();
	private static long submitted, accepted;
	private static final int[][] boxes = new int[HOLDS][7];

	private ShadeRtEdits() {}

	/** An edit at x, y, z that can change block light up to reach blocks (L1) away; s its section after the edit, or null. */
	static synchronized void edit(ShadeGiSections.Section s, int x, int y, int z, int reach, long now) {
		// (write prunes; while it doesn't run, path tracing on and the AO pass off, the ones done go here, past the longest hold)
		if (edits.size() > 256) edits.values().removeIf(o -> o.job != 0 && o.job <= accepted && now - o.time > 2_000_000_000L);
		var key = new ShadeGiSections.Key(x >> 4, y >> 4, z >> 4);
		Edit e = edits.get(key);
		if (e == null) {
			e = new Edit();
			e.x0 = e.x1 = x;
			e.y0 = e.y1 = y;
			e.z0 = e.z1 = z;
			edits.put(key, e);
		} else {
			e.x0 = Math.min(e.x0, x); e.x1 = Math.max(e.x1, x);
			e.y0 = Math.min(e.y0, y); e.y1 = Math.max(e.y1, y);
			e.z0 = Math.min(e.z0, z); e.z1 = Math.max(e.z1, z);
		}
		e.reach = Math.max(e.reach, reach);
		e.section = s;
		e.version = s != null ? s.version : 0;
		e.time = now;
		e.job = 0;
	}

	/** A build was submitted from sections: it holds every edit whose section it read after the edit, or that left the window. */
	static synchronized void submitted(ShadeGiSections sections) {
		submitted++;
		for (Edit e : edits.values())
			if (e.job == 0 && (e.section == null || !sections.contains(e.section) || e.section.read >= e.version)) e.job = submitted;
	}

	/**
	 * Nothing read since the last build changed the scene (ShadeChunkGi's changed is false): an edit whose section was read since
	 * is in that build already (its read found nothing new, so no build follows).
	 */
	static synchronized void unchanged(ShadeGiSections sections) {
		if (submitted == 0) return;
		for (Edit e : edits.values())
			if (e.job == 0 && e.section != null && sections.contains(e.section) && e.section.read >= e.version) e.job = submitted;
	}

	/** The build submitted last is the published scene now. */
	static synchronized void accepted() { accepted = submitted; }

	static synchronized void clear() {
		edits.clear();
		submitted = accepted = 0;
	}

	/**
	 * Drops the edits the published scene holds that are older than holdNs, and writes the rest into b at at as HOLDS boxes
	 * relative to the camera (cx, cy, cz): a float4 of the low corner and the reach in w (0: unused), a float4 of the high corner
	 * (the far side of the last block). Where there are more, each goes into the box it grows least. holdNs < 0: none written
	 * (a test: the false shadows the hold keeps off come back).
	 */
	static synchronized void write(ByteBuffer b, int at, double cx, double cy, double cz, long now, long holdNs) {
		int n = 0;
		for (Iterator<Edit> it = edits.values().iterator(); it.hasNext();) {
			Edit e = it.next();
			if (e.job != 0 && e.job <= accepted && now - e.time >= Math.max(holdNs, 0)) {
				it.remove();
				continue;
			}
			if (holdNs < 0) continue;
			if (n < HOLDS) {
				int[] o = boxes[n++];
				o[0] = e.x0; o[1] = e.y0; o[2] = e.z0; o[3] = e.x1; o[4] = e.y1; o[5] = e.z1; o[6] = e.reach;
				continue;
			}
			int best = 0;
			long grow = Long.MAX_VALUE;
			for (int i = 0; i < HOLDS; i++) {
				int[] o = boxes[i];
				long g = (long) Math.max(o[3], e.x1) - Math.min(o[0], e.x0) + Math.max(o[4], e.y1) - Math.min(o[1], e.y0)
					+ Math.max(o[5], e.z1) - Math.min(o[2], e.z0) - (o[3] - o[0]) - (o[4] - o[1]) - (o[5] - o[2]);
				if (g < grow) { grow = g; best = i; }
			}
			int[] o = boxes[best];
			o[0] = Math.min(o[0], e.x0); o[1] = Math.min(o[1], e.y0); o[2] = Math.min(o[2], e.z0);
			o[3] = Math.max(o[3], e.x1); o[4] = Math.max(o[4], e.y1); o[5] = Math.max(o[5], e.z1);
			o[6] = Math.max(o[6], e.reach);
		}
		for (int i = 0; i < HOLDS; i++, at += 32) {
			if (i >= n) {
				for (int k = 0; k < 32; k += 4) b.putFloat(at + k, 0f);
				continue;
			}
			int[] o = boxes[i];
			b.putFloat(at, (float) (o[0] - cx)).putFloat(at + 4, (float) (o[1] - cy)).putFloat(at + 8, (float) (o[2] - cz))
				.putFloat(at + 12, o[6]);
			b.putFloat(at + 16, (float) (o[3] + 1 - cx)).putFloat(at + 20, (float) (o[4] + 1 - cy)).putFloat(at + 24, (float) (o[5] + 1 - cz))
				.putFloat(at + 28, 0f);
		}
	}
}

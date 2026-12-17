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

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.invoke.MethodHandle;
import mcopt.metal.MetalBridge;
import static java.lang.foreign.ValueLayout.JAVA_INT;
import static java.lang.foreign.ValueLayout.JAVA_LONG;

/** The natives of the ambient occlusion passes (mcao.m). */
final class AoNative {
	private static final Linker LINKER = Linker.nativeLinker();
	private static final MethodHandle NEW = fn("mc_ao_new", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT);
	private static final MethodHandle RENDER = fn("mc_ao_render", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT,
		JAVA_INT, JAVA_INT, JAVA_LONG);
	private static final MethodHandle TRACED = fn("mc_ao_traced", JAVA_INT, JAVA_LONG);
	private static final MethodHandle FREE = fn("mc_ao_free", null, JAVA_LONG);
	private static final MethodHandle RT_TIMES = fn("mc_ao_rt_times", null, JAVA_LONG, JAVA_LONG);

	private AoNative() {
	}

	private static MethodHandle fn(String name, MemoryLayout ret, MemoryLayout... args) {
		var symbol = MetalBridge.library().find(name).orElseThrow(() -> new IllegalStateException("libmcmetal has no " + name));
		return LINKER.downcallHandle(symbol, ret == null ? FunctionDescriptor.ofVoid(args) : FunctionDescriptor.of(ret, args));
	}

	private static RuntimeException rethrow(Throwable t) {
		if (t instanceof RuntimeException r) return r;
		if (t instanceof Error e) throw e;
		return new IllegalStateException(t);
	}

	/** The state (pipelines) from source (UTF-8, NUL-terminated), or 0 with the message in err. */
	static long create(long ctx, long source, long err, int errCap) {
		try {
			return (long) NEW.invokeExact(ctx, source, err, errCap);
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}

	/**
	 * One frame of AO from depth into the next history (width x height, drawn in liveWidth x liveHeight); returns that history, or 0.
	 * scene: path tracing's near scene (GiState*) for the traced sun (phase 4; the params' rt.w asks for it), or 0.
	 */
	static long render(long enc, long state, long depth, long params, int paramBytes, int width, int height, int liveWidth, int liveHeight,
		long scene) {
		try {
			return (long) RENDER.invokeExact(enc, state, depth, params, paramBytes, width, height, liveWidth, liveHeight, scene);
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}

	/** (phase 4) What the last render traced: 1 the sun, 2 the placed lights (bits). */
	static int traced(long state) {
		try {
			return (int) TRACED.invokeExact(state);
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}

	/** (test: 4b's cost) out: 2 floats, the trace pass's mean GPU ms and the frames timed since the last call (the first starts it). */
	static void rtTimes(long state, long out) {
		try {
			RT_TIMES.invokeExact(state, out);
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}

	static void free(long state) {
		try {
			FREE.invokeExact(state);
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}
}

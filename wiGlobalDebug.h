//
// Created by Tesmio on 09.01.2026.
//

#ifndef WICKEDENGINE_DEBUG_H
#define WICKEDENGINE_DEBUG_H

// =============================================================================
// Engine-side debug switches (socrep fork).
// -----------------------------------------------------------------------------
// These are the SINGLE STORAGE for the fork's debug flags. The game's
// src/headers/debug.h does not declare its own copies any more — its familiar
// names (g_debugLoggingEnabled, g_extendedDebugLoggingEnabled, ...) are
// REFERENCES bound to the variables below.
//
// That is deliberate, and it is the whole point: engine code and game code then
// read the same bytes, so every existing toggle in the game (debug panels, hot
// keys, console) drives engine logging too, with no synchronisation step that
// somebody has to remember to call and no toggle site that can be missed.
//
// Nothing here should ever be renamed without updating the references in the
// game's debug.h — a mismatch is a compile error, not silent behaviour.
//
// History: this header used to declare a lone `g_isDebugEnabled` that NOTHING
// ever set to true, so every log behind it (all of wiTerrain.cpp, for one) was
// silently dead code. It is kept below, now bound to the extended-logging flag,
// so those logs finally answer to a switch.
// =============================================================================

namespace wi::dbg
{
	// Informational logging. Engine convention (mirrored from the game's): wrap
	// per-frame / per-operation info in this; warnings, errors and successes stay
	// unconditional.
	inline bool logging = true;

	// Verbose logging: per-frame counters, per-node dumps, diagnostics that would
	// drown the backlog if they were always on.
	inline bool logging_extended = false;

	// Per-frame logging inside long-lived interactive "sessions" (terrain editor
	// strokes, tool drags) that would otherwise spam once per frame while held.
	inline bool session_logging = false;

	// GPU/CPU profiling ranges.
	inline bool profiler = false;

	// On-screen debug drawing (socrep::viz overlays and engine debug geometry).
	inline bool visual = true;
	inline bool visual_extended = false;
}

// Back-compat alias for pre-existing engine code (wiTerrain.cpp). Bound to the
// extended-logging switch so those call sites are gated by something real.
inline bool& g_isDebugEnabled = wi::dbg::logging_extended;

#endif //WICKEDENGINE_DEBUG_H

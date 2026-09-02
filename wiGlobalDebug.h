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
	// Informational logging (SocRep "Level 2 / Extended"). Wrap one-shot / per-operation
	// diagnostic detail in this (resource loading breakdowns, one-time init dumps, terrain
	// edit statistics). Per-frame / per-drag-sample spam does NOT belong here — see
	// logging_extended and session_logging below. Warnings, errors and successes stay
	// unconditional regardless of this flag (SocRep "Level 1 / Basic").
	// Default OFF: a normal run must show only Level 1 (start/ready/error/warning +
	// missing-resource) lines. Flip on ("Debug Logging" toggle) for Level 2.
	inline bool logging = false;

	// Verbose per-FRAME logging (SocRep "Level 3 / Frame Trace", passive half). Simulation
	// and render-loop diagnostics that fire every tick/frame on their own (water sim STATS,
	// shadow/AO parameter dumps, CDLOD node selection, construction-site heartbeat) — nothing
	// the player is actively dragging a tool to produce. Would drown the backlog if always on.
	inline bool logging_extended = false;

	// Verbose per-FRAME logging (SocRep "Level 3 / Frame Trace", interactive half). Logging
	// tied to a long-lived interactive "session" the PLAYER is holding — terrain/quarry sculpt
	// strokes, road/pipe drawing, dragging a building ghost — that would otherwise spam once
	// per frame/mouse-sample while held. Kept a separate flag from logging_extended because a
	// tool-drag session and a passive per-frame render diagnostic are unrelated causes; muting
	// one should not silence the other.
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

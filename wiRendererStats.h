#pragma once
// MODIFY (socrep 2026-11-04): cumulative RenderMeshes counters, for scripted perf self-tests.
// Kept out of wiRenderer.h on purpose: the game includes that header almost everywhere, and a
// diagnostic getter must not force a full rebuild. Counters only grow (sample twice, subtract).
#include <cstdint>

namespace wi::renderer
{
	enum RenderMeshesPassGroup : uint32_t
	{
		RENDERMESHES_PREPASS = 0,   // RENDERPASS_PREPASS + RENDERPASS_PREPASS_DEPTHONLY
		RENDERMESHES_MAIN    = 1,   // RENDERPASS_MAIN
		RENDERMESHES_SHADOW  = 2,   // RENDERPASS_SHADOW (all cascades / lights)
		RENDERMESHES_GROUP_COUNT
	};

	struct RenderMeshesCounters
	{
		uint64_t draws[RENDERMESHES_GROUP_COUNT] = {};      // DrawIndexedInstanced / DispatchMesh calls issued
		uint64_t instances[RENDERMESHES_GROUP_COUNT] = {};  // instances those calls drew (sum of instanceCount)
	};

	RenderMeshesCounters GetRenderMeshesCounters();

	// The drawn LOD as part of the opaque/shadow sort key (wiRenderer.cpp SortBitsWithLOD), ON by
	// default. The switch exists only so a self-test can A/B the old grouping in the same world.
	void SetLODInSortKeyEnabled(bool enabled);
	bool IsLODInSortKeyEnabled();
}

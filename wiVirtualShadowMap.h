#pragma once
// =============================================================================
// wi::vsm — VIRTUAL SHADOW MAPS (socrep fork addition)
// -----------------------------------------------------------------------------
// CPU-side policy for the sun's virtual shadow map: clipmap windows, which pages
// the frame needs, physical-pool residency + LRU, invalidation and the per-frame
// render budget. It owns NO graphics resources and issues NO draws — the pool
// texture, the page-table texture and the actual rasterization live in
// wiRenderer.cpp (DrawVirtualShadowMaps), which is the only place that can reach
// the file-static RenderMeshes / RenderQueue machinery.
//
// Relationship to the rest of the engine:
//   * shaders/ShaderInterop_Renderer.h  — VSM_* constants + ShaderVSM (FrameCB block)
//   * shaders/shadowHF.hlsli            — vsm_shadow_directional (the sampler)
//   * wiRenderer.cpp                    — pool/page-table resources + page rendering
//
// The design deliberately mirrors the sparse virtual texture the fork already runs
// for terrain material data: page == tile, page table == residency map, page budget
// == kVTMaxTileAllocationsPerFrame. The one structural difference is that filling a
// page is a RASTERIZATION of the caster set, not a compute bake, which is why the
// per-frame budget is load-bearing rather than an optimization.
//
// Key invariant that makes caching possible at all: a page is identified by its
// position on a WORLD-ANCHORED integer grid in light space, never by its position
// relative to the camera. Camera movement therefore scrolls the window over the
// grid and only exposes new pages; it never invalidates existing ones.
//
// The SAME invariant applies to the depth axis, and violating it there is subtler:
// the value stored in a page is only meaningful if the receiver decodes it with the
// exact projection the page was rasterized with. So the light-space Z range must be
// a function of the WORLD alone (a snapped bounding sphere), never of the camera —
// otherwise every cached page silently decodes against a different range than it was
// written with, and the error shows up as bands of wrongly-lit / wrongly-shadowed
// ground. One shared range across all levels is what forces a 32-bit depth pool.
//
// Second invariant: a shadow is a projection along the light axis, so a caster and
// the shadow it casts share the same light-space XY. Page footprints are therefore
// pure light-space XY rectangles, and InvalidateRegion() only has to look at XY.
// =============================================================================
#include "CommonInclude.h"
#include "wiVector.h"
#include "wiUnorderedMap.h"
#include "wiPrimitive.h"

namespace wi::vsm
{

	// User-facing knobs (Graphics Settings). Changing anything that affects the pool or the level
	// layout triggers a full reset — see VirtualShadowMap::SetConfig.
	struct Config
	{
		float base_texel = 0.0625f;			// metres per texel at level 0
		// DERIVED by SetConfig from base_texel + shadow_distance; whatever a caller puts here is
		// overwritten. Kept in the struct because everything downstream reads it from here.
		uint32_t level_count = 8;
		uint32_t pool_pages_per_side = 32;	// physical pool is this squared pages (32 -> 1024 pages, ~38 MB at D16)
		uint32_t page_budget = 64;			// max page renders per frame
		float caster_height_ref = 30.0f;	// reference caster height (m); the SMALLER half of the drift lever
		// Re-render a page once the sun has rotated far enough to slide its stored depth field this
		// many texels sideways. NOT a cosmetic knob: it is the entire cost lever of a moving sun,
		// because light space is anchored in the world and every degree the sun turns displaces the
		// world footprint of EVERY page by (distance from the anchor) * angle. See GetRedrawReason.
		float drift_texels = 2.0f;
		float shadow_distance = 4000.0f;	// pages further than this from the camera are not requested
		// PCF kernel radius in TEXELS. Clamped to VSM_PAGE_BORDER so a whole kernel stays inside the
		// page it started in — that is what lets the sampler resolve the page table once per pixel.
		float filter_texels = 2.0f;
		float depth_bias = 0.05f;			// receiver-side bias in METRES along the light axis

		bool operator==(const Config& o) const
		{
			return base_texel == o.base_texel && level_count == o.level_count &&
				pool_pages_per_side == o.pool_pages_per_side && page_budget == o.page_budget &&
				caster_height_ref == o.caster_height_ref && drift_texels == o.drift_texels &&
				shadow_distance == o.shadow_distance && filter_texels == o.filter_texels &&
				depth_bias == o.depth_bias;
		}
		bool operator!=(const Config& o) const { return !(*this == o); }
	};

	// One page scheduled for rasterization this frame. Consumed by DrawVirtualShadowMaps.
	struct PageRender
	{
		XMFLOAT4X4 view_projection;			// light view * this page's padded ortho projection
		wi::primitive::Frustum frustum;		// same matrix, Z-extended; published to ShaderCamera
		// The page's footprint in light space, border included: (min.x, min.y, max.x, max.y).
		// Caster selection is a rectangle overlap against this — a shadow projects along the light
		// axis, so an object feeds exactly the pages its light-space XY covers, at any depth.
		XMFLOAT4 rect_ls = XMFLOAT4(0, 0, 0, 0);
		uint32_t level = 0;					// clipmap level (selects the terrain's culled node list)
		uint32_t slot = 0;					// physical page slot index in the pool
	};

	// Per-level shader constants, copied straight into ShaderVSM by the renderer.
	struct LevelParams
	{
		XMFLOAT2 origin = XMFLOAT2(0, 0);	// light-space XY of the window's lower corner
		float texels_per_metre = 0.0f;		// 1 / texel size
		float extent = 0.0f;				// window side in metres
		float z_near = 0.0f;				// light-space Z mapping to depth 0 (reversed Z)
		float inv_z_range = 0.0f;			// 1 / (z_near - z_at_depth_1)
		// The window's lower-left cell on the world-anchored page grid. Kept as integers rather than
		// re-derived from `origin` by division: these indices are what page identity (and therefore
		// the whole cache) is keyed on, and they must be exact.
		int32_t origin_page_x = 0;
		int32_t origin_page_y = 0;
	};

	struct Stats
	{
		uint32_t resident = 0;		// pages currently holding content
		uint32_t requested = 0;		// pages the frame wanted
		uint32_t dirty = 0;			// requested pages needing a (re)render
		// Why they are dirty. Worth having separately: "dirty is stuck high" has three completely
		// different causes and the fix for each is elsewhere in the system.
		uint32_t dirty_new = 0;			// never rasterized (cache still warming, or just allocated)
		uint32_t dirty_invalidated = 0;	// something in the page's footprint changed (caster moved, terrain edited)
		uint32_t dirty_sun = 0;			// sun drifted far enough that the cached shadow no longer lines up
		// Requested pages per clipmap level. A healthy distance-gated clipmap spends roughly the
		// same number of pages on every level; a level sitting at zero while its neighbours are
		// busy means the level gate is starving it, and a level far above the others means it is
		// absorbing work that should have gone to a coarser one.
		uint32_t requested_per_level[8] = {};
		uint32_t rendered = 0;		// actually rendered this frame (<= page_budget)
		uint32_t evicted = 0;		// pages dropped to make room
		uint32_t not_ready = 0;		// requested pages with no content yet (sampler falls back)
		// Requests refused because evicting a live page for them would have destroyed more cache
		// than the frame can refill. Non-zero means the pool is genuinely too small for the view,
		// NOT that something is broken — the refused pages fall back to the cascade for a frame.
		uint32_t alloc_denied = 0;
		// The worst misregistration currently being SAMPLED: how far the stored depth field of the
		// most stale resident page has slid, in texels of its own level. This is the number that
		// was invisible while the sun-drift threshold was wrong; it must stay near drift_texels.
		float drift_worst_texels = 0.0f;
		float drift_worst_metres = 0.0f;
		uint32_t drift_worst_level = 0;
		// Measured sun rotation between the last two frames (rad). Printed because every staleness
		// budget in the system is denominated in it and nothing else reports it.
		float sun_rate_rad = 0.0f;
	};

	class VirtualShadowMap
	{
	public:
		// Applies a new configuration. A change to the pool size or the level layout resets all
		// residency (the physical pool is reallocated by the renderer in the same frame).
		//	returns: true if the caller must reallocate the GPU pool / page table
		bool SetConfig(const Config& config);
		const Config& GetConfig() const { return m_config; }

		// Drops every page. Used on config change, on light discontinuity (load, teleport) and
		// whenever the renderer had to recreate the pool.
		void Reset();

		// Commits the world anchor (a hysteresis-grown bounding sphere) and returns its centre.
		// The renderer MUST call this before building the light view and pass the returned point as
		// that view's eye. Anchoring light space at the world centre is what makes the depth range
		// [-R, +R] regardless of where the sun is: R is rotation-invariant, so nothing about the
		// encoding moves as the day advances.
		//
		// The earlier scheme kept the light view at the origin and centred the range on
		// dot(worldCentre, lightDirection), snapped to 64 m. That value sweeps continuously as the
		// sun turns, so it crossed a snap boundary every couple of minutes and invalidated the whole
		// cache — and, far worse, every page not yet re-rendered decoded 64 m out of place, which is
		// two orders of magnitude past any bias and turned whole pages solid black or solid lit.
		XMFLOAT3 UpdateWorldAnchor(const wi::primitive::AABB& world_bounds);

		// Per-frame CPU pass. Rebuilds the clipmap windows around the camera, decides which pages
		// the frame needs, allocates/evicts, marks the dirty set and picks this frame's render list
		// under the budget. Issues nothing to the GPU.
		//	light_direction	 — normalized direction the sunlight TRAVELS (LightComponent::direction negated by the caller as needed)
		//	light_view		 — world -> light space, rotation only (eye at origin), same construction as CreateDirLightShadowCams
		//	world_bounds	 — RECEIVER slab: only its Y range is read, and only to work out how far
		//					   away each page's ground can be (page distance -> which clipmap levels
		//					   may read it). Pass the terrain's height range plus headroom for what
		//					   stands on it, NOT the full scene AABB — a slab N times too thick puts
		//					   every page on N times as many levels and oversubscribes the pool.
		//					   The depth range comes from UpdateWorldAnchor, not from here.
		void Update(
			const XMMATRIX& light_view,
			const XMFLOAT3& light_direction,
			const XMFLOAT3& camera_eye,
			const wi::primitive::Frustum& camera_frustum,
			const wi::primitive::AABB& world_bounds,
			uint32_t frame_count
		);

		// Marks every page whose light-space XY footprint overlaps `aabb` as needing a redraw.
		// Call it whenever world geometry that casts shadows appears, moves or disappears.
		// Safe to call before the first Update (it is then a no-op).
		void InvalidateRegion(const wi::primitive::AABB& aabb);

		// Same, but the footprint is already in light space: (min.x, min.y, max.x, max.y). Used by
		// the renderer's automatic caster tracking, which computes those rectangles anyway.
		void InvalidateRectLightSpace(const XMFLOAT4& rect);

		// Marks every resident page for redraw while KEEPING it resident, so the cache refills
		// gradually under the frame budget and the old (stale but plausible) content keeps being
		// sampled meanwhile. For world-scale discontinuities — loading a save, regenerating the
		// terrain — where an AABB-shaped invalidation would have to walk a practically unbounded
		// page range. Prefer this over Reset(), which would blank everything at once.
		void InvalidateAll();

		// World -> light space, for callers that need to produce light-space rectangles themselves.
		XMMATRIX GetLightView() const { return XMLoadFloat4x4(&m_light_view); }

		// This frame's render list, already budget-limited and sorted by priority.
		const wi::vector<PageRender>& GetPageRenders() const { return m_page_renders; }

		// Called by the renderer immediately before it uploads the page table and rasterizes the
		// render list, in that order, in one command list. Marks the listed pages as content-bearing
		// and rebuilds the page table around them, then returns it for upload.
		//
		// Why this is not done inside Update(): a page must never be advertised as valid unless the
		// draws that fill it are actually issued. Update() runs during the CPU frame pass and cannot
		// know whether the render path will reach the shadow command list at all; doing the commit
		// here makes "valid in the table" and "rasterized into the pool" the same event.
		const wi::vector<uint32_t>& CommitFrame();

		// Per-level frustums covering the whole window, for coarse caster prep (the terrain culls
		// its CDLOD node set against these once per level instead of once per page).
		const wi::vector<wi::primitive::Frustum>& GetLevelFrustums() const { return m_level_frustums; }

		const LevelParams& GetLevelParams(uint32_t level) const { return m_levels[level]; }
		uint32_t GetLevelCount() const { return m_config.level_count; }

		// View distance (metres) up to which level 0 is used. Level i then serves out to
		// GetLevel0Distance() * 2^i, which is what keeps the shadow texel roughly proportional to
		// the screen-pixel footprint and, far more importantly, keeps the number of pages a level
		// needs SMALL and independent of the level. Published to the shader so both sides pick the
		// same level for the same pixel.
		float GetLevel0Distance() const;

		// The clipmap level a receiver at view distance `d` resolves to. Mirrored exactly by
		// vsm_shadow_directional — if the two ever disagree, the CPU allocates pages the shader
		// never reads and the shader asks for pages that were never allocated.
		uint32_t LevelForDistance(float d) const;

		// Flat page table as produced by the last CommitFrame(): level-major,
		// VSM_PAGES_PER_LEVEL_SIDE^2 entries per level. Entries are VSM_PackPage(...) or 0 for
		// "no content yet" (the sampler then falls back to the cascade).
		const wi::vector<uint32_t>& GetPageTable() const { return m_page_table; }

		uint32_t GetPoolPagesPerSide() const { return m_config.pool_pages_per_side; }
		uint32_t GetPoolPageCount() const { return m_config.pool_pages_per_side * m_config.pool_pages_per_side; }

		const Stats& GetStats() const { return m_stats; }

	private:
		// A page's world-anchored identity. gx/gy index an infinite integer grid in light space
		// whose cell size is (VSM_PAGE_SIZE * texel size of the level).
		struct PageKey
		{
			int32_t gx = 0;
			int32_t gy = 0;
			uint32_t level = 0;
		};

		// Everything the allocator tracks about one physical page slot.
		struct PageState
		{
			PageKey key;
			XMFLOAT3 rendered_light_dir = XMFLOAT3(0, 0, 0);	// sun direction at the time it was filled
			// Distance from the WORLD ANCHOR to the piece of ground this page represents, in metres.
			// This is the lever arm of the sun's rotation: light space is a rigid frame pinned at the
			// anchor, so turning the sun by `angle` slides this page's world footprint sideways by
			// drift_radius * angle. A page 2 km from the anchor goes stale ~70x faster than the old
			// caster-height model assumed. Refreshed every frame from the request that claimed it.
			float drift_radius = 0.0f;
			uint32_t last_used_frame = 0;
			bool has_content = false;	// false until the first successful render -> sampler must fall back
			bool dirty = true;			// needs a (re)render
			// Anchor/depth-range generation this page was rasterized under. If it no longer matches
			// m_z_generation the stored depth decodes against a different projection, so the page is
			// withheld from the page table until it is redrawn.
			uint32_t z_generation = 0;
		};

		static uint64_t MakeKey(const PageKey& k)
		{
			// 24 bits per axis is 16.7M pages, i.e. >1000 km even at level 0's 8 m page. Levels use
			// the top 8 bits. Grid coordinates are biased to keep negatives packed monotonically.
			const uint64_t x = uint64_t(uint32_t(k.gx + (1 << 23)) & 0xFFFFFF);
			const uint64_t y = uint64_t(uint32_t(k.gy + (1 << 23)) & 0xFFFFFF);
			return (uint64_t(k.level) << 48) | (y << 24) | x;
		}

		Config m_config;
		bool m_initialized = false;

		wi::vector<PageState> m_slots;					// indexed by physical slot
		wi::vector<uint32_t> m_free_slots;
		wi::unordered_map<uint64_t, uint32_t> m_residency;	// page key -> slot

		LevelParams m_levels[8] = {};					// VSM_MAX_LEVELS
		wi::vector<wi::primitive::Frustum> m_level_frustums;
		wi::vector<PageRender> m_page_renders;
		wi::vector<uint32_t> m_page_table;

		XMFLOAT4X4 m_light_view = {};
		XMFLOAT3 m_light_direction = XMFLOAT3(0, -1, 0);
		// Last frame's sun direction, purely to MEASURE the rotation rate for the log. Every
		// staleness budget in this file is denominated in radians of sun rotation, and that rate was
		// nowhere in the diagnostics — which is how a threshold off by ~70x survived.
		XMFLOAT3 m_prev_light_direction = XMFLOAT3(0, 0, 0);
		uint32_t m_frame_count = 0;
		Stats m_stats;

		// World-anchored depth range, shared by every level (see the header comment). Held as
		// snapped values so it is a step function of the world and the sun angle rather than a
		// continuously drifting one; a step invalidates every cached page, which is rare.
		float m_z_center = 0.0f;
		float m_z_half = 0.0f;
		// Committed world sphere, grown with hysteresis. scene.bounds breathes as objects stream in
		// and out; without a committed value a centre near a snap boundary would flip every frame
		// and re-invalidate the whole cache each time.
		XMFLOAT3 m_committed_center = XMFLOAT3(0, 0, 0);
		float m_committed_radius = 0.0f;
		// Snapped anchor actually in use (the light view's eye). Changing it re-bases both the depth
		// encoding and the page grid, so it bumps m_z_generation.
		XMFLOAT3 m_anchor = XMFLOAT3(0, 0, 0);
		// Incremented whenever the anchor or the depth range changes. A page rendered under an older
		// generation decodes against a different projection and must not be advertised as valid —
		// falling back to the cascade is merely coarse, whereas sampling it is metres wrong.
		uint32_t m_z_generation = 0;

		// Scratch reused across frames to keep Update allocation-free.
		struct Request
		{
			PageKey key;
			float priority = 0.0f;		// lower renders first
			float drift_radius = 0.0f;	// see PageState::drift_radius
		};
		wi::vector<Request> m_requests;

		// One page that needs rasterizing, with the order the budget should be spent in. Sorting by
		// the REQUEST order alone (finest level first, always) starves the coarse levels the moment
		// demand exceeds the budget — and sun drift makes demand permanent — so a coarse page would
		// sit stale indefinitely while level 2 refreshed forever. See Update for the ordering.
		struct DirtyEntry
		{
			uint32_t slot = 0;
			float priority = 0.0f;	// lower renders first
		};
		wi::vector<DirtyEntry> m_dirty_slots;

		// How many NEW pages may still evict a live one this frame. Capped at the render budget:
		// evicting more cache than the frame can possibly refill is pure loss — the evicted pages
		// stop being sampled and the pages that replaced them are not rasterized either.
		uint32_t m_evict_allowance = 0;

		// Last reported pool-pressure verdict (0 healthy / 1 tight / 2 oversubscribed). Kept so the
		// warning is posted on TRANSITIONS only — a per-frame verdict would drown the backlog, and a
		// throttled one would be missed exactly when the camera move that caused it happened.
		int m_pool_pressure_reported = -1;

		void BuildLevels(const XMMATRIX& light_view, const XMFLOAT3& camera_eye);
		void CollectRequests(const XMMATRIX& light_view, const XMFLOAT3& camera_eye,
			const wi::primitive::Frustum& camera_frustum, float world_height_min, float world_height_max);
		uint32_t AcquireSlot(const PageKey& key, float drift_radius);
		// Why a page needs rasterizing this frame. Kept as a reason rather than a bool so the
		// per-frame counters can say WHICH cause is driving the workload.
		enum class RedrawReason
		{
			None,
			NeverRendered,	// allocated but never filled — cache warming
			Invalidated,	// something inside its footprint changed
			SunDrift,		// cached shadow no longer lines up with the current sun
		};
		// out_drift_texels (optional) receives the page's CURRENT misregistration in texels of its
		// own level, whatever the verdict — that value is the proof the drift model is calibrated.
		RedrawReason GetRedrawReason(const PageState& state, float* out_drift_texels = nullptr) const;
		void BuildPageTable();
		void BuildRenderList(const XMMATRIX& light_view);
	};
}

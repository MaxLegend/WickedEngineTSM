#include "wiVirtualShadowMap.h"
#include "wiBacklog.h"
#include "wiGlobalDebug.h"
#include "shaders/ShaderInterop_Renderer.h"

#include <algorithm>
#include <cmath>

using namespace wi::primitive;

namespace wi::vsm
{
	// The header's fixed-size arrays must agree with the shader-side constants.
	static_assert(VSM_MAX_LEVELS == 8u, "LevelParams m_levels[8] must match VSM_MAX_LEVELS");

	namespace
	{
		// Window side in pages. One clipmap level is this squared pages.
		constexpr int32_t PAGES_SIDE = int32_t(VSM_PAGES_PER_LEVEL_SIDE);

		inline float TexelSize(const Config& cfg, uint32_t level)
		{
			return cfg.base_texel * float(1u << level);
		}
		inline float PageWorldSize(const Config& cfg, uint32_t level)
		{
			return float(VSM_PAGE_SIZE) * TexelSize(cfg, level);
		}

		// Level 0 serves view distances up to base_texel * this. The value is a compromise between
		// shadow sharpness and page count: at 512, level 0's texel is ~1/512 of the distance it
		// serves, i.e. roughly twice a screen pixel's world footprint at 1080p / 60 deg. Raising it
		// sharpens near shadows and multiplies the pages every level needs by the same factor.
		//
		// It must also stay well inside a level's window: level i serves out to
		// base_texel*512*2^i while its window half-extent is base_texel*2048*2^i, a 4x margin.
		constexpr float LEVEL0_DISTANCE_TEXELS = 512.0f;

		// Snap helpers for the world-anchored depth range. Quantizing means the range is a step
		// function: it changes rarely, and each change costs one full (gradual) cache refill.
		constexpr float WORLD_SPHERE_SNAP = 256.0f;	// metres, for the world bounding sphere

		inline float SnapUp(float v, float step) { return std::ceil(v / step) * step; }
		inline float SnapNearest(float v, float step) { return std::round(v / step) * step; }
	}

	float VirtualShadowMap::GetLevel0Distance() const
	{
		return m_config.base_texel * LEVEL0_DISTANCE_TEXELS;
	}

	// Shared by the CPU request pass and (in the same form) by vsm_shadow_directional: the clipmap
	// level a receiver at view distance `d` resolves to. Level i serves (d0*2^(i-1), d0*2^i].
	uint32_t VirtualShadowMap::LevelForDistance(float d) const
	{
		const float d0 = GetLevel0Distance();
		if (d <= d0)
			return 0;
		const int level = (int)std::ceil(std::log2(d / d0));
		return (uint32_t)std::clamp(level, 0, int(m_config.level_count) - 1);
	}

	bool VirtualShadowMap::SetConfig(const Config& config)
	{
		Config sanitized = config;
		sanitized.pool_pages_per_side = std::clamp(sanitized.pool_pages_per_side, 8u, 96u);
		sanitized.page_budget = std::clamp(sanitized.page_budget, 1u, 4096u);
		sanitized.base_texel = std::clamp(sanitized.base_texel, 0.005f, 4.0f);
		sanitized.drift_texels = std::max(0.05f, sanitized.drift_texels);
		sanitized.caster_height_ref = std::max(1.0f, sanitized.caster_height_ref);
		// Hard clamp, not a suggestion: a kernel wider than the page border would read a neighbour
		// page's content and the single-lookup optimization in vsm_shadow_directional would break.
		sanitized.filter_texels = std::clamp(sanitized.filter_texels, 0.0f, float(VSM_PAGE_BORDER));
		sanitized.depth_bias = std::max(0.0f, sanitized.depth_bias);

		// level_count is DERIVED, not configured. Level i serves out to base_texel*512*2^i, so the
		// count is fixed the moment the texel size and the shadow distance are known. Exposing it
		// as a knob only creates a way to get it wrong: set too low and the outermost level has to
		// absorb the entire remaining distance, whose annulus needs hundreds of pages instead of the
		// ~20 every properly-sized level needs, which oversubscribes the pool and thrashes it.
		{
			const float d0 = sanitized.base_texel * LEVEL0_DISTANCE_TEXELS;
			const int needed = (int)std::ceil(std::log2(std::max(1.0f, sanitized.shadow_distance / d0))) + 1;
			sanitized.level_count = (uint32_t)std::clamp(needed, 1, int(VSM_MAX_LEVELS));
		}

		// A pool resize or a change to the clipmap layout makes every cached page meaningless, and
		// the renderer has to reallocate its GPU resources. Budget alone can change in place.
		const bool layout_changed =
			!m_initialized ||
			sanitized.pool_pages_per_side != m_config.pool_pages_per_side ||
			sanitized.level_count != m_config.level_count ||
			sanitized.base_texel != m_config.base_texel ||
			sanitized.shadow_distance != m_config.shadow_distance;

		m_config = sanitized;
		if (layout_changed)
		{
			m_initialized = true;
			Reset();
			// Unconditional and verbose: this single line answers "is VSM actually live, and with
			// what layout", which is the first thing anyone needs when the shadows look wrong.
			std::string s = "[VirtualShadowMap::SetConfig] levels=" + std::to_string(m_config.level_count) +
				" base_texel=" + std::to_string(m_config.base_texel) + "m" +
				" pool=" + std::to_string(m_config.pool_pages_per_side) + "x" + std::to_string(m_config.pool_pages_per_side) +
				" (" + std::to_string(GetPoolPageCount()) + " pages)" +
				" shadow_distance=" + std::to_string((int)m_config.shadow_distance) + "m | level ranges:";
			for (uint32_t i = 0; i < m_config.level_count; ++i)
			{
				const float d_out = GetLevel0Distance() * float(1u << i);
				s += " L" + std::to_string(i) + "<=" + std::to_string((int)d_out) + "m@" +
					std::to_string(TexelSize(m_config, i)) + "m/tx";
			}
			wi::backlog::post(s, wi::backlog::LogLevel::Success);

			// Receiver bias the shader will apply, per level, at a 45-degree slope (tan = 1).
			// Mirrors vsm_shadow_directional's slope_bias exactly. Printed because a bias computed
			// inside a shader is otherwise invisible: an earlier version displaced the receiver by
			// (filter_radius + 1) TEXELS along its normal, which is 0.19 m at level 0 but 12 m at
			// level 6 — a number that would have been obviously wrong the moment anyone saw it.
			// Anything here above a few tens of centimetres on the coarse levels means shadows will
			// visibly detach from their casters at distance.
			std::string b = "[VirtualShadowMap::SetConfig] receiver bias @45deg slope:";
			for (uint32_t i = 0; i < m_config.level_count; ++i)
			{
				const float slope_bias = TexelSize(m_config, i) * (m_config.filter_texels + 1.0f);
				b += " L" + std::to_string(i) + "=" + std::to_string(slope_bias + m_config.depth_bias) + "m";
			}
			wi::backlog::post(b, wi::backlog::LogLevel::Success);

			// How far a cached page is allowed to slide out from under its receivers before it is
			// redrawn, per level, in metres. Printed for the same reason as the bias above: it is
			// computed from a lever arm (the page's distance from the world anchor) that nothing
			// else reports, and the previous model used a fixed 30 m caster height there, which
			// under-refreshed pages on a 4 km map by a factor of 30-90. Compare against the observed
			// `drift_max=...m` in the per-frame line — they must agree.
			std::string d = "[VirtualShadowMap::SetConfig] sun drift tolerance (" +
				std::to_string(m_config.drift_texels) + " texels, lever = page distance from the world anchor):";
			for (uint32_t i = 0; i < m_config.level_count; ++i)
			{
				d += " L" + std::to_string(i) + "=" + std::to_string(m_config.drift_texels * TexelSize(m_config, i)) + "m";
			}
			wi::backlog::post(d, wi::backlog::LogLevel::Success);
		}
		return layout_changed;
	}

	void VirtualShadowMap::Reset()
	{
		const uint32_t pool_pages = GetPoolPageCount();
		m_slots.clear();
		m_slots.resize(pool_pages);
		m_free_slots.clear();
		m_free_slots.reserve(pool_pages);
		// Push in reverse so the first allocations come out in ascending slot order — purely so the
		// pool fills predictably, which makes the debug overlay readable.
		for (uint32_t i = pool_pages; i > 0; --i)
		{
			m_free_slots.push_back(i - 1);
		}
		m_residency.clear();
		m_page_table.clear();
		m_page_table.resize(size_t(PAGES_SIDE) * PAGES_SIDE * m_config.level_count, 0u);
		m_page_renders.clear();
		m_level_frustums.clear();
		// Slot indices in here would dangle if the pool just shrank.
		m_dirty_slots.clear();
		// Re-report the pool verdict: the capacity it is measured against has just changed.
		m_pool_pressure_reported = -1;
		m_stats = {};
	}

	XMFLOAT3 VirtualShadowMap::UpdateWorldAnchor(const AABB& world_bounds)
	{
		const XMFLOAT3 c = world_bounds.getCenter();
		const float r = std::max(64.0f, world_bounds.getRadius());

		// Hysteresis. scene.bounds breathes as objects stream in and out, and without this a centre
		// sitting near a snap boundary would flip back and forth every frame, invalidating the whole
		// cache each time. Commit a padded sphere and only recommit once the bounds escape it.
		const float dx = c.x - m_committed_center.x;
		const float dy = c.y - m_committed_center.y;
		const float dz = c.z - m_committed_center.z;
		const float offset = std::sqrt(dx * dx + dy * dy + dz * dz);
		if (m_committed_radius <= 0.0f || offset + r > m_committed_radius)
		{
			m_committed_center = c;
			m_committed_radius = (offset + r) * 1.25f + WORLD_SPHERE_SNAP;
		}

		const XMFLOAT3 anchor = XMFLOAT3(
			SnapNearest(m_committed_center.x, WORLD_SPHERE_SNAP),
			SnapNearest(m_committed_center.y, WORLD_SPHERE_SNAP),
			SnapNearest(m_committed_center.z, WORLD_SPHERE_SNAP));

		// Light space is anchored AT the world centre, so a point's light-space Z is
		// dot(P - anchor, lightDirection), which lies in [-R, +R] for any sun direction. The centre
		// is therefore exactly zero and, crucially, CONSTANT: nothing here is a function of the sun.
		const float z_center = 0.0f;
		const float z_half = SnapUp(m_committed_radius, WORLD_SPHERE_SNAP) + WORLD_SPHERE_SNAP;

		if (z_center != m_z_center || z_half != m_z_half ||
			anchor.x != m_anchor.x || anchor.y != m_anchor.y || anchor.z != m_anchor.z)
		{
			const bool had_range = (m_z_half != 0.0f);
			m_z_center = z_center;
			m_z_half = z_half;
			m_anchor = anchor;
			// Anything already in the pool was encoded against the previous anchor/range. Bump the
			// generation so BuildPageTable stops advertising it (see PageState::z_generation) — a
			// stale page must fall back to the cascade, never be sampled 64 m out of place.
			m_z_generation++;
			if (had_range)
			{
				InvalidateAll();
			}
			wi::backlog::post("[VirtualShadowMap::UpdateWorldAnchor] anchor=(" +
				std::to_string((int)anchor.x) + "," + std::to_string((int)anchor.y) + "," + std::to_string((int)anchor.z) +
				") depth range +/-" + std::to_string((int)z_half) + "m, generation=" + std::to_string(m_z_generation) +
				" (sun-independent: this must NOT reappear as the day advances)",
				wi::backlog::LogLevel::Success);
		}

		return m_anchor;
	}

	// The depth range is NOT derived here — UpdateWorldAnchor already committed it, before the
	// renderer built `light_view` around the anchor it returned.
	void VirtualShadowMap::BuildLevels(const XMMATRIX& light_view, const XMFLOAT3& camera_eye)
	{
		// Depth range. UpdateWorldAnchor already committed it, and the renderer built `light_view`
		// with its centre as the eye — so light-space Z is dot(P - worldCentre, lightDirection) and
		// the range is a flat [-R, +R] that does not move as the sun turns. See UpdateWorldAnchor.
		const float z_max = m_z_center + m_z_half;
		const float z_min = m_z_center - m_z_half;
		const float inv_z_range = 1.0f / (z_max - z_min);

		XMFLOAT3 eye_ls;
		XMStoreFloat3(&eye_ls, XMVector3Transform(XMLoadFloat3(&camera_eye), light_view));

		m_level_frustums.resize(m_config.level_count);

		for (uint32_t level = 0; level < m_config.level_count; ++level)
		{
			const float texel = TexelSize(m_config, level);
			const float page_world = PageWorldSize(m_config, level);
			const float extent = float(VSM_LEVEL_RESOLUTION) * texel;

			// Snap the window to the PAGE grid (not the texel grid): that is what makes a page's
			// content independent of where the camera happens to be, so scrolling only exposes new
			// pages instead of shifting every existing one.
			const int32_t origin_page_x = int32_t(std::floor(eye_ls.x / page_world)) - PAGES_SIDE / 2;
			const int32_t origin_page_y = int32_t(std::floor(eye_ls.y / page_world)) - PAGES_SIDE / 2;

			LevelParams& lp = m_levels[level];
			lp.origin_page_x = origin_page_x;
			lp.origin_page_y = origin_page_y;
			lp.origin = XMFLOAT2(float(origin_page_x) * page_world, float(origin_page_y) * page_world);
			lp.texels_per_metre = 1.0f / texel;
			lp.extent = extent;

			// Reversed Z, matching the projection built in BuildRenderList: light-space z_max maps
			// to depth 0, z_min maps to depth 1. The shader reconstructs depth = (z_ref - lsZ) * inv.
			// Identical for every level by design — see the world-anchoring block above.
			lp.z_near = z_max;
			lp.inv_z_range = inv_z_range;

			// Whole-window frustum, used by the terrain to cull its CDLOD node set once per level.
			const XMMATRIX proj = XMMatrixOrthographicOffCenterLH(
				lp.origin.x, lp.origin.x + extent,
				lp.origin.y, lp.origin.y + extent,
				z_max, z_min);
			m_level_frustums[level].Create(XMMatrixMultiply(light_view, proj));
		}
	}

	void VirtualShadowMap::CollectRequests(const XMMATRIX& light_view, const XMFLOAT3& camera_eye,
		const Frustum& camera_frustum, float world_height_min, float world_height_max)
	{
		m_requests.clear();

		// Light space -> world. light_view is a pure rotation, so the inverse is the transpose;
		// XMMatrixInverse is used anyway because it costs nothing here (once per level) and keeps
		// the code correct if the construction ever gains a translation.
		const XMMATRIX light_view_inv = XMMatrixInverse(nullptr, light_view);
		const XMVECTOR eye = XMLoadFloat3(&camera_eye);

		XMFLOAT3 eye_ls;
		XMStoreFloat3(&eye_ls, XMVector3Transform(eye, light_view));

		// A page is an infinite column along the light axis, so "how far is this page from the
		// camera" is only answerable once the column is intersected with the ground. Approximate the
		// ground by the world's height slab: world Y is a linear function of light-space coordinates,
		//     Y = axis_x.y*lsX + axis_y.y*lsY + axis_z.y*lsZ
		// so for a given (lsX, lsY) and a target Y the light-space Z follows directly. Two solves per
		// page (Y = min and Y = max) bracket every distance the page can be seen at.
		XMFLOAT3 axis_x, axis_y, axis_z;
		XMStoreFloat3(&axis_x, XMVector3TransformNormal(XMVectorSet(1, 0, 0, 0), light_view_inv));
		XMStoreFloat3(&axis_y, XMVector3TransformNormal(XMVectorSet(0, 1, 0, 0), light_view_inv));
		XMStoreFloat3(&axis_z, XMVector3TransformNormal(XMVectorSet(0, 0, 1, 0), light_view_inv));
		// Degenerate when the sun is on the horizon: the light axis becomes horizontal, a column no
		// longer crosses the height slab at a well-defined depth, and the solve blows up. Fall back
		// to "this page may serve any level from its perpendicular distance outwards".
		const float dY_dZ = axis_z.y;
		const bool height_solve_ok = std::abs(dY_dZ) > 0.05f;

		for (uint32_t level = 0; level < m_config.level_count; ++level)
		{
			const LevelParams& lp = m_levels[level];
			const float page_world = PageWorldSize(m_config, level);
			const float z_min = lp.z_near - 1.0f / lp.inv_z_range;
			const float z_max = lp.z_near;

			const int32_t base_gx = lp.origin_page_x;
			const int32_t base_gy = lp.origin_page_y;

			// Two-level test: reject 4x4 page blocks against the camera frustum first, so the common
			// case (most of a level's window is off screen) costs 64 tests instead of 1024.
			constexpr int32_t BLOCK = 4;
			for (int32_t by = 0; by < PAGES_SIDE; by += BLOCK)
			{
				for (int32_t bx = 0; bx < PAGES_SIDE; bx += BLOCK)
				{
					const float block_min_x = lp.origin.x + float(bx) * page_world;
					const float block_min_y = lp.origin.y + float(by) * page_world;
					const float block_size = float(BLOCK) * page_world;
					const AABB block_ls(
						XMFLOAT3(block_min_x, block_min_y, z_min),
						XMFLOAT3(block_min_x + block_size, block_min_y + block_size, z_max));
					if (!camera_frustum.CheckBoxFast(block_ls.transform(light_view_inv)))
						continue;

					for (int32_t ly = by; ly < std::min(by + BLOCK, PAGES_SIDE); ++ly)
					{
						for (int32_t lx = bx; lx < std::min(bx + BLOCK, PAGES_SIDE); ++lx)
						{
							// Outer page ring is never sampled: vsm_shadow_directional rejects a
							// level unless the pixel is at least one page inside its window, so the
							// ring exists only to give the coarser level somewhere to take over.
							// Allocating it would waste both pool slots and render budget.
							if (lx == 0 || ly == 0 || lx == PAGES_SIDE - 1 || ly == PAGES_SIDE - 1)
								continue;

							const float pmin_x = lp.origin.x + float(lx) * page_world;
							const float pmin_y = lp.origin.y + float(ly) * page_world;
							const float pmax_x = pmin_x + page_world;
							const float pmax_y = pmin_y + page_world;

							const AABB page_ls(XMFLOAT3(pmin_x, pmin_y, z_min), XMFLOAT3(pmax_x, pmax_y, z_max));
							if (!camera_frustum.CheckBoxFast(page_ls.transform(light_view_inv)))
								continue;

							// Perpendicular (light-space XY) distance to the page rectangle. This is a
							// lower bound on the view distance of anything inside the page, and the
							// fallback when the height solve is unusable.
							const float dx = std::max(0.0f, std::max(pmin_x - eye_ls.x, eye_ls.x - pmax_x));
							const float dy = std::max(0.0f, std::max(pmin_y - eye_ls.y, eye_ls.y - pmax_y));
							float dist_near = std::sqrt(dx * dx + dy * dy);
							float dist_far = m_config.shadow_distance;

							const float cx = (pmin_x + pmax_x) * 0.5f;
							const float cy = (pmin_y + pmax_y) * 0.5f;
							// LEVER ARM OF THE SUN'S ROTATION. The light view is a rigid frame pinned
							// at the world anchor, so light space rotates ABOUT the anchor as the day
							// advances and every point's light-space position slides by
							// |P - anchor| * angle. Since the anchor IS the light view's eye, that
							// distance is simply the length of the point's light-space vector — no
							// transform needed. This is what makes a cached page go stale, and it is
							// what the drift threshold has to be measured against (GetRedrawReason).
							float drift_radius = std::sqrt(cx * cx + cy * cy);

							if (height_solve_ok)
							{
								// Where this page's column crosses the world height slab, and how far
								// those crossings are from the camera.
								const float base = axis_x.y * cx + axis_y.y * cy;
								float d_lo = FLT_MAX;
								float d_hi = 0.0f;
								for (int h = 0; h < 2; ++h)
								{
									const float target_y = (h == 0) ? world_height_min : world_height_max;
									const float lsz = (target_y - base) / dY_dZ;
									const XMVECTOR p_world = XMVector3Transform(
										XMVectorSet(cx, cy, lsz, 1.0f), light_view_inv);
									const float d = XMVectorGetX(XMVector3Length(XMVectorSubtract(p_world, eye)));
									d_lo = std::min(d_lo, d);
									d_hi = std::max(d_hi, d);
								}
								// Depth term of the lever arm: where the column crosses the MIDDLE of
								// the height slab, which is also the height the anchor sits at. The
								// slab's two ends would bracket it to +/- half its span, but using the
								// far end instead would over-refresh the pages nearest the anchor by
								// several times for no visual gain — the estimate only has to be right
								// to within the drift tolerance's own slack.
								const float mid_y = 0.5f * (world_height_min + world_height_max);
								const float lsz_mid = (mid_y - base) / dY_dZ;
								drift_radius = std::max(drift_radius,
									std::sqrt(cx * cx + cy * cy + lsz_mid * lsz_mid));
								// Pad by the page's own footprint: the solve used its centre.
								dist_near = std::max(dist_near, d_lo - page_world);
								dist_far = d_hi + page_world;
							}
							else
							{
								// Sun on the horizon: the column no longer meets the height slab at a
								// defined depth. Bound the depth term by the world's own height span.
								const float slab = std::max(1.0f, world_height_max - world_height_min);
								drift_radius = std::sqrt(drift_radius * drift_radius + slab * slab);
							}

							if (dist_near > m_config.shadow_distance)
								continue;
							dist_far = std::min(dist_far, m_config.shadow_distance);

							// LEVEL GATE — the reason a level needs only a handful of pages instead of
							// its whole window. A receiver resolves to LevelForDistance(view distance),
							// so this page is only ever read at the levels its distance band covers.
							// Without this, level 0 owned every page inside its 256 m window and a
							// 1024-page pool was oversubscribed several times over.
							uint32_t level_lo = LevelForDistance(std::max(0.0f, dist_near));
							const uint32_t level_hi = LevelForDistance(dist_far);
							// One level of slack downwards. The shader picks its level from an exact
							// per-pixel distance while this gate works on a whole page, so on the
							// boundary between two levels a pixel can ask for a level this page was
							// not granted. It then falls through to a coarser one, which works but
							// changes resolution along a PAGE-QUANTIZED edge — visible as squares.
							// A few extra pages per level are much cheaper than that seam.
							if (level_lo > 0)
								level_lo--;
							if (level < level_lo || level > level_hi)
								continue;

							const float dist = dist_near;

							Request& req = m_requests.emplace_back();
							req.key.gx = base_gx + lx;
							req.key.gy = base_gy + ly;
							req.key.level = level;
							req.drift_radius = drift_radius;
							// Finest level first, then nearest — a missing near page is far more
							// visible than a missing far one.
							req.priority = float(level) * 1e6f + dist;
						}
					}
				}
			}
		}
	}

	uint32_t VirtualShadowMap::AcquireSlot(const PageKey& key, float drift_radius)
	{
		const uint64_t hash = MakeKey(key);
		auto it = m_residency.find(hash);
		if (it != m_residency.end())
		{
			PageState& live = m_slots[it->second];
			live.last_used_frame = m_frame_count;
			live.drift_radius = drift_radius;
			return it->second;
		}

		uint32_t slot = ~0u;
		if (!m_free_slots.empty())
		{
			slot = m_free_slots.back();
			m_free_slots.pop_back();
		}
		else
		{
			// CHURN CAP. Taking a slot from a live page destroys content that IS being sampled, and
			// the page that replaces it is worthless until it is rasterized — so evicting more pages
			// per frame than the budget can refill is a pure loss of shadow quality. Once the
			// allowance is spent the request is refused; the pixel falls back to the cascade for a
			// frame instead of the whole cache being churned.
			// Without this, an oversubscribed pool traded 457 valid pages for 457 empty ones in a
			// single frame while rendering only 48 of them, every frame.
			if (m_evict_allowance == 0)
			{
				m_stats.alloc_denied++;
				return ~0u;
			}
			// LRU: the oldest slot that this frame has not already claimed. A linear scan over the
			// pool (<= a few thousand entries) is deliberate — it runs only once the pool is full
			// AND a new page is needed, which after warm-up is a handful of times per frame.
			uint32_t oldest = ~0u;
			uint32_t oldest_frame = ~0u;
			for (uint32_t i = 0; i < (uint32_t)m_slots.size(); ++i)
			{
				if (m_slots[i].last_used_frame == m_frame_count)
					continue; // in use by this frame
				if (m_slots[i].last_used_frame < oldest_frame)
				{
					oldest_frame = m_slots[i].last_used_frame;
					oldest = i;
				}
			}
			if (oldest == ~0u)
			{
				m_stats.alloc_denied++;
				return ~0u; // pool fully claimed this frame — caller falls back to a coarser level
			}
			m_residency.erase(MakeKey(m_slots[oldest].key));
			slot = oldest;
			m_evict_allowance--;
			m_stats.evicted++;
		}

		PageState& state = m_slots[slot];
		state.key = key;
		state.has_content = false;
		state.dirty = true;
		state.last_used_frame = m_frame_count;
		state.drift_radius = drift_radius;
		state.rendered_light_dir = XMFLOAT3(0, 0, 0);
		m_residency[hash] = slot;
		return slot;
	}

	// Returns WHY the page needs redrawing, not just whether. The three causes are independent and
	// each points at a different part of the system, so collapsing them into a bool makes a stuck
	// `dirty` counter undiagnosable — which is exactly how a bug that invalidated every caster
	// every frame stayed hidden behind a plausible-looking number.
	VirtualShadowMap::RedrawReason VirtualShadowMap::GetRedrawReason(const PageState& state, float* out_drift_texels) const
	{
		if (out_drift_texels != nullptr)
			*out_drift_texels = 0.0f;
		if (!state.has_content)
			return RedrawReason::NeverRendered;
		if (state.dirty)
			return RedrawReason::Invalidated;

		const XMVECTOR a = XMLoadFloat3(&state.rendered_light_dir);
		const XMVECTOR b = XMLoadFloat3(&m_light_direction);
		const float cos_angle = std::clamp(XMVectorGetX(XMVector3Dot(a, b)), -1.0f, 1.0f);
		const float angle = std::acos(cos_angle);

		// SUN DRIFT — what a rotating sun actually does to a cached page.
		//
		// Light space is a RIGID FRAME PINNED AT THE WORLD ANCHOR (that is what makes the depth
		// encoding sun-independent, see UpdateWorldAnchor). Turning the sun rotates that whole frame
		// about the anchor, so the world point that lands in a given page cell moves by
		//     displacement = |P - anchor| * angle
		// The page's stored depth field therefore slides sideways relative to where the receiver
		// looks it up, by an amount proportional to the page's DISTANCE FROM THE ANCHOR — kilometres
		// on a 4 km map — and not at all to the height of what casts into it.
		//
		// The original threshold used `angle * caster_height_ref` (30 m), which models only the
		// second, much smaller error: the tip of a 30 m caster's shadow lengthening. On this map
		// that under-refreshed pages by a factor of |P - anchor| / 30, i.e. 30-90x. A level-2 page
		// 1.5 km from the anchor was allowed to slide 4 m — SIXTEEN of its own texels — before being
		// redrawn, and neighbouring pages crossed their thresholds at different moments, so shadow
		// edges jumped by metres across page boundaries: the "shadows flicker on and off in squares
		// that drift over the terrain" report. Both terms are summed here; the lever arm dominates
		// everywhere except right next to the anchor.
		const float lever = state.drift_radius + m_config.caster_height_ref;
		const float texel = TexelSize(m_config, state.key.level);
		const float drift_texels = (angle * lever) / texel;
		if (out_drift_texels != nullptr)
			*out_drift_texels = drift_texels;
		if (drift_texels > m_config.drift_texels)
			return RedrawReason::SunDrift;

		return RedrawReason::None;
	}

	void VirtualShadowMap::BuildPageTable()
	{
		const size_t per_level = size_t(PAGES_SIDE) * PAGES_SIDE;
		m_page_table.assign(per_level * m_config.level_count, 0u);

		const uint32_t pool_side = m_config.pool_pages_per_side;

		for (uint32_t level = 0; level < m_config.level_count; ++level)
		{
			const LevelParams& lp = m_levels[level];
			const int32_t base_gx = lp.origin_page_x;
			const int32_t base_gy = lp.origin_page_y;

			for (int32_t ly = 0; ly < PAGES_SIDE; ++ly)
			{
				for (int32_t lx = 0; lx < PAGES_SIDE; ++lx)
				{
					PageKey key;
					key.gx = base_gx + lx;
					key.gy = base_gy + ly;
					key.level = level;
					auto it = m_residency.find(MakeKey(key));
					if (it == m_residency.end())
						continue;
					const PageState& state = m_slots[it->second];
					// A page that has never been filled must stay INVALID so the sampler drops to
					// the fallback cascade instead of reading whatever the pool happens to hold.
					// The same applies to one rendered under an older anchor/depth generation: its
					// depth decodes against a different projection, and a coarse cascade shadow is
					// vastly preferable to a page that is tens of metres wrong.
					if (!state.has_content || state.z_generation != m_z_generation)
						continue;
					const uint32_t sx = it->second % pool_side;
					const uint32_t sy = it->second / pool_side;
					m_page_table[size_t(level) * per_level + size_t(ly) * PAGES_SIDE + size_t(lx)] =
						VSM_PackPage(sx, sy);
				}
			}
		}
	}

	void VirtualShadowMap::BuildRenderList(const XMMATRIX& light_view)
	{
		m_page_renders.clear();
		if (m_dirty_slots.empty())
			return;

		const uint32_t budget = std::min<uint32_t>(m_config.page_budget, (uint32_t)m_dirty_slots.size());
		m_page_renders.reserve(budget);

		for (uint32_t i = 0; i < budget; ++i)
		{
			// Read-only here: a page becomes "content-bearing" only in CommitFrame(), at the moment
			// the renderer actually issues its draws.
			const uint32_t slot = m_dirty_slots[i].slot;
			const PageState& state = m_slots[slot];
			const uint32_t level = state.key.level;
			const LevelParams& lp = m_levels[level];

			const float texel = TexelSize(m_config, level);
			const float page_world = PageWorldSize(m_config, level);
			const float border = float(VSM_PAGE_BORDER) * texel;

			// The viewport is VSM_PAGE_SIZE_PADDED wide, so the projection must cover the page plus
			// its border exactly — that border is what lets a whole PCF kernel stay inside one page
			// and be resolved with a single page-table lookup.
			const float min_x = float(state.key.gx) * page_world - border;
			const float min_y = float(state.key.gy) * page_world - border;
			const float max_x = min_x + page_world + border * 2.0f;
			const float max_y = min_y + page_world + border * 2.0f;

			const float z_max = lp.z_near;
			const float z_min = lp.z_near - 1.0f / lp.inv_z_range;

			// Reversed Z (near = z_max), identical in spirit to CreateDirLightShadowCams.
			const XMMATRIX proj = XMMatrixOrthographicOffCenterLH(min_x, max_x, min_y, max_y, z_max, z_min);
			const XMMATRIX vp = XMMatrixMultiply(light_view, proj);

			PageRender& out = m_page_renders.emplace_back();
			XMStoreFloat4x4(&out.view_projection, vp);
			out.rect_ls = XMFLOAT4(min_x, min_y, max_x, max_y);
			out.level = level;
			out.slot = slot;

			// Culling frustum is extended along the light axis: depth clip is off in the shadow
			// rasterizer, so a caster behind the near plane still occludes and must not be culled.
			const float cull_extra = std::max(lp.extent, 2000.0f);
			const XMMATRIX cull_proj = XMMatrixOrthographicOffCenterLH(
				min_x, max_x, min_y, max_y, z_max + cull_extra, z_min - cull_extra);
			out.frustum.Create(XMMatrixMultiply(light_view, cull_proj));
		}
		m_stats.rendered = (uint32_t)m_page_renders.size();
	}

	const wi::vector<uint32_t>& VirtualShadowMap::CommitFrame()
	{
		for (const PageRender& page : m_page_renders)
		{
			PageState& state = m_slots[page.slot];
			state.dirty = false;
			state.has_content = true;
			state.z_generation = m_z_generation;
			state.rendered_light_dir = m_light_direction;
		}
		BuildPageTable();
		return m_page_table;
	}

	void VirtualShadowMap::Update(
		const XMMATRIX& light_view,
		const XMFLOAT3& light_direction,
		const XMFLOAT3& camera_eye,
		const Frustum& camera_frustum,
		const AABB& world_bounds,
		uint32_t frame_count)
	{
		if (!m_initialized)
		{
			SetConfig(m_config);
		}

		m_frame_count = frame_count;
		XMStoreFloat4x4(&m_light_view, light_view);
		XMStoreFloat3(&m_light_direction, XMVector3Normalize(XMLoadFloat3(&light_direction)));

		m_stats = {}; // all counters are per-frame, including `evicted`

		// Measured sun rotation per frame. Every staleness budget here is denominated in it, and it
		// was nowhere in the diagnostics — reported so "how fast does the cache go stale" can be
		// read off the log instead of derived from the time scale.
		{
			const XMVECTOR prev = XMLoadFloat3(&m_prev_light_direction);
			if (XMVectorGetX(XMVector3LengthSq(prev)) > 0.5f)
			{
				const float c = std::clamp(XMVectorGetX(XMVector3Dot(prev, XMLoadFloat3(&m_light_direction))), -1.0f, 1.0f);
				m_stats.sun_rate_rad = std::acos(c);
			}
			m_prev_light_direction = m_light_direction;
		}

		// One frame may never evict more cache than one frame can refill — see AcquireSlot.
		m_evict_allowance = m_config.page_budget;

		BuildLevels(light_view, camera_eye);
		CollectRequests(light_view, camera_eye, camera_frustum, world_bounds._min.y, world_bounds._max.y);

		// Finest + nearest first, so the budget is always spent where a missing page shows most.
		std::sort(m_requests.begin(), m_requests.end(),
			[](const Request& a, const Request& b) { return a.priority < b.priority; });

		m_stats.requested = (uint32_t)m_requests.size();
		for (const Request& req : m_requests)
		{
			if (req.key.level < VSM_MAX_LEVELS)
				m_stats.requested_per_level[req.key.level]++;
		}
		m_dirty_slots.clear();

		uint32_t request_index = 0;
		for (const Request& req : m_requests)
		{
			const float order = float(request_index++);
			const uint32_t slot = AcquireSlot(req.key, req.drift_radius);
			if (slot == ~0u)
				continue; // pool exhausted this frame; sampler falls back
			const PageState& state = m_slots[slot];
			if (!state.has_content)
			{
				m_stats.not_ready++;
			}
			float drift_texels = 0.0f;
			const RedrawReason reason = GetRedrawReason(state, &drift_texels);
			// Track the WORST misregistration that is still being sampled, i.e. among pages that are
			// NOT being redrawn this frame. That is the visible error, and the single number that
			// proves the drift model is calibrated: it must stay at or just under drift_texels.
			if (reason == RedrawReason::None && drift_texels > m_stats.drift_worst_texels)
			{
				m_stats.drift_worst_texels = drift_texels;
				m_stats.drift_worst_metres = drift_texels * TexelSize(m_config, state.key.level);
				m_stats.drift_worst_level = state.key.level;
			}
			// BUDGET ORDER, three classes, most-wrong first:
			//   Invalidated  — the page SHOWS something that is no longer there (a demolished
			//                  building's shadow). Worst kind of wrong, and rare.
			//   NeverRendered— the page shows nothing; the sampler falls back to the cascade, which
			//                  is coarse but correct. Within the class, the request order (finest
			//                  level, then nearest) already ranks them.
			//   SunDrift     — ranked by how far PAST the tolerance the page already is, so the
			//                  page that has been wrong the longest goes first regardless of its
			//                  level. That is what keeps coarse levels from starving.
			switch (reason)
			{
			case RedrawReason::NeverRendered:
				m_stats.dirty_new++;
				m_dirty_slots.push_back({ slot, -1.0e6f + order });
				break;
			case RedrawReason::Invalidated:
				m_stats.dirty_invalidated++;
				m_dirty_slots.push_back({ slot, -2.0e6f + order });
				break;
			case RedrawReason::SunDrift:
				m_stats.dirty_sun++;
				m_dirty_slots.push_back({ slot, -(drift_texels / std::max(0.01f, m_config.drift_texels)) });
				break;
			case RedrawReason::None: break;
			}
		}
		std::sort(m_dirty_slots.begin(), m_dirty_slots.end(),
			[](const DirtyEntry& a, const DirtyEntry& b) { return a.priority < b.priority; });
		m_stats.dirty = (uint32_t)m_dirty_slots.size();
		m_stats.resident = (uint32_t)m_residency.size();

		BuildRenderList(light_view);
		// The page table is NOT built here: it is built by CommitFrame(), which the renderer calls
		// at the moment it uploads it and issues the page draws.

		// Throttled: these counters are the primary diagnostic (a healthy warm cache renders single
		// digits per frame; `evicted` staying non-zero means the pool is oversubscribed), but one
		// line per frame drowns the backlog.
		// TEMPORARY: under the NORMAL logging switch rather than the extended one, while the
		// technique is being brought up. Move back to wi::dbg::logging_extended once it is trusted.
		if (wi::dbg::logging && (m_frame_count % 60u) == 0u)
		{
			std::string per_level = " perlvl=[";
			for (uint32_t i = 0; i < m_config.level_count; ++i)
			{
				per_level += (i ? "," : "") + std::to_string(m_stats.requested_per_level[i]);
			}
			per_level += "]";

			wi::backlog::post("[VirtualShadowMap::Update] levels=" + std::to_string(m_config.level_count) +
				" lvl0_dist=" + std::to_string((int)GetLevel0Distance()) + "m" +
				" requested=" + std::to_string(m_stats.requested) + per_level +
				" dirty=" + std::to_string(m_stats.dirty) +
				" (new=" + std::to_string(m_stats.dirty_new) +
				" inval=" + std::to_string(m_stats.dirty_invalidated) +
				" sun=" + std::to_string(m_stats.dirty_sun) + ")" +
				" rendered=" + std::to_string(m_stats.rendered) +
				" resident=" + std::to_string(m_stats.resident) + "/" + std::to_string(GetPoolPageCount()) +
				" not_ready=" + std::to_string(m_stats.not_ready) +
				" evicted=" + std::to_string(m_stats.evicted) +
				" denied=" + std::to_string(m_stats.alloc_denied) +
				// THE number this iteration exists for: how far the worst page still being sampled
				// has slid out from under its receivers. Norm: <= drift_texels (default 2).
				" drift_max=" + std::to_string(m_stats.drift_worst_texels) + "tx (" +
				std::to_string(m_stats.drift_worst_metres) + "m @L" + std::to_string(m_stats.drift_worst_level) +
				", limit=" + std::to_string(m_config.drift_texels) + "tx)" +
				" sun_rate=" + std::to_string(m_stats.sun_rate_rad) + "rad/frame");
		}

		// Pool pressure, reported only when the verdict CHANGES so it cannot drown the log. The
		// clipmap needs headroom above `requested` for the cache to survive camera movement at all;
		// at or above capacity every frame trades live pages for empty ones and the view breaks into
		// page-shaped patches served by the fallback cascade.
		{
			const uint32_t capacity = GetPoolPageCount();
			const int pressure = (m_stats.requested > capacity) ? 2 :
				((m_stats.requested * 10u > capacity * 9u) ? 1 : 0);
			if (pressure != m_pool_pressure_reported)
			{
				m_pool_pressure_reported = pressure;
				const char* verdict = (pressure == 2) ? "OVERSUBSCRIBED - raise VSM Pool Size or VSM Texel Size" :
					((pressure == 1) ? "tight (>90% of the pool) - little room for camera movement" : "healthy");
				wi::backlog::post("[VirtualShadowMap::Update] pool pressure: requested=" +
					std::to_string(m_stats.requested) + " / capacity=" + std::to_string(capacity) + " -> " + verdict,
					pressure == 2 ? wi::backlog::LogLevel::Warning : wi::backlog::LogLevel::Success);
			}
		}
	}

	void VirtualShadowMap::InvalidateRegion(const AABB& aabb)
	{
		if (!m_initialized || m_residency.empty())
			return;

		// A shadow is a projection along the light axis, so a caster and everything it shadows share
		// the same light-space XY. Marking the XY footprint is therefore exact, not conservative —
		// no need to extrude along the light direction.
		const AABB ls = aabb.transform(XMLoadFloat4x4(&m_light_view));
		InvalidateRectLightSpace(XMFLOAT4(ls._min.x, ls._min.y, ls._max.x, ls._max.y));
	}

	void VirtualShadowMap::InvalidateAll()
	{
		if (!m_initialized)
			return;
		for (PageState& state : m_slots)
		{
			state.dirty = true;
		}
		wi::backlog::post("[VirtualShadowMap::InvalidateAll] " + std::to_string(m_residency.size()) +
			" resident page(s) marked for redraw");
	}

	void VirtualShadowMap::InvalidateRectLightSpace(const XMFLOAT4& rect)
	{
		if (!m_initialized || m_residency.empty())
			return;

		uint32_t touched = 0;
		for (uint32_t level = 0; level < m_config.level_count; ++level)
		{
			const float page_world = PageWorldSize(m_config, level);
			const int32_t gx0 = int32_t(std::floor(rect.x / page_world));
			const int32_t gx1 = int32_t(std::floor(rect.z / page_world));
			const int32_t gy0 = int32_t(std::floor(rect.y / page_world));
			const int32_t gy1 = int32_t(std::floor(rect.w / page_world));

			for (int32_t gy = gy0; gy <= gy1; ++gy)
			{
				for (int32_t gx = gx0; gx <= gx1; ++gx)
				{
					PageKey key;
					key.gx = gx;
					key.gy = gy;
					key.level = level;
					auto it = m_residency.find(MakeKey(key));
					if (it == m_residency.end())
						continue;
					m_slots[it->second].dirty = true;
					touched++;
				}
			}
		}

		if (wi::dbg::logging_extended && touched > 0)
		{
			wi::backlog::post("[VirtualShadowMap::InvalidateRectLightSpace] " + std::to_string(touched) + " page(s) dirtied");
		}
	}
}

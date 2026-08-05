#ifndef WI_RC_COMMON_HF
#define WI_RC_COMMON_HF
#include "globals.hlsli"

// Radiance Cascades — shared math (socrep). Implements the core operators from Osborne & Sannikov
// (2024): the radiance interval merge operator, the cascade scaling laws (branching factor b=2:
// probe spacing x2/axis, angular x4, interval length x4 per cascade), and a hierarchical octahedral
// direction mapping so a child cascade's direction refines into 4 parent directions (angular merge).

// ── Radiance interval: rgb = radiance accumulated over the interval, a = TRANSMITTANCE (exp(-tau)) ──
// (Storing transmittance rather than optical depth τ makes the merge a plain multiply/lerp.)
struct RCInterval
{
	half3 radiance;
	half transmittance; // 1 = fully clear, 0 = fully blocked over the interval
};

inline RCInterval rc_interval_clear()
{
	RCInterval it;
	it.radiance = (half3)0;
	it.transmittance = (half)1;
	return it;
}

// Merge operator M (paper eq. 11), in transmittance form:
//   radiance = radiance_near + transmittance_near * radiance_far
//   transmittance = transmittance_near * transmittance_far
inline RCInterval rc_merge(RCInterval near_it, RCInterval far_it)
{
	RCInterval it;
	it.radiance = near_it.radiance + near_it.transmittance * far_it.radiance;
	it.transmittance = near_it.transmittance * far_it.transmittance;
	return it;
}

// ── Cascade scaling laws (branching factor b = 2) ────────────────────────────────────────────────
// Octahedral direction square side for cascade c: dirCount = side*side, side doubles per cascade.
inline uint rc_dir_side(uint cascade, uint base_side) { return base_side << cascade; }
// Probe grid dimension per cascade: halves per cascade per axis.
inline uint3 rc_cascade_dims(uint3 base_dims, uint cascade)
{
	return max(uint3(1, 1, 1), base_dims >> cascade);
}
// Interval [t0, t0+len] for cascade c, with interval length x4 per cascade and t0 = sum of lengths
// of all lower cascades: len(c) = base_len * 4^c, t0(c) = base_len * (4^c - 1) / 3.
inline float rc_interval_start(float base_len, uint cascade)
{
	const float p = (float)(1u << (2u * cascade)); // 4^c
	return base_len * (p - 1.0) / 3.0;
}
inline float rc_interval_length(float base_len, uint cascade)
{
	return base_len * (float)(1u << (2u * cascade)); // 4^c
}

// ── Octahedral direction mapping ─────────────────────────────────────────────────────────────────
// Map a signed octahedral coordinate in [-1,1]^2 to a unit sphere direction.
inline float3 rc_oct_to_dir(float2 e)
{
	float3 v = float3(e.xy, 1.0 - abs(e.x) - abs(e.y));
	float t = saturate(-v.z);
	v.xy += select(v.xy >= 0.0, -t, t); // octahedral fold (vector condition -> select, not ternary)
	return normalize(v);
}
// Direction for octahedral cell (ix,iy) in a side*side grid (cell centers).
inline float3 rc_dir_from_index(uint2 cell, uint side)
{
	float2 uv = (float2(cell) + 0.5) / (float)side; // [0,1]
	float2 e = uv * 2.0 - 1.0;                       // [-1,1]
	return rc_oct_to_dir(e);
}
// Flatten / unflatten a direction cell index within a cascade's octahedral square.
inline uint2 rc_dir_unflatten(uint dirIndex, uint side) { return uint2(dirIndex % side, dirIndex / side); }
inline uint rc_dir_flatten(uint2 cell, uint side) { return cell.y * side + cell.x; }

#endif // WI_RC_COMMON_HF

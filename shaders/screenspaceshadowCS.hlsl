//#define BRDF_NDOTL_BIAS 0.1
#define RAYTRACING_HINT_COHERENT_RAYS // xbox
#include "globals.hlsli"
#include "ShaderInterop_Postprocess.h"
#include "raytracingHF.hlsli"

PUSHCONSTANT(postprocess, PostProcess);

static const uint MAX_RTSHADOWS = 16;
static const uint DOWNSAMPLE = 2;

// MODIFY (socrep): contact-shadow tunables, pushed from Postprocess_ScreenSpaceShadow instead of
// being hardcoded, so the debug panel / GraphicsConfig can dial the effect in. params0.x/.y stay
// range/samplecount (unchanged); the rest are new and only read on the screen-space path (the
// RTSHADOW variant of this file, included by rtshadowCS.hlsl, never touches them).
//   thickness  — max depth difference (m) behind a depth sample that still counts as an occluder;
//                bigger = thicker/longer shadows, but a flat surface starts shadowing itself.
//   depthbias  — min depth difference (m) required before a hit counts; kills self-occlusion acne.
//   strength   — 0..1 scale on the occlusion term (1 = fully black contact shadow).
//   normalbias — ray start pushed off the surface along its normal, in depth-texel units.
//   jitter     — 0..1 blend of the Bayer start dither (0 = deterministic, smooth; 1 = stock).
#define sss_range       postprocess.params0.x
#define sss_samplecount postprocess.params0.y
#define sss_thickness   postprocess.params0.z
#define sss_depthbias   postprocess.params0.w
#define sss_strength    postprocess.params1.y
#define sss_normalbias  postprocess.params1.z
#define sss_jitter      postprocess.params1.w

RWTexture2D<uint4> output : register(u0);

#ifdef RTSHADOW
RWTexture2D<float3> output_normals : register(u1);
RWStructuredBuffer<uint4> output_tiles : register(u2);
#endif // RTSHADOW

[numthreads(POSTPROCESS_BLOCKSIZE, POSTPROCESS_BLOCKSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID, uint3 Gid : SV_GroupID, uint3 GTid : SV_GroupThreadID, uint groupIndex : SV_GroupIndex)
{
	const float2 uv = ((float2)DTid.xy + 0.5) * postprocess.resolution_rcp;
	const float depth = texture_depth.SampleLevel(sampler_linear_clamp, uv, 0);
	if (depth == 0)
		return;

	float3 P = reconstruct_position(uv, depth);
	float3 N = decode_oct(texture_normal[DTid.xy * DOWNSAMPLE]);
	bool normal_reconstructed = false;

	// MODIFY (socrep): the custom CDLOD terrain — and the SDF road decks drawn over it — have no
	// primitiveID, so visibility_surfaceCS never writes a normal for those pixels and texture_normal
	// holds whatever the previous frame left there. Their DEPTH is present (TerrainDepth_Patch merges
	// the terrain into depthBuffer_Copy / rtLinearDepth before this pass), so rebuild a geometric
	// normal from depth. Without this the NdotL gate below rejects every ray on ground pixels and the
	// mask stays 0 == fully shadowed — i.e. any shader that consumes the mask turns pitch black. That
	// is why contact shadows had to be opted out of on terrain/roads (CLAUDE_AO.md §3.2).
	[branch]
	if (GetCamera().texture_primitiveID_index < 0 || texture_primitiveID[DTid.xy * DOWNSAMPLE] == 0)
	{
		normal_reconstructed = true;
		// Fallback for the cases the finite difference below cannot serve (screen border, sky
		// neighbour): face the camera. Never keep the stale texture_normal value.
		N = normalize(GetCamera().position - P);

		const float2 texel = GetCamera().internal_resolution_rcp;
		const float depth_r = texture_depth.SampleLevel(sampler_point_clamp, uv + float2(texel.x, 0), 0);
		const float depth_d = texture_depth.SampleLevel(sampler_point_clamp, uv + float2(0, texel.y), 0);
		[branch]
		if (depth_r > 0 && depth_d > 0)
		{
			const float3 Pr = reconstruct_position(uv + float2(texel.x, 0), depth_r);
			const float3 Pd = reconstruct_position(uv + float2(0, texel.y), depth_d);
			float3 Ngeo = cross(Pr - P, Pd - P);
			const float len2 = dot(Ngeo, Ngeo);
			[branch]
			if (len2 > 1e-12)
			{
				Ngeo *= rsqrt(len2);
				// Winding of the cross product depends on the projection handedness; just force the
				// normal to face the camera (every visible fragment must).
				N = (dot(Ngeo, GetCamera().position - P) < 0) ? -Ngeo : Ngeo;
			}
		}
	}

	Surface surface;
	surface.init();
	surface.P = P;
	surface.N = N;

	const float4 bluenoise = blue_noise(DTid.xy);

	const uint2 tileIndex = uint2(floor(DTid.xy * DOWNSAMPLE / TILED_CULLING_BLOCKSIZE));
	const uint flatTileIndex = flatten2D(tileIndex, GetCamera().entity_culling_tilecount.xy) * SHADER_ENTITY_TILE_BUCKET_COUNT;

	uint4 shadow_mask = 0;
	uint shadow_index = 0;

	RayDesc ray;
	ray.TMin = 0.01;
	ray.Origin = P;

#ifndef RTSHADOW
	// MODIFY (socrep): NORMAL-OFFSET START. The march compares its reconstructed ray position against
	// texture_lineardepth mip 1 — a QUARTER-resolution depth. On a surface seen at a grazing angle one
	// such texel spans a large depth range, so the very first steps easily read the shading surface
	// ITSELF as sitting in front of the ray => false self-occlusion. Per-pixel jittered by the Bayer
	// dither below, that false hit is precisely the regular dot grid seen on flat walls. Pushing the
	// ray origin off the surface along its normal by ~one depth texel removes it. The offset is scaled
	// by the world size of a depth texel at this distance, so it stays sub-centimetre up close and
	// grows only where the depth buffer is genuinely coarse.
	// Hoisted out of the block below: the slope-scaled depth bias in the march needs it too.
	float sss_texel_world = 0;
	{
		float3 originVS = mul(GetCamera().view, float4(ray.Origin, 1)).xyz;
		const float3 normalVS = mul((float3x3)GetCamera().view, N);
		// world size of one FULL-res depth texel at this depth; x2 because the march reads mip 1.
		sss_texel_world = abs(originVS.z) * 2.0 /
			max(GetCamera().projection._22 * (float)GetCamera().internal_resolution.y, 1e-4);
		// MODIFY (socrep): CLAMP THE OFFSET TO THE RAY. The offset above grows linearly with
		// distance (~|viewZ| / 470 at 1080p / 60 deg), so past a few hundred metres it exceeds
		// sss_range (0.6 m) and the ray STARTS further from the surface than it can ever travel.
		// The origin then floats metres above the ground — on the far side of a ridge silhouette,
		// or inside a tree canopy — and the march reports occlusion for geometry that does not
		// touch the shaded point at all. Reads as contact shadows bleeding through the terrain,
		// and only became visible once alpha-tested vegetation put high-frequency depth all over
		// the map. Half the ray length is the most an offset can be and still leave a march.
		const float sss_offset = min(sss_normalbias * sss_texel_world * 2.0, sss_range * 0.5);
		originVS += normalVS * sss_offset;
		ray.Origin = originVS;
	}

	const float range = sss_range;
	const uint samplecount = sss_samplecount;
	const float stepsize = range / samplecount;
	// MODIFY (socrep): the Bayer-8x8 start jitter only pays off when something averages it out —
	// TAA or a denoiser. This project runs with TAA off and there is no denoiser on the screen-space
	// shadow path, so at full strength the pattern survives all the way to the screen as a static dot
	// grid. sss_jitter fades it toward a deterministic half-step start (smooth, at worst banded).
	const float offset = lerp(0.5, abs(dither(DTid.xy + GetTemporalAASampleRotation())), saturate(sss_jitter));
	const float thickness = max(sss_thickness, 0.001);          // was a hardcoded 0.5
	const float depthbias = max(sss_depthbias, 0.0);            // was a hardcoded 0.02
	const float strength  = saturate(sss_strength);
#endif // RTSHADOW

	[branch]
	if (!lights().empty())
	{
		// Loop through light buckets in the tile:
		ShaderEntityIterator iterator = lights();
		for (uint bucket = iterator.first_bucket(); bucket <= iterator.last_bucket(); ++bucket)
		{
			uint bucket_bits = load_entitytile(flatTileIndex + bucket);

			// Bucket scalarizer - Siggraph 2017 - Improved Culling [Michal Drobot]:
			bucket_bits = WaveReadLaneFirst(WaveActiveBitOr(bucket_bits));
			
			bucket_bits = iterator.mask_entity(bucket, bucket_bits);

			[loop]
			while (bucket_bits != 0 && shadow_index < MAX_RTSHADOWS)
			{
				// Retrieve global entity index from local bucket, then remove bit from local bucket:
				const uint bucket_bit_index = firstbitlow(bucket_bits);
				const uint entity_index = bucket * 32 + bucket_bit_index;
				bucket_bits ^= 1u << bucket_bit_index;
				
				shadow_index = entity_index - lights().first_item();
				if (shadow_index >= MAX_RTSHADOWS)
					break;

				ShaderEntity light = load_entity(entity_index);

				if (!light.IsCastingShadow())
				{
					continue;
				}

				if (light.IsStaticLight())
				{
					continue; // static lights will be skipped (they are used in lightmap baking)
				}

				float3 L;
				ray.TMax = 0;

				switch (light.GetType())
				{
				default:
				case ENTITY_TYPE_DIRECTIONALLIGHT:
				{
					L = normalize(light.GetDirection());

#ifdef RTSHADOW
					L += mul(hemispherepoint_cos(bluenoise.x, bluenoise.y), get_tangentspace(L)) * light.GetRadius();
#endif // RTSHADOW

					SurfaceToLight surfaceToLight;
					surfaceToLight.create(surface, L);

					[branch]
					if (any(surfaceToLight.NdotL))
					{
						[branch]
						if (light.IsCastingShadow())
						{
							ray.TMax = FLT_MAX;
						}
					}
				}
				break;
				case ENTITY_TYPE_POINTLIGHT:
				{
#ifdef RTSHADOW
					light.position += light.GetDirection() * (bluenoise.z - 0.5) * light.GetLength();
					light.position += mul(hemispherepoint_cos(bluenoise.x, bluenoise.y), get_tangentspace(normalize(light.position - surface.P))) * light.GetRadius();
#endif // RTSHADOW
					L = light.position - surface.P;
					const float dist2 = dot(L, L);
					const float range = light.GetRange();
					const float range2 = range * range;

					[branch]
					if (dist2 < range2)
					{
						const float3 Lunnormalized = L;
						const float dist = sqrt(dist2);
						L /= dist;

						SurfaceToLight surfaceToLight;
						surfaceToLight.create(surface, L);

						[branch]
						if (any(surfaceToLight.NdotL))
						{
							ray.TMax = dist;
						}
					}
				}
				break;
				case ENTITY_TYPE_RECTLIGHT:
				{
#ifdef RTSHADOW
					const half4 quaternion = light.GetQuaternion();
					const half3 right = rotate_vector(half3(1, 0, 0), quaternion);
					const half3 up = rotate_vector(half3(0, 1, 0), quaternion);
					light.position += right * (bluenoise.x - 0.5) * light.GetLength();
					light.position += up * (bluenoise.y - 0.5) * light.GetHeight();
#endif // RTSHADOW
					L = light.position - surface.P;
					const float dist2 = dot(L, L);
					const float range = light.GetRange();
					const float range2 = range * range;

					[branch]
					if (dist2 < range2)
					{
						const float3 Lunnormalized = L;
						const float dist = sqrt(dist2);
						L /= dist;

						SurfaceToLight surfaceToLight;
						surfaceToLight.create(surface, L);

						[branch]
						if (any(surfaceToLight.NdotL))
						{
							ray.TMax = dist;
						}
					}
				}
				break;
				case ENTITY_TYPE_SPOTLIGHT:
				{
					float3 Loriginal = normalize(light.position - surface.P);
#ifdef RTSHADOW
					light.position += mul(hemispherepoint_cos(bluenoise.x, bluenoise.y), get_tangentspace(normalize(light.position - surface.P))) * light.GetRadius();
#endif // RTSHADOW
					L = light.position - surface.P;
					const float dist2 = dot(L, L);
					const float range2 = light.GetRange() * light.GetRange();

					[branch]
					if (dist2 < range2)
					{
						const float dist = sqrt(dist2);
						L /= dist;

						SurfaceToLight surfaceToLight;
						surfaceToLight.create(surface, L);

						[branch]
						if (any(surfaceToLight.NdotL_sss) && (dot(Loriginal, light.GetDirection()) > light.GetConeAngleCos()))
						{
							ray.TMax = dist;
						}
					}
				}
				break;
				}

				[branch]
				if (ray.TMax > 0)
				{
#ifdef RTSHADOW
					// true ray traced shadow:
					uint seed = 0;
					float shadow = 0;

					ray.Direction = normalize(L + max3(surface.sss));

#ifdef RTAPI
					wiRayQuery q;
					q.TraceRayInline(
						scene_acceleration_structure,	// RaytracingAccelerationStructure AccelerationStructure
						RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES |
						RAY_FLAG_CULL_FRONT_FACING_TRIANGLES |
						RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH,								// uint RayFlags
						asuint(postprocess.params1.x),	// uint InstanceInclusionMask
						ray								// RayDesc Ray
					);
					while (q.Proceed())
					{
						if(q.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE) // see xbox coherent ray traversal documentation
							continue;
						PrimitiveID prim;
						prim.init();
						prim.primitiveIndex = q.CandidatePrimitiveIndex();
						prim.instanceIndex = q.CandidateInstanceID();
						prim.subsetIndex = q.CandidateGeometryIndex();

						Surface surface;
						surface.init();
						if (!surface.load(prim, q.CandidateTriangleBarycentrics()))
							break;
	
						surface.opacity = lerp(surface.opacity, 0.5, surface.material.GetCloak());

						float alphatest = clamp(blue_noise(DTid.xy, q.CandidateTriangleRayT()).r, 0, 0.99);

						[branch]
						if (surface.opacity - alphatest >= 0)
						{
							q.CommitNonOpaqueTriangleHit();
						}
					}
					shadow = q.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? 0 : 1;
#else
					shadow = TraceRay_Any(ray, asuint(postprocess.params1.x), groupIndex) ? 0 : 1;
#endif // RTAPI

#else
					// screen space raymarch shadow:
					ray.Direction = normalize(mul((float3x3)GetCamera().view, L));
					float3 rayPos = ray.Origin + ray.Direction * stepsize * offset;

					// MODIFY (socrep): SLOPE-SCALED DEPTH BIAS.
					// depthbias is a constant in metres, which is only correct when the ray leaves
					// the surface steeply. With the sun low (morning/evening) the ray runs nearly
					// PARALLEL to a hillside, so it stays within a fraction of a metre of the
					// ground for its whole length — while one texel of the quarter-res depth mip
					// the march samples spans metres of depth across that same slope. The delta
					// then oscillates around zero and every few steps clears the fixed 0.02 m
					// threshold, producing self-occlusion. With the Bayer start jitter turned off
					// (this project runs without TAA) that error is coherent across neighbouring
					// pixels, so it lands as the regular dashed streaks seen on open terrain
					// rather than as noise.
					// Widening the bias by the world size of a depth texel, scaled by how grazing
					// the light is, matches the threshold to the actual depth uncertainty. It is a
					// no-op for a head-on light (NdotL -> 1) and for close-up geometry (texel is
					// sub-centimetre there), so genuine contact shadows at the foot of a wall keep
					// their tightness.
					const float sss_ndotl = saturate(dot(N, L));
					const float depthbias_eff = depthbias +
						sss_texel_world * (1.0 + 3.0 * (1.0 - sss_ndotl));

					float occlusion = 0;
					[loop]
					for (uint i = 0; i < samplecount; ++i)
					{
						float4 proj = mul(GetCamera().projection, float4(rayPos, 1));
						proj.xyz /= proj.w;
						proj.xy = proj.xy * float2(0.5f, -0.5f) + float2(0.5f, 0.5f);
							
						[branch]
						if (is_saturated(proj.xy))
						{
							const float ray_depth_real = proj.w;
							const float ray_depth_sample = texture_lineardepth.SampleLevel(sampler_point_clamp, proj.xy, 1) * GetCamera().z_far;
							const float ray_depth_delta = ray_depth_real - ray_depth_sample;
							if (ray_depth_delta > depthbias_eff && ray_depth_delta < thickness)
							{
								float hit = 1 - pow(float(i) / float(samplecount), 8);

								// MODIFY (socrep): soften both ends of the acceptance window instead of a
								// binary in/out. A hit that only just clears `depthbias` (ray grazing the
								// surface) or that only just fits under `thickness` (ray leaving behind the
								// occluder) is a partial contact — fading it turns the hard on/off edge,
								// which is what makes the term read as a pasted-on decal, into a gradient.
								const float fade_near = saturate((ray_depth_delta - depthbias_eff) / max(thickness * 0.15, 1e-4));
								const float fade_far  = saturate((thickness - ray_depth_delta) / max(thickness * 0.25, 1e-4));
								hit *= fade_near * fade_far;

								// screen edge fade:
								float2 fade = max(12 * abs(proj.xy - 0.5) - 5, 0);
								hit *= saturate(1 - dot(fade, fade));

								occlusion = max(occlusion, hit);

								// A faint grazing contact must NOT stop the march — the real blocker may be
								// two steps further along. Only a solid hit ends it (stock behaviour).
								if (occlusion > 0.5)
									break;
							}
						}
							
						rayPos += ray.Direction * stepsize;
					}
					float shadow = 1 - occlusion * strength;
#endif // RTSHADOW

					uint mask = uint(saturate(shadow) * 255); // 8 bits
					uint mask_shift = (shadow_index % 4) * 8;
					uint mask_bucket = shadow_index / 4;
					shadow_mask[mask_bucket] |= mask << mask_shift;
				}
				// MODIFY (socrep): no ray was traced (surface faces away from the light), so this slot
				// keeps its cleared value 0 == "fully shadowed". Fine for a visibility-buffer pixel,
				// where the consumer shades with the SAME normal and is unlit anyway — but on the
				// reconstructed-normal path the receiver (terrain / road) shades with its NORMAL-MAPPED
				// normal, which near the terminator can still face the sun. Leaving 0 there hard-clips
				// the terminator to black, so default those slots to "lit" instead and let the cascade
				// shadow do its job.
				else if (normal_reconstructed)
				{
					const uint lit_shift = (shadow_index % 4) * 8;
					const uint lit_bucket = shadow_index / 4;
					shadow_mask[lit_bucket] |= 0xFFu << lit_shift;
				}

			}

		}
	}

#ifdef RTSHADOW
	output_normals[DTid.xy] = saturate(N * 0.5 + 0.5);
	
	uint flatTileIdx = 0;
	if (GTid.y < 4)
	{
		flatTileIdx = flatten2D(Gid.xy * uint2(1, 2) + uint2(0, 0), (postprocess.resolution + uint2(7, 3)) / uint2(8, 4));
	}
	else
	{
		flatTileIdx = flatten2D(Gid.xy * uint2(1, 2) + uint2(0, 1), (postprocess.resolution + uint2(7, 3)) / uint2(8, 4));
	}

	// pack 4 lights into tile bitmask:
	int lane_index = (DTid.y % 4) * 8 + (DTid.x % 8);
	for (uint i = 0; i < 4; ++i)
	{
		uint bit = ((shadow_mask[0] >> (i * 8)) & 0xFF) ? (1u << lane_index) : 0;
		InterlockedOr(output_tiles[flatTileIdx][i], bit);
	}
	output[DTid.xy] = uint4(shadow_mask[0], shadow_mask[1], shadow_mask[2], shadow_mask[3]);
#else
	output[DTid.xy] = shadow_mask;
#endif // RTSHADOW

}

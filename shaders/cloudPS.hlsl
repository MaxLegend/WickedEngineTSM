// ============================================================================
// CLOUD PIXEL SHADER  (pipeline stage: PIXEL)
// Raymarches a single flat cloud slab [cloudBottom, cloudBottom+thickness] for
// every pixel and composites the result over the scene. Coverage comes from
// the compute-baked weather map; vertical shape + edge erosion are done here.
//
// OCCLUSION (depth + height, camera-stable): the cloud march is CLAMPED to the scene
// surface instead of discarded by a distance/height test. The PS samples the scene depth
// (texture_depth = depthBuffer_Copy, which carries the custom CDLOD terrain via the
// terrain Z-prepass + TerrainDepth_Patch), reconstructs the terrain distance, and marches
// the slab only over the segment that is IN FRONT of the terrain (t1 = min(t1, sceneDist)).
// Because the slab lives in a FIXED altitude band [cloudBottom, +thickness], the cloud deck
// stays put on the mountain: a peak above the deck pokes out of the cloud sea (from above),
// the band shrouds the mid-slopes, terrain below is clear — and the cloud line no longer
// slides with the camera (that was the flaw of a nearer-AND-higher discard). Sky pixels
// leave the full slab. Output is premultiplied (ONE / INV_SRC_ALPHA); no SV_Depth / HW test.
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Clouds.h"

struct CloudVSOut
{
    float4 pos : SV_POSITION;
    float2 uv  : TEXCOORD0;
};

struct CloudPSOut
{
    float4 color : SV_TARGET;  // premultiplied; terrain occlusion is done in-shader (no SV_Depth)
};

// --- cheap hash-based value noise (matches cloudWeatherCS) ------------------
float c_hash21(float2 p)
{
    p = frac(p * float2(123.34, 345.45));
    p += dot(p, p + 34.345);
    return frac(p.x * p.y);
}
float c_valueNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = c_hash21(i + float2(0, 0));
    float b = c_hash21(i + float2(1, 0));
    float c = c_hash21(i + float2(0, 1));
    float d = c_hash21(i + float2(1, 1));
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

// --- 3D value noise: carves the flat 2D coverage into real volume. Without
//     vertical (Y) variation the slab is just an extruded 2D map -> "boxy" clouds.
float c_hash13(float3 p3)
{
    p3 = frac(p3 * 0.1031);
    p3 += dot(p3, p3.zyx + 31.32);
    return frac((p3.x + p3.y) * p3.z);
}
float c_valueNoise3(float3 p)
{
    float3 i = floor(p);
    float3 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float n000 = c_hash13(i + float3(0, 0, 0));
    float n100 = c_hash13(i + float3(1, 0, 0));
    float n010 = c_hash13(i + float3(0, 1, 0));
    float n110 = c_hash13(i + float3(1, 1, 0));
    float n001 = c_hash13(i + float3(0, 0, 1));
    float n101 = c_hash13(i + float3(1, 0, 1));
    float n011 = c_hash13(i + float3(0, 1, 1));
    float n111 = c_hash13(i + float3(1, 1, 1));
    float nx00 = lerp(n000, n100, f.x);
    float nx10 = lerp(n010, n110, f.x);
    float nx01 = lerp(n001, n101, f.x);
    float nx11 = lerp(n011, n111, f.x);
    return lerp(lerp(nx00, nx10, f.y), lerp(nx01, nx11, f.y), f.z);
}
float c_fbm3(float3 p)
{
    float s = 0.0, a = 0.5;
    [unroll]
    for (int i = 0; i < 3; ++i) { s += a * c_valueNoise3(p); p *= 2.03; a *= 0.5; }
    return s; // ~[0,1]
}

// Vertical density profile: cumulus rounds top & bottom, stratus is flat-topped.
float densityProfile(float heightFrac, float cloudType)
{
    float roundBottom = saturate(heightFrac / 0.2);
    float roundTop    = saturate((1.0 - heightFrac) / 0.4);
    float cumulus = roundBottom * roundTop;
    float stratus = roundBottom; // fills upward
    return lerp(cumulus, stratus, cloudType);
}

float sampleCoverage(float2 worldXZ)
{
    float2 wuv = worldXZ / windAndScale.z + 0.5;
    return bindless_textures[descriptor_index(weatherTexIndex)]
        .SampleLevel(sampler_linear_wrap, wuv, 0).r;
}

CloudPSOut main(CloudVSOut input)
{
    CloudPSOut output;
    output.color = float4(0, 0, 0, 0);

    // Skip entirely if clouds are effectively absent.
    if (coverage < 0.005)
        discard;

    float3 ro = GetCamera().position;
    float3 farPos = reconstruct_position(input.uv, 0.0); // far-plane world point
    float3 rd = normalize(farPos - ro);

    float yb = cloudBottom;
    float yt = cloudBottom + cloudThickness;

    // Ray vs horizontal slab (only y-planes matter for a flat layer). Capped so
    // grazing (near-horizon) rays don't blow the step size up into blocky aliasing.
    // maxDist 25 km -> 12 km: beyond that the deck only forms a solid white horizon
    // wall (the aerial-perspective fade below handles the far look instead).
    float t0, t1;
    const float maxDist = 12000.0;
    if (abs(rd.y) < 1e-4)
    {
        if (ro.y < yb || ro.y > yt)
            discard;
        t0 = 0.0;
        t1 = maxDist;
    }
    else
    {
        float ta = (yb - ro.y) / rd.y;
        float tb = (yt - ro.y) / rd.y;
        t0 = min(ta, tb);
        t1 = max(ta, tb);
    }
    t0 = max(t0, 0.0);
    t1 = min(t1, maxDist);
    if (t1 <= 0.0 || t0 >= t1)
        discard;

    // Clamp the cloud march to the terrain surface so the cloud only accumulates IN FRONT
    // of the scene (see header). texture_depth carries the CDLOD terrain here (Z-prepass +
    // TerrainDepth_Patch). This keeps the cloud deck at its fixed altitude band on the
    // mountain, so the visible cloud line is stable as the camera moves up/down.
    {
        float sceneDepth = texture_depth.SampleLevel(sampler_point_clamp, input.uv, 0);
        if (sceneDepth > 0.0) // reversed-Z: >0 = real geometry (terrain/opaque), 0 = sky
        {
            float3 scenePos  = reconstruct_position(input.uv, sceneDepth);
            float  sceneDist = distance(ro, scenePos);
            t1 = min(t1, sceneDist);   // never draw cloud behind the terrain surface
            if (t0 >= t1)              // terrain fully in front of the slab -> no cloud here
                discard;
        }
    }

    // Cap the marched span: inside the deck alpha saturates within a few km anyway,
    // and a bounded span keeps the per-step size small enough on grazing rays to
    // avoid banding stripes along the slab's top edge.
    t1 = min(t1, t0 + 8000.0);

    int steps = max(stepCount, 8);
    float dt = (t1 - t0) / steps;

    // Per-pixel dither to break up step banding.
    float dither = c_hash21(input.uv * 1024.0);
    float t = t0 + dt * dither;

    float3 sunDir = GetSunDirection();
    float3 sunCol = GetSunColor();
    // Skylight fill for the cloud body (top = zenith, bottom = horizon), floored so
    // a fully overcast sky glows grey instead of going black (overcast = bright grey).
    float3 skyTop    = max(GetZenithColor(),  float3(0.20, 0.22, 0.27));
    float3 skyBottom = max(GetHorizonColor(), float3(0.14, 0.15, 0.18));

    float2 windDir = windAndScale.xy;
    float detailScale = windAndScale.w;

    float transmittance = 1.0;
    float3 scatter = 0.0;

    int lsteps = max((int)lightStepCount, 1);
    float lstep = (cloudThickness / lsteps) * 0.6;

    [loop]
    for (int i = 0; i < steps; ++i)
    {
        float3 p = ro + rd * t;
        t += dt;

        float heightFrac = saturate((p.y - yb) / cloudThickness);
        float density = sampleCoverage(p.xz) * densityProfile(heightFrac, cloudType);

        // 3D detail erosion: carve the flat 2D coverage into volumetric blobs.
        // Higher vertical frequency (p.y * 1.6) breaks the slab into stacked puffs
        // instead of one solid vertical column.
        if (density > 0.01)
        {
            float3 np = float3(p.x, p.y * 1.6, p.z) * detailScale;
            np.xz += windDir * cloudTime * 0.05;
            float detail = c_fbm3(np);
            float erode = lerp(0.62, 0.22, cloudType); // cumulus puffy, stratus flat
            density = saturate(density - (1.0 - detail) * erode);
        }

        if (density > 0.001)
        {
            // Cheap self-shadow: short optical-depth march toward the sun.
            float lightDensity = 0.0;
            [loop]
            for (int l = 1; l <= lsteps; ++l)
            {
                float3 lp = p + sunDir * (lstep * l);
                float lhf = saturate((lp.y - yb) / cloudThickness);
                lightDensity += sampleCoverage(lp.xz) * densityProfile(lhf, cloudType);
            }
            float lightEnergy = exp(-lightDensity * 1.4);

            // Skylight that fills the cloud body (brighter near the top where light
            // filters down). Floored grey glow -> never pitch black under full overcast.
            float3 ambientFill = max(lerp(skyBottom, skyTop, heightFrac) * ambientStrength,
                                     float3(0.30, 0.32, 0.37) * (0.55 + 0.45 * heightFrac));
            // Direct sun highlight (only on lit faces).
            float3 sunLight = sunCol * lightEnergy;
            // White cloud, tinted toward a cool grey in the self-shadowed interior.
            float3 albedo = lerp(cloudShadowColor.rgb, cloudLitColor.rgb, lightEnergy);
            float3 col = albedo * (ambientFill + sunLight);
            // Soft top-down transmission so cloud crowns always read as lit.
            col += skyTop * (heightFrac * heightFrac) * 0.12;

            // Beer-Lambert extinction along the view ray.
            float sampleAlpha = 1.0 - exp(-density * dt * densityScale);
            scatter += transmittance * col * sampleAlpha;
            transmittance *= (1.0 - sampleAlpha);

            if (transmittance < 0.02)
                break;
        }
    }

    float alpha = 1.0 - transmittance;
    if (alpha < 0.003)
        discard;

    // Clouds ARE the bright overcast layer — only mildly dimmed so they stay grey,
    // never crushed to black under heavy darkening.
    scatter *= lerp(1.0, 0.85, skyDarkening);

    // Global brightness scale: lowers the cloud's contribution to the HDR scene
    // (and therefore to bloom / auto-exposure) without changing how it occludes the
    // sky (alpha stays). Driven by clouds.json "brightness".
    scatter *= cloudBrightness;

    // Aerial perspective: distant cloud — above all the grazing-angle "white wall"
    // near the horizon, where the ray travels many km inside the slab — dissolves
    // into the sky's horizon colour instead of staying a solid opaque band.
    // Driven by the slab entry distance t0; alpha is untouched so the far deck
    // blends seamlessly into the sky behind it.
    float hazeK = 1.0 - exp(-t0 * 1.5e-4); // ~0.7 at 8 km, ~0.95 at 20 km
    scatter = lerp(scatter, skyBottom * alpha, hazeK);

    output.color = float4(scatter, alpha); // premultiplied
    return output;
}

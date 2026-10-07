#ifndef SHADERINTEROP_ROADSDF_H
#define SHADERINTEROP_ROADSDF_H

#include "ShaderInterop.h"

// =============================================================================
// Constants
// =============================================================================

static const uint ROAD_SDF_GROUPSIZE = 8;
static const uint ROAD_SDF_TILE_SIZE = 256;
static const uint ROAD_SDF_MAX_SEGMENTS = 4096;

// Junction field (outputSDF2.R) = SIGNED GAP between the two nearest roads of different roadIDs,
// ordered canonically by road type: > 0 when the LOWER-type road is the nearer one (see the
// "canonical pair + signed gap" note in roadSDF_generateCS). |R| is the old d2 - d1, so the
// crossing road's SDF is reconstructed in the PS as d2 = d1 + |R|.
// This magnitude means "no other road anywhere near", and is also what the blend texture is
// cleared to, so untouched texels decode as "no junction" instead of "crossing right here".
static const float ROAD_JUNCTION_FAR = 500.0f;
// Half-width (m, measured in the ROAD GAP) of the junction UV repair ribbon around the SDF
// medial line. The gap moves ~2 m per metre of ground, so this is HALF this many metres of
// ground: 3 m of gap = a 1.5 m half-ribbon = 3 m of ribbon across, i.e. 3 SDF texels at the
// default 1 m/texel.
// 1.5 -> 3.0 (socrep 2026-09-07): at 1.5 the ribbon spanned 0.75 m of ground per side — BELOW
// one SDF texel — so the very thing meant to hide the per-segment UV discontinuity was itself
// narrower than the texel grid it is sampled on, and its edges aliased into the seam they were
// covering. The UV jump it hides can be a full texture tile wide, which needs a few texels of
// crossfade to read as a blend rather than as a torn edge.
static const float ROAD_JUNCTION_SEAM_HALF = 3.0f;
// Feather (m of GROUND) of the junction patch at the crossing OUTLINE, measured on the crossing
// road's reconstructed SDF (jd2). The patch is no longer a ribbon along the medial axis — it owns
// the whole crossing body, and this is the only place where its frame hands over to the road's own
// (socrep 2026-09-08; see the long note at jbTex in roadSDF_renderPS).
// Keep it SMALL. Inside this ring the same texture is mixed in two decorrelated frames, which
// cancels structure into flat average — the wide version of that ring is exactly the smeared,
// stone-less junction centre this pass removes. 1.5 m = ~1.5 SDF texels at the default 1 m/texel:
// enough that the handover is not a hard tear, narrow enough that the mush reads as a joint line.
static const float ROAD_JUNCTION_PAD_FEATHER = 1.5f;
// Half-width of the COVERAGE crossfade where two road types meet, in METRES OF GROUND.
//
// UNITS CHANGED 2026-09-08 (and the value with them: 4.0 of signed gap -> 1.5 of ground).
// The weight used to be a function of the signed GAP between the two nearest coverage types.
// A gap is a difference of two distance fields, and the iso-lines of such a difference are the
// MEDIAL AXES — at a crossroads, the two diagonals. So the crossfade was a diagonal X band whose
// edges tracked the bilinear wobble of that medial line, which is the "wavy cross" that survived
// four rounds of encoding fixes. No width makes a diagonal band look like two roads meeting.
// The weight is now a function of the distance to the HIGH-type surface alone, whose iso-lines
// are that surface's own edge — lines that run ALONG the roads. Since a plain distance moves at
// 1 m per metre of ground while a gap moved at ~2, the same visual width is ~half the number.
// 1.5 m of ground = a 3 m wide transition = 3 SDF texels at the default 1 m/texel (the joint must
// still span more than one texel or it aliases), and it stays narrow enough not to swamp a 2 m
// pavement from its own edge.
// Deliberately separate from ROAD_JUNCTION_SEAM_HALF: that one is a UV repair and stays narrow.
static const float ROAD_COVERAGE_BLEND_HALF = 1.5f;

// =============================================================================
// SOLID-COLOUR TYPE JOINT (socrep 2026-09-08, rebuild step 1) — the ONE mechanism the
// stripped baseline shader adds back: where two coverage types meet, the flat colour of one
// changes into the flat colour of the other across a LINE, not across the texel grid.
//
// WHY THIS IS NOT ROAD_COVERAGE_BLEND_HALF. That constant belongs to the future TEXTURE layer,
// where the two surfaces have to be cross-faded over a band wide enough to hide a change of UV
// frame. A colour needs no such band: the artifact being removed here is that the type came from
// a POINT sample of the packed G channel, so the boundary followed texel CELL EDGES — a 1 m
// staircase. Reading the boundary off the bilinear signed gap instead makes it a smooth isoline,
// and then the transition only has to be wide enough to anti-alias.
//
// UNITS: METRES OF SIGNED GAP, not of ground. The gap is a difference of two distance fields, so
// where two surfaces meet head-on it moves ~2 m per metre of ground: 0.7 here is ~0.35 m of
// ground, i.e. a crisp single line on a 6 m carriageway, which is what a real material joint
// looks like. Raise it to soften the joint (1.5 -> ~0.75 m of ground); the screen-space AA floor
// in the PS widens it automatically at distance, so it can never alias however small it is set.
static const float ROAD_TYPE_JOINT_HALF = 0.7f;

// =============================================================================
// THE APRON — how far a road's material laps OUTWARDS over the road it meets, in METRES OF GROUND.
//
// WHO PAINTS IT CHANGED ON 2026-09-09 (second pass), and that is the whole fix.
//
// IT USED TO BE THE JUNIOR'S JOB: the junior fragment asked "is my neighbour senior to me, and
// which surface is it?", then blended towards it. Both halves of that question came from the
// POINT-SAMPLED canonical type pair — and the pair is an ARGMIN OVER TYPES. A minimum of continuous
// fields is continuous; an ARGMIN IS NOT. It is discontinuous exactly where two candidates are
// equidistant, which is precisely inside a junction, and point-sampling put that discontinuity on
// the texel grid. MEASURED, with the probe, at world (43.4, 92.3): the second member of the pair
// changes identity inside one 5x5 window (PANEL/ASPHALT next to PANEL/CONCRETE), because the two
// runners-up there are 2.50 m and 1.94 m away — half a metre apart. Every rule built on the pair
// inherited that: `selfInPair` -> the junior showed its OWN material on one texel and 100 % of the
// senior's on the next; `slotMate` -> it blended towards asphalt here and concrete one texel over.
// That is the entire dither, and it explains why an asphalt x asphalt crossing was always clean:
// with equal types there is nothing for the argmin to decide.
//
// IT IS NOW THE SENIOR'S JOB, and it asks nothing. Every ribbon simply extends ITS OWN material
// past ITS OWN kerb with a fading alpha, and only where another road's body lies under it. The
// ribbon's type comes from the vertex (exact), its kerb from the analytic lateral (exact), and the
// "is there a road under me" gate from the bilinear union (continuous). No pair, no rank lookup,
// no identity decision, no point sample anywhere in the path — the defect class is gone by
// construction rather than by tuning.
//
// WHY THE RESULT LOOKS THE SAME: BuildRibbonMeshes already emits the strips sorted by seniority
// rank (junior first, senior last) and the road PSO writes no depth, so the SENIOR's apron simply
// lands on top of the junior road, while the junior's own apron is repainted by the senior's
// full-alpha carriageway. The draw order was already doing the arbitration; it now does the
// blending too.
//
// 1.5 m reads as a proper junction apron on a 6 m carriageway. HARD CONSTRAINT: a ribbon can only
// paint inside its own triangles, so this must stay <= ROAD_RIBBON_MARGIN_M or the fade is cut off
// mid-ramp at the edge of the mesh. The two move together; the BuildRibbonMeshes log prints both.
//
// THIS IS THE ARTISTIC WIDTH ONLY, NOT THE RUNTIME ONE (socrep 2026-09-10). The PS widens the far
// edge of the apron ramp to at least one pixel's worth of fwidth(dCov) — the same AA-floor pattern
// aOwn already used (ownAA/fadeEnd) — because a fixed 1.5 m ramp goes sub-pixel once the camera is
// far enough that one screen pixel covers more than 1.5 m of ground, and a sub-pixel smoothstep is
// a threshold, not a ramp: neighbouring pixels' independently-interpolated dCov land on opposite
// sides of it, which is a dither. That is what "the fix from 2026-09-09 came back, fainter, only
// at distance" turned out to be — the SAME class of bug (a fixed-metre transition read by pixels
// wider than the transition), just on the one ramp in this file that was never guarded by fwidth.
// So the EFFECTIVE apron can grow up to 2.0 m at grazing/far pixels (clamp mirrors ownAA's), which
// can exceed the ROAD_RIBBON_MARGIN_M budget below in the same rare extreme as ownAA already can —
// accepted for the same reason: at that point the ribbon is a few screen pixels wide and a mid-ramp
// truncation there is no longer visible as a hard line.
static const float ROAD_SENIOR_BLEED_M = 1.5f;

// =============================================================================
// ROAD RIBBONS (socrep 2026-09-08, rebuild step 4) — the road's (u, v) moved OFF the shared
// raster and ONTO per-road geometry.
//
// THE ROOT CAUSE THIS ENDS. U/V baked into a texture is a coordinate stored in a SHARED grid: a
// texel neighbourhood on the border of two roads has no single owner, and the bilinear filter
// mixes two unrelated parameterisations. That mixing — not the values, which were always computed
// correctly from the bezier — is the wavy junction, the whirlpool and every "one-texel ramp"
// artifact of the previous rounds. A VERTEX ATTRIBUTE cannot be mixed: the rasteriser interpolates
// it only inside the triangles of the road that owns it. So each road is drawn as its own ribbon
// carrying (lateral metres, arc metres) per vertex, and the SDF keeps the jobs it is good at —
// coverage, the alpha edge, the type joint and, above all, the SHAPE of a junction, which is still
// the plain min() union of the segment fields and is therefore unchanged.
//
// PER-VERTEX LAYOUT (must match RoadSDFSystem::BuildRibbonMeshes and RoadSDFChunk):
//   uvset_0 = TILE-RELATIVE world XZ, in metres. The material's texMulAdd turns it into the SDF
//             atlas UV in the vertex shader, so the pixel shader still reads uvsets.xy exactly as
//             it always did — grid mesh, bridge deck and ribbon all feed it the same way.
//   uvset_1 = ribbon ? (lateral metres from the kerb, arc metres along) : (SDF array slice, 0)
//   atlas   = ribbon ? (1, halfWidth / ROAD_RIBBON_WIDTH_SCALE) : (nothing — the stream is absent)
//
// WHY THE ROAD FRAME IS NOT IN `atlas` AND THE WIDTH IS. MeshComponent stores uvset_0 and uvset_1
// as 16-bit values over ONE uv_range shared by both sets (auto-fitted to the data, promoted to
// fp32 only past a 65536 span), while `atlas` is R16G16_UNORM hard-wired to [0,1]. So metres can
// only live in the uvsets — and they must share their range with whatever uvset_0 holds, which is
// why uvset_0 carries tile-relative metres too: mixing a [0,1] atlas UV with a 700 m arc length in
// one range would quantise that UV to ~16 m of world. With both in metres the mesh's range is a
// few hundred, i.e. ~1 cm per step. The half-width is a bounded normalised quantity, so it fits
// `atlas` exactly, and its .x doubles as the "this vertex has a road frame" marker.
//
// Lateral overhang of the ribbon past each kerb, in metres. It exists so the anti-aliased road
// edge (which lives OUTSIDE d1 = 0) is rasterised, and — since 2026-09-09 — so that the road's own
// APRON has geometry to be painted on: a ribbon cannot paint outside its own triangles, so an
// apron wider than this overhang would be cut off mid-ramp, which is a hard line, i.e. the exact
// thing the apron exists to avoid. RAISED 1.0 -> 2.0 m for that reason (ROAD_SENIOR_BLEED_M = 1.5
// plus the corner fillet's 1.0 m both have to fit). The cost is raster area on a surface that is
// alpha-gated anyway; the old warning about "two parallel roads fighting over each other's pixels"
// no longer applies, because nothing arbitrates any more — overlapping ribbons composite in draw
// order and coverage is gated by each road's own analytic edge.
//
// RAISED 2.0 -> 3.0 m on 2026-09-09 (third pass) because THREE things now have to fit inside it,
// not two: the corner fillet (opaque, 1.5), the senior apron (fading, 1.5) and the new terrain
// edge fade (fading, 1.2). The binding inequality is written out at ROAD_EDGE_FADE_M.
//
// RAISED 3.0 -> 3.5 m on 2026-09-10 for the GRAVEL PAD, which is the widest thing in the overhang
// now: 1.5 m of opaque gravel plus the 1.2 m terrain fade behind it = 2.7, on top of the corner
// fillet. The fillet paid for most of it by shrinking 1.5 -> 0.8 in the same pass, so the net cost
// is half a metre of raster per side on a surface that is alpha-gated anyway.
// RAISED AGAIN 3.5 -> 4.0 m the same day for the EDGE BREAK-UP: the noise can push the boundary out
// by its full amplitude (0.3 m), and an overhang that stops short of that would clip the wobble
// against a dead-straight mesh edge — the machined line the break-up exists to destroy, back again
// and now in a place nothing else explains.
// BACK DOWN 4.0 -> 3.0 m when the gravel pad was narrowed 1.5 -> 0.5: the binding term is now
// max(apron 1.5, pad 0.5 + fade 1.2 + noise 0.3 = 2.0) = 2.0 on top of the 0.8 fillet = 2.8, so the
// extra raster the wide pad needed is given back rather than left standing.
static const float ROAD_RIBBON_MARGIN_M = 3.0f;

// =============================================================================
// THE TERRAIN EDGE FADE — the road's own surface dissolving into the ground, in METRES OF GROUND,
// measured OUTWARDS from the kerb (socrep 2026-09-09).
//
// WHAT WAS MISSING. Coverage had exactly two ramps: `aOwn`, a screen-space ANTI-ALIASING ramp about
// one pixel wide, and `aApron`, which is multiplied by the bilinear union and therefore exists ONLY
// where another road's body lies underneath. So a road running across open grass ended at a hard
// line one pixel wide, and the only place a soft edge could be seen was a junction — which is
// exactly the report: "this kerb is visible only in the debug view, and it should be on the whole
// road". The archived gravel pad used to provide it (it faded out 2.5 m past the paved edge); when
// the pad was cut on 2026-09-07 its alpha was replaced by the carriageway's AA edge alone, and the
// GROUNDING went with it.
//
// WHY IT IS THE SAME RAMP AND NOT A SECOND ONE. `aOwn` is now
//     1 - smoothstep(-aa, max(ROAD_EDGE_FADE_M, aa), dCov)
// i.e. the anti-aliasing floor and the artistic fade are ONE smoothstep whose far end is whichever
// of the two is wider. That is the invariant the gravel pad existed to protect: two independent
// coverage ramps over the same ground composite as 1-(1-a)^2 and leave a bright terrain hairline
// along every road once the edge goes sub-pixel. One ramp cannot do that, at any distance.
//
// THE BUDGET (a ribbon can only paint inside its own triangles). Two things compete for the
// overhang and they are mutually exclusive on the ground — the apron only exists where another
// road's body lies under us, the gravel pad only where none does — so the budget takes the LARGER
// of the two, not their sum:
//     ROAD_CORNER_FILLET_M + max(ROAD_SENIOR_BLEED_M,
//                                ROAD_GRAVEL_PAD_M + ROAD_EDGE_FADE_M + ROAD_EDGE_NOISE_M)
//         <= ROAD_RIBBON_MARGIN_M
//     0.8                  + max(1.5, 0.5 + 1.2 + 0.3)                              = 2.8
// The noise term is there because the break-up can push the boundary OUTWARDS by its full
// amplitude: coverage ends where dCov + n = fadeEnd, so with n = -amplitude the covered ground
// reaches amplitude metres further than the analytic edge.
// Exceed it and the fade is truncated at the edge of the mesh, which is a hard line again — the
// precise defect this constant exists to remove. BuildRibbonMeshes prints all the numbers and the
// verdict; the line to watch is "EDGE FADE: ... -> FITS".
static const float ROAD_EDGE_FADE_M = 1.2f;

// =============================================================================
// GRAVEL BASE PAD — the unpaved shoulder a hard-surfaced road is laid on, in METRES OF GROUND
// measured outwards from the kerb (socrep 2026-09-10; restored from the 2026-09-07 archive at
// SocialistRepublic/acrhive/road_gravel_pad_2026-09-07/, rebuilt for the ribbon architecture).
//
// WHAT IT IS. A band of gravel around the carriageway of the HARD surfaces — asphalt, cobblestone
// and concrete — so a paved road sits in a bed instead of being a coloured sticker on the grass.
// The unpaved types (dirt, gravel, crushed) get none: they already ARE that material, and a pad
// around them would just be a second, slightly different gravel.
//
// THE ONE INVARIANT THAT MUST SURVIVE — and it is what the original pad existed to protect. Before
// the pad, the shoulder was shaded by a SEPARATE early-return path, so a road was two surfaces with
// two independent coverage ramps; at distance the shared edge went sub-pixel, neither side covered
// the pixel, and the terrain leaked through as a bright hairline along every road. So the pad is
// NOT a second surface and NOT a second alpha: it widens the ONE existing coverage ramp (aOwn) and
// changes only WHICH MATERIAL the covered fragment shows. There is still exactly one smoothstep
// writing alpha in this shader. Never add a second one.
//
// WHERE IT IS SUPPRESSED, and why each case is load-bearing:
//   * over ANOTHER ROAD's body (the aUnion gate) — that ground belongs to the junction, and the
//     apron paints the road's own PAVED material there; gravel in a crossing would read as a hole;
//   * on a pedestrian pavement — a footway has a kerb, not a shoulder (ROAD_RIBBON_CODE_PED);
//   * on a building apron — it is cosmetic yard surfacing with no roadside at all.
//
// TILING is WORLD-PLANAR, not the road frame: gravel has no direction to align to, and the world
// plane is continuous across a junction where the road frame hands over. 32 m matches the paved
// deck and the terrain VT (~32 texels/m at "Maximum" with 1024 art), which is the whole reason the
// archived version's 6.67 m tiling was fixed before it was cut. Mirrored on the CPU as
// socrep::roads::kRoadGravelPadTileMeters, which is where the density check gets logged.
// NARROWED 1.5 -> 0.5 m on 2026-09-10, on sight: at 1.5 the bed read as a gravel ROAD running
// alongside the asphalt one rather than as its shoulder — it was as wide as a footway. A shoulder
// is a hand's breadth of ballast that the paving stops short of, so it should only just show past
// the kerb; the grounding work is done by the terrain fade and the contact band behind it, not by
// the width of the gravel.
static const float ROAD_GRAVEL_PAD_M      = 0.5f;
static const float ROAD_GRAVEL_PAD_TILE_M = 32.0f;

// =============================================================================
// EDGE BREAK-UP — how far the coverage boundary is allowed to wander, in METRES OF GROUND, and the
// size of the features it wanders with (socrep 2026-09-10).
//
// THE PROBLEM. Every ramp in this shader is a function of a DISTANCE FIELD, and a distance field's
// iso-lines are geometrically exact: the outer edge of a road is a perfect offset curve of its
// centreline. That is precisely what makes a road read as a sticker laid on the ground — nothing in
// nature ends on a machined line. The fix is not a texture: it is to wobble the FIELD itself, so
// every consumer of it (the coverage ramp, the kerb material handover, the contact band below)
// inherits the same irregular boundary and they cannot disagree about where the edge is.
//
// WHY IT IS SAFE AGAINST THE ONE INVARIANT. Perturbing dCov does not add a ramp — there is still
// exactly one smoothstep writing alpha, it just measures a slightly noisier distance. And because
// ownAA is `fwidth(dCov)` taken AFTER the perturbation, the anti-aliasing floor automatically
// accounts for the noise's own slope (amplitude/scale ~ 0.09 per metre against the field's own 1.0,
// so it barely moves).
//
// IT FADES OUT WITH DISTANCE. Features 3.5 m across go sub-pixel eventually, and a sub-pixel noise
// is just shimmer; the PS ramps the amplitude to zero as the world footprint of one pixel
// approaches half the feature size. A road far away therefore ends on the clean analytic edge,
// which is what you want there anyway.
static const float ROAD_EDGE_NOISE_M       = 0.30f;
static const float ROAD_EDGE_NOISE_SCALE_M = 3.5f;

// =============================================================================
// CONTACT OCCLUSION AT THE ROAD EDGE — the "the road is bedded in the ground, not glued on top of
// it" cue, as a multiplier on the AO channel and a width in METRES OF GROUND (socrep 2026-09-10).
//
// WHY NOT A REAL CONTACT SHADOW. Screen-space contact shadows ray-march the depth buffer, and the
// road deck is COPLANAR with the terrain it lies on — there is no height difference to march
// against, so the technique returns nothing however it is tuned. What actually sells the contact is
// ambient occlusion: the dirt in the angle between two surfaces is darker because less sky reaches
// it. That is a material property, and this shader can simply write it.
//
// AND IT LANDS ON THE TERRAIN, NOT ONLY ON THE ROAD. Road ribbons are drawn AFTER the terrain, with
// a real destination-read alpha blend, and their geometry overhangs the carriageway by
// ROAD_RIBBON_MARGIN_M. So the fragments in that overhang are painting over already-shaded ground:
// darkening them darkens the GROUND beside the road, which is exactly where a contact shadow
// belongs. No second pass, no extra geometry, no depth trickery.
//
// The band is anchored to the OUTER end of the coverage (fadeEnd), not to the kerb: the boundary
// the eye reads as "where the road stops" is where road-stuff meets terrain, which after the gravel
// pad went in is the outside of the pad. Widened to the pixel footprint at distance so it cannot
// alias into a dotted line.
static const float ROAD_CONTACT_AO_M     = 0.8f;
static const float ROAD_CONTACT_AO_FLOOR = 0.45f;

// =============================================================================
// LANE MARKINGS — the atlas layout, the style ids, and how a crossing treats them.
// (socrep 2026-09-10: markings used to be ERASED inside a crossing; now they cross-fade.)
//
// WHY THE ERASE WAS WRONG. The rule was "a junction is bare asphalt", implemented as a hard
// multiply by (1 - jbZone) over the crossing body. Two roads meeting therefore had their paint
// deleted in a disc around the meeting point, which reads as a hole in the network rather than as
// an intersection — and it deleted the paint of BOTH roads, including the one that runs straight
// through. Real intersections keep their markings and simply lose definition where traffic wears
// them; so the crossing now attenuates to ROAD_MARK_JUNCTION_FADE instead of to zero, over a
// feather wide enough to read as wear rather than as a stencil.
//
// The two ribbons keep painting their OWN markings in their OWN frames, and because the senior one
// is drawn last with its own alpha, the two sets composite over each other — that is the "flowing
// into each other" part: no ribbon has to know anything about its neighbour's paint.
//
// THE ATLAS — the groundwork for several marking kinds. roadmark_albedo is treated as a COLUMN of
// ROAD_MARK_ATLAS_ROWS equal rows stacked along V; a style is a row index. With one row (the art
// shipping today) the remap is the identity, so nothing changes until a taller texture is dropped
// in and this constant is raised. The PS wraps U and V FIRST and only then folds V into the row —
// wrapping after the fold would tile the whole atlas and drag the neighbouring styles in. The V
// gradient is divided by the row count for the same reason: an unscaled gradient makes the sampler
// pick a mip for the FULL atlas height and rows bleed into one another two mips down.
//
// WHERE THE PER-ROAD SELECTOR WILL PLUG IN when there is more than one style: the road-type buffer
// entry is full (32 B, see ROAD_TYPE_ENTRY_STRIDE) and all four userdata slots are taken, so the
// cheapest channel is the ribbon's own seniority code — ROAD_RIBBON_CODE_SCALE is 32 today and the
// UNORM16 stream resolves far more, so the code can grow a style field without a new vertex stream.
// Until then every road uses ROAD_MARK_STYLE_DEFAULT.
static const uint  ROAD_MARK_ATLAS_ROWS   = 1;
static const uint  ROAD_MARK_STYLE_DEFAULT = 0;   // row 0 — the lane dash strip shipping today
// Reserved ids for the styles already planned, so the numbering is fixed before the art exists:
//   1 = solid centre line, 2 = double solid, 3 = stop line, 4 = crossing hatch.
static const float ROAD_MARK_JUNCTION_FADE      = 0.55f;
static const float ROAD_MARK_JUNCTION_FEATHER_M = 2.5f;
// Width of the MATERIAL handover at the kerb (paved -> gravel). Not a coverage ramp: both sides are
// fully covered here, this only crossfades the maps. Kept short so the kerb reads as a line; the PS
// widens it to the pixel footprint at distance so it can never alias.
static const float ROAD_GRAVEL_PAD_KERB_M = 0.35f;
// Which surfaces get a pad, as a bitmask over RoadType. Lives here rather than in roads.json
// because the per-type buffer entry is FULL (4 SRVs + 2 tiling floats + 2 material floats = 32 B)
// and there is no free userdata slot to carry a per-type flag to the GPU.
static const uint ROAD_GRAVEL_PAD_TYPE_MASK =
	(1u << 4) |   // COBBLESTONE
	(1u << 5) |   // ASPHALT
	(1u << 6);    // CONCRETE

// =============================================================================
// JUNCTION FILLET — the ROUNDED corner where two roads meet: a real smooth union, at last.
//
// THE HISTORY IN ONE PARAGRAPH. `RoadSDFConfig::sminK` (12 m) has never reached the GPU; the bake
// does a hard `min()` and the rounding everyone remembers was a by-product of reading that min
// through a bilinear filter on ~1 m texels. ROAD_CORNER_FILLET_M restored a fillet of sorts by
// letting a ribbon paint up to k metres past its own kerb wherever the union says another road is
// there — but that only FILLS the re-entrant corner, it does not ROUND the outer one. The outer
// corner is the corner of the UNION of two exact rectangles, and no per-ribbon rule can round it,
// because the shape is a property of the two fields together.
//
// THE MECHANISM, and the reason it needs no new bake data and cannot dither. The quadratic
// polynomial smooth-min is
//     smin(a, b, k) = min(a, b) - h*h*k/4,   h = saturate((k - |a - b|) / k)
// and BOTH ingredients are already published as CONTINUOUS fields:
//     min(a, b) = d1       — the union of every road's distance field;
//     |a - b|   = roadGap  — outputSDF2.R, the gap between the two NEAREST ROADS (d2 - d1).
// So the smooth union of the two nearest carriageways is `d1 - h*h*k/4` with h from roadGap, and
// nothing anywhere has to decide WHICH road is which. That matters more than it looks: every
// previous attempt to reason about "the other road" went through the canonical type pair, which is
// an ARGMIN and therefore discontinuous inside every junction — the seven-round dither saga. An
// order statistic (d1, d2) is continuous; the argmin over which type produced it is not. This uses
// only the order statistics.
//
// SIDE EFFECT, stated so it is not rediscovered as a bug: two roads whose kerbs are closer than
// k/4 (= 1 m at k = 4) MERGE into one blob, because that is what a smooth union does. That is the
// desired behaviour for a junction and a harmless one for two streets laid a metre apart. Raising k
// rounds harder and merges from further away; the opaque part of the growth must stay under
// ROAD_CORNER_FILLET_M or the clamp there cuts the fillet back into a straight bevel.
//   k = 4.0  ->  the union grows by at most k/4 = 1.0 m, fillet radius ~2 m on a right-angle
//                crossing. ROAD_CORNER_FILLET_M = 1.5 leaves head-room over that 1.0.
//
// LOWERED 4.0 -> 2.5 (socrep 2026-09-10, by request: "уменьши радиус скругления для перекрёстков").
// The growth is k/4, so the blob now swells by at most 0.625 m instead of 1.0 and the corner radius
// on a right-angle crossing drops from ~2 m to ~1.25 m — a junction reads as two streets meeting
// rather than as a rounded blob. The side effect scales with it and is the reason not to go much
// lower: two roads whose kerbs are closer than k/4 merge into one shape, and below ~2 m of k the
// smooth union stops rounding the corner at all and the crossing goes back to a hard 90 degrees.
// ROAD_CORNER_FILLET_M follows it down (it is the CLAMP on this growth and must stay above k/4).
static const float ROAD_JUNCTION_FILLET_M = 2.5f;

// =============================================================================
// CORNER FILLET — the ROUNDED junction corner, restored (socrep 2026-09-09).
//
// THE REGRESSION AND ITS REAL CAUSE. There is NO smooth-min anywhere in the bake and there never
// was in this version: roadSDF_generateCS does `bestMinDist = min(bestMinDist, segDist)` — a hard
// union — and `RoadSDFConfig::sminK` (12 m) is referenced in exactly two places on the CPU, both of
// them a bounding-box pad; it is never uploaded to the GPU at all. So the rounded corners were not
// produced by a smooth union. They were a BYPRODUCT of reading the union through a FILTER: the SDF
// is baked at ~1 m per texel and sampled bilinearly, and a bilinear reconstruction of a min-field
// rounds a concave corner by roughly one texel. The coverage came from that field (d1), so every
// junction got a free ~0.5-1 m fillet.
//
// On 2026-09-09 a ribbon started taking its coverage from its OWN ANALYTIC edge (dOwn) instead, to
// stop the union's flat end caps from tearing carriageways open on bends. That edge is exact — and
// exact means the junction is the union of two exact rectangles: hard corners. Nothing was
// "switched off"; the rounding was collateral of the thing that got replaced.
//
// WHAT IS RESTORED, and why in this precise form:
//     dCov = min(dOwn, max(d1, dOwn - k))
//   * `max(d1, dOwn - k)` — take the union where it is more generous, but never further than k
//     metres beyond MY OWN kerb. Without the clamp a ribbon's overhang would paint MY material
//     over a neighbouring road's body (the material comes from the vertex now, not from the field,
//     so this is not the old behaviour and would widen a senior road beside every junior one).
//   * `min(dOwn, ...)` — never LESS than my own edge. This is what keeps the 2026-09-09 fix: on a
//     bend the union has a flat-cap wedge where d1 > 0 while dOwn < 0, and without this min the
//     mitre would be thrown away again and curves would tear exactly as before.
//   The result can only ADD coverage, and only within k of my kerb, and only where some road's
//   body actually is — i.e. at junctions, which is the whole point.
//
// THE BUDGET, and it is a hard one: a ribbon can only paint inside its own triangles, so
//     ROAD_CORNER_FILLET_M + max(ROAD_SENIOR_BLEED_M, ROAD_EDGE_FADE_M) <= ROAD_RIBBON_MARGIN_M
// The fillet is the OPAQUE part of the overhang and the two fades share the rest of it; exceed
// the margin and a fade is cut off mid-ramp at the edge of the mesh, which is a hard line — the
// exact defect all three exist to remove. 1.5 + max(1.5, 1.2) = 3.0 = the margin, exactly. The
// BuildRibbonMeshes log prints all four numbers and the verdict.
//
// RAISED 0.5 -> 1.5 on 2026-09-09 (third pass). 0.5 was calibrated against the rounding a bilinear
// read of a 1 m texel grid used to give away for free — about half a texel. It is now the CLAMP on
// a real smooth union (ROAD_JUNCTION_FILLET_M), which grows the blob by up to k/4 = 1.0 m, so a
// clamp of 0.5 would shave the new fillet straight back off into a bevel. 1.5 leaves head-room.
//
// LOWERED 1.5 -> 0.8 (socrep 2026-09-10) — it FOLLOWS ROAD_JUNCTION_FILLET_M down, it is not an
// independent taste knob. That constant went 4.0 -> 2.5, so the union's growth went 1.0 -> 0.625 m,
// and a clamp of 1.5 would now sit far above anything the smooth union can produce: the opaque
// overhang would be reserved for a fillet that no longer exists, and it is exactly the part of the
// ribbon budget the gravel pad needs. 0.8 keeps a little head-room over 0.625 and nothing more.
// =============================================================================
static const float ROAD_CORNER_FILLET_M = 0.8f;

// OWNERSHIP TEST tolerance, in metres. NO LONGER READ BY THE PIXEL SHADER (socrep 2026-09-09):
// the medial-split ownership test it belonged to is deleted, because "the true owner is never
// rejected, and where both strips pass the draw order decides" turned out to be false — road
// ribbons WRITE DEPTH, so where both passed it was the depth test that decided, per pixel, and
// that is the speckle of stray chips that survived every fix. Overlaps are now resolved by making
// the draw order real (rank-sorted strips + no depth write). Kept as a constant so the C++ log
// line and the archived shader still resolve.
static const float ROAD_RIBBON_OWN_EPS = 0.05f;

// Divisor that packs a road's half-width into the UNORM `atlas` stream. Must exceed the widest
// carriageway the game can build; 64 m leaves a 21-lane road head-room and still resolves the
// width to 64/65535 ≈ 1 mm, which is far below anything the tiling can notice.
static const float ROAD_RIBBON_WIDTH_SCALE = 64.0f;

// =============================================================================
// RIBBON SENIORITY CODE — the divisor that packs it into the UNORM `atlas`.x stream, and the three
// bands the code is split into. Shared with RoadSDFSystem::BuildRibbonMeshes; it used to be a bare
// 16 written out in both files, which is exactly how two halves of an encoding drift apart.
//
//   0                     = NOT a ribbon (the grid mesh and bridge decks leave the stream absent,
//                           so it reads back as zero)
//   ROAD_RIBBON_CODE_ROAD   + roadType = an ordinary road    (1 .. 7)
//   ROAD_RIBBON_CODE_APRON  + roadType = a building apron    (9 .. 15)
//   ROAD_RIBBON_CODE_PED    + PATHtype = a pedestrian path   (17 .. 23)
//
// THE PED BAND CARRIES A PATH TYPE, NOT A ROAD TYPE (socrep 2026-09-12). Footpaths are their own
// surface family — socrep::roads::PathType, textured from resources/config/footpaths.json — and
// the type buffer holds their materials in a second bank of entries, ROAD_PATH_SLOT_BASE +
// pathType (8 .. 14), so a "paving slabs" footway never has to borrow a carriageway's material.
// The SDF bake still sees the footpath as a road of the SAME INDEX (PathType mirrors RoadType
// 0..6 one-to-one: dirt/gravel/crushed/slabs~panel/pavers~cobble/asphalt/concrete), so the
// coverage shape, the union and the joint fields are untouched — only the material lookup changed.
//
// WHY PEDESTRIAN PATHS NEEDED THEIR OWN BAND (socrep 2026-09-10). A pavement is not a carriageway:
// it runs ALONGSIDE a road for its whole length instead of crossing it, and where the two touch
// there is a kerb, not a material joint. The apron and the corner fillet exist to hide the seam
// where two carriageways MEET, and they are gated only by "is there another road's body under me"
// — which is true along every metre of a pavement laid beside a street. So whichever of the two
// ranked higher painted metres of its own surface over the other: with pavements senior (they are
// CONCRETE, which used to be the top of the surface ranking) a concrete tongue lay over the
// asphalt; with roads senior — the ordering lane count now produces — an asphalt tongue would lie
// over 2 m of a 3 m pavement instead. Neither is right, and no ranking fixes it, because the
// lapping itself is what does not belong here.
// A pavement therefore paints its OWN carriageway and nothing else: no fillet, no apron, no lane
// markings — and it is emitted LAST, so a road's apron reaching onto it is repainted by the
// pavement's own full-alpha surface. Both directions of the tongue are gone by construction.
// The band costs nothing: the scale moved 16 -> 32, and a UNORM16 resolves 32 steps exactly.
//
// BRIDGE DECKS ARE RIBBONS TOO (socrep 2026-09-12). The same word now also carries the SDF ARRAY
// SLICE the deck's segment was baked into (ComputeStructBand, 0 = ground, 1..4 = stack bands):
//   packed = code + slice * ROAD_RIBBON_SLICE_MUL,   code = packed % SLICE_MUL, slice = packed / SLICE_MUL
// The scale moved 32 -> 256 to make room (8 slices x 32 codes); a UNORM16 resolves 256 steps with
// 255 spare quanta per step, so round() is exact. A non-zero slice is ALSO the "this is a deck"
// bit: a deck gets no gravel pad, no edge noise and no ground fade — its kerb is a line on a
// concrete slab, and the slab (BridgeSystem's swept profile) is what shows past it.
static const float ROAD_RIBBON_CODE_SCALE = 256.0f;
static const uint  ROAD_RIBBON_SLICE_MUL  = 32u;
static const uint  ROAD_RIBBON_CODE_ROAD  = 1u;
static const uint  ROAD_RIBBON_CODE_APRON = 9u;
static const uint  ROAD_RIBBON_CODE_PED   = 17u;

// =============================================================================
// FOOTPATHS — their own surface family (socrep 2026-09-12).
//
// A pedestrian path used to be "a 1-lane road of some RoadType": it borrowed the carriageway's
// material and the carriageway's soft, noisy shoulder. It is now its own kind of surface:
//   * ITS OWN TYPES: socrep::roads::PathType (ROAD_PATH_TYPE_COUNT of them), each with its own
//     albedo/normal/surface/displacement, tiling and material knobs from footpaths.json;
//   * ITS OWN BANK in the type buffer: entries ROAD_PATH_SLOT_BASE .. +COUNT-1 (8 .. 14). Entry 7
//     stays the junction/joint/display-chain entry, entry 15 is spare. The ribbon's vertex code
//     (ROAD_RIBBON_CODE_PED + pathType) is what selects the entry — the SDF never sees a path type;
//   * ITS OWN EDGE: a laid footway ends on a kerb or a cut edge, not on a road's crumbling shoulder,
//     so its terrain fade and edge break-up are the two narrower numbers below. Same single
//     coverage ramp as the road (the one-alpha invariant is untouched), just a shorter one.
// MUST match the CPU: RoadSDFSystem::m_roadTypeEntries has ROAD_TYPE_ENTRY_COUNT entries and
// BuildRoadTypeTextureBuffer fills the path bank from RoadSDFConfig::pathTexturePaths.
static const uint  ROAD_PATH_TYPE_COUNT   = 7u;
static const uint  ROAD_PATH_SLOT_BASE    = 8u;
static const uint  ROAD_TYPE_ENTRY_COUNT  = 16u;
static const float ROAD_PATH_EDGE_FADE_M  = 0.35f;  // road: ROAD_EDGE_FADE_M  = 1.2
static const float ROAD_PATH_EDGE_NOISE_M = 0.08f;  // road: ROAD_EDGE_NOISE_M = 0.30

// =============================================================================
// DEAD-END CAP (socrep 2026-09-14) — how a road ENDS, in METRES OF GROUND past its end face.
//
// WHAT WAS MISSING. dOwn was |lat - halfW| - halfW: a LATERAL distance only, so a ribbon's
// coverage had no idea where the road stopped along its length — the strip simply ended on the
// terminal station's flat cross-section and the surface was cut off on a hard line (every side
// dissolves into the ground over ROAD_EDGE_FADE_M, the two ends did not dissolve at all).
//
// HOW IT WORKS. The ribbon now carries a LONGITUDINAL signed distance past each terminal face in
// its VERTEX COLOUR (R = past the start face, G = past the end face; see the encoding below), and
// BuildRibbonMeshes emits ROAD_END_EXT_M of extra strip past a DEAD-END terminal for the cap to
// be rasterised on. dOwn becomes the 2-D box distance of (lateral, longitudinal), so the outer
// corners of the cap are round (Euclidean), and EVERYTHING downstream — the one coverage ramp, the
// gravel pad handover, the edge break-up, the contact band — inherits the end edge for free
// because they all read dCov. Still exactly one smoothstep writes alpha.
//
// THE CAP IS WIDER AND ROUGHER THAN THE SIDE. A road end is where the paving crew stopped: the
// gravel bed runs out past the last slab, so the pad is wider (ROAD_END_PAD_M vs ROAD_GRAVEL_PAD_M),
// the terrain fade longer and the break-up amplitude larger. The side numbers blend into the end
// numbers over the last ROAD_END_ZONE_M before the face (wEnd in the PS), so the side shoulder
// widens smoothly into the cap instead of stepping.
//
// WHERE THERE IS NO CAP: a terminal that meets another road end (a joint or a junction — the SDF
// union and the corner fillet shape those), a terminal sitting on another road's body (a T), a
// bridge deck (ends on its abutment), a tunnel and a building apron. Those terminals carry the
// "no cap" value, and the box distance collapses to the plain lateral one — bit-for-bit what it
// was before.
//
// BUDGET (longitudinal): PAD + FADE + NOISE = 1.2 + 1.6 + 0.55 = 3.35 <= ROAD_END_EXT_M = 4.0.
// BUDGET (lateral, inside the end zone): the same 3.35 <= ROAD_END_MARGIN_M = 4.5 — the strip's
// lateral overhang is widened from ROAD_RIBBON_MARGIN_M to this over the end zone, because the
// wider pad + fade would otherwise be clipped by the mesh edge (a hard line, the exact defect the
// cap exists to remove). BuildRibbonMeshes prints both budgets and the verdict ("END CAP: ... FITS").
static const float ROAD_END_PAD_M        = 1.2f;   // gravel pad past a dead-end face (side: ROAD_GRAVEL_PAD_M = 0.5)
static const float ROAD_END_FADE_M       = 1.6f;   // terrain fade past the end pad (side: ROAD_EDGE_FADE_M = 1.2)
static const float ROAD_END_NOISE_M      = 0.55f;  // edge break-up amplitude at the end (side: ROAD_EDGE_NOISE_M = 0.30)
static const float ROAD_END_ZONE_M       = 2.0f;   // side numbers blend into the end numbers over this much BEFORE the face
static const float ROAD_END_EXT_M        = 4.0f;   // strip geometry emitted past a dead-end face
static const float ROAD_END_MARGIN_M     = 4.5f;   // lateral overhang of the end zone + the cap
static const float ROAD_PATH_END_FADE_M  = 0.6f;   // footpath end fade (side: ROAD_PATH_EDGE_FADE_M = 0.35)
static const float ROAD_PATH_END_NOISE_M = 0.16f;  // footpath end break-up (side: 0.08)
static const float ROAD_PATH_END_EXT_M   = 1.5f;   // strip geometry past a footpath's dead end
// VERTEX-COLOUR ENCODING of the two longitudinal distances (R8G8B8A8_UNORM, read as input.color):
//     c = (RANGE - d) / (2 * RANGE),   d = RANGE - 2 * RANGE * c,   d clamped to [-RANGE, +RANGE]
// Chosen so that WHITE decodes to d = -RANGE = "deep inside, no cap": a mesh with no colour stream
// at all (the legacy grid, the BridgeSystem deck) reads back white from GetVertexColor() and is
// therefore untouched. 8 bits over 16 m = 6.3 cm per step at the vertices; the value is linear
// along the strip, so the face (d = 0) is exact at its station.
static const float ROAD_END_ENC_RANGE_M  = 8.0f;

// CONTINUATION JOINT ZONE (socrep 2026-09-26) — no junction fillet where two roads simply continue.
//
// THE DEFECT. The corner fillet (ROAD_JUNCTION_FILLET_M smooth union + ROAD_CORNER_FILLET_M clamp)
// grows the coverage wherever ANOTHER road is within k — which is right at a crossing (rounded
// corners) and wrong at an END-TO-END joint: two roads meeting face to face (a PANEL road drawn on
// from an ASPHALT one, a ground road leaving a bridge ramp, a merged same-type pair) have
// roadGap < k along both kerbs for ~2.5 m either side of the seam, so the smooth-min pushed the edge
// out by up to k/4 = 0.625 m and the union clamp let the other road's flat end-cap corner poke up to
// 0.8 m past the kerb — the "swelling" at every joint.
//
// THE FIX. BuildRibbonMeshes marks every station within ROAD_JOINT_ZONE_M of a CONTINUATION seam
// (exactly two road ends meeting, directions within 45 degrees of a straight run, no third road's
// body across the point; or the seam inside a merged ribbon) in the vertex colour's BLUE channel:
//     B = 1 - wSeam,   wSeam = saturate(1 - |arc distance to the seam| / ROAD_JOINT_ZONE_M)
// (PS name `wSeam` — `wJoint` is already the coverage-type joint weight in section 3d.)
// WHITE (no colour stream: legacy grid, BridgeSystem deck) decodes to wSeam = 0 = "no joint", so
// nothing else changes. The PS scales BOTH the smooth-union depth and the fillet clamp by
// (1 - smoothstep(0, 0.5, wSeam)): fully off within 2 m of the seam, back to normal at 4 m, i.e.
// past the k = 2.5 m where the fillet could act at all — so the transition itself is invisible.
static const float ROAD_JOINT_ZONE_M     = 4.0f;

// KERB-EDGE MODE (socrep 2026-10-07) — a road with SIDEWALKS ends on its kerb, not on a soft shoulder.
//
// The sidewalk is an opaque raised mesh (RoadSDFSystem::BuildRibbonMeshes, resources/data/transport/
// sidewalks.json) whose kerb face stands exactly on the ribbon's kerb line. The ribbon is a DECAL:
// no depth write, GREATER test with a positive slope-scaled bias (ROAD_DEPTH_*), so any of its
// pixels lying over the pavement's footprint wins the depth test once the slope bias outgrows the
// 15 cm kerb — at distance and grazing angles. Its normal edge reaches gravel pad + ground fade +
// break-up = ~2 m past the kerb, which is precisely the defect of the archived sidewalk.
// So such a ribbon carries kerbMode in its vertex colour ALPHA:
//     A = 1 - kerbMode      (255 = ordinary road, 0 = road with sidewalks)
// WHITE (no colour stream: legacy grid, BridgeSystem deck) decodes to kerbMode = 0, i.e. no change.
// With kerbMode = 1 the PS drops the gravel pad, the edge fade, the edge break-up and the junction
// fillet (a sidewalk corner is square at J1; a rounded asphalt corner would slide under it), and
// shifts the anti-aliasing ramp INSIDE the kerb (it ends at dOwn = 0 instead of straddling it), so
// not one painted pixel lies past the kerb line. The apron (another road's body under us) and the
// dead-end cap are untouched. The contact-AO band at the edge narrows to this gutter strip.
static const float ROAD_KERB_CONTACT_AO_M = 0.25f;

// Band period, in metres ACROSS the carriageway, of the black/white test pattern drawn by road
// debug mode 15 (UV_V1). It was the surface itself for one iteration, before the real material set
// replaced it; it survives as the fastest visual check on the LATERAL axis, because a coordinate
// defect shows up in a hard-edged band pattern long before it shows up in a noise texture.
//
// What it must look like: bands marching across the whole carriageway in ONE direction, no mirror
// line down the middle (the lateral is a SIGNED ramp — see section 3b of roadSDF_renderPS.hlsl),
// and a clean STEP at a junction rather than a smear.
static const float ROAD_TYPE_STRIPE_METERS = 0.8f;

// Lane width the bake normalised the surface parameterisation by: U1 = arcLength / perLaneWidth,
// and segment width = laneCount * this. MUST match RoadSDFSystem::Config::laneWidth — the lateral
// coordinate reconstructs the road's half-width from it, and the centreline of every road is
// seamless only while that reconstruction is EXACT.
static const float ROAD_LANE_WIDTH_M = 3.0f;

// =============================================================================
// COVERAGE JOINT FIELD (outputJoint / u2, SRV in road-type entry[7].normalIdx)
// R16_FLOAT -> R16G16B16A16_FLOAT (socrep 2026-09-08). Channels:
//   R  = SIGNED gap between the two nearest coverage TYPES, canonical order. Unchanged.
//   GB = (cos phi, sin phi) * roadWidth2 — the RUNNER-UP TYPE's OWN road frame, where
//        phi = 2*PI * arcLength2 / ROAD_JOINT_U_WRAP and roadWidth2 is that road's full
//        carriageway width in metres.
//   A  = lateral distance from that road's LEFT edge, in metres (0 .. roadWidth2).
//
// WHY THE SECOND SAMPLE EXISTS. The crossing surface used to be sampled at the OWN road's
// (V1, U1), merely re-tiled by the crossing type's tile size. At a crossroads the two frames
// are PERPENDICULAR, so concrete slabs / cobbles inside the joint band ran along the wrong
// street. The blend was continuous but the geometry it painted was wrong. Carrying the
// runner-up type's own frame in the joint field fixes that at the source.
//
// WHY THE LONGITUDINAL COORDINATE IS AN ANGLE AND NOT A LENGTH. Arc length is unbounded
// (kilometres) and fp16 has 11 mantissa bits: at U = 1024 m the quantum is 0.5 m, i.e. a
// staircase of ~1.6 % of a 32 m tile that bilinear turns into a per-texel breathing of the
// texture. Encoding the position on a CIRCLE keeps the stored numbers in [-w2, w2], where
// fp16 is exact to ~5e-4 relative => ~0.08 m of position over the whole wrap, and atan2 of a
// bilinearly interpolated circle point is continuous THROUGH the wrap (the chord shortens the
// radius, the angle does not jump). The radius is not wasted: it carries roadWidth2, which the
// PS needs to resolve "tile_meters_v = 0 = fit the road width" for the crossing surface.
//
// WHY THE PS SNAPS EVERY LONGITUDINAL TILE TO A DIVISOR OF THIS WRAP. The own surface reads a
// true arc length while the crossing one reads arc length MODULO the wrap. frac() of the two
// agrees only if the tile divides the wrap exactly; otherwise the phase drifts apart with
// distance along the road and the own/cross role swap at wHi = 0.5 stops being invisible.
// 1024 m is an exact multiple of the default 32 m asphalt tile, so the default tiling does not
// move at all; an arbitrary JSON tile shifts by well under 1 %.
// =============================================================================
static const float ROAD_JOINT_U_WRAP = 1024.0f;


// =============================================================================
// ROAD PSO DEPTH BIAS, in ULPs of the fragment's own depth. Shared with the C++ side so
// RoadSDFRenderer::Initialize and this header can never drift apart.
//
// Measured 2026-09-09 with a (since removed) per-fragment histogram: with the test bypassed the
// smallest margin anywhere on the network was 58752 ULP / 124 mm, i.e. the depth test removes no
// road pixel at all. Do not go hunting for road z-fighting again without new evidence.
// =============================================================================
static const int   ROAD_DEPTH_BIAS_UNITS = 16;
static const float ROAD_DEPTH_SLOPE_BIAS = 4.0f;

// =============================================================================
// Shader debug modes — stored in material.userdata.z (as a float cast from int).
// Set via RoadSDFSystem::SetShaderDebugMode(mode); GameUI cycles them with < Prev / Next >.
//
// TRIMMED TO THE WORKING SET on 2026-09-09. The surface layer spent three sessions under
// instrumentation — depth-margin views, joint-decision flip counters, a per-fragment histogram in
// a UAV, a depth-test bypass PSO, a discard-reason view. They answered their questions (the depth
// test is innocent; the dither was the type pair's argmin) and the answers are now in the code
// itself, so the apparatus is gone. What is left is the set that is useful while WORKING on the
// surface: one mode per INPUT the material has, the field the coverage is built from, and two
// views of the parameterisation.
//
// The ids are CONTIGUOUS (0..11). Nothing outside this header depends on the numbering: the
// PS compares against these names, GameUI cycles this list, and the texel-density checker lives
// far above at ROAD_DEBUG_CHECKER_BASE.
//
// EVERY MODE BELOW 12 IS DISPLAY-CALIBRATED (socrep 2026-09-09). A debug view that paints a number
// as a colour writes into the HDR scene target, which is then multiplied by Exposure (3.2 by
// default) and pushed through the ACES tone curve before it reaches the screen — so a roughness of
// 0.72 was arriving as a display value of ~0.94 and every surface map looked "bright and washed
// out". That is a property of the VIEW, not of the texture, and it made the views useless for the
// one question they exist to answer. DebugDisplay() in the PS now inverts the whole display chain
// (sRGB encode -> tone curve -> exposure) so what lands on screen is the sampled number itself:
// point a colour picker at the road in mode 9 and it reads the roughness. The exposure and the
// active tonemap travel in entry[7] +8 / +12 of the road-type buffer.
// =============================================================================
static const int ROAD_DEBUG_NONE         = 0;  // Normal PBR — what the road actually looks like
static const int ROAD_DEBUG_ALBEDO       = 1;  // Albedo only, unlit (lane markings included)
static const int ROAD_DEBUG_DISPLACEMENT = 2;  // Displacement (height) map only, greyscale
static const int ROAD_DEBUG_NORMAL       = 3;  // TANGENT-SPACE normal — the map itself, lilac = flat
static const int ROAD_DEBUG_SURFACE      = 4;  // Surface map raw: R = AO, G = roughness, B = metalness
static const int ROAD_DEBUG_SDF          = 5;  // Coverage field: GREEN edge, BLUE inside, RED outside
static const int ROAD_DEBUG_UV_LATERAL   = 6;  // Lateral axis as bands running ACROSS the carriageway
static const int ROAD_DEBUG_UV_TILE      = 7;  // The texture UV itself: R = frac(across), G = frac(along)
// --- the surface map, split into its three channels (socrep 2026-09-09) ---------------------
// Mode 4 shows all three at once as RGB, which is fine for "is a channel empty" and useless for
// "is this value right": a grey ramp can be read off the screen, a colour mixture cannot. These
// three are the same data one channel at a time, greyscale, display-calibrated.
static const int ROAD_DEBUG_AO           = 8;  // Surface .R — ambient occlusion, 1 = unoccluded
static const int ROAD_DEBUG_ROUGHNESS    = 9;  // Surface .G — roughness, after the material multiplier
static const int ROAD_DEBUG_METALNESS    = 10; // Surface .B — metalness; a road must read BLACK here
// --- the mesh itself -------------------------------------------------------------------------
// WIREFRAME is not a pixel-shader mode in the usual sense: it also re-points the chunk materials
// at a second PSO whose rasteriser fill mode is WIREFRAME (RoadSDFRenderer::SetWireframe). The PS
// still runs, and in this mode it skips the coverage discard and paints a flat unlit colour, so
// the OVERHANG triangles outside the carriageway — the ones carrying the fade and the apron — are
// drawn too. That is the point: the polygon budget is spent on geometry you cannot otherwise see.
// Density is one number, RoadSDFConfig::roadRibbonStepM (0 = follow the terrain cell size).
static const int ROAD_DEBUG_WIREFRAME    = 11; // Polygon mesh of the road ribbons
// --- the ribbon code stream, as the PS actually decodes it (socrep 2026-09-12) ----------------
// RIBBON CODE paints what section 1 of the PS decodes from the `atlas.x` vertex stream — the
// seniority code and the SDF slice — per PIXEL, BEFORE the coverage / height discard, opaque:
//   GREEN (lighter = higher type)  ground road          BLUE (lighter = higher slice)  bridge deck
//   YELLOW  building apron         CYAN  pedestrian path       RED  decodes to 0 (= "not a ribbon")
//   MAGENTA the interpolated value sits BETWEEN two integer codes — this pixel lies in a quad
//           whose two ends carry DIFFERENT codes. A vertex attribute is interpolated linearly
//           across the quad, and this word is CATEGORICAL: between a deck station (code + 32) and
//           a ground station (code) it sweeps through every code in between — codes 0 (not a
//           ribbon: legacy path, wrong slice, height discard), 7..31 (apron / footpath bands,
//           clamped types) — which is the stripe of garbage at every deck/road joint. NORM: no
//           magenta and no red anywhere; BuildRibbonMeshes splits a chain at every code change
//           into two coincident stations (DECK SEAMS log) precisely so no quad can straddle two.
//   ORANGE  overlay (socrep 2026-09-26): continuation-joint zone, where the junction fillet is
//           switched off (ROAD_JOINT_ZONE_M). NORM: around every end-to-end seam, never at a crossing.
static const int ROAD_DEBUG_RIBBON_CODE  = 12; // Decoded ribbon code / slice per pixel, mixed = magenta
// PLANNING SKETCH (socrep 2026-09-15). Not a diagnostic: the road painted as a flat, display-exact
// CATEGORY colour (socrepSketchHF.hlsli SKETCH_CAT_ROAD_RGB) with a hard AA kerb, no lighting, no
// fade / pad / apron, no fog. The planning sketch filter (sketchPostprocessCS) classifies pixels by
// hue, so this is how a built road tells the filter "I am a road" — it then draws kerb lines and
// keeps the paper bare inside. RoadSDFSystem::SetPlanningMode switches every chunk material here
// and back (the previous mode is restored), the same userdata.z path the debug modes use.
static const int ROAD_DEBUG_SKETCH       = 13;
// KERB EDGE (socrep 2026-10-07) — the sidewalk kerb-edge mode, per pixel, opaque, BEFORE the
// coverage discard (pixels the shader would throw away are not painted at all):
//   GREY   ordinary ribbon (soft shoulder: gravel pad + ground fade + break-up)
//   GREEN  kerb-edge ribbon (vertex colour A = 0: a road with sidewalks — the strip ends ON the kerb)
//   RED    a FULLY kerb-edge pixel PAST the kerb line that still has its own surface painted. That is
//          exactly what the old sidewalk lost to: a decal lapping onto the raised pavement, winning
//          the depth test through the slope bias with distance. NORM: no red anywhere.
static const int ROAD_DEBUG_KERB_EDGE    = 14;
static const int ROAD_DEBUG_LAST         = 14; // highest enumerated mode (UI / SetShaderDebugMode range)

// TEXEL-DENSITY CHECKER (Texel Density debug panel). userdata.z carries ONE int and all four
// userdata slots are already taken (SDF index / texScale / debug mode / road-type buffer), so
// the checker's second parameter — the cell size in texels — rides in the mode id itself:
//     mode = ROAD_DEBUG_CHECKER_BASE + cellTexels
// Anything at or above the base is the checker; the offset is the cell size. Kept far above the
// enumerated modes so the two can never collide.
static const int ROAD_DEBUG_CHECKER_BASE  = 1000;

// Per-road-type entry in the type buffer (material.userdata.w), in BYTES. 8 entries:
//   +0  albedoIdx | +4 normalIdx | +8 surfaceIdx | +12 displacementIdx   (bindless SRV, -1 = none)
//   +16 tileMetersU (float bits) — metres per texture repeat ALONG the road; 0 = square to V
//   +20 tileMetersV (float bits) — metres per repeat ACROSS the road;       0 = FIT the road width
//   +24 normalStrength     (float bits) — multiplier on the tangent normal's XY; 1 = the map as-is
//   +28 displacementScale  (float bits) — per-type multiplier on the global POM depth; 1 = as-is
// Entry [7] is NOT a road type. +0 carries the junction-blend (outputSDF2) SRV index, so the PS can
// read it in every shader mode without spending a userdata slot; +4 the coverage-joint
// (outputJoint) SRV; +8 / +12 are free (they briefly held a diagnostic UAV index; that instrument
// was removed). Its LAST TWO SLOTS carry the display chain instead of the material knobs:
//   [7] +24 = DISPLAY EXPOSURE (float bits) — GraphicsConfig "exposure", re-uploaded whenever it
//             changes. The debug views invert the display chain with it (see the debug-mode block);
//             nothing in the lit path reads it.
//   [7] +28 = ACTIVE TONEMAP (uint bits) — GraphicsConfig "tonemap" (0 Reinhard .. 4 ACES). The two
//             curves the debug views can invert exactly are 0 and 4; anything else falls back to
//             exposure-only compensation, which is still far closer than no compensation at all.
// MUST match socrep::roads::RoadSDFSystem::RoadTypeTexEntry (sizeof == this).
static const uint ROAD_TYPE_ENTRY_STRIDE = 32;

// Tonemap ids as GraphicsConfig enumerates them ("tonemap" combo, GraphicsConfig.cpp).
static const uint ROAD_TONEMAP_REINHARD = 0;
static const uint ROAD_TONEMAP_ACES     = 4;

// Road type constants — MUST match socrep::roads::RoadType (RoadSDFSystem.h)
//
// THE ORDER IS THE SURFACE RANKING, NOT A NAMING ACCIDENT. Dirt is the most junior surface and
// concrete the most senior, and the value itself is that rank, so this list must never be reordered
// or have a type inserted in the middle without moving everything that reads it:
//   * SURFACE OWNERSHIP — where two coverages overlap, the senior one is painted over the junior.
//     There is no longer a discard doing this: BuildRibbonMeshes emits the strips in rank order and
//     the later strip simply paints over the earlier one (the road PSO writes no depth).
//   * MATERIAL JOINT — the canonical (low, high) pair the bake publishes is sorted by this value.
//   * RIGHT OF WAY — the priority-to-the-right rules will read the same ranking, so a junction's
//     traffic behaviour and its looks stay derived from one number.
//
// IT IS ONLY HALF THE SENIORITY RANK (socrep 2026-09-10). The draw order is sorted by
//     rank = laneCount * ROAD_TYPE_COUNT + type
// i.e. WIDTH first and this ordering second, because width is the better proxy for "which of the
// two is the major road". Reason it had to change: every pedestrian pavement is CONCRETE with
// laneCount 1, which is the TOP of the list below — a 1 m footway outranked a six-lane highway and
// painted its apron over the carriageway at every kerb. At equal lane count this ordering decides,
// exactly as before. The full derivation is at the roadRank block in RoadSDFSystem::BuildRibbonMeshes.
// A BUILDING APRON ranks below every road regardless of the surface it copied: it is cosmetic yard
// asphalt, and a street crossing a yard is laid through it. The ribbon encodes that by carrying
// type+9 instead of type+1 in its seniority code.
static const uint ROAD_TYPE_DIRT        = 0;  // грунтовка
static const uint ROAD_TYPE_GRAVEL      = 1;  // гравийная
static const uint ROAD_TYPE_CRUSHED     = 2;  // щебёночная
static const uint ROAD_TYPE_PANEL       = 3;  // панельная (бетонные плиты)
static const uint ROAD_TYPE_COBBLESTONE = 4;  // мощёная камнем
static const uint ROAD_TYPE_ASPHALT     = 5;  // асфальтовая
static const uint ROAD_TYPE_CONCRETE    = 6;  // бетонная
static const uint ROAD_TYPE_COUNT       = 7;

// Road flags
static const uint ROAD_FLAG_ONE_WAY      = (1u << 0);
static const uint ROAD_FLAG_HAS_SIDEWALK = (1u << 1);
static const uint ROAD_FLAG_HAS_MARKING  = (1u << 2);
static const uint ROAD_FLAG_IS_MASTER    = (1u << 3);  // master lane → road SDF + UV reference
static const uint ROAD_FLAG_IS_TRAFFIC   = (1u << 4);  // traffic lane → lane marking SDF
// (socrep) Building apron: cosmetic asphalt under a building's road zone. Rasterised like any
// master lane, but the PS must know it is NOT a road — no lane markings and no kerb/pavement
// bands, otherwise a stretched stripe and a kerb ring would be painted across the yard (and the
// ring would cut straight through the point where the apron meets the street).
static const uint ROAD_FLAG_IS_APRON     = (1u << 11);

// =============================================================================
// GPU Structures
// =============================================================================

// Road segment data (96 bytes, 16-byte aligned)
// data4.w carries laneCount (1-6) for multi-lane road rendering
// data5.x carries the SDF height-band index (structLayer): the array slice this
// segment is rasterised into. 0 = ground; >0 = elevated band = round(clearance/bandSize).
struct RoadSegmentGPU
{
    float4 data0;  // xy = start XZ, zw = end XZ
    float4 data1;  // xy = control1 XZ, zw = control2 XZ
    float4 data2;  // x = width, y = curveStrength, z = roadType, w = flags
    float4 data3;  // x = startY, y = endY, z = ctrl1Y, w = ctrl2Y
    float4 data4;  // x = roadID, y = accumulatedLength, z = segmentLength, w = laneCount
    float4 data5;  // x = structBand (SDF array slice), yzw = reserved
};

// =============================================================================
// Push Constants (48 bytes max!)
// =============================================================================

struct RoadSDFPushConstants
{
    uint   resolution;        // 4  — texture resolution (square)
    float  resolution_rcp;    // 4  — 1.0 / resolution
    float2 worldOrigin;       // 8  — world-space XZ origin of chunk
    float2 worldScale;        // 8  — world-space XZ size of chunk
    uint   segmentCount;      // 4  — number of road segments
    // Dirty-region partial update: packed texel coords — (x & 0xFFFF) | (z << 16)
    uint   dirtyRectMin;      // 4  — min corner of dirty rect (texel space)
    uint   dirtyRectMax;      // 4  — max corner of dirty rect (texel space, inclusive)
    uint   nodeCount;         // 4  — junction node count (degree>=3) for the junction blend
};
// Total: 40 bytes (max 48)

#endif // SHADERINTEROP_ROADSDF_H

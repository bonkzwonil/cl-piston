;;;; render/shaders.lisp — GLSL for the solids (§5.1, §5.3).
;;;;
;;;; One program at M2.  The gas volumes of §5.4, the flame of §5.5 and
;;;; the arrows of §5.6 each get their own later; there is no point in a
;;;; material system before there is a second material that needs one.
;;;;
;;;; Two things here are worth reading rather than skimming: the clip
;;;; plane, which is what makes the section of §5.3 work at all, and the
;;;; treatment of back faces, which is what stops the section from looking
;;;; like a hole.

(in-package #:cl-piston)

(defparameter *solid-vertex-glsl* "#version 450 core
layout(location = 0) in vec3 a_pos;
layout(location = 1) in vec3 a_normal;

uniform mat4 u_model;
uniform mat4 u_viewproj;
uniform vec4 u_section;   // xyz = plane normal, w = offset.  Keep n·p <= w.

out vec3 v_world;
out vec3 v_normal;
out vec3 v_object;

void main() {
    vec4 world = u_model * vec4(a_pos, 1.0);
    v_world = world.xyz;
    // Object space as well as world space.  A marking painted on a part
    // has to turn *with* the part, which means it has to be a function of
    // where it is on the part rather than of where the part currently is.
    v_object = a_pos;
    // The model transforms are rigid — rotations and translations only
    // (see render/mesh.lisp), so the plain upper 3x3 carries normals
    // correctly and no inverse transpose is needed.  If a non-uniform
    // scale ever appears, this is the line that has to change.
    v_normal = mat3(u_model) * a_normal;

    // The section (5.3).  Everything on the far side of the plane is
    // discarded before rasterisation, so the cut costs nothing per pixel
    // and works on geometry the fragment shader never sees.
    gl_ClipDistance[0] = u_section.w - dot(u_section.xyz, world.xyz);

    gl_Position = u_viewproj * world;
}
")

(defparameter *solid-fragment-glsl* "#version 450 core
in vec3 v_world;
in vec3 v_normal;
in vec3 v_object;
out vec4 frag;

uniform vec3 u_eye;
uniform vec3 u_albedo;
uniform float u_rough;   // 0 mirror, 1 matte
uniform float u_metal;
uniform float u_cast;    // 0 machined, 1 sand-cast
uniform float u_freckle; // 0 for everything that is not a banana
uniform float u_mark;    // 0 plain, > 0 = timing marks on the rim
uniform sampler2D u_ao;
uniform vec2 u_viewport;
uniform float u_ao_on;

// Three lights, none of them physical.  A key from over the viewer's
// shoulder to read the form, a cool fill from the opposite side so the
// shadowed half is not black, and an environment term so metal has
// something to reflect -- which is what stops polished steel looking like
// grey plastic.
const vec3 KEY_DIR  = normalize(vec3( 0.45, 0.80,  0.60));
const vec3 FILL_DIR = normalize(vec3(-0.60, 0.15, -0.45));
const vec3 KEY_COL  = vec3(1.00, 0.97, 0.92);
const vec3 FILL_COL = vec3(0.30, 0.36, 0.48);

// The colour of cut material.  The one place the picture uses a
// convention rather than a physical quantity, and it earns the exception:
// hatching a section in a contrasting tone is how engineering drawings
// have distinguished a surface you could touch from a surface the cut
// made for two centuries, and in a cutaway most of what is visible is cut.
const vec3 CUT_TINT = vec3(0.86, 0.66, 0.42);

// ---- value noise, for the cast surfaces -----------------------------
float hash13(vec3 p) {
    p = fract(p * 0.3183099 + vec3(0.71, 0.113, 0.419));
    p *= 17.0;
    return fract(p.x * p.y * p.z * (p.x + p.y + p.z));
}
float vnoise(vec3 x) {
    vec3 i = floor(x), f = fract(x);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(mix(hash13(i + vec3(0,0,0)), hash13(i + vec3(1,0,0)), f.x),
                   mix(hash13(i + vec3(0,1,0)), hash13(i + vec3(1,1,0)), f.x), f.y),
               mix(mix(hash13(i + vec3(0,0,1)), hash13(i + vec3(1,0,1)), f.x),
                   mix(hash13(i + vec3(0,1,1)), hash13(i + vec3(1,1,1)), f.x), f.y),
               f.z);
}

// ---- the environment ------------------------------------------------
// A sky, a ground and a horizon.  Crude, and it is the difference between
// metal and grey paint: a mirror with nothing to reflect is a flat colour.
vec3 environment(vec3 r, float rough) {
    float up = r.y * 0.5 + 0.5;
    vec3 sky = mix(vec3(0.13, 0.16, 0.22), vec3(0.34, 0.42, 0.58), up);
    vec3 ground = vec3(0.07, 0.065, 0.060);
    vec3 c = mix(ground, sky, smoothstep(0.44, 0.56, up));
    // a bright band at the horizon, which is what a workshop actually
    // looks like to a shiny part and what makes a curved surface read
    float band = exp(-pow((up - 0.53) * 16.0, 2.0));
    c += vec3(0.30, 0.32, 0.36) * band;
    // rough surfaces see an average of all of it
    return mix(c, vec3(0.17, 0.19, 0.24), rough * rough);
}

// ---- GGX ------------------------------------------------------------
float d_ggx(float ndoth, float a) {
    float a2 = a * a;
    float d = ndoth * ndoth * (a2 - 1.0) + 1.0;
    return a2 / max(3.14159265 * d * d, 1e-7);
}
float g_smith(float ndotv, float ndotl, float a) {
    float k = (a + 1.0) * (a + 1.0) / 8.0;
    float gv = ndotv / (ndotv * (1.0 - k) + k);
    float gl = ndotl / (ndotl * (1.0 - k) + k);
    return gv * gl;
}

void main() {
    vec3 n = normalize(v_normal);
    vec3 view = normalize(u_eye - v_world);

    // ---- timing marks ---------------------------------------------
    //
    // A solid of revolution has no visual cue for rotation whatsoever, so
    // a spinning flywheel and a stationary one are the *same image* and the
    // instruction to watch the flywheel carry the engine down is one that
    // cannot be followed.  No shading model can tell them apart, because
    // there is nothing there to tell apart.  In object space, so the marks
    // turn with the part.
    vec3 albedo0 = u_albedo;
    float rough = u_rough;
    if (u_mark > 0.0) {
        float rr = length(v_object.xy) / max(u_mark, 1e-6);
        if (rr > 0.55) {
            float a = atan(v_object.y, v_object.x);
            float sector = floor((a + 3.14159265) / (6.2831853 / 12.0));
            albedo0 = mix(albedo0, albedo0 * 0.45, mod(sector, 2.0) * 0.85);
            if (sector == 0.0) albedo0 = mix(u_albedo, vec3(0.92, 0.72, 0.28), 0.80);
        }
    }

    // ---- freckles -------------------------------------------------
    //
    // Brown speckle for the scale reference, faded out by the same
    // footprint rule as the cast grain below and for the same reason: a
    // spot pattern finer than a pixel is not a spot pattern, it is
    // static.  Threshold rather than mixed, so they read as spots with
    // edges instead of as a stain.
    if (u_freckle > 0.0) {
        const float FRECKLE_FREQ = 520.0;
        float ffoot = max(max(fwidth(v_object.x), fwidth(v_object.y)),
                          fwidth(v_object.z));
        float ffade = clamp(1.0 - ffoot * FRECKLE_FREQ * 2.2, 0.0, 1.0);
        if (ffade > 0.001) {
            float sp = vnoise(v_object * FRECKLE_FREQ);
            // A high threshold on smooth value noise picks isolated peaks;
            // a low one picks whole connected regions, which is speckle
            // turning into camouflage.
            float spot = smoothstep(0.70, 0.80, sp) * ffade * u_freckle;
            albedo0 = mix(albedo0, vec3(0.26, 0.15, 0.06), spot * 0.85);
        }
    }

    // ---- surface finish -------------------------------------------
    //
    // On an engine the material is largely *where the finish is*: the same
    // alloy sand-cast, honed and machined looks like three things.  A cast
    // surface scatters because it is not flat, so the normal is perturbed
    // rather than the colour -- which is why a casting reads as a casting
    // from any angle and a tinted one only reads from the front.
    if (u_cast > 0.01) {
        // The frequency has to be tied to what a pixel covers, or the
        // grain aliases into salt and pepper — which is what the first
        // version did: 900 cycles per metre on a 40 mm part is far finer
        // than a pixel at any sensible zoom, so it sampled the noise at
        // random and the castings looked like dirt rather than like sand.
        //
        // fwidth gives the object-space footprint of a pixel, so the grain
        // fades out exactly when it stops being resolvable instead of
        // turning to static.
        const float FREQ = 320.0;
        float foot = max(max(fwidth(v_object.x), fwidth(v_object.y)),
                         fwidth(v_object.z));
        float fade = clamp(1.0 - foot * FREQ * 2.2, 0.0, 1.0);
        if (fade > 0.001) {
            vec3 q = v_object * FREQ;
            vec3 d = vec3(vnoise(q), vnoise(q + 31.4), vnoise(q + 71.7)) - 0.5;
            n = normalize(n + d * (0.19 * u_cast * fade));
            rough = clamp(rough + 0.10 * u_cast * fade
                          * (vnoise(q * 0.25) - 0.5), 0.04, 1.0);
        }
    }

    // A back face is only visible because the section plane removed what
    // was in front of it: what you are looking at is the inside of the far
    // wall, which is the cut.
    n *= gl_FrontFacing ? 1.0 : -1.0;
    vec3 albedo = gl_FrontFacing ? albedo0 : mix(albedo0, CUT_TINT, 0.80);
    float metal = gl_FrontFacing ? u_metal : 0.0;
    if (!gl_FrontFacing) rough = 0.85;   // a fresh cut is matte, not polished

    float a = max(rough * rough, 0.002);
    float ndotv = max(dot(n, view), 1e-4);
    float ndotl = max(dot(n, KEY_DIR), 0.0);
    vec3 h = normalize(KEY_DIR + view);
    float ndoth = max(dot(n, h), 0.0);
    float vdoth = max(dot(view, h), 0.0);

    // F0 is the albedo for a metal and a few per cent for anything else.
    vec3 f0 = mix(vec3(0.04), albedo, metal);
    vec3 fres = f0 + (1.0 - f0) * pow(1.0 - vdoth, 5.0);
    vec3 spec = d_ggx(ndoth, a) * g_smith(ndotv, ndotl, a) * fres
              / max(4.0 * ndotv * ndotl, 1e-4) * ndotl;

    // Metals have no diffuse — which is most of why the crank stopped
    // looking like painted plastic — except that a *rough* metal does
    // scatter, by bouncing between its own microfacets.  A pure
    // single-scatter model makes a sand casting nearly black, which is not
    // what a crankcase looks like.  Keeping a share of the diffuse in
    // proportion to roughness is the usual cheap stand-in for that
    // multiple scattering.
    vec3 kd = (1.0 - fres) * (1.0 - metal * (1.0 - 0.42 * rough));
    vec3 diff = albedo * kd
              * (0.10 + 1.00 * ndotl + FILL_COL * max(dot(n, FILL_DIR), 0.0) * 0.60);

    vec3 refl = reflect(-view, n);
    vec3 envf = f0 + (1.0 - f0) * pow(1.0 - ndotv, 5.0) * (1.0 - rough);
    vec3 env = environment(refl, rough) * envf * mix(0.35, 1.0, metal)
             + environment(n, 1.0) * albedo * kd * 0.55;

    // Ambient occlusion multiplies the *ambient* terms only — the diffuse
    // fill and the environment.  Not the key light and not the specular:
    // a crevice is dark because less of the sky reaches it, not because
    // the lamp pointed at it stopped working.
    float ao = 1.0;
    if (u_ao_on > 0.5) {
        // Four bilinear taps at the corners of this pixel: the occlusion
        // pass dithers its sample directions over a 2x2 grid, and this is
        // the average that undoes it.  Cheaper than a separate blur pass
        // and it needs no second buffer.
        vec2 uv = gl_FragCoord.xy / u_viewport;
        vec2 t = 0.5 / u_viewport;
        ao = 0.25 * (texture(u_ao, uv + vec2(-t.x, -t.y)).r
                   + texture(u_ao, uv + vec2( t.x, -t.y)).r
                   + texture(u_ao, uv + vec2(-t.x,  t.y)).r
                   + texture(u_ao, uv + vec2( t.x,  t.y)).r);
    }

    vec3 c = diff * mix(1.0, ao, 0.85) + spec * KEY_COL + env * ao;

    // A gentle filmic knee.  The denominator sets where the roll-off
    // starts; keeping it high leaves the midtones where the form is
    // legible instead of compressing a scene of light grey metal toward
    // white.
    c = c / (c + vec3(1.60));
    c = pow(c, vec3(1.0 / 2.2));
    frag = vec4(c, 1.0);
}
")

(defparameter *background-vertex-glsl* "#version 450 core
out vec2 v_uv;
void main() {
    vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
    v_uv = p;
    gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
}
")

(defparameter *background-fragment-glsl* "#version 450 core
in vec2 v_uv;
out vec4 frag;
// A vertical gradient, dark enough that a rim light reads against it and
// not so dark that the crankcase disappears into it.
void main() {
    vec3 c = mix(vec3(0.030, 0.033, 0.040), vec3(0.075, 0.082, 0.098), v_uv.y);
    frag = vec4(c, 1.0);
}
")

;;; --------------------------------------------------------------------
;;; The gas (§5.4)
;;; --------------------------------------------------------------------
;;;
;;; Drawn on the section plane, which is where it can be seen.  The field
;;; is two-dimensional and lives in z = 0 — the same plane §5.3 cuts on —
;;; so the natural way to show it is to paint it onto the cut, blended
;;; over the metal behind.
;;;
;;; That is a section, not a volume render, and §5.4 records the
;;; difference.  With the engine whole there is nothing to see through and
;;; the gas is not drawn at all.

(defparameter *gas-vertex-glsl* "#version 450 core
layout(location = 0) in vec2 a_pos;      // world x, y on the section plane
uniform mat4 u_viewproj;
uniform vec4 u_bounds;                   // x0 y0 x1 y1 of the field
uniform float u_z;
out vec2 v_uv;
out vec3 v_world;
void main() {
    v_uv = (a_pos - u_bounds.xy) / (u_bounds.zw - u_bounds.xy);
    v_world = vec3(a_pos, u_z);
    gl_Position = u_viewproj * vec4(v_world, 1.0);
}
")

(defparameter *gas-fragment-glsl* "#version 450 core
in vec2 v_uv;
in vec3 v_world;
out vec4 frag;

uniform sampler2D u_field;   // r: fresh, g: burned, b: temperature, a: region
uniform float u_peak;        // heaviest cell in the engine
uniform float u_duct_peak;   // heaviest cell in the exhaust duct
uniform vec2 u_plug;         // where the electrode is, world x/y
uniform float u_flame;       // kernel radius, metres.  0 when not burning.

void main() {
    vec4 c = texture(u_field, v_uv);
    float fresh = c.r, burned = c.g, temp = c.b, region = c.a;
    if (region < 0.5) discard;               // metal, or outside the engine

    // The crankcase is drawn far more faintly than the cylinder, and that
    // is honesty rather than art direction.  A 0D crankcase has exactly
    // one composition and one temperature: there is no structure in it to
    // show, and drawing it at full strength both invents detail the model
    // does not have and hides the mechanism, which is the thing actually
    // worth looking at down there.
    // 1 cylinder, 2 crankcase, 3 the exhaust duct.  The duct is drawn at
    // full strength — it is the charge visibly leaving, which is the whole
    // reason it exists — and the crankcase faintly.
    float region_alpha = (region > 2.5) ? 1.0 : ((region > 1.5) ? 0.22 : 1.0);

    float total = fresh + burned;
    if (total <= 0.0) discard;
    float frac = burned / max(total, 1e-30);  // 0 fresh, 1 burned

    // §5.4's palette, and it is doing work rather than decoration.  Fresh
    // charge cool and faintly blue; burned products hot orange fading down
    // to soot as they cool.  The two have to be separable at a glance,
    // because the entire point of the picture is watching one push the
    // other out -- and watching some of the first leave with it.
    vec3 cool = vec3(0.36, 0.62, 0.92);
    float heat = clamp((temp - 500.0) / 1800.0, 0.0, 1.0);
    vec3 hot = mix(vec3(0.30, 0.26, 0.24),    // cooled products, soot
                   vec3(1.00, 0.52, 0.12),    // hot products
                   heat);
    vec3 col = mix(cool, hot, frac);

    // Opacity from density.  Square-rooted: a linear ramp against a peak
    // that changes by two orders of magnitude across a cycle leaves the
    // scavenging period nearly invisible, which is the period worth
    // seeing.
    // The duct is normalised against *itself*, not against the cylinder.
    //
    // It holds perhaps two per cent of what the cylinder does, so scaled
    // on the same axis it is invisible — and being invisible is exactly
    // the complaint that put it there.  Its own scale is the honest one:
    // what is in the duct has left the engine, it is no longer part of the
    // cylinder's story, and how much of it there is relative to the
    // charge still being compressed is not a comparison anyone is making.
    float peak = (region > 2.5) ? u_duct_peak : u_peak;
    float a = sqrt(clamp(total / max(peak, 1e-30), 0.0, 1.0))
             * 0.90 * region_alpha;

    // The flame (§5.5), added rather than mixed: it is a light source.
    if (u_flame > 0.0) {
        float d = length(v_world.xy - u_plug);
        float f = 1.0 - smoothstep(0.65 * u_flame, 1.05 * u_flame, d);
        col += vec3(1.00, 0.72, 0.34) * f * 1.6;
        a = max(a, f * 0.92);
    }

    frag = vec4(col, a);
}
")

;;; --------------------------------------------------------------------
;;; Ambient occlusion (§5.9)
;;; --------------------------------------------------------------------
;;;
;;; The largest single legibility win available on a machine of nested
;;; cylinders, and the reason M4.1 waited for M4: it interacts directly
;;; with a glowing chamber.
;;;
;;; Depth-only.  Normals are not written to a buffer and not reconstructed
;;; from derivatives either — the estimate below compares linearised
;;; depths in a screen-space disc, which is the cheapest thing that finds
;;; the places this scene actually needs darkening: the roots of the fins,
;;; the gap where the barrel meets the case, and the inside corners of the
;;; section.  A hemisphere-sampled, normal-oriented kernel would be more
;;; correct and would need a G-buffer to be correct *about*.

(defparameter *depth-vertex-glsl* "#version 450 core
layout(location = 0) in vec3 a_pos;
uniform mat4 u_model;
uniform mat4 u_viewproj;
uniform vec4 u_section;
void main() {
    vec4 world = u_model * vec4(a_pos, 1.0);
    gl_ClipDistance[0] = u_section.w - dot(u_section.xyz, world.xyz);
    gl_Position = u_viewproj * world;
}
")

(defparameter *depth-fragment-glsl* "#version 450 core
void main() { }
")

(defparameter *ao-vertex-glsl* "#version 450 core
out vec2 v_uv;
void main() {
    vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
    v_uv = p;
    gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
}
")

(defparameter *ao-fragment-glsl* "#version 450 core
in vec2 v_uv;
out float frag;

uniform sampler2D u_depth;
uniform vec2 u_viewport;
uniform float u_near;
uniform float u_far;
uniform float u_proj;      // 1/tan(fovy/2), the projection's y scale
uniform float u_radius;    // world metres

float linear_depth(float d) {
    float z = d * 2.0 - 1.0;                       // back to NDC
    return (2.0 * u_near * u_far) / (u_far + u_near - z * (u_far - u_near));
}

void main() {
    float d0 = texture(u_depth, v_uv).r;
    if (d0 >= 0.9999) { frag = 1.0; return; }      // nothing drawn here
    float z0 = linear_depth(d0);

    // The sampling disc shrinks with distance, so the occlusion radius is
    // roughly constant in *world* terms rather than in pixels — otherwise
    // the effect strengthens as the camera pulls back, which reads as the
    // engine getting dirtier the further away you stand.
    float px = (u_radius / z0) * u_proj * u_viewport.y * 0.5;
    px = clamp(px, 2.0, 96.0);

    // Samples are taken in *opposite pairs*, which is the whole trick.
    // A single depth tap cannot tell a crevice from a slope: on any
    // surface tilted away from the camera roughly half the neighbourhood
    // is nearer than the centre, and a one-sided test reads that as
    // occlusion and washes every flat face grey.  A pair does not have
    // that problem — on a plane one neighbour is nearer by as much as the
    // other is farther, so the pair cancels, and only when *both* sides
    // come towards the camera is the pixel genuinely sitting in a valley.
    // This is what a normal-oriented hemisphere kernel buys with a
    // G-buffer, bought here with a second texture fetch instead.
    // Eight directions on their own streak: every pixel samples the same
    // eight angles, so the pattern is coherent across a whole surface and
    // shows up as spokes.  Rotating the set by one of four angles on a
    // 2x2 pixel grid turns the spokes into a dither that a 2x2 average at
    // sampling time removes completely — which is why the main shader
    // reads this texture with four bilinear taps rather than one.
    const int PAIRS = 8;
    const float PI = 3.14159265;
    ivec2 cell = ivec2(gl_FragCoord.xy) & 1;
    float rot = float(cell.x + 2 * cell.y) * PI / (4.0 * float(PAIRS));

    float occ = 0.0;
    for (int i = 0; i < PAIRS; ++i) {
        float a = float(i) * PI / float(PAIRS) + rot;
        // Radius decoupled from direction order, so the sample set is a
        // spiral rather than eight spokes of increasing length.
        float r = sqrt((mod(float(i) * 5.0, float(PAIRS)) + 0.5)
                       / float(PAIRS));
        vec2 off = vec2(cos(a), sin(a)) * r * px / u_viewport;

        float da = texture(u_depth, v_uv + off).r;
        float db = texture(u_depth, v_uv - off).r;
        // A tap that hits the background is not an occluder, and treating
        // it as absent rather than skipping it is what keeps silhouettes
        // from acquiring a bright halo.
        float za = (da >= 0.9999) ? -1e9 : z0 - linear_depth(da);
        float zb = (db >= 0.9999) ? -1e9 : z0 - linear_depth(db);

        if (za > 0.0002 && zb > 0.0002) {
            // Depth of the valley, in radii: rises to full occlusion at
            // one radius, then falls back to nothing by two, because
            // something that far in front is a separate object in front
            // of this one, not a crease in it.
            float t = min(za, zb) / u_radius;
            occ += clamp(t * 2.0, 0.0, 1.0) * (1.0 - smoothstep(1.0, 2.0, t));
        }
    }
    frag = clamp(1.0 - occ / float(PAIRS) * 1.15, 0.0, 1.0);
}
")

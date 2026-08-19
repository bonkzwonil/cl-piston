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
uniform float u_gloss;
uniform float u_mark;   // 0 = plain, > 0 = timing marks on the rim

// Three lights, and none of them is physical.  A key from over the
// viewer's shoulder to read the form, a cool fill from the opposite side
// so the shadowed half is not black, and a rim from behind to separate
// one grey part from the grey part behind it -- which is the whole
// problem with drawing a machine that is entirely made of one material.
const vec3 KEY_DIR  = normalize(vec3( 0.45, 0.80,  0.60));
const vec3 FILL_DIR = normalize(vec3(-0.60, 0.15, -0.45));
const vec3 KEY_COL  = vec3(1.00, 0.97, 0.92);
const vec3 FILL_COL = vec3(0.30, 0.36, 0.48);

// The colour of cut material.  This is the one place the picture uses a
// convention rather than a physical quantity, and it is worth the
// exception: hatching a section in a contrasting tone is how engineering
// drawings have distinguished \"surface you could touch\" from \"surface
// the cut made\" for two centuries, and the eye reads it instantly.
//
// It also solves a problem that only appears once a section exists. In a
// cutaway most of what is visible is cut, so shading cut material as
// pale metal — which is what it looks like in life — turns the whole
// frame into one bright mass with the outside indistinguishable from the
// inside. A warm cut against cool castings separates them at a glance.
const vec3 CUT_TINT = vec3(0.86, 0.66, 0.42);

void main() {
    vec3 n = normalize(v_normal);
    vec3 view = normalize(u_eye - v_world);

    // A back face is only visible because the section plane removed what
    // was in front of it, so what you are looking at is the inside of the
    // far wall -- the cut.  Flipping the normal makes it shade as a
    // surface rather than as an unlit hole, and lightening the albedo
    // reads as freshly machined metal against the cast outside.
    //
    // This is not a true section cap: a cap would be flat, in the plane,
    // and would need a stencil pass over closed geometry to find where
    // the solid is.  This is the inside of the far half of the part, and
    // for nested cylinders -- a bore, a piston, a skirt -- it is very
    // nearly the same picture for a fraction of the machinery.  5.3
    // records the difference.
    // ---- timing marks --------------------------------------------
    //
    // A solid of revolution has no visual cue for rotation whatsoever.
    // The flywheel and the crank web are both perfectly axisymmetric, so
    // a spinning one and a stationary one are the *same image*, so the
    // instruction to watch the flywheel carry the engine down is one that
    // cannot be followed.  This is not a shortcoming of the lighting: no
    // shading model can tell them apart, because there is nothing there to
    // tell apart.
    //
    // So the rim is marked.  Like the warm cut tint of 5.3 this is a
    // declared convention rather than a physical quantity -- but it is a
    // mild one, because a real flywheel magneto carries timing marks for
    // exactly the same reason: somebody needed to see where it was.
    //
    // In object space, so the marks turn with the part.  Anything else
    // would paint them onto the world and leave the wheel looking still.
    vec3 albedo0 = u_albedo;
    if (u_mark > 0.0) {
        float r = length(v_object.xy);
        float rr = r / max(u_mark, 1e-6);          // 1.0 at the rim
        if (rr > 0.55) {
            float a = atan(v_object.y, v_object.x);
            float sector = floor((a + 3.14159265) / (6.2831853 / 12.0));
            float band = mod(sector, 2.0);
            albedo0 = mix(albedo0, albedo0 * 0.45, band * 0.85);
            // one sector brighter than the rest: a single mark reads as a
            // *position*, where a checker alone reads only as motion
            if (sector == 0.0) albedo0 = mix(u_albedo, vec3(0.92, 0.72, 0.28), 0.80);
        }
    }

    float facing = gl_FrontFacing ? 1.0 : -1.0;
    n *= facing;
    vec3 albedo = gl_FrontFacing ? albedo0 : mix(albedo0, CUT_TINT, 0.80);
    float gloss = gl_FrontFacing ? u_gloss : 0.10;

    float key = max(dot(n, KEY_DIR), 0.0);
    float fill = max(dot(n, FILL_DIR), 0.0);

    // Blinn-Phong: the half vector, not the reflection vector.  Cheaper,
    // and better behaved at grazing angles, which a cylinder has rather a
    // lot of.
    vec3 h = normalize(KEY_DIR + view);
    float spec = pow(max(dot(n, h), 0.0), mix(12.0, 90.0, gloss)) * gloss;

    // Fresnel-ish rim.  On a scene of grey cylinders in front of other
    // grey cylinders this does more for legibility than the key light.
    float rim = pow(1.0 - max(dot(n, view), 0.0), 3.0) * 0.35;

    vec3 c = albedo * (0.055 + 1.00 * key)
           + albedo * FILL_COL * fill * 0.60
           + KEY_COL * spec
           + vec3(0.55, 0.65, 0.85) * rim;

    // A gentle filmic knee, so a specular highlight rolls off instead of
    // clipping to a flat white patch.  The denominator sets where the
    // roll-off starts; 1.6 keeps the midtones where the form is legible
    // instead of compressing everything toward white, which is what a
    // scene made entirely of light grey metal will otherwise do.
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

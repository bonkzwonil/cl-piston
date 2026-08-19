;;;; fluid-glsl.lisp — the compute shaders of §6.1.
;;;;
;;;; Stable Fluids on a fixed Eulerian grid: semi-Lagrangian advection,
;;;; which is unconditionally stable at any step size, followed by a
;;;; pressure projection that makes the field divergence-free.  Each stage
;;;; below is one dispatch over the whole grid.
;;;;
;;;; **The grid is staggered — a MAC grid — and it has to be.**  The first
;;;; version of this file put all three velocity components at the cell
;;;; centre, which is simpler and is wrong in a way that a picture will
;;;; not show you.  With velocity collocated, the natural divergence and
;;;; gradient are both central differences over 2h, so the operator the
;;;; projection actually applies is div(grad p) = (p[i+2] - 2p[i] +
;;;; p[i-2]) / (2h)^2 — a Laplacian on a grid of every *other* cell, whose
;;;; odd and even cells are completely decoupled.  Solving the compact
;;;; six-neighbour Laplacian in the Jacobi sweeps, as everyone does,
;;;; therefore solves a different equation from the one being corrected,
;;;; and subtracting that pressure does not remove the divergence.  It was
;;;; measurable: the residual sat at the same value for twenty Jacobi
;;;; iterations and for five hundred, which is the signature of a solver
;;;; converging perfectly well to the answer to the wrong question.
;;;;
;;;; The staggering fixes it by construction.  Each velocity component
;;;; lives on the face it crosses: `u.x` at (i-1/2, j, k), `u.y` at
;;;; (i, j-1/2, k), `u.z` at (i, j, k-1/2), pressure at the centre.  Then
;;;; divergence is a *forward* difference of faces, the pressure gradient
;;;; on a face is a *backward* difference of centres, and their
;;;; composition is exactly the compact Laplacian the Jacobi sweeps
;;;; solve.  Consistent operators, and a residual that falls when you
;;;; iterate.
;;;;
;;;; All three components still share one RGBA texture and one index.
;;;; Nothing says a MAC grid needs three allocations — it needs three
;;;; different *interpretations of the same index*, which is what
;;;; SAMPLE_VEL below is for and what every kernel here is careful about.
;;;;
;;;; Reading order: every kernel takes the previous field as a sampler3D
;;;; (so it can be interpolated) and writes the next as an image3D (so it
;;;; can be written at all).  That is why every field is a ping-pong pair.

(in-package #:cl-piston)

(defparameter *fluid-preamble* "#version 450 core
layout(local_size_x = 8, local_size_y = 8, local_size_z = 4) in;

uniform ivec3 u_size;      // cells
uniform float u_h;         // cell size, metres
uniform float u_dt;        // seconds

// 0 where there is air, 1 inside the engine's own castings (§6.2).
layout(binding = 7) uniform sampler3D u_solid;

bool outside(ivec3 p) { return any(lessThan(p, ivec3(0))) ||
                               any(greaterThanEqual(p, u_size)); }

// Cell centre in texture coordinates.  The half-cell is not a detail:
// without it every sample lands on a corner and the interpolation is
// shifted by half a cell in each direction, which shows up as a plume
// that drifts diagonally for no reason anybody can see.
vec3 uvw(vec3 cell) { return (cell + 0.5) / vec3(u_size); }

float solid_at(ivec3 p) {
    if (outside(p)) return 0.0;         // domain edges are open, not walls
    return texture(u_solid, uvw(vec3(p))).r;
}
bool is_solid(ivec3 p) { return solid_at(p) > 0.5; }

// --- the staggered grid ---------------------------------------------
//
// CELL coordinates are in cell-centre units: the centre of cell (i,j,k)
// is at cell = (i,j,k).  The velocity component stored at index p is not
// there — u.x[p] is the face at (p.x - 1/2, p.y, p.z), and likewise for
// the others.  So reading u.x *at* a cell coordinate c means sampling the
// texture at index c.x + 1/2, and forgetting that half is the difference
// between a solver and a plume that drifts diagonally.
vec3 sample_vel(sampler3D vel, vec3 cell) {
    return vec3(texture(vel, uvw(vec3(cell.x + 0.5, cell.y, cell.z))).x,
                texture(vel, uvw(vec3(cell.x, cell.y + 0.5, cell.z))).y,
                texture(vel, uvw(vec3(cell.x, cell.y, cell.z + 0.5))).z);
}

// The cell coordinate at which the component C of index P lives.
vec3 face_of(ivec3 p, int c) {
    vec3 f = vec3(p);
    f[c] -= 0.5;
    return f;
}
")

;;; --------------------------------------------------------------------
;;; Advection
;;; --------------------------------------------------------------------
;;;
;;; Trace backwards from each cell centre along the velocity field and
;;; read what was there.  Unconditionally stable because the value written
;;; is always a value that already existed somewhere — nothing is
;;; extrapolated, so nothing can grow.
;;;
;;; The price is dissipation: the trilinear read averages four to eight
;;; neighbours every step, which is a low-pass filter applied once per
;;; frame forever.  That is what eats the small-scale curl smoke is made
;;; of, and it is why §6.1 also asks for MacCormack and vorticity
;;; confinement.  This kernel does the plain step; U_MACC turns it into
;;; the forward half of the corrected one.

(defparameter *fluid-advect-glsl*
  "layout(binding = 0) uniform sampler3D u_vel;
layout(binding = 1) uniform sampler3D u_src;
layout(binding = 0, @FORMAT@) uniform writeonly image3D dst;
uniform float u_dissipate;
uniform int u_staggered;     // 1 = SRC is a velocity field

void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (outside(p)) return;
    if (is_solid(p)) { imageStore(dst, p, vec4(0.0)); return; }

    if (u_staggered == 1) {
        // Each component is traced from the face it lives on, with the
        // whole velocity vector interpolated *to that face* to do it.
        vec4 out_v = vec4(0.0);
        for (int c = 0; c < 3; ++c) {
            vec3 at = face_of(p, c);
            vec3 v = sample_vel(u_vel, at);
            vec3 back = at - u_dt * v / u_h;
            back = clamp(back, vec3(-0.5), vec3(u_size) - 0.5);
            // and read back the same component, from its own lattice
            vec3 idx = back; idx[c] += 0.5;
            out_v[c] = texture(u_src, uvw(idx))[c];
        }
        imageStore(dst, p, out_v * u_dissipate);
    } else {
        // A carried scalar lives at the centre, so the velocity has to be
        // interpolated to the centre from the six faces around it.
        vec3 cell = vec3(p);
        vec3 v = sample_vel(u_vel, cell);
        vec3 back = clamp(cell - u_dt * v / u_h, vec3(0.0), vec3(u_size) - 1.0);
        imageStore(dst, p, texture(u_src, uvw(back)) * u_dissipate);
    }
}
")

(defparameter *fluid-maccormack-glsl*
  "layout(binding = 0) uniform sampler3D u_vel;
layout(binding = 1) uniform sampler3D u_src;      // field before advection
layout(binding = 2) uniform sampler3D u_fwd;      // advected forward
layout(binding = 3) uniform sampler3D u_back;     // and back again
layout(binding = 0, @FORMAT@) uniform writeonly image3D dst;
uniform float u_dissipate;

void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (outside(p)) return;
    if (is_solid(p)) { imageStore(dst, p, vec4(0.0)); return; }

    vec4 phi_n   = texture(u_src,  uvw(vec3(p)));
    vec4 phi_fwd = texture(u_fwd,  uvw(vec3(p)));
    vec4 phi_bak = texture(u_back, uvw(vec3(p)));
    vec4 corrected = phi_fwd + 0.5 * (phi_n - phi_bak);

    // The bound: the eight cells the backward trace sampled.  Only
    // carried scalars reach this kernel — velocity is advected without
    // the correction — so the centre interpretation is the right one.
    vec3 cell = vec3(p);
    vec3 v = sample_vel(u_vel, cell);
    vec3 back = clamp(cell - u_dt * v / u_h, vec3(0.0), vec3(u_size) - 1.0);
    ivec3 b0 = ivec3(floor(back));
    vec4 lo = vec4( 1e30), hi = vec4(-1e30);
    for (int k = 0; k <= 1; ++k)
    for (int j = 0; j <= 1; ++j)
    for (int i = 0; i <= 1; ++i) {
        ivec3 q = clamp(b0 + ivec3(i, j, k), ivec3(0), u_size - 1);
        vec4 s = texelFetch(u_src, q, 0);
        lo = min(lo, s); hi = max(hi, s);
    }
    imageStore(dst, p, clamp(corrected, lo, hi) * u_dissipate);
}
")

;;; --------------------------------------------------------------------
;;; Buoyancy and vorticity confinement
;;; --------------------------------------------------------------------
;;;
;;;   f_buoy = ( beta*(T - T_ambient) - alpha*rho_s ) * yhat
;;;
;;; Hot gas up, soot loading down — §6.3's "it rises harder when it is
;;; hotter", and the reason a labouring engine has a lazier plume than one
;;; on song without anything saying so.
;;;
;;; Vorticity confinement (Fedkiw et al. 2001) is the other half.
;;; Advection damped the curl; this finds where curl is still
;;; concentrated, and pushes along the gradient of its magnitude to feed
;;; those spots back up.  It is an admitted cheat — it adds energy the
;;; equations did not put there — but it restores structure at the scale
;;; the grid can just barely hold, which is exactly the scale that makes
;;; smoke read as smoke rather than as grey mush.

(defparameter *fluid-forces-glsl*
  "layout(binding = 0) uniform sampler3D u_vel;
layout(binding = 1) uniform sampler3D u_dens;
layout(binding = 2) uniform sampler3D u_temp;
layout(binding = 0, rgba16f) uniform writeonly image3D dst;
uniform float u_ambient;     // K
uniform float u_buoy;        // beta,  m/s^2 per K
uniform float u_weight;      // alpha, m/s^2 per unit density
uniform float u_confine;     // epsilon, dimensionless

float scalar_at(sampler3D s, ivec3 p) {
    if (outside(p)) return 0.0;
    return texture(s, uvw(vec3(p))).r;
}

vec3 curl_at(ivec3 p) {
    // Curl of the interpolated field at the cell centre.  Cheap and good
    // enough: confinement is an admitted cheat already, and what it needs
    // is to know where curl is *concentrated*, not its exact value.
    float s = 0.5 / u_h;
    vec3 xp = sample_vel(u_vel, vec3(p + ivec3(1,0,0)));
    vec3 xm = sample_vel(u_vel, vec3(p - ivec3(1,0,0)));
    vec3 yp = sample_vel(u_vel, vec3(p + ivec3(0,1,0)));
    vec3 ym = sample_vel(u_vel, vec3(p - ivec3(0,1,0)));
    vec3 zp = sample_vel(u_vel, vec3(p + ivec3(0,0,1)));
    vec3 zm = sample_vel(u_vel, vec3(p - ivec3(0,0,1)));
    return vec3((yp.z - ym.z) - (zp.y - zm.y),
                (zp.x - zm.x) - (xp.z - xm.z),
                (xp.y - xm.y) - (yp.x - ym.x)) * s;
}

void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (outside(p)) return;
    if (is_solid(p)) { imageStore(dst, p, vec4(0.0)); return; }

    vec3 v = vec3(texture(u_vel, uvw(vec3(p))).xyz);

    // Buoyancy acts on u.y, which lives at (i, j-1/2, k) — between this
    // cell and the one below.  So the temperature and density driving it
    // are the average of those two, not this cell's.
    ivec3 below = p - ivec3(0,1,0);
    float t = 0.5 * (scalar_at(u_temp, p) +
                     (outside(below) ? u_ambient : scalar_at(u_temp, below)));
    float d = 0.5 * (scalar_at(u_dens, p) + scalar_at(u_dens, below));
    if (!outside(below) && !is_solid(below))
        v.y += u_dt * (u_buoy * (t - u_ambient) - u_weight * d);

    if (u_confine > 0.0) {
        // eta = grad |curl|, normalised; f = eps * h * (eta x curl).
        // Evaluated at the centre and applied to the faces stored at this
        // index — a half-cell approximation in a term that is already an
        // approximation, and not worth three more curl evaluations.
        float s = 0.5 / u_h;
        float gx = length(curl_at(p + ivec3(1,0,0))) - length(curl_at(p - ivec3(1,0,0)));
        float gy = length(curl_at(p + ivec3(0,1,0))) - length(curl_at(p - ivec3(0,1,0)));
        float gz = length(curl_at(p + ivec3(0,0,1))) - length(curl_at(p - ivec3(0,0,1)));
        vec3 eta = vec3(gx, gy, gz) * s;
        float m = length(eta);
        if (m > 1e-8)
            v += u_dt * u_confine * u_h * cross(eta / m, curl_at(p));
    }
    imageStore(dst, p, vec4(v, 0.0));
}
")

;;; --------------------------------------------------------------------
;;; Projection: divergence, Jacobi, gradient subtraction
;;; --------------------------------------------------------------------
;;;
;;; The velocity field after advection and forcing is not
;;; divergence-free — it has sources and sinks that no incompressible
;;; fluid has.  Solving the Poisson equation for a pressure whose gradient
;;; carries exactly that divergence, and subtracting it, is what removes
;;; them.  Jacobi rather than multigrid: it is a handful of lines, it is
;;; embarrassingly parallel, and forty iterations on a grid this size is
;;; cheaper than the frame it is part of.
;;;
;;; Boundaries.  A solid neighbour contributes *this* cell's own pressure,
;;; which is a zero normal gradient — no flow through the casting.  A
;;; neighbour outside the domain contributes zero, which is an open edge
;;; the plume can leave through.  Getting these two the wrong way round is
;;; the difference between a plume that fills the screen and one that
;;; inflates a sealed box.

(defparameter *fluid-divergence-glsl*
  "layout(binding = 0) uniform sampler3D u_vel;
layout(binding = 0, r16f) uniform writeonly image3D dst;

// Component C of the face at index Q.  A face against a casting carries
// no flow, and a face outside the domain carries whatever the cell next
// to it does, which is an open edge rather than a wall.
float face(ivec3 q, int c, ivec3 owner) {
    if (is_solid(owner)) return 0.0;
    ivec3 other = q; other[c] -= 1;
    if (!outside(other) && is_solid(other)) return 0.0;
    if (outside(q)) return 0.0;
    return texture(u_vel, uvw(vec3(q)))[c];
}

void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (outside(p)) return;
    if (is_solid(p)) { imageStore(dst, p, vec4(0.0)); return; }
    // Forward difference: u.x[p+1] is the face at p.x+1/2, u.x[p] the one
    // at p.x-1/2, so their difference over h is the flux out of the cell.
    float d = ( (face(p + ivec3(1,0,0), 0, p) - face(p, 0, p))
              + (face(p + ivec3(0,1,0), 1, p) - face(p, 1, p))
              + (face(p + ivec3(0,0,1), 2, p) - face(p, 2, p)) ) / u_h;
    imageStore(dst, p, vec4(d, 0, 0, 0));
}
")

(defparameter *fluid-jacobi-glsl*
  "layout(binding = 0) uniform sampler3D u_press;
layout(binding = 1) uniform sampler3D u_diverg;
layout(binding = 0, r16f) uniform writeonly image3D dst;

float press_at(ivec3 c, ivec3 p) {
    if (outside(c)) return 0.0;                                  // open
    if (is_solid(c)) return texture(u_press, uvw(vec3(p))).r;    // Neumann
    return texture(u_press, uvw(vec3(c))).r;
}

void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (outside(p)) return;
    if (is_solid(p)) { imageStore(dst, p, vec4(0.0)); return; }
    float d = texture(u_diverg, uvw(vec3(p))).r;
    float sum = press_at(p + ivec3(1,0,0), p) + press_at(p - ivec3(1,0,0), p)
              + press_at(p + ivec3(0,1,0), p) + press_at(p - ivec3(0,1,0), p)
              + press_at(p + ivec3(0,0,1), p) + press_at(p - ivec3(0,0,1), p);
    imageStore(dst, p, vec4((sum - u_h * u_h * d) / 6.0, 0, 0, 0));
}
")

(defparameter *fluid-project-glsl*
  "layout(binding = 0) uniform sampler3D u_vel;
layout(binding = 1) uniform sampler3D u_press;
layout(binding = 0, rgba16f) uniform writeonly image3D dst;

float press_at(ivec3 c, ivec3 p) {
    if (outside(c)) return 0.0;
    if (is_solid(c)) return texture(u_press, uvw(vec3(p))).r;
    return texture(u_press, uvw(vec3(c))).r;
}

void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (outside(p)) return;
    vec3 v = texture(u_vel, uvw(vec3(p))).xyz;

    // Backward difference: the face u.x[p] sits between cells p-1 and p,
    // so the pressure it feels is (p[p] - p[p-1])/h.  Composed with the
    // forward difference in the divergence kernel this is exactly the
    // compact Laplacian the Jacobi sweeps solve — which is the whole
    // reason the grid is staggered.
    for (int c = 0; c < 3; ++c) {
        ivec3 back = p; back[c] -= 1;
        bool wall = is_solid(p) || (!outside(back) && is_solid(back));
        if (wall) { v[c] = 0.0; continue; }        // no flow through metal
        v[c] -= (press_at(p, p) - press_at(back, p)) / u_h;
    }
    imageStore(dst, p, vec4(v, 0.0));
}
")

;;; --------------------------------------------------------------------
;;; The source
;;; --------------------------------------------------------------------
;;;
;;; §6.3's coupling, and the whole point of the section: nothing here is a
;;; constant emitter.  Every number this kernel is handed comes from the
;;; engine model on the step being drawn — the mass flow through the
;;; exhaust port, the gas temperature as it leaves, and the unburned
;;; fraction going with it.  The kernel only knows how to place them.
;;;
;;; The falloff is a smoothstep across the bore rather than a hard edge,
;;; because a hard edge on a six-cell jet is a square jet.

(defparameter *fluid-inject-glsl*
  "layout(binding = 0) uniform sampler3D u_vel;
layout(binding = 1) uniform sampler3D u_dens;
layout(binding = 2) uniform sampler3D u_temp;
layout(binding = 0, rgba16f) uniform writeonly image3D dst_vel;
layout(binding = 1, r16f)    uniform writeonly image3D dst_dens;
layout(binding = 2, r16f)    uniform writeonly image3D dst_temp;

uniform vec3  u_origin;      // domain origin in metres
uniform vec3  u_mouth;       // outlet centre, metres
uniform vec3  u_axis;        // outlet normal, unit
uniform float u_radius;      // outlet radius, metres
uniform float u_speed;       // jet speed, m/s
uniform float u_dens_rate;   // density added per second
uniform float u_temp_gas;    // gas temperature, K

// A disc one cell deep at the mouth, not a sphere: the gas is entering
// through an opening, and a spherical source would push as much back
// into the stub as out of it.
float mouth_weight(vec3 world) {
    vec3 rel = world - u_mouth;
    float along = dot(rel, u_axis);
    float across = length(rel - along * u_axis);
    if (across >= u_radius || abs(along) >= u_h) return 0.0;
    return 1.0 - smoothstep(u_radius * 0.6, u_radius, across);
}

void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (outside(p)) return;

    vec3  v = texture(u_vel,  uvw(vec3(p))).xyz;
    float d = texture(u_dens, uvw(vec3(p))).r;
    float t = texture(u_temp, uvw(vec3(p))).r;

    if (!is_solid(p)) {
        // The scalars live at the centre; each velocity component lives
        // on its own face, so each is tested where it actually is.
        vec3 centre = u_origin + (vec3(p) + 0.5) * u_h;
        float wc = mouth_weight(centre);
        d += u_dt * u_dens_rate * wc;
        t = mix(t, u_temp_gas, wc);
        for (int c = 0; c < 3; ++c) {
            vec3 at = u_origin + (face_of(p, c) + 0.5) * u_h;
            float w = mouth_weight(at);
            v[c] = mix(v[c], u_axis[c] * u_speed, w);
        }
    }
    imageStore(dst_vel,  p, vec4(v, 0.0));
    imageStore(dst_dens, p, vec4(d, 0, 0, 0));
    imageStore(dst_temp, p, vec4(t, 0, 0, 0));
}
")

(defparameter *fluid-clear-glsl*
  "layout(binding = 0, rgba16f) uniform writeonly image3D dst_vel;
layout(binding = 1, r16f)    uniform writeonly image3D dst_dens;
layout(binding = 2, r16f)    uniform writeonly image3D dst_temp;
uniform float u_ambient;
void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (outside(p)) return;
    imageStore(dst_vel,  p, vec4(0.0));
    imageStore(dst_dens, p, vec4(0.0));
    imageStore(dst_temp, p, vec4(u_ambient, 0, 0, 0));
}
")

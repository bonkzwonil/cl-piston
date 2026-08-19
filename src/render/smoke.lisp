;;;; render/smoke.lisp — the M0 acceptance frame.
;;;;
;;;; M0's definition of done is "a headless context comes up and writes a
;;;; non-black PNG" (§9).  A `glClear` to a known colour would technically
;;;; satisfy that sentence while proving almost nothing, so this draws a
;;;; real frame instead: a fullscreen triangle through a compiled and
;;;; linked GLSL 450 program, with uniforms, into a multisampled FBO, read
;;;; back and encoded.  If any link in that chain is broken the picture is
;;;; wrong in a way the tests can see.
;;;;
;;;; The image is a *sketch of the engine* rather than a test pattern —
;;;; a section through barrel, piston, rod and crank — so the milestone is
;;;; judgeable by eye and not only by pixel statistics.
;;;;
;;;; One thing here is real, and deliberately so.  The piston is not
;;;; placed by hand: its position comes from engine/geom.lisp — §3.2's
;;;; crank-slider, on the engine in §3.1's parameter block — and the
;;;; shader is handed a position it did not compute.  That is the §2.1
;;;; boundary, model computes and shader draws.
;;;;
;;;; At M0 this file carried its own copy of that formula, because there
;;;; was no engine module yet.  M1 deleted the copy.  The tests that went
;;;; with it moved to tests/engine.lisp, where they now guard the real one.
;;;;
;;;; Everything else is a drawing.  Port heights are plausible numbers
;;;; typed into a shader, there is no gas and nothing moves under its own
;;;; power.  **This whole file is deleted at M2**, when render/mesh.lisp
;;;; builds the same engine out of the parameter block for real.

(in-package #:cl-piston)

(defun smoke-mechanism-mm (theta &optional (e *engine*))
  "(values pin-y crankpin-x crankpin-y), millimetres, in a frame whose
origin is the crank axis and whose +y runs up the cylinder.

A unit conversion and nothing else.  The geometry is engine/geom.lisp's;
this exists because the shader below is drawn in millimetres and the
model is in metres, and §3.1 is emphatic that the conversion happens in
exactly one place per consumer rather than being sprinkled about."
  (let ((r (* 1.0d3 (engine-crank-radius e)))
        (theta (float theta 1.0d0)))
    (values (* 1.0d3 (pin-height e theta))
            (* r (sin theta))
            (* r (cos theta)))))

(defparameter *smoke-vertex-glsl* "#version 450 core
// Fullscreen triangle from gl_VertexID alone: no vertex buffer, no
// attributes.  v_uv is 0..1 across the visible region and runs past it on
// the two clipped corners, which costs nothing and avoids a quad.
out vec2 v_uv;
void main() {
    vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
    v_uv = p;
    gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
}
")

(defparameter *smoke-fragment-glsl* "#version 450 core
in vec2 v_uv;
out vec4 frag;

uniform vec2  u_res;
uniform float u_pin_y;     // piston pin height above the crank axis, mm
uniform vec2  u_crankpin;  // crankpin centre, mm
uniform float u_theta;     // crank angle from TDC, radians

// The section is drawn in millimetres.  Everything below is a length on
// the real engine, which is the only reason a sketch is worth drawing at
// all: at M2 these numbers come from engine/params and the picture does
// not change shape.
const float BORE_R   = 20.0;   // bore radius
const float BARREL_R = 32.0;   // outside of the barrel wall
const float FIN_R    = 45.0;   // fin tips
const float CROWN    = 16.0;   // pin to crown
const float PIS_H    = 34.0;   // crown to skirt bottom
const float TDC_PIN  = 99.6;   // r + l
const float DECK     = 52.0;   // barrel meets crankcase
const float HEAD_Y   = 124.0;  // top of the head

float sdCircle(vec2 p, vec2 c, float r) { return length(p - c) - r; }

float sdBox(vec2 p, vec2 c, vec2 b) {
    vec2 d = abs(p - c) - b;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
}

float sdSeg(vec2 p, vec2 a, vec2 b, float r) {
    vec2 pa = p - a, ba = b - a;
    float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
    return length(pa - ba * h) - r;
}

// Paint a shape over what is already there, antialiased over one pixel.
void paint(inout vec3 c, float d, vec3 col, float px) {
    c = mix(col, c, smoothstep(0.0, px, d));
}

void main() {
    float aspect = u_res.x / u_res.y;

    // world window: 250 mm tall, centred a little above the crank axis
    float halfH = 125.0;
    vec2 centre = vec2(0.0, 46.0);
    vec2 p = centre + (v_uv - 0.5) * vec2(2.0 * halfH * aspect, 2.0 * halfH);
    float px = (2.0 * halfH) / u_res.y;    // one pixel, in mm

    float crownY = u_pin_y + CROWN;

    // ---- background ------------------------------------------------
    vec3 c = mix(vec3(0.035, 0.038, 0.046), vec3(0.015, 0.016, 0.020),
                 clamp(v_uv.y, 0.0, 1.0));

    // ---- cooling fins ----------------------------------------------
    // Eight of them, and they are the reason MSAA is on: at this scale a
    // fin is about two pixels thick.
    for (int i = 0; i < 8; ++i) {
        float y = DECK + 8.0 + float(i) * 8.5;
        paint(c, sdBox(p, vec2(0.0, y), vec2(FIN_R, 2.2)),
              vec3(0.30, 0.32, 0.35), px);
    }

    // ---- crankcase -------------------------------------------------
    paint(c, sdBox(p, vec2(0.0, 6.0), vec2(46.0, 46.0)) - 6.0,
          vec3(0.26, 0.27, 0.30), px);
    // its inside, which is the pump of 3.2
    paint(c, sdBox(p, vec2(0.0, 6.0), vec2(38.0, 38.0)) - 6.0,
          vec3(0.07, 0.075, 0.09), px);

    // ---- barrel ----------------------------------------------------
    paint(c, sdBox(p, vec2(0.0, (DECK + HEAD_Y) * 0.5),
                   vec2(BARREL_R, (HEAD_Y - DECK) * 0.5)),
          vec3(0.34, 0.36, 0.39), px);
    // the head, closing the top
    paint(c, sdBox(p, vec2(0.0, HEAD_Y - 5.0), vec2(BARREL_R + 4.0, 5.0)),
          vec3(0.38, 0.40, 0.43), px);

    // ---- the bore, cut open ----------------------------------------
    float bore = sdBox(p, vec2(0.0, (DECK + HEAD_Y) * 0.5),
                       vec2(BORE_R, (HEAD_Y - DECK) * 0.5));
    paint(c, bore, vec3(0.05, 0.052, 0.06), px);

    // ---- trapped charge above the crown ----------------------------
    // Warm where it is being squeezed: brightness follows how far up the
    // piston is, which is the one thing in this frame that changes.
    float squeeze = clamp((crownY - (TDC_PIN + CROWN - 39.2)) / 39.2, 0.0, 1.0);
    float gas = max(bore, -(p.y - crownY));
    paint(c, gas, mix(vec3(0.10, 0.11, 0.14),
                      vec3(0.55, 0.24, 0.10), squeeze * squeeze), px);

    // ---- ports -----------------------------------------------------
    // Exhaust right, transfer left, at the heights 3.1 gives them.
    float exTop = TDC_PIN + CROWN - 23.73;
    float trTop = TDC_PIN + CROWN - 31.22;
    paint(c, sdBox(p, vec2(26.0, exTop - 6.0), vec2(6.0, 6.0)),
          vec3(0.42, 0.18, 0.08), px);
    paint(c, sdBox(p, vec2(-26.0, trTop - 5.0), vec2(6.0, 5.0)),
          vec3(0.10, 0.24, 0.38), px);

    // ---- piston ----------------------------------------------------
    vec2 pisC = vec2(0.0, crownY - PIS_H * 0.5);
    paint(c, sdBox(p, pisC, vec2(BORE_R - 0.6, PIS_H * 0.5)) - 1.2,
          vec3(0.62, 0.63, 0.66), px);
    // two ring grooves
    for (int i = 0; i < 2; ++i) {
        float y = crownY - 4.0 - float(i) * 5.0;
        paint(c, sdBox(p, vec2(0.0, y), vec2(BORE_R - 0.6, 1.0)),
              vec3(0.16, 0.16, 0.18), px);
    }

    // ---- conrod and crank ------------------------------------------
    vec2 pin = vec2(0.0, u_pin_y);
    paint(c, sdSeg(p, pin, u_crankpin, 6.5), vec3(0.50, 0.51, 0.55), px);
    // counterweight: a disc opposite the crankpin
    vec2 cw = -normalize(u_crankpin + vec2(1e-4)) * 14.0;
    paint(c, sdCircle(p, cw, 24.0), vec3(0.40, 0.41, 0.45), px);
    paint(c, sdCircle(p, u_crankpin, 8.0), vec3(0.56, 0.57, 0.60), px);
    paint(c, sdCircle(p, vec2(0.0), 7.0), vec3(0.30, 0.31, 0.34), px);
    paint(c, sdCircle(p, pin, 5.0), vec3(0.30, 0.31, 0.34), px);

    frag = vec4(c, 1.0);
}
")

(defun draw-smoke-frame (o &key (theta 0.7d0))
  "Draw the M0 frame into O at crank angle THETA.  Requires a current GL
context.

The program is built and thrown away per call: this runs a handful of
times per test run, and a renderer that caches programs is M2's problem."
  (declare (type offscreen o))
  (let ((prog (link-program *smoke-vertex-glsl* *smoke-fragment-glsl*)))
    (unwind-protect
         (multiple-value-bind (pin-y cx cy) (smoke-mechanism-mm theta)
           (bind-offscreen o)
           (gl:disable :depth-test)
           (gl:clear-color 0.0 0.0 0.0 1.0)
           (gl:clear :color-buffer-bit :depth-buffer-bit)
           (gl:use-program prog)
           (gl:uniformf (gl:get-uniform-location prog "u_res")
                        (float (offscreen-width o) 1.0)
                        (float (offscreen-height o) 1.0))
           (gl:uniformf (gl:get-uniform-location prog "u_pin_y")
                        (float pin-y 1.0))
           (gl:uniformf (gl:get-uniform-location prog "u_crankpin")
                        (float cx 1.0) (float cy 1.0))
           (gl:uniformf (gl:get-uniform-location prog "u_theta")
                        (float theta 1.0))
           (gl:bind-vertex-array (offscreen-empty-vao o))
           (gl:draw-arrays :triangles 0 3)
           (gl:bind-vertex-array 0)
           (gl:use-program 0)
           ;; The readback that follows must see finished work.
           (gl:finish))
      (gl:delete-program prog)))
  (values))

(defun render-smoke-png (path &key (width 720) (height 900) (theta 0.7d0))
  "Draw the M0 frame and write it to PATH.  Requires a current context;
use M0-SMOKE to get one."
  (with-offscreen (o width height)
    (draw-smoke-frame o :theta theta)
    (capture-offscreen o path)))

(defun m0-smoke (&key (path #p"out/m0-smoke.png") (width 720) (height 900)
                      (theta 0.7d0))
  "M0 end to end: bring up a headless context, report what GL we got,
draw a frame, write a PNG.  This is what `make smoke` runs."
  (with-headless-gl (c :width width :height height)
    (let ((info (gl-info)))
      (unless (getf info :version)
        (error "GL reports no version string.  This is the libGL trap — ~
                see src/render/preload.lisp.  Run under: guix shell nvda@580 -- ..."))
      (format t "~&GL       ~a~@
                 renderer ~a~@
                 vendor   ~a~@
                 GLSL     ~a~%"
              (getf info :version) (getf info :renderer)
              (getf info :vendor) (getf info :glsl))
      (let ((out (render-smoke-png path :width width :height height
                                        :theta theta)))
        (format t "~&wrote ~a (~dx~d) at ~,1f deg ATDC~%"
                (namestring (truename out)) width height
                (/ (* theta 180) pi))
        out))))

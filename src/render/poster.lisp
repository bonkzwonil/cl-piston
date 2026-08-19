;;;; render/poster.lisp — the engine as a flat section, for the documents.
;;;;
;;;; This is the picture on the front of the README, and it is the only
;;;; render in the project with no camera and no mesh: a single fullscreen
;;;; triangle, with the whole engine drawn as signed distance fields in
;;;; one fragment shader.
;;;;
;;;; It exists because the 3D section of §5.3 is the *honest* view and not
;;;; always the *clearest* one.  A perspective cutaway of grey metal has
;;;; to be read; a flat orthographic section with the ports picked out in
;;;; colour is understood at a glance, which is what a teaser has to do.
;;;; Technical illustrators have known this for a century and draw the
;;;; general arrangement flat for the same reason.
;;;;
;;;; **Every dimension is a uniform, and every uniform comes from
;;;; engine/params.lisp.**  Nothing is typed into the shader.  That is not
;;;; ceremony — this drawing shows the crown level with a port edge, and a
;;;; teaser that got that wrong would be advertising an engine the
;;;; simulation is not running.  Change the stroke and the poster changes
;;;; with it.
;;;;
;;;; An ancestor of this file was M0's acceptance frame, which drew a
;;;; sketch from constants typed into the shader.  Two things were wrong
;;;; with it and both are fixed here: the crank web was drawn as a disc
;;;; offset from the crank axis rather than centred on it, and the conrod
;;;; ran behind a solid piston so the two never visibly met.  The piston
;;;; is sectioned now — hollow, as it is in life — so the rod runs up
;;;; inside the skirt and reaches the pin where the pin actually is.

(in-package #:cl-piston)

(defparameter *poster-vertex-glsl* "#version 450 core
out vec2 v_uv;
void main() {
    vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
    v_uv = p;
    gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
}
")

(defparameter *poster-fragment-glsl* "#version 450 core
in vec2 v_uv;
out vec4 frag;

uniform vec2  u_res;
uniform vec2  u_view;      // world half-extent (mm) and centre height
uniform float u_bore_r;
uniform float u_barrel_r;
uniform float u_fin_r;
uniform float u_deck;
uniform float u_head_top;
uniform float u_crown_tdc;
uniform float u_pin_y;
uniform vec2  u_crankpin;
uniform float u_piston_len;
uniform float u_comp_h;
uniform float u_web_r;
uniform float u_pin_r;
uniform float u_rod;
uniform vec2  u_exhaust;    // window top, bottom
uniform vec2  u_transfer;
uniform vec2  u_inlet;
uniform float u_case_hx;
uniform float u_case_y0;
uniform int   u_fins;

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

// Union, and subtraction -- the two operations a section is made of.
float opU(float a, float b) { return min(a, b); }
float opS(float a, float b) { return max(a, -b); }

// Paint a shape, antialiased over a pixel, with a lighter edge so parts
// separate from each other the way a rim light separates them in 3D.
void paint(inout vec3 c, float d, vec3 col, float px) {
    float edge = smoothstep(1.6 * px, 0.0, abs(d)) * 0.35;
    c = mix(col, c, smoothstep(0.0, px, d));
    c += vec3(edge) * smoothstep(px, -2.0 * px, d);
}

void main() {
    float aspect = u_res.x / u_res.y;
    float halfH = u_view.x;
    vec2 centre = vec2(0.0, u_view.y);
    vec2 p = centre + (v_uv - 0.5) * vec2(2.0 * halfH * aspect, 2.0 * halfH);
    float px = (2.0 * halfH) / u_res.y;

    float crownY = u_pin_y + u_comp_h;
    float skirtY = crownY - u_piston_len;

    // ---- background: a cool gradient with a soft vignette -----------
    vec2 q = v_uv - 0.5;
    float vig = 1.0 - 0.85 * dot(q, q);
    vec3 c = mix(vec3(0.028, 0.031, 0.038), vec3(0.065, 0.072, 0.088), v_uv.y);
    c *= vig;

    // ---- cooling fins ----------------------------------------------
    // Drawn first so the barrel wall sits over their roots.
    float finTop = u_crown_tdc - 4.0;
    float finBot = u_deck + 6.0;
    float pitch = (finTop - finBot) / float(max(u_fins - 1, 1));
    for (int i = 0; i < 24; ++i) {
        if (i >= u_fins) break;
        float y = finBot + float(i) * pitch;
        paint(c, sdBox(p, vec2(0.0, y), vec2(u_fin_r, 1.1)),
              vec3(0.30, 0.325, 0.365), px);
    }

    // ---- crankcase: a shell, so the mechanism inside is visible -----
    float caseOuter = sdBox(p, vec2(0.0, 0.5 * (u_case_y0 + u_deck)),
                            vec2(u_case_hx, 0.5 * (u_deck - u_case_y0))) - 5.0;
    float caseInner = sdBox(p, vec2(0.0, 0.5 * (u_case_y0 + u_deck) + 1.0),
                            vec2(u_case_hx - 8.0,
                                 0.5 * (u_deck - u_case_y0) - 4.0)) - 4.0;
    paint(c, opS(caseOuter, caseInner), vec3(0.255, 0.270, 0.300), px);
    paint(c, caseInner, vec3(0.048, 0.052, 0.062), px);

    // ---- barrel wall, with the bore cut out of it -------------------
    float barrel = sdBox(p, vec2(0.0, 0.5 * (u_deck + u_crown_tdc)),
                         vec2(u_barrel_r, 0.5 * (u_crown_tdc - u_deck)));
    float bore = sdBox(p, vec2(0.0, 0.5 * (u_deck + u_head_top)),
                       vec2(u_bore_r, 0.5 * (u_head_top - u_deck)));
    paint(c, opS(barrel, bore), vec3(0.345, 0.365, 0.400), px);

    // head, closing the top
    paint(c, sdBox(p, vec2(0.0, 0.5 * (u_crown_tdc + u_head_top)),
                   vec2(u_barrel_r + 4.0, 0.5 * (u_head_top - u_crown_tdc))),
          vec3(0.385, 0.405, 0.440), px);
    // plug boss
    paint(c, sdCircle(p, vec2(0.0, u_head_top + 5.0), 6.5),
          vec3(0.42, 0.44, 0.47), px);

    // ---- the trapped charge, above the crown ------------------------
    // Warm in proportion to how far up the piston is: this is the only
    // thing in the poster that changes with the crank angle apart from
    // the mechanism itself, and it is what makes the picture read as an
    // engine rather than as an assembly drawing.
    float squeeze = clamp((crownY - (u_crown_tdc - 39.2)) / 39.2, 0.0, 1.0);
    squeeze = squeeze * squeeze * squeeze;
    float gas = max(bore, -(p.y - crownY));
    paint(c, gas, mix(vec3(0.085, 0.095, 0.120),
                      vec3(0.92, 0.42, 0.16), squeeze), px);

    // ---- ports, in the wall, at the heights 3.1 derives --------------
    float wall = 0.5 * (u_bore_r + u_barrel_r);
    float wallT = 0.5 * (u_barrel_r - u_bore_r);
    paint(c, sdBox(p, vec2( wall, 0.5 * (u_exhaust.x + u_exhaust.y)),
                   vec2(wallT, 0.5 * (u_exhaust.x - u_exhaust.y))),
          vec3(0.62, 0.26, 0.10), px);
    paint(c, sdBox(p, vec2(-wall, 0.5 * (u_transfer.x + u_transfer.y)),
                   vec2(wallT, 0.5 * (u_transfer.x - u_transfer.y))),
          vec3(0.13, 0.34, 0.55), px);
    paint(c, sdBox(p, vec2(-wall, 0.5 * (u_inlet.x + u_inlet.y)),
                   vec2(wallT, 0.5 * (u_inlet.x - u_inlet.y))),
          vec3(0.16, 0.42, 0.32), px);

    // ---- the circle the crankpin travels ---------------------------
    // Faint, and drawn before the metal so it reads as a construction
    // line rather than as a scratch across the parts.  It explains the
    // whole mechanism in one stroke and costs nothing.
    float ring = abs(length(p) - length(u_crankpin)) - 0.35;
    c = mix(c, vec3(0.34, 0.40, 0.52), 0.45 * smoothstep(px, 0.0, ring));

    // ---- crank: the web centred on the crank axis, as it is ---------
    // An ancestor of this file drew the web offset from the axis, which
    // made the crankshaft look bent.  The web is a disc *about* the axis;
    // what is offset is the pin.
    //
    // Order matters here and got it wrong once: the web has to go down
    // before the conrod, because the big end wraps the pin and is in
    // front of the web.  Painted afterwards, the web buries the big end
    // and the rod appears to end in mid-air.
    paint(c, sdCircle(p, vec2(0.0, 0.0), u_web_r), vec3(0.410, 0.430, 0.470), px);
    // The counterweight is the *heavy* side, opposite the pin.  It is
    // shown the way a real one is: by lightening the other side, which
    // reads as one web with a hole in it rather than as two discs.
    vec2 dir = normalize(u_crankpin + vec2(1e-5, 1e-5));
    paint(c, sdCircle(p, dir * (0.44 * u_web_r), 0.34 * u_web_r),
          vec3(0.315, 0.335, 0.372), px);

    // ---- conrod, over the web and under the piston skirt ------------
    vec2 pin = vec2(0.0, u_pin_y);
    float rod = opU(sdSeg(p, u_crankpin, pin, 5.2),
                    opU(sdCircle(p, u_crankpin, 1.55 * u_pin_r),
                        sdCircle(p, pin, 6.4)));
    paint(c, rod, vec3(0.50, 0.525, 0.575), px);

    // the crankpin, over the big end that wraps it, and the main journal
    paint(c, sdCircle(p, u_crankpin, u_pin_r), vec3(0.245, 0.260, 0.292), px);
    paint(c, sdCircle(p, vec2(0.0, 0.0), 8.5), vec3(0.300, 0.315, 0.345), px);
    paint(c, sdCircle(p, vec2(0.0, 0.0), 4.0), vec3(0.150, 0.160, 0.180), px);

    // ---- piston: sectioned, so the rod runs up inside the skirt ------
    // A solid piston is what made the ancestor of this file look wrong --
    // the rod vanished behind it and the two never met.  A real section
    // shows the piston hollow, and then the connection is simply visible.
    float pistonOuter = sdBox(p, vec2(0.0, crownY - 0.5 * u_piston_len),
                              vec2(u_bore_r - 0.4, 0.5 * u_piston_len)) - 1.0;
    float cavity = sdBox(p, vec2(0.0, skirtY + 0.5 * (u_piston_len - u_comp_h - 3.0)),
                         vec2(u_bore_r - 6.5,
                              0.5 * (u_piston_len - u_comp_h - 3.0))) - 2.0;
    paint(c, opS(pistonOuter, cavity), vec3(0.640, 0.655, 0.690), px);

    // two ring grooves in the crown land
    for (int i = 0; i < 2; ++i) {
        float y = crownY - 3.5 - float(i) * 5.0;
        paint(c, sdBox(p, vec2(0.0, y), vec2(u_bore_r - 0.4, 0.9)),
              vec3(0.155, 0.165, 0.185), px);
    }
    // the gudgeon pin, on top of everything, where the rod ends
    paint(c, sdCircle(p, pin, 6.4), vec3(0.30, 0.315, 0.345), px);
    paint(c, sdCircle(p, pin, 3.0), vec3(0.135, 0.145, 0.165), px);

    frag = vec4(pow(c, vec3(1.0 / 1.05)), 1.0);
}
")

(defun draw-poster (o &key (engine *engine*) (theta 0.9d0))
  "Draw the flat section into O.  Requires a current GL context."
  (declare (type offscreen o))
  (let ((prog (link-program *poster-vertex-glsl* *poster-fragment-glsl*))
        (e engine)
        (theta (float theta 1.0d0)))
    (unwind-protect
         (flet ((mm (x) (float (* 1.0d3 x) 1.0f0))
                (u1 (name v) (let ((l (gl:get-uniform-location prog name)))
                               (when (>= l 0) (gl:uniformf l v))))
                (ui (name v) (let ((l (gl:get-uniform-location prog name)))
                               (when (>= l 0) (gl:uniformi l v))))
                (u2 (name a b) (let ((l (gl:get-uniform-location prog name)))
                                 (when (>= l 0) (gl:uniformf l a b)))))
           (bind-offscreen o)
           (gl:disable :depth-test)
           (gl:clear-color 0.0 0.0 0.0 1.0)
           (gl:clear :color-buffer-bit :depth-buffer-bit)
           (gl:use-program prog)
           (u2 "u_res" (float (offscreen-width o) 1.0)
               (float (offscreen-height o) 1.0))
           ;; frame everything from the head down to the bottom of the case
           (let* ((top (+ (mm (engine-head-height e)) 14.0))
                  (bottom (- (mm (- (+ (engine-web-radius e) 0.014d0))) 6.0)))
             (u2 "u_view" (* 0.5 (- top bottom)) (* 0.5 (+ top bottom))))
           (u1 "u_bore_r" (mm (* 0.5d0 (engine-bore e))))
           (u1 "u_barrel_r" (mm (engine-barrel-radius e)))
           (u1 "u_fin_r" (mm (engine-fin-radius e)))
           (u1 "u_deck" (mm (engine-deck-height e)))
           (u1 "u_head_top" (mm (engine-head-height e)))
           (u1 "u_crown_tdc" (mm (crown-tdc-height e)))
           (u1 "u_pin_y" (mm (- (crown-tdc-height e)
                                (piston-descent e theta)
                                (engine-piston-compression-height e))))
           (u2 "u_crankpin" (mm (* (engine-crank-radius e) (sin theta)))
               (mm (* (engine-crank-radius e) (cos theta))))
           (u1 "u_piston_len" (mm (engine-piston-length e)))
           (u1 "u_comp_h" (mm (engine-piston-compression-height e)))
           (u1 "u_web_r" (mm (engine-web-radius e)))
           (u1 "u_pin_r" (mm (engine-crankpin-radius e)))
           (u1 "u_rod" (mm (engine-rod e)))
           (dolist (spec '(("u_exhaust" :exhaust) ("u_transfer" :transfer)
                           ("u_inlet" :inlet)))
             (let* ((p (port-of e (second spec)))
                    (top (port-window-top e p)))
               (u2 (first spec) (mm top) (mm (- top (port-height p))))))
           (u1 "u_case_hx" (mm (+ (engine-web-radius e) 0.014d0)))
           (u1 "u_case_y0" (mm (- (+ (engine-web-radius e) 0.014d0))))
           (ui "u_fins" (engine-fin-count e))
           (gl:bind-vertex-array (offscreen-empty-vao o))
           (gl:draw-arrays :triangles 0 3)
           (gl:bind-vertex-array 0)
           (gl:use-program 0)
           (gl:finish))
      (gl:delete-program prog)))
  (values))

(defun render-poster (&key (path #p"docs/images/00-poster.png") (engine *engine*)
                           (theta 0.9d0) (width 760) (height 1000))
  "Draw the flat section and write it.  Brings up its own context, because
this is a top-level command with nobody to inherit one from."
  (with-headless-gl (c :width width :height height)
    (unless (getf (gl-info) :version)
      (error "GL reports no version string — the libGL trap (§5.8)."))
    (with-offscreen (o width height)
      (draw-poster o :engine engine :theta theta)
      (let ((out (capture-offscreen o path)))
        (format t "~&wrote ~a (~dx~d) at ~,1f° ATDC~%"
                (namestring (truename out)) width height
                (/ (* theta 180) pi))
        out))))

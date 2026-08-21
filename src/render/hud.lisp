;;;; render/hud.lisp — screen-space panels and text (§5.7).
;;;;
;;;; The overlay layer: the key legend, the telemetry readout, and
;;;; eventually the p–V diagram and the port timing wheel.  Kept entirely
;;;; separate from DRAW-ENGINE, because the engine is drawn through a
;;;; camera and this is not — a HUD that zoomed with the scene would be
;;;; unreadable at both ends of the range.
;;;;
;;;; Carried over from antsim (~/coden/antsim/src/render/hud.lisp): the
;;;; font, the instanced-quad shader and the persistent-mapped buffer are
;;;; that project's, unchanged apart from the package.  What is new here
;;;; is HUD-PANEL, because this project wants boxes with titles and
;;;; two-column rows rather than antsim's free-floating lines.
;;;;
;;;; **No font dependency.**  A 3×5 bitmap font is embedded below,
;;;; authored as ASCII art so it can actually be read and corrected in the
;;;; source rather than being a wall of hex nobody can check.  It is
;;;; small, but drawn at two or three screen pixels per font pixel it is
;;;; perfectly legible, and it costs one integer per glyph.
;;;;
;;;; One quad per glyph, one draw call for the lot.  The whole HUD is a
;;;; single instanced draw against a persistently-mapped buffer the CPU
;;;; writes straight into, so a panel of two hundred characters costs one
;;;; GL call rather than two hundred.

(in-package #:cl-piston)

(defconstant +map-persistent-bit+ #x0040)
(defconstant +map-coherent-bit+ #x0080)
(defconstant +map-write-bit+ #x0002)

(defparameter *font-3x5*
  '((#\Space "..." "..." "..." "..." "...")
    (#\0 "###" "#.#" "#.#" "#.#" "###")
    (#\1 ".#." "##." ".#." ".#." "###")
    (#\2 "###" "..#" "###" "#.." "###")
    (#\3 "###" "..#" "###" "..#" "###")
    (#\4 "#.#" "#.#" "###" "..#" "..#")
    (#\5 "###" "#.." "###" "..#" "###")
    (#\6 "###" "#.." "###" "#.#" "###")
    (#\7 "###" "..#" "..#" "..#" "..#")
    (#\8 "###" "#.#" "###" "#.#" "###")
    (#\9 "###" "#.#" "###" "..#" "###")
    (#\A "###" "#.#" "###" "#.#" "#.#")
    (#\B "##." "#.#" "##." "#.#" "##.")
    (#\C "###" "#.." "#.." "#.." "###")
    (#\D "##." "#.#" "#.#" "#.#" "##.")
    (#\E "###" "#.." "###" "#.." "###")
    (#\F "###" "#.." "###" "#.." "#..")
    (#\G "###" "#.." "#.#" "#.#" "###")
    (#\H "#.#" "#.#" "###" "#.#" "#.#")
    (#\I "###" ".#." ".#." ".#." "###")
    (#\J "..#" "..#" "..#" "#.#" "###")
    (#\K "#.#" "#.#" "##." "#.#" "#.#")
    (#\L "#.." "#.." "#.." "#.." "###")
    (#\M "#.#" "###" "###" "#.#" "#.#")
    (#\N "#.#" "###" "###" "###" "#.#")
    (#\O "###" "#.#" "#.#" "#.#" "###")
    (#\P "###" "#.#" "###" "#.." "#..")
    (#\Q "###" "#.#" "#.#" "###" "..#")
    (#\R "###" "#.#" "##." "#.#" "#.#")
    (#\S "###" "#.." "###" "..#" "###")
    (#\T "###" ".#." ".#." ".#." ".#.")
    (#\U "#.#" "#.#" "#.#" "#.#" "###")
    (#\V "#.#" "#.#" "#.#" "#.#" ".#.")
    (#\W "#.#" "#.#" "###" "###" "#.#")
    (#\X "#.#" "#.#" ".#." "#.#" "#.#")
    (#\Y "#.#" "#.#" ".#." ".#." ".#.")
    (#\Z "###" "..#" ".#." "#.." "###")
    (#\. "..." "..." "..." "..." ".#.")
    (#\: "..." ".#." "..." ".#." "...")
    (#\- "..." "..." "###" "..." "...")
    (#\+ "..." ".#." "###" ".#." "...")
    (#\/ "..#" "..#" ".#." "#.." "#..")
    (#\( "..#" ".#." ".#." ".#." "..#")
    (#\) "#.." ".#." ".#." ".#." "#..")
    (#\% "#.#" "..#" ".#." "#.." "#.#")
    (#\? "###" "..#" ".##" "..." ".#.")
    (#\* "#.#" ".#." "###" ".#." "#.#")
    ;; Added for this project's readouts.  The engine's numbers want
    ;; ranges, units and separators that antsim's ants never asked for.
    (#\, "..." "..." "..." ".#." "#..")
    (#\= "..." "###" "..." "###" "...")
    (#\< "..#" ".#." "#.." ".#." "..#")
    (#\> "#.." ".#." "..#" ".#." "#..")
    (#\[ "##." "#.." "#.." "#.." "##.")
    (#\] ".##" "..#" "..#" "..#" ".##")
    (#\! ".#." ".#." ".#." "..." ".#.")
    (#\# "#.#" "###" "#.#" "###" "#.#")
    (#\_ "..." "..." "..." "..." "###")
    (#\| ".#." ".#." ".#." ".#." ".#.")
    ;; A degree sign, which every angle on the telemetry panel wants and
    ;; which is the one glyph here that is not ASCII.  HUD-TEXT maps the
    ;; Unicode code point onto it explicitly — see the note there.
    (#\@ "##." "#.#" "##." "..." "..."))
  "A 3x5 bitmap font, authored as ASCII art so it is reviewable.
Lowercase is deliberately absent — HUD text is upcased on the way in,
which is both legible at this size and half the glyphs.")

(defparameter *font-index* nil
  "char-code -> glyph slot, or 0 (space) for anything unmapped.")
(defparameter *font-bits* nil
  "Glyph slot -> 15-bit mask, row-major from the top-left.")

(defun build-font ()
  (let* ((n (length *font-3x5*))
         (idx (make-array 128 :element-type '(unsigned-byte 32)
                              :initial-element 0))
         (bits (make-array n :element-type '(unsigned-byte 32)
                             :initial-element 0)))
    (loop for (ch . rows) in *font-3x5*
          for slot from 0
          do (setf (aref idx (char-code ch)) slot)
             (let ((m 0))
               (loop for row in rows
                     for r from 0
                     do (loop for c from 0 below 3
                              do (when (char= (char row c) #\#)
                                   (setf m (logior m (ash 1 (+ (* r 3) c)))))))
               (setf (aref bits slot) m)))
    (setf *font-index* idx *font-bits* bits)
    (values idx bits)))

(build-font)

;;; --------------------------------------------------------------------
;;; Shaders
;;; Shaders
;;; --------------------------------------------------------------------

(defparameter *hud-vertex-glsl* "#version 450 core
// One quad per item, in *pixel* coordinates with the origin top-left.
struct Item { vec4 rect; vec4 color; vec4 misc; };  // misc.x: glyph or -1
layout(std430, binding = 1) readonly buffer Items { Item items[]; };

uniform vec2 u_viewport;

out vec2 v_uv;
flat out vec4 v_color;
flat out float v_glyph;

void main() {
    Item it = items[gl_InstanceID];
    vec2 corner = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2) * 0.5;
    v_uv = corner;
    v_color = it.color;
    v_glyph = it.misc.x;

    // pixels, origin top-left, to NDC.  y is flipped once, here.
    vec2 p = it.rect.xy + corner * it.rect.zw;
    vec2 ndc = vec2(p.x / u_viewport.x * 2.0 - 1.0,
                    1.0 - p.y / u_viewport.y * 2.0);
    gl_Position = vec4(ndc, 0.0, 1.0);
}
")

(defparameter *hud-fragment-glsl* "#version 450 core
in vec2 v_uv;
flat in vec4 v_color;
flat in float v_glyph;
out vec4 frag;

layout(std430, binding = 2) readonly buffer Glyphs { uint glyphs[]; };

void main() {
    if (v_glyph < 0.0) {           // solid rectangle
        frag = v_color;
        return;
    }
    int col = int(floor(v_uv.x * 3.0));
    int row = int(floor(v_uv.y * 5.0));
    col = clamp(col, 0, 2);
    row = clamp(row, 0, 4);
    uint m = glyphs[int(v_glyph)];
    if ((m & (1u << uint(row * 3 + col))) == 0u) discard;
    frag = v_color;
}
")

;;; --------------------------------------------------------------------
;;; The HUD
;;; --------------------------------------------------------------------

(defconstant +hud-capacity+ 4096
  "Maximum quads per frame — a panel plus a few hundred glyphs is far
under this, and running out silently truncates rather than crashing.")

(defstruct (hud (:constructor %make-hud))
  (program 0 :type unsigned-byte)
  (vao 0 :type unsigned-byte)
  (ssbo 0 :type unsigned-byte)
  (map (cffi:null-pointer) :type cffi:foreign-pointer)
  (glyph-ssbo 0 :type unsigned-byte)
  (count 0 :type fixnum))

(defun make-hud ()
  (let ((h (%make-hud :program (link-program *hud-vertex-glsl*
                                             *hud-fragment-glsl*)
                      :vao (gl:gen-vertex-array))))
    (let ((buf (gl:gen-buffer))
          (bytes (* +hud-capacity+ 12 4)))   ; 3 vec4 per item
      (gl:bind-buffer :shader-storage-buffer buf)
      (%gl:buffer-storage :shader-storage-buffer bytes (cffi:null-pointer)
                          (logior +map-write-bit+ +map-persistent-bit+
                                  +map-coherent-bit+))
      (let ((ptr (%gl:map-buffer-range :shader-storage-buffer 0 bytes
                                       (logior +map-write-bit+
                                               +map-persistent-bit+
                                               +map-coherent-bit+))))
        (when (cffi:null-pointer-p ptr)
          (error "Failed to map the HUD buffer"))
        (setf (hud-ssbo h) buf (hud-map h) ptr)))
    ;; the font, uploaded once
    (let ((buf (gl:gen-buffer))
          (n (length *font-bits*)))
      (gl:bind-buffer :shader-storage-buffer buf)
      (cffi:with-foreign-object (tmp :uint32 n)
        (dotimes (i n) (setf (cffi:mem-aref tmp :uint32 i) (aref *font-bits* i)))
        (%gl:buffer-data :shader-storage-buffer (* n 4) tmp :static-draw))
      (setf (hud-glyph-ssbo h) buf))
    h))

(defun destroy-hud (h)
  (declare (type hud h))
  (gl:delete-program (hud-program h))
  (gl:delete-vertex-arrays (list (hud-vao h)))
  (gl:delete-buffers (list (hud-ssbo h) (hud-glyph-ssbo h)))
  (values))

(defun hud-reset (h)
  (declare (type hud h))
  (setf (hud-count h) 0)
  h)

(defun hud-quad (h x y w gh r g b a &optional (glyph -1.0f0))
  "Queue one screen-space quad.  GLYPH < 0 means a solid rectangle."
  (declare (type hud h))
  (when (< (hud-count h) +hud-capacity+)
    (let ((o (* (hud-count h) 12))
          (p (hud-map h)))
      (setf (cffi:mem-aref p :float (+ o 0)) (float x 1.0f0)
            (cffi:mem-aref p :float (+ o 1)) (float y 1.0f0)
            (cffi:mem-aref p :float (+ o 2)) (float w 1.0f0)
            (cffi:mem-aref p :float (+ o 3)) (float gh 1.0f0)
            (cffi:mem-aref p :float (+ o 4)) (float r 1.0f0)
            (cffi:mem-aref p :float (+ o 5)) (float g 1.0f0)
            (cffi:mem-aref p :float (+ o 6)) (float b 1.0f0)
            (cffi:mem-aref p :float (+ o 7)) (float a 1.0f0)
            (cffi:mem-aref p :float (+ o 8)) (float glyph 1.0f0)
            (cffi:mem-aref p :float (+ o 9)) 0.0f0
            (cffi:mem-aref p :float (+ o 10)) 0.0f0
            (cffi:mem-aref p :float (+ o 11)) 0.0f0)
      (incf (hud-count h))))
  h)

(defun hud-text (h x y string &key (scale 3.0f0) (r 0.92f0) (g 0.94f0)
                                   (b 0.96f0) (a 1.0f0))
  "Draw STRING at pixel (X, Y), upcased.  Returns the x after the text,
so callers can chain runs of different colour on one line."
  (declare (type hud h))
  (let ((cx (float x 1.0f0))
        (gw (* 3.0f0 scale))
        (gh (* 5.0f0 scale))
        (adv (* 4.0f0 scale)))
    (loop for ch across (string-upcase string)
          ;; The degree sign is the one character the readouts want that
          ;; is not ASCII.  Folding it onto `@` here rather than widening
          ;; the index to 65536 entries keeps the table a 128-byte array,
          ;; and keeps the font a list of ASCII art rather than a list of
          ;; ASCII art with one surprise in it.
          for mapped = (case ch ((#\°) #\@) (t ch))
          for code = (char-code mapped)
          do (unless (char= mapped #\Space)
               (let ((slot (if (< code 128) (aref *font-index* code) 0)))
                 (hud-quad h cx y gw gh r g b a (float slot 1.0f0))))
             (incf cx adv))
    cx))

(defun hud-bar (h x y w gh frac r g b)
  "A bounded quantity as a filled bar.  Reads faster than a number for
anything with a natural full scale — a throttle opening, a port's open
area as a fraction of its window."
  (declare (type hud h))
  (hud-quad h x y w gh 1.0 1.0 1.0 0.10)
  (hud-quad h x y (* w (max 0.0f0 (min 1.0f0 (float frac 1.0f0)))) gh
            r g b 0.95))

(defun hud-draw (h vw vh)
  "Flush the queued quads.  Screen space, no camera, blended over the
scene in the order they were queued.

**Depth testing is turned off for the whole pass**, and that line is not
inherited from antsim — it is the fix for a bug this project introduced by
carrying the file into a 3D renderer.

antsim draws in two dimensions and never enables GL_DEPTH_TEST, so its HUD
never had to think about it.  Here DRAW-ENGINE leaves depth testing on.
Every HUD quad is emitted at z = 0, which is depth 0.5, so a panel's
*background* passes the test against the cleared buffer and writes 0.5 —
and then every glyph drawn on top of it, at exactly the same depth, fails
GL_LESS and vanishes.  The box appears, the text does not, and text drawn
outside any box is fine, which is a symptom pointing nowhere near the
depth buffer.

Painter's order is what an overlay wants anyway: later quads go on top,
full stop.  The previous state is restored on the way out, because the
window draws the next frame's engine immediately afterwards and expects
to find its own."
  (declare (type hud h))
  (when (plusp (hud-count h))
    (let ((depth (gl:enabledp :depth-test)))
      (gl:disable :depth-test)
      (gl:enable :blend)
      (gl:blend-func :src-alpha :one-minus-src-alpha)
      (gl:use-program (hud-program h))
      (gl:uniformf (gl:get-uniform-location (hud-program h) "u_viewport")
                   (float vw 1.0f0) (float vh 1.0f0))
      (%gl:bind-buffer-base :shader-storage-buffer 1 (hud-ssbo h))
      (%gl:bind-buffer-base :shader-storage-buffer 2 (hud-glyph-ssbo h))
      (gl:bind-vertex-array (hud-vao h))
      (%gl:draw-arrays-instanced :triangle-strip 0 4 (hud-count h))
      (gl:bind-vertex-array 0)
      (gl:use-program 0)
      (gl:disable :blend)
      (when depth (gl:enable :depth-test))))
  (values))

;;; --------------------------------------------------------------------
;;; Panels
;;; --------------------------------------------------------------------
;;;
;;; A panel is a titled box of rows, and it exists because free-floating
;;; text over a rendered scene is unreadable at exactly the moments it
;;; matters: light glyphs vanish against the piston crown, dark ones
;;; against the crankcase.  A dimmed background is not decoration, it is
;;; what makes the overlay legible over an image it cannot predict.
;;;
;;; A row is one of:
;;;
;;;   "TEXT"            a plain line
;;;   ("LABEL" . "VALUE")  two columns, the value right-aligned
;;;   :rule             a horizontal divider
;;;
;;; Values are right-aligned because they are mostly numbers, and a column
;;; of numbers that shifts sideways as digits come and go is a column
;;; nobody can read a trend from.  The rpm on the telemetry panel changes
;;; every frame; ragged alignment would make it flicker.

(defparameter *hud-panel-bg* '(0.035 0.040 0.050 0.86))
(defparameter *hud-panel-border* '(0.26 0.32 0.40 0.90))
(defparameter *hud-title-color* '(0.96 0.74 0.38))
(defparameter *hud-label-color* '(0.58 0.63 0.70))
(defparameter *hud-value-color* '(0.92 0.94 0.97))

(defun %row-width (row)
  (etypecase row
    (keyword 0)
    (string (length row))
    (cons (+ (length (car row)) 2 (length (cdr row))))))

(defun hud-panel-size (rows &key title (scale 2.0f0))
  "(values width height) in pixels, without drawing anything.

Separate from HUD-PANEL so a caller can anchor a panel to the bottom or
the right of the window, which needs the size before the position."
  (let* ((adv (* 4.0f0 scale))
         (line (* 8.0f0 scale))
         (pad (* 5.0f0 scale))
         (cols (max (if title (length title) 0)
                    (reduce #'max rows :key #'%row-width :initial-value 0)))
         (nlines (+ (length rows) (if title 1 0))))
    (values (+ (* 2 pad) (* adv (max 1 cols)))
            (+ (* 2 pad) (* line (max 1 nlines))))))

(defun hud-panel (h x y rows &key title (scale 2.0f0))
  "Draw a titled box of ROWS with its top-left corner at (X, Y).
Returns (values width height), the same numbers HUD-PANEL-SIZE gives."
  (declare (type hud h))
  (multiple-value-bind (w ht) (hud-panel-size rows :title title :scale scale)
    (let* ((adv (* 4.0f0 scale))
           (line (* 8.0f0 scale))
           (pad (* 5.0f0 scale))
           (gh (* 5.0f0 scale))
           (inner-right (+ x (- w pad)))
           (cy (+ y pad)))
      ;; the box, then a one-pixel frame round it
      (apply #'hud-quad h x y w ht *hud-panel-bg*)
      (destructuring-bind (r g b a) *hud-panel-border*
        (hud-quad h x y w 1.0 r g b a)
        (hud-quad h x (+ y ht -1.0) w 1.0 r g b a)
        (hud-quad h x y 1.0 ht r g b a)
        (hud-quad h (+ x w -1.0) y 1.0 ht r g b a))
      (when title
        (destructuring-bind (r g b) *hud-title-color*
          (hud-text h (+ x pad) cy title :scale scale :r r :g g :b b))
        (incf cy line)
        ;; a hairline under the title, inset, so the heading reads as a
        ;; heading rather than as the first row
        (destructuring-bind (r g b a) *hud-panel-border*
          (hud-quad h (+ x pad) (- cy (* 0.30 line)) (- w (* 2 pad)) 1.0
                    r g b (* 0.7 a))))
      (dolist (row rows)
        (etypecase row
          (keyword
           (destructuring-bind (r g b a) *hud-panel-border*
             (hud-quad h (+ x pad) (+ cy (* 0.4 gh)) (- w (* 2 pad)) 1.0
                       r g b (* 0.6 a)))
           (incf cy line))
          (string
           (destructuring-bind (r g b) *hud-value-color*
             (hud-text h (+ x pad) cy row :scale scale :r r :g g :b b))
           (incf cy line))
          (cons
           (destructuring-bind (r g b) *hud-label-color*
             (hud-text h (+ x pad) cy (car row) :scale scale :r r :g g :b b))
           (destructuring-bind (r g b) *hud-value-color*
             (hud-text h (- inner-right (* adv (length (cdr row)))) cy
                       (cdr row) :scale scale :r r :g g :b b))
           (incf cy line))))
      (values w ht))))

;;; --------------------------------------------------------------------
;;; The engine's own panels
;;; --------------------------------------------------------------------
;;;
;;; These live here rather than in live/window.lisp for the same reason
;;; DRAW-ENGINE does: the overlay is part of the frame, and a frame that
;;; can only be produced by opening a window is a frame no test can look
;;; at.  The window passes in what only it knows — the frame rate, which
;;; keys are held — and knows nothing about how any of it is laid out.

(defparameter *engine-keys*
  '(("LEFT DRAG" . "ORBIT")
    ("RIGHT DRAG" . "PAN")
    ("WHEEL" . "ZOOM")
    :rule
    ("DRAG THE BAR" . "THROTTLE")
    ("LEFT / RIGHT" . "THROTTLE 1%")
    ("0 - 9" . "THROTTLE STEPS")
    ("I" . "IGNITION ON/OFF")
    ("M" . "MUTE")
    ("K" . "STEP RESOLUTION")
    ("L" . "LOAD")
    ("G" . "GAS ON/OFF")
    ("P" . "PLUME ON/OFF")
    ("B" . "BANANA FOR SCALE")
    ("UP / DOWN" . "KICK / BRAKE")
    ("SPACE" . "PAUSE")
    ("+ / -" . "TIME")
    ("R" . "RESET")
    :rule
    ("S" . "SECTION ON/OFF")
    (", / ." . "MOVE THE CUT")
    ("HOME" . "FRAME IT")
    ("H" . "HIDE THIS")
    ("Q / ESC" . "QUIT"))
  "The key legend, as HUD-PANEL rows.

Drawn by default, and that is a decision rather than an oversight: none
of these controls is guessable, and a window that does not say what it
responds to is a window most people will only ever pan around in.")

(defun port-readout (e theta name)
  "One port's state as the panel shows it: shut, or how much of its window
is uncovered.

A percentage of the *area* rather than of the height, because §3.3's area
curve is what the flow of §3.7 will actually see — a port uncovered a
third of the way down its window is not a third open, and the corners are
most of why."
  (let* ((p (port-of e name))
         (full (port-full-area p))
         (open (port-area e p theta)))
    (if (< open (* 1.0d-4 full))
        "SHUT"
        (format nil "~D%" (max 1 (round (* 100 (/ open full))))))))

(defun engine-hud-rows (e s &key (fps 0.0) (speed 1.0) section paused
                                 drive brake (throttle 0.0) (ignition t)
                                 (sound nil) (quality nil) (realtime nil)
                                 (load-name nil))
  "The telemetry panel's rows.

Every number is read from the model on the spot rather than accumulated
by the caller — §2.1 applies to the readout as much as to the picture,
and a HUD that kept its own running totals would be a second, quieter
simulation that could disagree with the first."
  (let* ((theta (engine-state-theta s))
         (omega (engine-state-omega s))
         (pc (cylinder-pressure e s))
         (pk (crankcase-pressure e s))
         (cycles (+ (engine-state-fires s) (engine-state-misfires s))))
    ;; Integers as ~D over ~,0F: the latter prints "2400." and a trailing
    ;; point with nothing after it reads as a typo on every frame.
    (list (cons "RPM" (format nil "~D" (round (state-rpm s))))
          (cons "CRANK" (format nil "~,1F°" (/ (* 180 theta) pi)))
          (cons "DESCENT" (format nil "~,2F MM" (* 1d3 (piston-descent e theta))))
          (cons "PISTON" (format nil "~,2F M/S"
                                 (abs (piston-velocity e theta omega))))
          (cons "ROD ANGLE" (format nil "~,1F°" (/ (* 180 (rod-angle e theta)) pi)))
          :rule
          ;; J(θ) in g·m².  Small in SI, and the interesting part is that
          ;; it *moves* through the revolution — which a leading 0.00
          ;; would hide completely.
          (cons "INERTIA" (format nil "~,2F G M2" (* 1d3 (effective-inertia e theta))))
          (cons "ENERGY" (format nil "~,2F J" (kinetic-energy e s)))
          :rule
          :rule
          ;; The two pressures, which is the whole of §3.4 on two lines: a
          ;; two-stroke works with the top of the piston and breathes with
          ;; the bottom, and the two are exactly out of phase.
          (cons "CYLINDER" (format nil "~,1F BAR" (/ pc 1d5)))
          (cons "CRANKCASE" (format nil "~,2F BAR" (/ pk 1d5)))
          (cons "GAS TEMP" (format nil "~D K" (round (state-cyl-temp s))))
          (cons "BURNED" (format nil "~D%"
                                 (round (* 100 (state-burned-fraction s)))))
          (cons "COMBUSTION" (cond ((engine-state-burning s) "BURNING")
                                   ((not ignition) "NO SPARK")
                                   ((not (spark-fires-p e omega)) "NO MAGNETO")
                                   (t "-")))
          :rule
          (cons "EXHAUST" (port-readout e theta :exhaust))
          (cons "TRANSFER" (port-readout e theta :transfer))
          (cons "INLET" (port-readout e theta :inlet))
          :rule
          ;; The last completed cycle: what it made, and §3.8's three
          ;; numbers for how well it breathed while making it.
          (cons "IMEP" (format nil "~,2F BAR" (/ (state-imep e s) 1d5)))
          (cons "POWER" (format nil "~,2F KW"
                                (/ (state-indicated-power e s) 1d3)))
          (cons "PEAK" (format nil "~,1F BAR"
                               (/ (engine-state-last-peak-pressure s) 1d5)))
          (cons "DELIVERY" (format nil "~,2F" (state-delivery-ratio e s)))
          (cons "TRAPPING" (format nil "~,2F" (state-trapping-efficiency s)))
          (cons "SCAVENGE" (format nil "~,2F" (state-scavenging-efficiency s)))
          (cons "MISFIRE" (if (zerop cycles) "-"
                              (format nil "~D%"
                                      (round (* 100 (/ (engine-state-misfires s)
                                                       cycles))))))
          :rule
          ;; One decimal, because the control is continuous now: rounding
          ;; to whole percent would show two different settings as the
          ;; same number and make the fine keys look broken.
          (cons "THROTTLE" (format nil "~,1F%" (* 100 throttle)))
          (cons "LOAD" (if load-name (string-upcase (string load-name)) "-"))
          (cons "SOUND" (or sound "-"))
          (cons "STEPS" (if quality (string-upcase (string quality)) "-"))
          ;; Achieved against requested.  The one number that says whether
          ;; what you are hearing is what you are watching.
          (cons "REALTIME" (if realtime
                               (format nil "~,2FX" realtime)
                               "-"))
          (cons "TIME" (format nil "~,4FX" speed))
          (cons "SECTION" (if section (format nil "~,1F MM" (* 1d3 section)) "OFF"))
          (cons "STATE" (cond (paused "PAUSED")
                              (drive "DRIVING")
                              (brake "BRAKING")
                              ((< (abs omega) 0.05d0) "STOPPED")
                              (t "COASTING")))
          (cons "FPS" (format nil "~D" (round fps))))))

(defparameter *throttle-slider-width* 200.0f0)
(defparameter *throttle-slider-height* 12.0f0)

(defun throttle-slider-rect (vw vh)
  "Where the throttle control is, in framebuffer pixels: (values x y w h).

One definition, called both by the code that draws the slider and by the
code that decides whether the mouse landed on it.  A control whose
picture and whose hit box are worked out in two places is a control that
works until somebody moves it, and then goes on looking exactly right
while responding to clicks an inch away."
  (values (float (max 330.0 (- vw 250.0)) 1.0f0)
          (float (- vh 21.0) 1.0f0)
          *throttle-slider-width*
          *throttle-slider-height*))

(defun throttle-slider-fraction (vw vh px py &key (pad 10.0))
  "The throttle (PX PY) selects, or NIL if the pointer is not on the
slider.  PAD widens the hit box beyond the drawn track, because a 12-pixel
target is a target most people miss."
  (multiple-value-bind (x y w h) (throttle-slider-rect vw vh)
    (when (and (<= (- x pad) px (+ x w pad))
               (<= (- y pad) py (+ y h pad)))
      (max 0.0d0 (min 1.0d0 (/ (- (float px 1.0d0) x) (float w 1.0d0)))))))

(defun draw-throttle-slider (h vw vh throttle &key grabbed)
  "The throttle as something you can take hold of.

Drawn as a track, a fill and a knob rather than as a bare bar: a bar is a
gauge and reads as output, and this one is an input.  The knob is what
says so."
  (declare (type hud h))
  (multiple-value-bind (x y w hh) (throttle-slider-rect vw vh)
    (let* ((f (max 0.0f0 (min 1.0f0 (float throttle 1.0f0))))
           (knob-w 5.0f0)
           ;; Kept wholly inside the track, so at 0% and 100% the knob is
           ;; flush with the end rather than hanging off it.
           (kx (+ x (* f (- w knob-w)))))
      (hud-text h x (- y 13.0) "THROTTLE" :scale 1.5
                :r 0.58 :g 0.63 :b 0.70)
      ;; track, fill, knob
      (hud-quad h x y w hh 1.0 1.0 1.0 (if grabbed 0.18 0.10))
      (hud-quad h x y (* w f) hh 0.35 0.72 0.45 0.95)
      (hud-quad h kx (- y 2.0) knob-w (+ hh 4.0)
                0.92 0.96 0.94 (if grabbed 1.0 0.85))
      ;; The number, because a slider you are dragging to a particular
      ;; value is a slider that has to say what the value is.
      (hud-text h (+ x w 8.0) (- y 1.0)
                (format nil "~,1f%" (* 100 f)) :scale 1.5
                :r 0.92 :g 0.94 :b 0.97))))

(defparameter *kick-hint* "KICKSTART WITH UP-KEY"
  "The one thing a newcomer needs before anything else on screen means
much.  It lives here beside *ENGINE-KEYS* rather than in the window, for
the same reason that legend does: what the overlay says is part of the
frame, and a string a test can only reach by opening a window is a string
no test will check.")

(defparameter *hud-hint-color* '(0.96 0.74 0.38)
  "The amber a panel title uses.  The hint is the one piece of text on
screen that is asking to be read rather than waiting to be consulted, so
it borrows the colour the eye has already been taught to go to.")

(defparameter *hud-hint-scale* 3.0f0
  "Larger than the panels, which are at 2.0.  A hint the size of the
telemetry is a hint that reads as more telemetry.")

(defun hud-hint-rect (text vw vh &key (scale *hud-hint-scale*))
  "Where the hint box goes, in framebuffer pixels: (values x y w h).

Centred across the window and set down in the lower third, which is the
one band that is neither panel nor bottom furniture: the two panels are
anchored to the top corners and the exhaust bar and the throttle live in
the last twenty pixels or so.  Its own function for the same reason
THROTTLE-SLIDER-RECT is — so a test can say where it lands without
needing a GL context to look."
  (let* ((scale (float scale 1.0f0))
         (adv (* 4.0f0 scale))
         (pad (* 5.0f0 scale))
         (w (+ (* 2 pad) (* adv (length text))))
         (h (+ (* 2 pad) (* 5.0f0 scale))))
    (values (max 0.0f0 (* 0.5f0 (- (float vw 1.0f0) w)))
            (- (* 0.72f0 (float vh 1.0f0)) (* 0.5f0 h))
            w h)))

(defun hud-hint (h text vw vh &key (scale *hud-hint-scale*))
  "One line over the scene, boxed so it stays legible against an engine.

Drawn rather than printed to the terminal because the person who needs it
is looking at the window.  Nothing here decides *when* it is shown: the
window owns that, and passes the text or NIL."
  (declare (type hud h))
  (multiple-value-bind (x y w hh) (hud-hint-rect text vw vh :scale scale)
    (let ((pad (* 5.0f0 (float scale 1.0f0))))
      (apply #'hud-quad h x y w hh *hud-panel-bg*)
      (destructuring-bind (r g b a) *hud-panel-border*
        (hud-quad h x y w 1.0 r g b a)
        (hud-quad h x (+ y hh -1.0) w 1.0 r g b a)
        (hud-quad h x y 1.0 hh r g b a)
        (hud-quad h (+ x w -1.0) y 1.0 hh r g b a))
      (destructuring-bind (r g b) *hud-hint-color*
        (hud-text h (+ x pad) (+ y pad) text :scale scale :r r :g g :b b)))
    (values w hh)))

(defun draw-engine-hud (h e s vw vh &key (fps 0.0) (speed 1.0) section
                                         paused drive brake (keys t)
                                         (throttle 0.0) (ignition t)
                                         (sound nil) (quality nil)
                                         (realtime nil) (load-name nil)
                                         (throttle-grabbed nil)
                                         (hint nil))
  "Both panels, plus the exhaust-opening bar along the bottom.

HINT is a string drawn once across the middle, or NIL for none.  It
defaults to NIL so that the generated pictures — which come through here
too, from RENDER-ENGINE-FAMILY and the poster — cannot pick up a
first-run prompt aimed at somebody sitting in front of a window."
  (declare (type hud h))
  (let ((theta (engine-state-theta s)))
    (hud-reset h)
    (hud-panel h 14.0 14.0
               (engine-hud-rows e s :fps fps :speed speed :section section
                                    :paused paused :drive drive :brake brake
                                    :throttle throttle :ignition ignition
                                    :sound sound :quality quality
                                    :realtime realtime :load-name load-name)
               :title "ENGINE" :scale 2.0)
    ;; The legend goes on the *right*, anchored to that edge rather than
    ;; stacked under the telemetry.  Stacked, the two panels together are
    ;; taller than a default window and the keys fall off the bottom —
    ;; which is a poor fate for the one panel whose whole job is to tell a
    ;; newcomer what the window responds to.
    (when keys
      (multiple-value-bind (kw kh) (hud-panel-size *engine-keys*
                                                   :title "KEYS" :scale 2.0)
        (declare (ignore kh))
        (hud-panel h (- vw kw 14.0) 14.0 *engine-keys*
                   :title "KEYS" :scale 2.0)))
    ;; The exhaust's open area as a bar along the bottom.  Port area is
    ;; the one quantity on screen with a natural full scale, and at M3
    ;; this is the row you watch during blowdown.
    (let* ((p (port-of e :exhaust))
           (frac (/ (port-area e p theta) (port-full-area p))))
      (hud-text h 14.0 (- vh 32.0) "EXHAUST OPEN" :scale 1.5
                :r 0.58 :g 0.63 :b 0.70)
      (hud-bar h 14.0 (- vh 19.0) (min 300.0 (- vw 28.0)) 9.0 frac
               0.86 0.42 0.18))
    ;; and the throttle, which is a *control* and not only a readout —
    ;; see THROTTLE-SLIDER-RECT.
    (draw-throttle-slider h vw vh throttle :grabbed throttle-grabbed)
    ;; Last before the flush, so it sits over everything else it overlaps.
    (when hint
      (hud-hint h hint vw vh))
    (hud-draw h vw vh)))

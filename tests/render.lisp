;;;; tests/render.lisp — renderer tests.
;;;;
;;;; Split from the core suite because these need cl-opengl loaded, and
;;;; the GL ones need a driver.  The PNG tests and the kinematics test do
;;;; not, and run anywhere.
;;;;
;;;; Skipping is the last resort, not the plan.  Mesa's llvmpipe provides
;;;; a 4.5 core context in software, so `make test-render-mesa` runs this
;;;; entire suite on a machine with no GPU at all — slowly, which does not
;;;; matter for a few small frames.  A skip therefore means the
;;;; environment is misconfigured, not that the machine is modest.
;;;;
;;;; Which GL actually ran is printed when the suite loads, because "the
;;;; render tests passed" is not a useful statement on its own: passing on
;;;; llvmpipe and passing on an RTX 3070 are different claims, and a log
;;;; that does not say which one it made cannot be read later.

(defpackage #:cl-piston/render-test
  (:use #:cl #:fiveam)
  (:export #:render))

(in-package #:cl-piston/render-test)

(def-suite render)
(in-suite render)

(defun about= (a b &optional (eps 1.0d-6))
  (< (abs (- (float a 1.0d0) (float b 1.0d0))) eps))

(defmacro is-about (a b &optional (eps 1.0d-6))
  `(is (about= ,a ,b ,eps) "~a is not ~a (within ~a)" ,a ,b ,eps))

;;; Frames the tests draw are kept rather than deleted.  This is a
;;; graphics project: when a render test fails the first question is
;;; always "what did it look like?", and a temporary file that has
;;; already been unlinked cannot answer it.  They are small, and out/ is
;;; ignored by git.
(defparameter *test-output-directory* #p"out/tests/")

(defun test-png-path (name)
  (merge-pathnames name (ensure-directories-exist *test-output-directory*)))

;;; --------------------------------------------------------------- PNG

(defun decode-png-header (path)
  "(values width height bit-depth colour-type) read back from a PNG."
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (let ((sig (make-array 8 :element-type '(unsigned-byte 8))))
      (read-sequence sig in)
      (assert (equalp sig #(137 80 78 71 13 10 26 10)) () "Bad PNG signature")
      (dotimes (i 8) (read-byte in))    ; IHDR length + type
      (flet ((u32 () (let ((v 0)) (dotimes (i 4 v)
                                    (setf v (+ (* v 256) (read-byte in)))))))
        (let* ((w (u32)) (h (u32))
               (depth (read-byte in)) (ctype (read-byte in)))
          (values w h depth ctype))))))

(test png-header-round-trips
  "A well-formed header with the right dimensions.  The width of 7 is not
arbitrary: 7 × 3 bytes is not a multiple of four, so this is also the
test that catches a pack-alignment mistake in the readback."
  (let* ((w 7) (h 5)
         (px (make-array (* w h 3) :element-type '(unsigned-byte 8)))
         (path (test-png-path "png-test.png")))
    (dotimes (i (length px)) (setf (aref px i) (mod (* i 37) 256)))
    (pist:write-png path px w h :channels 3)
    (multiple-value-bind (rw rh depth ctype) (decode-png-header path)
      (is (= rw w))
      (is (= rh h))
      (is (= depth 8))
      (is (= ctype 2)))))                ; truecolour

(test png-rgba-is-colour-type-six
  (let* ((w 4) (h 4)
         (px (make-array (* w h 4) :element-type '(unsigned-byte 8)
                                   :initial-element 200))
         (path (test-png-path "png-rgba.png")))
    (pist:write-png path px w h :channels 4)
    (multiple-value-bind (rw rh depth ctype) (decode-png-header path)
      (declare (ignore rw rh depth))
      (is (= ctype 6)))))

(test crc32-and-adler32-are-the-published-values
  "Pinned against the canonical check values, because a checksum that is
wrong in a consistent way produces files that only this project can read."
  (let ((abc (map '(simple-array (unsigned-byte 8) (*)) #'char-code "abc"))
        (check (map '(simple-array (unsigned-byte 8) (*)) #'char-code
                    "123456789")))
    (is (= #x352441C2 (pist:crc32 abc)))
    (is (= #xCBF43926 (pist:crc32 check)))
    (is (= #x024D0127 (pist:adler32 abc)))))

;;; ---------------------------------------------------------------- GL
;;;
;;; From here on a context is needed.  Each test asks for one and skips
;;; if it cannot have one — see the file header on why a skip is a
;;; misconfiguration rather than a modest machine.

(defvar *gl-checked* nil)
(defvar *gl-available* nil)

(defun gl-required-p ()
  "True when the environment says a missing GL context is a *failure*.

Set by `make test-render-ci`.  Skipping is the graceful answer on a
developer machine with no driver installed, and exactly the wrong one in
CI: a container whose Mesa EGL driver is missing would otherwise produce
a green run that verified no rendering at all — which is a worse outcome
than a red one, because nobody looks twice at green."
  (let ((v (uiop:getenv "CL_PISTON_REQUIRE_GL")))
    (and v (string/= v "") (string/= v "0"))))

(defun gl-available-p ()
  "True if a headless 4.5 core context can be created *and* has a version
string.  The second half is the libGL trap (§5.8): a context that answers
NIL to glGetString is worse than no context, because it renders black
without erroring."
  (unless *gl-checked*
    (setf *gl-checked* t
          *gl-available*
          (handler-case
              (pist:with-headless-gl (c :width 32 :height 32)
                (let ((info (pist:gl-info)))
                  (when (getf info :version)
                    (format t "~&; render suite backend: ~a | ~a~%"
                            (getf info :version) (getf info :renderer))
                    t)))
            (error (e)
              (format t "~&; no GL context: ~a~%" e)
              nil))))
  *gl-available*)

(defun no-gl (&optional (what "this test"))
  "What to do when there is no context: fail under CI, skip otherwise."
  (if (gl-required-p)
      (fail "CL_PISTON_REQUIRE_GL is set but no GL context is available, so ~
             ~a could not run.  In a container this usually means the Mesa ~
             EGL driver is missing — libegl-mesa0 and libgl1-mesa-dri." what)
      (skip "no GL context available")))

(defmacro with-gl-or-skip ((var &rest options) &body body)
  `(if (gl-available-p)
       (pist:with-headless-gl (,var ,@options) ,@body)
       (no-gl)))

(test gl-context-reports-a-version
  "The libGL trap's direct guard.  A NIL version means GL resolved
against a library with no current context, and every frame after it would
be black with nothing signalled."
  (with-gl-or-skip (c :width 64 :height 64)
    (let ((info (pist:gl-info)))
      (is-true (getf info :version) "glGetString(GL_VERSION) returned NIL")
      (is-true (getf info :glsl) "no shading language version"))))

(test offscreen-target-is-complete
  (with-gl-or-skip (c :width 64 :height 64)
    (pist:with-offscreen (o 64 48)
      (is (= 64 (pist:offscreen-width o)))
      (is (= 48 (pist:offscreen-height o)))
      ;; a bound, complete target reads back the right number of bytes
      (pist:bind-offscreen o)
      (gl:clear-color 0.0 0.0 0.0 1.0)
      (gl:clear :color-buffer-bit)
      (is (= (* 64 48 3) (length (pist:read-offscreen o)))))))

(test clear-colour-actually-reaches-the-pixels
  "The smallest possible end-to-end check, and the one that fails first
when a context is bad: clear to a known colour, read it back."
  (with-gl-or-skip (c :width 32 :height 32)
    (pist:with-offscreen (o 16 16)
      (pist:bind-offscreen o)
      (gl:clear-color 0.2 0.4 0.6 1.0)
      (gl:clear :color-buffer-bit)
      (gl:finish)
      (let ((px (pist:read-offscreen o)))
        (is (= 51 (aref px 0)))          ; 0.2 * 255
        (is (= 102 (aref px 1)))
        (is (= 153 (aref px 2)))))))

(test shader-compile-error-carries-the-log
  "A GLSL error without the driver's log next to it is close to useless."
  (with-gl-or-skip (c :width 32 :height 32)
    (signals error
      (pist:compile-shader :fragment-shader
                           "#version 450 core
                            void main() { this is not glsl }"))))

;;; ------------------------------------------------------- §5.2 meshes
;;;
;;; No GL needed for any of these: a mesh is an array of numbers until
;;; somebody uploads it.  They run on a machine with no driver, which is
;;; where most of the mistakes a generated mesh makes are catchable.

(defparameter *parts*
  '(:crankcase :barrel :head :crank :flywheel :rod :piston
    ;; §5.9's ancillaries, added at M4.1
    :plug :exhaust-stub :carburettor :throttle-slide :magneto))

(defun build-part (e name)
  (ecase name
    (:crankcase (pist:make-crankcase-mesh e))
    (:barrel (pist:make-barrel-mesh e))
    (:head (pist:make-head-mesh e))
    (:crank (pist:make-crank-mesh e))
    (:flywheel (pist:make-flywheel-mesh e))
    (:rod (pist:make-rod-mesh e))
    (:piston (pist:make-piston-mesh e))
    (:plug (pist:make-plug-mesh e))
    (:exhaust-stub (pist:make-exhaust-stub-mesh e))
    (:carburettor (pist:make-carburettor-mesh e))
    (:throttle-slide (pist:make-throttle-slide-mesh e))
    (:magneto (pist:make-magneto-mesh e))))

(test every-part-is-a-closed-solid
  "**The test the mesh builder exists to pass.**  Enclosed volume by the
divergence theorem is positive only if the surface closes *and* every
triangle is wound outward, so one number catches both of the mistakes a
generated mesh actually makes: a missing face, and a profile traversed
the wrong way round.

Both were made while writing render/mesh.lisp, and both were found here
rather than by looking at a picture — an inside-out solid renders as
something perfectly plausible until the section plane cuts it."
  (let ((e (pist:make-engine)))
    (dolist (name *parts*)
      (let* ((m (build-part e name))
             (v (pist:mesh-volume m)))
        (is-true (> v 0.0d0)
                 "~a encloses ~,3f cm³ — negative or zero means it is ~
                  inside out or has a hole in it" name (* 1d6 v))
        (is-true (pist:mesh-normals-are-unit-p m) "~a has a non-unit normal" name)
        (is-true (> (pist:mesh-triangle-count m) 0))))))

(test the-flywheel-is-the-disc-it-claims-to-be
  "A part whose volume has a closed form, checked against it.  The mesh
is a 64-sided prism inscribed in the circle, so it comes out a fraction
*under* π·r²·w — and by the amount a 64-gon should, not by an arbitrary
amount."
  (let* ((e (pist:make-engine))
         (m (pist:make-flywheel-mesh e))
         (r (pist:engine-flywheel-radius e))
         (w (pist:engine-flywheel-width e))
         (analytic (* pi r r w))
         (measured (pist:mesh-volume m))
         (n 64)
         ;; area of a regular n-gon inscribed in radius r, over the circle
         (inscribed (/ (* n (sin (/ (* 2 pi) n)) 0.5d0) pi)))
    (is-about (* analytic inscribed) measured (* 1d-3 analytic))))

(test parts-are-the-size-the-parameter-block-says
  "Tolerances are 1 µm rather than the 1 nm used elsewhere, and that is not
slack: mesh vertices are single-float (§4.2 — they are going into a vertex
buffer), and near 0.1 m a single-float step is about 7 nm.  Asking for
more precision than the storage has is a test that fails for a reason
that has nothing to do with the geometry."
  (let ((e (pist:make-engine)))
    ;; the piston fills the bore, less a running clearance
    (multiple-value-bind (x0 y0 z0 x1 y1 z1) (pist:mesh-bounds (build-part e :piston))
      (declare (ignore y0 z0 z1))
      (is-about (* 0.5d0 (pist:engine-bore e)) x1 0.001d0)
      (is-about (- (* 0.5d0 (pist:engine-bore e))) x0 0.001d0)
      (is-about 0.0d0 y1 1d-6))                ; built with the crown at zero
    ;; the barrel runs from the deck to the crown's TDC height
    (multiple-value-bind (x0 y0 z0 x1 y1 z1) (pist:mesh-bounds (build-part e :barrel))
      (declare (ignore x0 z0 x1 z1))
      (is-about (pist:engine-deck-height e) y0 1d-6)
      (is-about (pist:crown-tdc-height e) y1 1d-6))
    ;; and the rod is the length §3.2 integrates
    (multiple-value-bind (x0 y0 z0 x1 y1 z1) (pist:mesh-bounds (build-part e :rod))
      (declare (ignore x0 z0 x1 z1))
      (is-true (< y0 0.0d0))                   ; big end straddles the origin
      (is-about (pist:engine-rod e) (- y1 0.009d0) 0.001d0))))

(test the-geometry-follows-the-parameter-block
  "**§2.1, as a test.**  Change the stroke and the drawing must change with
it — because there is one parameter block and the mesh builder reads
*it*, not a copy.  A renderer with its own dimensions would pass every
other test in this file and still be drawing a different engine from the
one being simulated."
  (let* ((a (pist:make-engine :stroke-mm 39.2d0))
         (b (pist:make-engine :stroke-mm 50.0d0)))
    ;; a longer stroke puts the crown higher at TDC and the deck lower
    (is-true (> (pist:crown-tdc-height b) (pist:crown-tdc-height a)))
    (is-true (< (pist:engine-deck-height b) (pist:engine-deck-height a)))
    ;; so the barrel is taller
    (flet ((barrel-height (e)
             (multiple-value-bind (x0 y0 z0 x1 y1 z1)
                 (pist:mesh-bounds (pist:make-barrel-mesh e))
               (declare (ignore x0 z0 x1 z1))
               (- y1 y0))))
      (is-true (> (barrel-height b) (barrel-height a))
               "a 50 mm stroke did not make a taller barrel than a 39.2 mm one"))
    ;; and the crank throw follows too
    (flet ((throw-radius (e)
             (multiple-value-bind (x0 y0 z0 x1 y1 z1)
                 (pist:mesh-bounds (pist:make-crank-mesh e))
               (declare (ignore x0 y0 z0 x1 z1))
               y1)))
      (is-true (> (throw-radius b) (throw-radius a))))))

(test the-inlet-window-is-where-the-skirt-uncovers-it
  "The one place the drawing and the physics describe the same edge from
opposite ends.  §3.3 derives the inlet's *timing* from a crown descent;
§5.2 has to draw a window that the *skirt* uncovers at exactly that
descent.  If the two disagree, the timing stays right and the picture
lies — which is the failure §2.1 exists to prevent, and the only way to
catch it is to state the identity."
  (let* ((e (pist:make-engine))
         (p (pist:port-of e :inlet))
         (theta (pist:crank-angle-at-descent e (pist:port-threshold p))))
    ;; at the threshold descent the skirt's lower edge is exactly at the
    ;; window's bottom edge, so the window has just closed
    (is-about (- (pist:port-window-top e p) (pist:port-height p))
              (pist:skirt-bottom-height e theta) 1d-12)
    (is-about 0.0d0 (pist:port-uncovered-depth e p theta) 1d-12)
    ;; and at TDC the skirt has cleared the whole window
    (is-true (>= (pist:skirt-bottom-height e 0.0d0) (pist:port-window-top e p)))
    (is-about (pist:port-height p) (pist:port-uncovered-depth e p 0.0d0) 1d-12)))

(test the-barrel-has-a-hole-where-each-port-is
  "The windows are real openings, not painted patches (§5.2).  A tube with
holes in it encloses less than the same tube without them, by about the
volume of the material removed — so the difference is checkable without
looking at a single pixel."
  (let* ((e (pist:make-engine))
         (ri (* 0.5d0 (pist:engine-bore e)))
         (ro (pist:engine-barrel-radius e))
         (solid (pist:make-barrel-mesh (pist:make-engine :ports (list
                  (pist:make-port :name :exhaust :kind :crown
                                  :threshold-mm 23.7d0 :height-mm 0.0d0
                                  :width-mm 25.0d0)))))
         (ported (pist:make-barrel-mesh e))
         (removed (- (pist:mesh-volume solid) (pist:mesh-volume ported))))
    ;; every window contributes roughly (arc × height × wall thickness)
    (let ((expected
            (loop for p in (pist:engine-ports e)
                  sum (* (pist:port-count p)
                         (* 2.0d0 (asin (min 1.0d0 (/ (* 0.5d0 (pist:port-width p)) ri))))
                         (* 0.5d0 (+ ri ro))
                         (pist:port-height p)
                         (- ro ri)))))
      (is-true (> removed (* 0.6d0 expected))
               "only ~,2f cm³ of wall was removed; the windows should take ~
                about ~,2f" (* 1d6 removed) (* 1d6 expected))
      (is-true (< removed (* 1.5d0 expected))
               "~,2f cm³ removed is far more than the ~,2f the windows are"
               (* 1d6 removed) (* 1d6 expected)))))

;;; ---------------------------------------------- §5.1 the drawn frame
;;;
;;; From here a context is needed again.  These are the tests that say the
;;; scene reaches the screen; the ones above say the geometry is right
;;; before it gets there.

(defun frame-stats (px)
  "(values mean spread distinct) over a captured frame."
  (let ((sum 0) (lo 255) (hi 0) (seen (make-hash-table)))
    (dotimes (i (length px))
      (let ((v (aref px i)))
        (incf sum v) (setf lo (min lo v) hi (max hi v) (gethash v seen) t)))
    (values (/ (float sum) (length px)) (- hi lo) (hash-table-count seen))))

(test the-engine-is-drawn-and-is-shaded
  "M2's acceptance criterion in one test: the parts of §5.2 go through the
program of §5.1 into a multisampled FBO and come back as a shaded frame.

Checks structure rather than pixels.  Pinning an image would pin a
lighting decision, and the lighting is going to change at M4 when there
is glowing gas behind the piston."
  (with-gl-or-skip (c :width 320 :height 240)
    (pist:with-offscreen (o 320 240)
      (let ((s (pist:make-engine-scene)))
        (unwind-protect
             (progn
               (pist:bind-offscreen o)
               (gl:clear-color 0.0 0.0 0.0 1.0)
               (gl:clear :color-buffer-bit :depth-buffer-bit)
               (pist:draw-engine s pist:*engine* 0.9d0
                                 (pist:frame-engine-camera pist:*engine*
                                                           :width 320 :height 240)
                                 :section 0.0d0)
               (gl:finish)
               (multiple-value-bind (mean spread distinct)
                   (frame-stats (pist:read-offscreen o))
                 (is-true (> mean 8.0) "frame is essentially black (mean ~,1f)" mean)
                 (is-true (< mean 245.0) "frame is essentially white (mean ~,1f)" mean)
                 (is-true (> spread 120) "almost no contrast (~d levels apart)" spread)
                 ;; a shaded solid has a continuum of levels; a flat fill
                 ;; or a broken program has a handful
                 (is-true (> distinct 60)
                          "only ~d distinct byte values — is anything being ~
                           shaded?" distinct)))
          (pist:destroy-scene s))))))

(defun capture-at (o s theta &key (section 0.0d0))
  (pist:bind-offscreen o)
  (gl:clear-color 0.0 0.0 0.0 1.0)
  (gl:clear :color-buffer-bit :depth-buffer-bit)
  (pist:draw-engine s pist:*engine* theta
                    (pist:frame-engine-camera pist:*engine*
                                              :width (pist:offscreen-width o)
                                              :height (pist:offscreen-height o))
                    :section section)
  (gl:finish)
  (copy-seq (pist:read-offscreen o)))

(defun fraction-differing (a b)
  (/ (float (loop for i below (length a) count (/= (aref a i) (aref b i))))
     (length a)))

(test the-mechanism-moves-with-the-crank
  "§2.1 again, on the far side of the GPU: two crank angles must produce
two different pictures.  If they do not, the model matrices are not
reaching the shader and the engine is a photograph."
  (with-gl-or-skip (c :width 300 :height 240)
    (pist:with-offscreen (o 300 240)
      (let ((s (pist:make-engine-scene)))
        (unwind-protect
             (let ((tdc (capture-at o s 0.0d0))
                   (bdc (capture-at o s pi)))
               ;; 2%, not 20%.  Most of the frame is background, barrel and
               ;; crankcase, none of which move; what moves is the piston,
               ;; rod and crank, and in a sectioned view much of that is
               ;; behind the cut.  A few per cent of bytes changing is what
               ;; a moving mechanism in a static case actually looks like,
               ;; and a threshold set by intuition rather than by measuring
               ;; would have failed a working renderer.
               (is-true (> (fraction-differing tdc bdc) 0.02)
                        "TDC and BDC frames differ in only ~,1f% of bytes"
                        (* 100 (fraction-differing tdc bdc))))
          (pist:destroy-scene s))))))

(test the-section-plane-opens-the-engine
  "§5.3.  Cutting must change the picture, and must change it a lot — a
clip plane that silently failed to enable would leave the two frames
identical, which is a mistake with no other symptom."
  (with-gl-or-skip (c :width 300 :height 240)
    (pist:with-offscreen (o 300 240)
      (let ((s (pist:make-engine-scene)))
        (unwind-protect
             (let ((whole (capture-at o s 0.9d0 :section nil))
                   (cut (capture-at o s 0.9d0 :section 0.0d0)))
               (is-true (> (fraction-differing whole cut) 0.10)
                        "sectioning changed only ~,1f% of the frame"
                        (* 100 (fraction-differing whole cut))))
          (pist:destroy-scene s))))))

(test a-headless-frame-reaches-a-file
  "The whole M2 graphics path, as `make smoke` runs it.

RENDER-ENGINE-PNG builds its own offscreen target but *not* its own
context — the caller owns that, because the caller is the one that knows
whether it is a window or a test.  Calling it without one gets a
framebuffer whose status is literally zero, which is the libGL trap's
symptom wearing a different hat."
  (with-gl-or-skip (c :width 320 :height 240)
    (let ((path (pist:render-engine-png (test-png-path "m2-frame.png")
                                        :width 320 :height 240)))
      (is-true (probe-file path))
      (multiple-value-bind (w h) (decode-png-header path)
        (is (= 320 w))
        (is (= 240 h))))))

(test the-poster-draws
  "The flat section on the front of the README (render/poster.lisp).

It is documentation rather than simulation, but it is a GLSL program with
twenty uniforms and it is regenerated by a Makefile target nobody runs
often — so a shader that stopped compiling would be discovered by a
reader of the README rather than by the suite."
  (with-gl-or-skip (c :width 240 :height 320)
    (pist:with-offscreen (o 240 320)
      (pist:draw-poster o :theta 0.9d0)
      (multiple-value-bind (mean spread distinct)
          (frame-stats (pist:read-offscreen o))
        (is-true (> mean 8.0) "poster is essentially black (mean ~,1f)" mean)
        (is-true (> spread 120) "poster has almost no contrast" )
        (is-true (> distinct 60) "only ~d distinct levels in the poster"
                 distinct))
      ;; and it tracks the crank like everything else (§2.1)
      (let ((a (progn (pist:draw-poster o :theta 0.0d0)
                      (copy-seq (pist:read-offscreen o))))
            (b (progn (pist:draw-poster o :theta pi)
                      (copy-seq (pist:read-offscreen o)))))
        (is-true (> (fraction-differing a b) 0.02)
                 "the poster does not move with the crank")))))

;;; ------------------------------------------------------- §5.7 the HUD

(test the-hud-panels-draw-their-text
  "**The test the HUD's own bug earned.**  A panel is a background quad
with glyphs on top of it, and the first version drew the background and
lost every glyph — because the overlay inherited depth testing from
DRAW-ENGINE, the background wrote depth 0.5, and the text sat at exactly
that depth and failed GL_LESS.

The box appeared and the text did not, which points nowhere near the
depth buffer.  So the check is specific: draw a panel over a frame the
engine has already been drawn into, and require substantially more
coverage than the background alone would give."
  (with-gl-or-skip (c :width 360 :height 300)
    (pist:with-offscreen (o 360 300)
      (let ((s (pist:make-engine-scene))
            (h (pist:make-hud))
            (st (pist:make-state :rpm 2400 :theta 2.1d0)))
        (unwind-protect
             (progn
               (pist:bind-offscreen o)
               (gl:clear-color 0.0 0.0 0.0 1.0)
               (gl:clear :color-buffer-bit :depth-buffer-bit)
               ;; the engine first, so depth testing is on when the HUD runs
               (pist:draw-engine s pist:*engine* 2.1d0
                                 (pist:frame-engine-camera pist:*engine*
                                                           :width 360 :height 300)
                                 :section 0.0d0)
               (let ((without (copy-seq (pist:read-offscreen o))))
                 ;; READ-OFFSCREEN resolves the multisample target and
                 ;; leaves the *resolve* framebuffer bound, so anything
                 ;; drawn after it goes to the wrong buffer and is
                 ;; overwritten by the next resolve.  Re-bind before
                 ;; drawing again.  Cost this test a run to find, and it
                 ;; would cost the same anywhere else that reads a frame
                 ;; back mid-way through building it.
                 (pist:bind-offscreen o)
                 (pist:draw-engine-hud h pist:*engine* st 360 300
                                       :fps 60.0 :speed 0.25 :section 0.0d0)
                 (gl:finish)
                 (let* ((with (pist:read-offscreen o))
                        (changed (fraction-differing without with)))
                   ;; The two panels cover perhaps a fifth of a 360x300
                   ;; frame; if only their backgrounds landed it would be
                   ;; that fifth at a uniform value.  Requiring a large
                   ;; change is what distinguishes "a box appeared" from
                   ;; "a box with writing in it appeared".
                   (is-true (> changed 0.10)
                            "the HUD changed only ~,1f% of the frame"
                            (* 100 changed))
                   ;; and the glyphs must be brighter than the panel they
                   ;; sit on, which a depth-failed glyph never is
                   (let ((bright (loop for i below (length with)
                                       count (> (aref with i) 180))))
                     (is-true (> bright 400)
                              "only ~d bright pixels — the text is missing"
                              bright)))))
          (pist:destroy-hud h)
          (pist:destroy-scene s))))))

(test the-telemetry-reads-the-model
  "Every row is computed from the engine on the spot (§2.1).  Spot-checks
that the readout agrees with the functions it claims to be reporting —
a HUD that kept its own running totals would be a second, quieter
simulation that could drift from the first."
  (let* ((e (pist:make-engine))
         (st (pist:make-state :rpm 2400 :theta 2.1d0))
         (rows (pist:engine-hud-rows e st :fps 60.0 :speed 0.25))
         (find (lambda (label)
                 (cdr (find-if (lambda (r) (and (consp r) (string= (car r) label)))
                               rows)))))
    (is (string= (format nil "~D" (round (pist:state-rpm st)))
                 (funcall find "RPM")))
    (is (string= (format nil "~,2F MM" (* 1d3 (pist:piston-descent e 2.1d0)))
                 (funcall find "DESCENT")))
    ;; at 120° the exhaust is well open and the transfer has only just
    ;; cracked — the blowdown window of §3.1, as a readout
    (is (string/= "SHUT" (funcall find "EXHAUST")))
    (is (string= "SHUT" (funcall find "INLET")))))

;;; ------------------------------------------------- §5.4 the charge field
;;;
;;; No GL needed: the field is an array of numbers until somebody draws
;;; it, and everything that matters about it is checkable here.

(defun field-region-totals (f region)
  "(values fresh burned) summed over one region."
  (let ((fr 0d0) (bu 0d0))
    (dotimes (j (pist:charge-field-ny f) (values fr bu))
      (dotimes (i (pist:charge-field-nx f))
        (when (= region (pist:cell-region f i j))
          (let ((k (+ i (* j (pist:charge-field-nx f)))))
            (incf fr (aref (pist:charge-field-fresh f) k))
            (incf bu (aref (pist:charge-field-burned f) k))))))))

(defun run-with-field (&key (rpm 5000) (throttle 0.9d0) (settle 0.3d0)
                            (ticks 0) (field-dt 2.5d-4))
  "Settle the engine, seed a field, and tick both.  Returns (f e s)."
  (let* ((e (pist:make-engine))
         (s (pist:make-state :engine e :rpm rpm))
         (f (pist:make-charge-field e)))
    (pist:run-engine! e s settle :controls (list :throttle throttle))
    (pist:charge-seed f e s)
    (dotimes (i ticks)
      (pist:run-engine! e s field-dt :controls (list :throttle throttle))
      (pist:charge-step f e s field-dt :throttle throttle))
    (values f e s)))

(test the-field-never-disagrees-with-the-model
  "**§5.4's guardrail, and the whole reason the picture is allowed to
exist.**  The field distributes gas; it does not own any.  After every
step its totals are scaled to the model's actual masses, so it can be
wrong about *where* the charge is and can never be wrong about how much
there is or what it is made of.

If this test fails, the picture has become a second simulation."
  (multiple-value-bind (f e s) (run-with-field :ticks 600)
    (declare (ignore e))
    (multiple-value-bind (fr bu) (field-region-totals f pist:+region-cylinder+)
      (is-about (pist:state-cyl-fresh s) fr
                (max 1d-15 (* 1d-6 (pist:state-cyl-fresh s))))
      (is-about (pist:state-cyl-burned s) bu
                (max 1d-15 (* 1d-6 (pist:state-cyl-burned s)))))
    (multiple-value-bind (fr bu) (field-region-totals f pist:+region-crankcase+)
      (is-about (pist:state-case-fresh s) fr
                (max 1d-15 (* 1d-6 (pist:state-case-fresh s))))
      (is-about (pist:state-case-burned s) bu
                (max 1d-15 (* 1d-6 (pist:state-case-burned s)))))))

(test the-regions-follow-the-piston
  "The piston sweeps through the field twice a revolution, so which cells
are gas is not a static property of the grid."
  (let* ((e (pist:make-engine))
         (f (pist:make-charge-field e))
         (r (* 0.5d0 (pist:engine-bore e))))
    (flet ((at (theta x y)
             (pist:update-charge-regions f e theta)
             ;; nearest cell
             (let* ((nx (pist:charge-field-nx f)) (ny (pist:charge-field-ny f))
                    (bi 0) (bj 0) (bd 1d9))
               (dotimes (j ny) (dotimes (i nx)
                 (let ((d (+ (expt (- (pist:cf-cell-x f i) x) 2)
                             (expt (- (pist:cf-cell-y f j) y) 2))))
                   (when (< d bd) (setf bd d bi i bj j)))))
               (pist:cell-region f bi bj))))
      ;; At TDC the gas is the clearance volume — *above* the crown's TDC
      ;; height, between it and the head.  The field's first version
      ;; stopped at the crown and so had nowhere to put it.
      (is (= pist:+region-cylinder+
             (at 0d0 0d0 (+ (pist:crown-tdc-height e) 0.002d0))))
      ;; and at BDC the same place is still cylinder, with far more below it
      (is (= pist:+region-cylinder+
             (at pi 0d0 (+ (pist:crown-tdc-height e) 0.002d0))))
      ;; two millimetres *below* the crown at TDC is the piston itself
      (is (= pist:+region-solid+
             (at 0d0 0d0 (- (pist:crown-tdc-height e) 0.006d0))))
      ;; and outside the bore, above the deck, is metal too
      (is (= pist:+region-solid+ (at pi (* 1.3d0 r) (pist:crown-tdc-height e)))))))

(test scavenging-shows-fresh-charge-arriving-on-the-transfer-side
  "**What M4 is for.**  The model knows how much fresh charge crossed the
transfer port; it cannot know that the transfer and the exhaust are on
opposite sides of the bore.  Putting the source and the sink where they
really are is what turns §3.8's coefficients into something you can
watch — so the test is that, mid-scavenge, the fresh charge is *not*
evenly spread: it is on the transfer side, with burned gas ahead of it on
the exhaust side."
  ;; wind to mid-scavenge, around 220° after top dead centre
  (multiple-value-bind (f e s) (run-with-field :settle 0.3d0)
    (let ((throttle 0.9d0) (dt 2.5d-4))
      (loop repeat 20000
            until (let ((d (/ (* 180 (pist:engine-state-theta s)) pi)))
                    (and (> d 215d0) (< d 232d0)))
            do (pist:run-engine! e s dt :controls (list :throttle throttle))
               (pist:charge-step f e s dt :throttle throttle))
      ;; fresh mass on each side of the bore, in the cylinder only
      (let ((left 0d0) (right 0d0))
        (dotimes (j (pist:charge-field-ny f))
          (dotimes (i (pist:charge-field-nx f))
            (when (= pist:+region-cylinder+ (pist:cell-region f i j))
              (let ((v (aref (pist:charge-field-fresh f)
                             (+ i (* j (pist:charge-field-nx f))))))
                (if (< (pist:cf-cell-x f i) 0d0) (incf left v) (incf right v))))))
        (is-true (> (+ left right) 0d0) "no fresh charge in the cylinder at all")
        (is-true (> left (* 1.5d0 right))
                 "fresh charge is spread evenly (~,3e left, ~,3e right) — the ~
                  loop is not carrying it" left right)))))

(test the-flame-is-the-heat-release
  "§5.5.  The kernel's radius comes from integrating the Wiebe burned mass
fraction into a volume, so it cannot be out of step with the combustion —
it *is* the combustion.

Also a regression.  Between the spark and the start of heat release there
is an ignition delay (§3.5), and through it the flame must not exist yet.
It did: BURN-ELAPSED returns nearly 2π before the burn begins, which reads
as `not yet` to a rate and as `finished` to a fraction, so WIEBE reported
the charge fully burned and the kernel appeared at full size the instant
the plug fired — then collapsed to nothing when combustion actually
started.  The physics never saw it, because the first law uses the rate."
  (let* ((e (pist:make-engine))
         (s (pist:make-state :engine e :rpm 6000)))
    (is (= 0d0 (pist:flame-radius e s)) "a stopped engine has a flame")
    (pist:run-engine! e s 0.3d0 :controls '(:throttle 0.9d0))
    ;; wind to the spark
    (loop repeat 400000 until (pist:engine-state-burning s)
          do (pist:run-engine! e s 2d-6 :controls '(:throttle 0.9d0)))
    (is-true (pist:engine-state-burning s) "it never lit")
    ;; through the ignition delay there is a spark but no flame
    (is (= 0d0 (pist:flame-radius e s))
        "the kernel exists during the ignition delay")
    (is (= 0d0 (pist:burn-fraction e s)))
    ;; then it grows, and keeps growing
    (loop repeat 200000 until (> (pist:flame-radius e s) 0d0)
          do (pist:run-engine! e s 2d-6 :controls '(:throttle 0.9d0)))
    (let ((early (pist:flame-radius e s)))
      (is-true (> early 0d0))
      (pist:run-engine! e s 3d-5 :controls '(:throttle 0.9d0))
      (let ((later (pist:flame-radius e s)))
        (is-true (> later early)
                 "the kernel did not grow: ~,4f then ~,4f mm"
                 (* 1d3 early) (* 1d3 later))
        ;; and never larger than the engine it is inside
        (is-true (< later (pist:engine-bore e)))))))

(test the-short-circuit-is-visible-at-the-exhaust-port
  "**M4's acceptance criterion.**  §5.4 calls a ribbon of fresh mixture
going straight out of the exhaust the single most valuable thing in the
whole picture, because it is the thing a diagram cannot show.

It is also the thing the field got wrong twice.  The loop template on its
own carried every incoming parcel round the cylinder and showed *perfect*
displacement — no fresh charge at the exhaust at all — while the model was
reporting a trapping efficiency of 0.59, which is two fifths of the
delivered charge going out of the pipe.  Placed hard against the port
instead, it made the gas there 99% fresh while the cylinder was 13% fresh,
which is as implausible the other way.

So the test is a *relationship*, not a number: mid-scavenge there must be
real fresh charge at the exhaust, and its concentration must be in the
same neighbourhood as the cylinder's own."
  (multiple-value-bind (f e s) (run-with-field :settle 0.3d0)
    (let ((throttle 0.9d0) (dt 2.5d-4)
          (p (pist:port-of (pist:make-engine) :exhaust)))
      (loop repeat 20000
            until (let ((d (/ (* 180 (pist:engine-state-theta s)) pi)))
                    (and (> d 175d0) (< d 200d0)))
            do (pist:run-engine! e s dt :controls (list :throttle throttle))
               (pist:charge-step f e s dt :throttle throttle))
      (let* ((ex-x (* 0.75d0 0.5d0 (pist:engine-bore e)))
             (ex-y (- (pist:port-window-top e p)
                      (* 0.5d0 (pist:port-height p))))
             (r (* 0.22d0 (pist:engine-bore e)))
             (fr 0d0) (bu 0d0))
        (dotimes (j (pist:charge-field-ny f))
          (dotimes (i (pist:charge-field-nx f))
            (when (= pist:+region-cylinder+ (pist:cell-region f i j))
              (when (< (+ (expt (- (pist:cf-cell-x f i) ex-x) 2)
                          (expt (- (pist:cf-cell-y f j) ex-y) 2))
                       (* r r))
                (let ((k (+ i (* j (pist:charge-field-nx f)))))
                  (incf fr (aref (pist:charge-field-fresh f) k))
                  (incf bu (aref (pist:charge-field-burned f) k)))))))
        (let ((share (/ fr (max 1d-30 (+ fr bu))))
              (cyl (/ (pist:state-cyl-fresh s)
                      (max 1d-30 (+ (pist:state-cyl-fresh s)
                                    (pist:state-cyl-burned s))))))
          (is-true (> (+ fr bu) 0d0) "there is no gas at the exhaust port")
          (is-true (> share 0.10d0)
                   "only ~,3f of the gas at the exhaust is fresh — the ~
                    short circuit is invisible" share)
          (is-true (< share 0.99d0)
                   "~,3f of the gas at the exhaust is fresh, which is more ~
                    short circuit than the model has" share)
          ;; and in the same neighbourhood as the cylinder's own fraction
          (is-true (< (abs (- share cyl)) 0.45d0)
                   "port ~,3f against cylinder ~,3f — the picture and the ~
                    model have parted company" share cyl))))))

;;; ------------------------------------------------ §5.9 the ancillaries

(test the-plug-and-the-flame-share-one-electrode
  "**Why the plug is physics rather than decoration.**  §3.5 fires a spark
and §5.5's kernel grows from the electrode rather than from the middle of
the chamber.  At M4 the position existed and the model did not; the moment
the model arrived the two had to be made to agree, and they agree by
reading one number rather than by being kept in step."
  (let ((e (pist:make-engine)))
    (multiple-value-bind (px py) (pist:electrode-position e)
      (multiple-value-bind (fx fy) (pist:plug-position e)
        (is-about px fx 1d-12)
        (is-about py fy 1d-12))
      ;; and it is inside the chamber, not in the head casting or the bore
      (is-about 0d0 px 1d-12)
      ;; Inside the *chamber*, which is not the same as inside the head.
      ;; The head was eight millimetres thick — about the chamber's own
      ;; depth — and threading a real half-inch-reach plug through it put
      ;; the electrode four millimetres below the crown at top dead
      ;; centre, where the piston would have hit it.
      (is-true (> py (pist:crown-tdc-height e))
               "the electrode is below the crown at TDC — the piston would ~
                hit it on the first revolution")
      (is-true (< py (pist:chamber-height e))
               "the electrode is buried in the head casting, not in the gas")
      (is-true (pist:electrode-clears-the-piston-p e)))))

(test the-ancillaries-are-where-their-ports-are
  "Each bolts to the port it serves, at the height that port actually sits
at — so moving a port in §3.1 moves the part with it."
  (let* ((e (pist:make-engine))
         (ex (pist:port-of e :exhaust))
         (in (pist:port-of e :inlet)))
    (is-about (- (pist:port-window-top e ex) (* 0.5d0 (pist:port-height ex)))
              (pist:exhaust-stub-centre e) 1d-12)
    (is-about (- (pist:port-window-top e in) (* 0.5d0 (pist:port-height in)))
              (pist:carburettor-centre e) 1d-12)
    ;; and they leave the engine on opposite sides
    (multiple-value-bind (x0 y0 z0 x1 y1 z1)
        (pist:mesh-bounds (pist:make-exhaust-stub-mesh e))
      (declare (ignore y0 z0 y1 z1))
      (is-true (> x1 (pist:engine-barrel-radius e)) "the stub does not stick out")
      (is-true (> x0 0d0) "the stub is on the wrong side"))
    (multiple-value-bind (x0 y0 z0 x1 y1 z1)
        (pist:mesh-bounds (pist:make-carburettor-mesh e))
      (declare (ignore y0 z0 y1 z1))
      (is-true (< x0 (- (pist:engine-barrel-radius e))))
      (is-true (< x1 0d0) "the carburettor is on the wrong side"))))

(test the-throttle-slide-is-the-one-part-a-control-moves
  "§5.9's reason for modelling the carburettor at all: §8.2's throttle
should be seen to move something.  Everything else in the engine is
positioned by the crank."
  (let* ((e (pist:make-engine))
         (shut (pist:throttle-slide-matrix e 0d0 0d0))
         (open (pist:throttle-slide-matrix e 0d0 1d0)))
    ;; the slide rises as the throttle opens, and by about a bore
    (is-about 0d0 (aref shut 13) 1d-9)
    (is-about (pist:engine-carburettor-bore e) (aref open 13) 1d-6)
    ;; and the crank angle does not move it
    (is-about (aref open 13) (aref (pist:throttle-slide-matrix e pi 1d0) 13)
              1d-9)))

;;; --------------------------------------------------------------------
;;; §5.9 — ambient occlusion
;;; --------------------------------------------------------------------

(defun capture-ao (o s theta on)
  (pist:bind-offscreen o)
  (gl:clear-color 0.0 0.0 0.0 1.0)
  (gl:clear :color-buffer-bit :depth-buffer-bit)
  (pist:draw-engine s pist:*engine* theta
                    (pist:frame-engine-camera pist:*engine*
                                              :width (pist:offscreen-width o)
                                              :height (pist:offscreen-height o))
                    :section 0.0d0 :ambient-occlusion on)
  (gl:finish)
  (copy-seq (pist:read-offscreen o)))

(test ambient-occlusion-removes-light-and-only-removes-light
  "§5.9.  Occlusion is a statement about how much of the sky reaches a
point, so switching it on can only ever make a pixel darker.  A pixel
that gets *brighter* means the estimate is being read as light rather
than as shadow — which is exactly what a silhouette halo is, and what an
earlier version of this pass produced by dropping background taps out of
the average instead of counting them as unoccluded."
  (with-gl-or-skip (c :width 320 :height 240)
    (pist:with-offscreen (o 320 240)
      (let ((s (pist:make-engine-scene)))
        (unwind-protect
             (let* ((off (capture-ao o s 1.9d0 nil))
                    (on (capture-ao o s 1.9d0 t))
                    (brighter 0) (darker 0) (worst 0))
               (loop for i below (length off)
                     for d = (- (aref off i) (aref on i))
                     do (cond ((> d 1) (incf darker) (setf worst (max worst d)))
                              ((< d -1) (incf brighter))))
               ;; A handful of pixels may cross a rounding boundary the
               ;; other way; a halo is thousands.
               (is-true (< brighter (/ (length off) 500))
                        "~d subpixels got *brighter* with occlusion on" brighter)
               (is-true (> darker (/ (length off) 100))
                        "occlusion changed almost nothing (~d subpixels)" darker)
               (is-true (> worst 12)
                        "the deepest occlusion is only ~d levels — too weak to ~
                         separate anything" worst))
          (pist:destroy-scene s))))))

(test ambient-occlusion-leaves-the-background-alone
  "Nothing was drawn there, so there is nothing to occlude.  This is the
test that fails if the depth prepass is empty and every pixel reads as
fully enclosed, or if the disc taps wrap round the edge of the screen."
  (with-gl-or-skip (c :width 320 :height 240)
    (pist:with-offscreen (o 320 240)
      (let ((s (pist:make-engine-scene)))
        (unwind-protect
             (let ((off (capture-ao o s 1.9d0 nil))
                   (on (capture-ao o s 1.9d0 t)))
               ;; The corners are background at this framing.
               (dolist (corner (list 0 (- (length off) 3)))
                 (loop for k below 3
                       do (is (= (aref off (+ corner k)) (aref on (+ corner k)))
                              "background subpixel ~d changed: ~d -> ~d"
                              (+ corner k) (aref off (+ corner k))
                              (aref on (+ corner k))))))
          (pist:destroy-scene s))))))

(test the-occlusion-buffer-follows-the-viewport
  "One scene draws at half a dozen sizes — the gallery does, and a
resizable window does it continuously.  The AO target has to be
reallocated when that happens, or the estimate is sampled at the wrong
scale for every frame after the first."
  (with-gl-or-skip (c :width 320 :height 240)
    (let ((s (pist:make-engine-scene)))
      (unwind-protect
           (dolist (size '((320 . 240) (200 . 150) (320 . 240)))
             (pist:with-offscreen (o (car size) (cdr size))
               (capture-ao o s 1.9d0 t)
               (let ((a (pist:scene-ao s)))
                 (is-true a "no AO target was made at ~dx~d"
                          (car size) (cdr size))
                 (is (= (pist:ao-target-width a) (car size)))
                 (is (= (pist:ao-target-height a) (cdr size))))))
        (pist:destroy-scene s)))))

;;; --------------------------------------------------------------------
;;; §6 — the exhaust plume
;;; --------------------------------------------------------------------
;;;
;;; A fluid solver whose only output is a picture is a fluid solver nobody
;;; can check, so every field here is read back and measured.  The
;;; headline number is the divergence the projection leaves behind: an
;;; incompressible solver that does not make its velocity field
;;; divergence-free is not solving the equations it claims to, and the
;;; symptom on screen is "the smoke looks a bit odd", which is not a
;;; symptom anybody can act on.

(defun %plume-mouth (e)
  (pist:v3 (+ (* 0.92d0 (pist:engine-barrel-radius e))
              (pist:engine-exhaust-stub-length e))
           (pist:exhaust-stub-centre e) 0.0d0))

(defun %rms (a)
  (sqrt (/ (reduce #'+ (map 'list (lambda (x) (* x x)) a)) (length a))))

(defmacro with-plume ((var &key (cells-x 24)) &body body)
  `(let ((,var (pist:make-fluid :cells-x ,cells-x)))
     (unwind-protect (progn ,@body)
       (pist:destroy-fluid ,var))))

(defun %inject-jet (f &key (dt (/ 1.0d0 120)) (speed 25.0d0)
                           (temperature 900.0d0) (density 40.0d0))
  (let ((e pist:*engine*))
    (pist:fluid-inject f dt :mouth (%plume-mouth e) :axis (pist:v3 1 0 0)
                            :radius (* 0.5d0 (pist:engine-exhaust-stub-bore e))
                            :speed speed :density density
                            :temperature temperature)))

(defun %density-centroid (f)
  "(values x y z) in cells, weighted by smoke density, or NIL if empty."
  (let ((d (pist:fluid-read f :density))
        (sx 0.0d0) (sy 0.0d0) (sz 0.0d0) (sw 0.0d0))
    (dotimes (z (pist:fluid-nz f))
      (dotimes (y (pist:fluid-ny f))
        (dotimes (x (pist:fluid-nx f))
          (let ((w (aref d (pist:fluid-cell-index f x y z))))
            (incf sx (* w x)) (incf sy (* w y)) (incf sz (* w z))
            (incf sw w)))))
    (when (> sw 1.0d-6)
      (values (/ sx sw) (/ sy sw) (/ sz sw)))))

(test the-plume-grid-has-cubic-cells
  "Every gradient in every kernel divides by *one* cell size.  A grid
whose cells are not cubes makes each of them wrong by a different factor
per axis, and the result still looks like a plume — so the resolution is
given on one axis only and the other two are derived."
  (let* ((e pist:*engine*))
    (dolist (nx '(16 24 40 72))
      (destructuring-bind (gx gy gz) (pist:fluid-grid-for e nx)
        (multiple-value-bind (origin size) (pist:fluid-domain e)
          (declare (ignore origin))
          (let ((hx (/ (pist:v3x size) gx))
                (hy (/ (pist:v3y size) gy))
                (hz (/ (pist:v3z size) gz)))
            ;; The bound is not a taste in tolerances.  The cell count on
            ;; an axis is a rounding of length/h, so it is off by at most
            ;; half a cell, and the cell size that results is off by at
            ;; most that half spread over the whole axis: 0.5/n relative.
            ;; A flat percentage would pass at high resolution and fail at
            ;; low for a grid that is as cubic as an integer count allows.
            (is (< (abs (- hy hx)) (* (/ 0.5 gy) hx 1.05))
                "at nx=~d the cell is ~,4f tall against ~,4f wide (n=~d)"
                nx hy hx gy)
            (is (< (abs (- hz hx)) (* (/ 0.5 gz) hx 1.05))
                "at nx=~d the cell is ~,4f deep against ~,4f wide (n=~d)"
                nx hz hx gz)))))))

(test still-air-stays-still
  "Nothing injected, so nothing may happen.  This is the test that fails
when a field is left uninitialised — the obstacle grid was, once, and the
symptom was random no-slip cells scattered through the domain that
differed on every run."
  (with-gl-or-skip (c :width 64 :height 64)
    (with-plume (f)
      (dotimes (i 5) (pist:fluid-step f (/ 1.0d0 120)))
      (let ((v (pist:fluid-read f :velocity))
            (d (pist:fluid-read f :density))
            (tt (pist:fluid-read f :temperature)))
        (is (< (reduce #'max (map 'list #'abs v)) 1.0d-3)
            "still air acquired a velocity of ~,4f m/s"
            (reduce #'max (map 'list #'abs v)))
        (is (< (reduce #'max d) 1.0d-3) "smoke appeared from nowhere")
        (is (< (abs (- (reduce #'min tt) pist:*fluid-ambient-temperature*)) 1.0)
            "air cooled below ambient on its own")
        (is (< (abs (- (reduce #'max tt) pist:*fluid-ambient-temperature*)) 1.0)
            "air warmed above ambient on its own")))))

(test the-projection-removes-the-divergence
  "§6.1's whole reason for existing.  A jet is injected, which leaves a
field full of sources, and the projection has to take them out.

Measured rather than assumed, because the failure is silent: the first
version of this solver put all three velocity components at the cell
centre, which makes the divergence and gradient operators inconsistent
with the Laplacian the Jacobi sweeps solve.  It converged beautifully to
the answer to the wrong question, and the plume still looked like a
plume."
  (with-gl-or-skip (c :width 64 :height 64)
    (flet ((reduction (iterations)
             (with-plume (f)
               (%inject-jet f)
               (pist:fluid-max-divergence f)
               (let ((before (%rms (pist:fluid-read f :divergence))))
                 (pist:fluid-project f (/ 1.0d0 120) :iterations iterations)
                 (pist:fluid-max-divergence f)
                 (let ((after (%rms (pist:fluid-read f :divergence))))
                   (is (> before 1.0)
                       "the injection did not make any divergence (~,3f)" before)
                   (values (/ before (max 1d-9 after)) before after))))))
      ;; Given enough sweeps to actually converge, the residual has to
      ;; collapse.  This is the assertion that catches inconsistent
      ;; operators: those converge to the answer to a different question,
      ;; so their reduction stalls near 1x no matter how long they run.
      (multiple-value-bind (factor before after) (reduction 120)
        (is (> factor 100)
            "120 sweeps cut rms divergence from ~,3f to ~,3f — only ~,1fx, ~
             and a converging projection cuts it by orders of magnitude"
            before after factor))
      ;; And what the *shipped* sweep count buys, which is a different
      ;; and weaker claim.  Jacobi is a local smoother: the sweeps needed
      ;; grow with the grid, so 40 gives 87x at cells-x 48, 53x at 72 and
      ;; 38x at 96 — a threshold pinned tight against one resolution is a
      ;; threshold that fails the day the source changes shape, which is
      ;; exactly how this one first went red.
      (multiple-value-bind (factor before after) (reduction 40)
        (is (> factor 25)
            "the shipped ~d sweeps cut rms divergence from ~,3f to ~,3f, ~
             only ~,1fx" pist:*fluid-jacobi-iterations* before after factor)))))

(test more-sweeps-remove-more-divergence
  "The signature that separates a converging solver from a broken one.
With inconsistent operators the residual is the same after twenty sweeps
and after five hundred; with consistent ones it falls."
  (with-gl-or-skip (c :width 64 :height 64)
    (let (coarse fine)
      (with-plume (f)
        (%inject-jet f)
        (pist:fluid-project f (/ 1.0d0 120) :iterations 10)
        (pist:fluid-max-divergence f)
        (setf coarse (%rms (pist:fluid-read f :divergence))))
      (with-plume (f)
        (%inject-jet f)
        (pist:fluid-project f (/ 1.0d0 120) :iterations 80)
        (pist:fluid-max-divergence f)
        (setf fine (%rms (pist:fluid-read f :divergence))))
      (is (< fine (* 0.5 coarse))
          "80 sweeps (~,3f) did not beat 10 (~,3f)" fine coarse))))

(test a-jet-carries-its-smoke-downstream
  "The exhaust leaves along +x, so the smoke has to as well.  Catches a
sign error in the advection trace, and the half-cell offset in the
staggered sampler — both of which move the plume in a direction nobody
asked for."
  (with-gl-or-skip (c :width 64 :height 64)
    (with-plume (f)
      (let ((mouth-x (/ (- (pist:v3x (%plume-mouth pist:*engine*))
                           (pist:v3x (pist:fluid-origin f)))
                        (pist:fluid-h f))))
        (dotimes (i 20)
          (%inject-jet f)
          (pist:fluid-step f (/ 1.0d0 120)))
        (multiple-value-bind (cx) (%density-centroid f)
          (is-true cx "no smoke in the domain at all")
          (when cx
            (is (> cx (+ mouth-x 1.0))
                "smoke centroid at x=~,1f cells is not downstream of the ~
                 mouth at x=~,1f" cx mouth-x)))))))

(test hot-gas-rises
  "§6.3's third consequence: buoyancy reads the gas temperature, which is
a model output.  Injected with no jet velocity at all, so the only thing
that can move it is the temperature difference."
  (with-gl-or-skip (c :width 64 :height 64)
    (with-plume (f)
      (let (y-cold y-hot)
        (dotimes (i 24)
          (%inject-jet f :speed 0.0d0 :temperature 300.0d0)
          (pist:fluid-step f (/ 1.0d0 60)))
        (setf y-cold (nth-value 1 (%density-centroid f)))
        (pist:fluid-reset f)
        (dotimes (i 24)
          (%inject-jet f :speed 0.0d0 :temperature 1100.0d0)
          (pist:fluid-step f (/ 1.0d0 60)))
        (setf y-hot (nth-value 1 (%density-centroid f)))
        (is-true (and y-cold y-hot) "no smoke to weigh")
        (when (and y-cold y-hot)
          (is (> y-hot y-cold)
              "hot gas (~,2f) did not end up above cold gas (~,2f)"
              y-hot y-cold))))))

;;; --- §6.2, the engine as a boundary ---------------------------------

(test the-engine-blocks-the-air
  "§6.2.  The plume does not float through the cylinder, and the way that
is arranged is the castings being no-slip obstacles in the grid.  A field
that came out empty would leave the plume sailing through the engine; one
that came out full would make the domain a brick.  Both look like a
solver bug and neither is."
  (with-gl-or-skip (c :width 64 :height 64)
    (with-plume (f :cells-x 40)
      (let* ((n (* (pist:fluid-nx f) (pist:fluid-ny f) (pist:fluid-nz f)))
             (solid (pist:fluid-voxelise-engine f))
             (s (pist:fluid-read f :solid))
             (h (pist:fluid-h f))
             (o (pist:fluid-origin f)))
        (flet ((at (wx wy wz)
                 (aref s (pist:fluid-cell-index
                          f (floor (- wx (pist:v3x o)) h)
                          (floor (- wy (pist:v3y o)) h)
                          (floor (- wz (pist:v3z o)) h)))))
          (is (< 0.005 (/ solid (float n)) 0.25)
              "~,1f% of the domain came out solid" (* 100.0 (/ solid n)))
          ;; on the barrel axis, half way up the finned section
          (is (= 1.0 (at 0.0d0 0.08d0 0.0d0)) "the barrel is not solid")
          (is (= 1.0 (at 0.0d0 0.0d0 0.0d0)) "the crankcase is not solid")
          ;; well past the stub mouth, where the plume has to be able to go
          (is (= 0.0 (at 0.20d0 0.09d0 0.0d0))
              "the air past the exhaust mouth is blocked")
          (is (= 0.0 (at 0.0d0 0.30d0 0.0d0))
              "the air above the engine is blocked"))))))

(test the-fins-are-in-the-grid-as-fins
  "The acceptance criterion is that the plume wraps the cooling fins.
That needs the fin annulus to be *neither* empty nor solid: eight fins
2.2 mm thick at 7.9 mm pitch are 28% metal, and supersampling each cell
turns that into alternating blocked and open bands the flow can catch
on.  Point-sampling the centre would decide the whole stack on which
side of a fin each centre happened to land."
  (let* ((e pist:*engine*)
         (h 0.0036d0)                     ; the live grid's cell
         (r (* 0.5d0 (+ (pist:engine-barrel-radius e)
                        (pist:engine-fin-radius e))))
         (deck (pist:engine-deck-height e))
         (top (pist:crown-tdc-height e))
         (n 0) (solid 0))
    ;; a vertical line through the middle of the fin annulus
    (loop for y from (+ deck 0.008d0) below (- top 0.006d0) by h
          do (incf n)
             (when (>= (pist:engine-solid-fraction e (- r (/ h 2)) y (- (/ h 2)) h)
                       0.5d0)
               (incf solid)))
    (is (> n 8) "not enough samples up the barrel (~d)" n)
    (is (< 0.15 (/ solid (float n)) 0.85)
        "the fin annulus came out ~,0f% solid — it has to be neither ~
         a smooth cylinder nor open air" (* 100.0 (/ solid n)))))

;;; --- §6.3, the coupling ---------------------------------------------

(defun %exhaust-trace (&key (rpm 3000) (throttle 0.5d0) (samples 96)
                            (revolutions 2))
  "Sample the exhaust jet over whole revolutions.  Returns a list of
(theta speed temperature smoke)."
  (let* ((e pist:*engine*)
         (s (pist:make-state :engine e :rpm rpm)))
    (dotimes (i 40)
      (pist:run-engine! e s (/ 1.0d0 200) :controls (list :throttle throttle)))
    ;; Stepped by a fixed crank *angle*, not a fixed time.  The engine
    ;; speeds up and slows down within the cycle — that is §3.9's whole
    ;; point — so a fixed time step walks the samples off the angles they
    ;; are supposed to land on, and two revolutions sampled that way do
    ;; not line up with each other even when the engine is perfectly
    ;; periodic.
    (let ((dtheta (/ (* revolutions 2 pi) samples)))
      (loop repeat samples
            do (pist:run-engine! e s (/ dtheta (pist:engine-state-omega s))
                                 :controls (list :throttle throttle))
            collect (multiple-value-bind (speed tg smoke)
                        (pist:exhaust-jet e s :throttle throttle)
                      (list (mod (pist:engine-state-theta s) (* 2 pi))
                            speed tg smoke))))))

(test the-plume-source-pulses-once-per-revolution
  "§6.3's first consequence, and the one nothing in the code arranges.
The exhaust port opens once per revolution because the piston uncovers it
once per revolution, so the source switches on and off once per
revolution.  There is no puff generator anywhere in §6.

Counting *every* interval of outflow gives more than one per turn, and
that is not a defect: after the blowdown and the scavenge there is a
second, much weaker flow as the rising piston pushes the last of the
residual out before the port closes.  It is real, it is small, and it is
not what anybody means by a puff.  So the test counts the pulses that
would be *visible* — runs reaching a quarter of the revolution's peak —
and separately checks the thing that makes it a pulse train at all: that
the whole signal repeats, turn for turn."
  (let* ((samples 96)
         (trace (%exhaust-trace :revolutions 2 :samples samples))
         (peak (reduce #'max (mapcar #'second trace)))
         (threshold (* 0.25 peak))
         (major 0) (in nil) (loud nil))
    (is (> peak 20.0d0) "the exhaust barely opened (peak ~,1f m/s)" peak)
    ;; walk the runs of outflow, counting the ones that get loud
    (dolist (row trace)
      (let ((open (> (second row) 0.5d0)))
        (cond ((and open (not in)) (setf in t loud (> (second row) threshold)))
              ((and open in) (when (> (second row) threshold) (setf loud t)))
              ((and (not open) in)
               (when loud (incf major))
               (setf in nil loud nil)))))
    (when (and in loud) (incf major))
    (is (= 2 major)
        "~d visible pulses in two revolutions (peak ~,1f m/s)" major peak)
    ;; and the signal is periodic in one revolution
    (let* ((half (floor samples 2))
           (worst 0.0d0))
      (dotimes (i half)
        (let ((a (second (nth i trace)))
              (b (second (nth (+ i half) trace))))
          (setf worst (max worst (/ (abs (- a b)) (max 1.0d0 peak))))))
      (is (< worst 0.15)
          "the two revolutions differ by up to ~,0f% of peak — the source ~
           is not periodic in one turn" (* 100 worst)))))

(test the-blowdown-is-hot-and-clean-and-the-scavenge-is-smoky
  "§6.3's second consequence: the blue haze of a two-stroke *is* the
short-circuit loss, made visible outside the engine.

The order within one pulse is the evidence.  What leaves first is burned
products under pressure — fast, very hot, and barely smoky.  What leaves
later is the fresh charge that crossed the cylinder without being
trapped — slower, much cooler, and carrying nearly all of the smoke.
Neither is arranged; both fall out of the cylinder's composition at the
moment the gas goes past the port."
  (let* ((trace (remove-if (lambda (r) (< (second r) 0.5d0))
                           (%exhaust-trace :revolutions 1 :samples 64)))
         (peak (first (sort (copy-list trace) #'> :key #'second))))
    (is-true peak "the exhaust never opened")
    (when peak
      (let* ((hottest (first (sort (copy-list trace) #'> :key #'third)))
             (smokiest (first (sort (copy-list trace) #'> :key #'fourth))))
        ;; the fastest gas is among the hottest, and it is not the smokiest
        (is (> (third peak) 1000.0d0)
            "the blowdown pulse left at only ~,0f K" (third peak))
        (is (< (fourth peak) (* 0.5 (fourth smokiest)))
            "the fastest gas (smoke ~,2f) was as smoky as the smokiest ~
             (~,2f) — blowdown should be burned products"
            (fourth peak) (fourth smokiest))
        (is (< (third smokiest) (third hottest))
            "the smokiest gas (~,0f K) was not cooler than the hottest ~
             (~,0f K)" (third smokiest) (third hottest))))))

(test smoke-is-the-unburned-fraction-plus-the-oil
  "The one place a number in §6 is a *look* rather than a measurement is
the gain, and it is isolated so that the shape around it can be checked.
With nothing unburned leaving, the smoke is the oil in the fuel and
nothing else — which is why a perfectly scavenged two-stroke still
hazes."
  (let* ((e pist:*engine*)
         (s (pist:make-state :engine e :rpm 3000)))
    (dotimes (i 60) (pist:run-engine! e s (/ 1.0d0 200)
                                      :controls (list :throttle 0.5d0)))
    ;; Step until the port is actually flowing.  Sampling at whatever
    ;; instant the settling loop happened to stop leaves the exhaust shut
    ;; about two thirds of the time, and a test that asserts nothing
    ;; passes just as green as one that does.
    (let ((found nil))
      (dotimes (i 400)
        (pist:run-engine! e s (/ 1.0d0 4000) :controls (list :throttle 0.5d0))
        (when (plusp (nth-value 3 (pist:exhaust-jet e s :throttle 0.5d0)))
          (setf found t)
          (return)))
      (is-true found "the exhaust never opened in a whole cycle")
      (when found
        ;; drive the cylinder composition to fully burned: nothing
        ;; unburned is leaving, so all that is left is the oil
        (setf (pist:state-cyl-fresh s) 0.0d0)
        (multiple-value-bind (speed tg smoke mdot)
            (pist:exhaust-jet e s :throttle 0.5d0)
          (declare (ignore speed tg))
          (is (plusp mdot) "no flow to measure")
          ;; A concentration now, not a rate: the soot loading of the gas
          ;; leaving, which does not depend on how fast it is leaving.  How
          ;; much reaches the air is this times the jet that carries it,
          ;; and the jet is the fluid's business.
          (let ((expected (* pist:*plume-smoke-gain*
                             pist:*plume-oil-fraction*)))
            (is (< (abs (- smoke expected)) (* 1.0d-9 (max 1.0d0 expected)))
                "fully burned exhaust smoked ~,6f, the oil floor is ~,6f"
                smoke expected)
            ;; and with fresh charge going out it must be strictly smokier
            (setf (pist:state-cyl-fresh s) (* 2.0d0 (pist:state-cyl-burned s)))
            (is (> (nth-value 2 (pist:exhaust-jet e s :throttle 0.5d0))
                   (* 5.0d0 expected))
                "short-circuited fresh charge did not raise the smoke")))))))

;;; --- §6.4, drawing it -----------------------------------------------

(defun %run-plume (f &key (steps 60) (throttle 0.55d0) (rpm 3500))
  "Run the engine and the air together, and give back the state."
  (let ((e pist:*engine*)
        (s (pist:make-state :engine pist:*engine* :rpm rpm))
        (dt (/ 1.0d0 120)))
    (dotimes (i 40) (pist:run-engine! e s (/ 1.0d0 200)
                                      :controls (list :throttle throttle)))
    (dotimes (i steps)
      (pist:run-engine! e s dt :controls (list :throttle throttle))
      (pist:fluid-inject-exhaust f e s dt :throttle throttle)
      (pist:fluid-step f dt))
    s))

(defun %charge-gap (f e theta)
  "How far the lowest gas in the cylinder sits above the piston crown,
metres, and how tall the cylinder is at this angle."
  (let* ((nx (pist:charge-field-nx f)) (ny (pist:charge-field-ny f))
         (fr (pist:charge-field-fresh f)) (bu (pist:charge-field-burned f))
         (crown (- (pist:crown-tdc-height e) (pist:piston-descent e theta)))
         (top (pist:chamber-height e))
         (lo nil))
    (pist:update-charge-regions f e theta)
    (dotimes (j ny)
      (dotimes (i nx)
        (when (= (pist:cell-region f i j) pist:+region-cylinder+)
          (let ((m (+ (aref fr (+ i (* j nx))) (aref bu (+ i (* j nx))))))
            (when (> m 1.0d-9)
              (let ((y (pist:cf-cell-y f j)))
                (setf lo (if lo (min lo y) y))))))))
    (values (if lo (- lo crown) (- top crown)) (- top crown))))

(defun %run-charge (&key (rpm 4000) (fps 60) (substeps 1) (throttle 0.4d0)
                         (target 2.1d0))
  "Run the engine for a second stepping the charge field SUBSTEPS times a
frame, then creep to a fixed crank angle.  Returns (values gap span field
engine theta)."
  (let* ((e pist:*engine*)
         (s (pist:make-state :engine e :rpm rpm))
         (f (pist:make-charge-field e))
         (dt (/ 1.0d0 fps)))
    (pist:charge-seed f e s)
    (dotimes (i fps)
      (pist:run-engine! e s dt :controls (list :throttle throttle))
      (dotimes (k substeps)
        (pist:charge-step f e s (/ dt substeps) :throttle throttle)))
    ;; Creep up on a fixed crank angle, so the comparison is between the
    ;; same picture drawn two ways rather than between two moments.
    (loop repeat 20000
          until (< (abs (- (pist:engine-state-theta s) target)) 0.05d0)
          do (pist:run-engine! e s (/ dt 40) :controls (list :throttle throttle))
             (dotimes (k substeps)
               (pist:charge-step f e s (/ dt 40 substeps) :throttle throttle)))
    (multiple-value-bind (gap span) (%charge-gap f e (pist:engine-state-theta s))
      (values gap span))))

(test the-exhaust-only-leaves-while-the-port-is-open
  "The plume's source is the port, and the port is the piston.

Reported from the window as fumes leaving at the wrong piston state,
seeming bound to nothing and puffing every fraction of a second — which
is what a source running on the *renderer's* clock instead of the
engine's looks like.  Two separate things had to be true for it not to.

The gas has to carry a soot *loading* rather than an amount per second,
or what the air ends up holding depends on the step size and not on the
engine; and the air has to advance in steps short against a revolution,
or a step spans a whole exhaust event and smears it into a continuous
haze.  This test is the first: nothing leaves while the port is shut."
  (let* ((e pist:*engine*)
         (s (pist:make-state :engine e :rpm 3000)))
    (dotimes (i 400)
      (pist:run-engine! e s (/ 1.0d0 2000) :controls (list :throttle 0.4d0)))
    (multiple-value-bind (opens closes) (pist:port-timing e (pist:port-of e :exhaust))
      (let ((shut-with-smoke 0) (open-with-smoke 0) (samples 0))
        (dotimes (k 36)
          (let ((target (* k (/ (* 2 pi) 36))))
            (loop repeat 4000
                  until (< (abs (- (pist:engine-state-theta s) target)) 0.02d0)
                  do (pist:run-engine! e s (/ 1.0d0 20000)
                                       :controls (list :throttle 0.4d0)))
            (let* ((theta (pist:engine-state-theta s))
                   ;; the window is symmetric about BDC, so "open" is
                   ;; simply between the two angles
                   (open-p (and (>= theta opens) (<= theta closes))))
              (multiple-value-bind (speed tg smoke) (pist:exhaust-jet e s :throttle 0.4d0)
                (declare (ignore speed tg))
                (incf samples)
                (cond ((and (not open-p) (plusp smoke))
                       (incf shut-with-smoke))
                      ((and open-p (plusp smoke))
                       (incf open-with-smoke)))))))
        (is (> samples 30) "not enough of the cycle was sampled")
        (is (zerop shut-with-smoke)
            "smoke left the pipe at ~d crank angles where the exhaust port ~
             is shut" shut-with-smoke)
        (is (> open-with-smoke 3)
            "only ~d angles inside the open window carried smoke — the ~
             source has been switched off rather than bounded"
            open-with-smoke)))))

(test the-plume-looks-the-same-at-every-time-compression
  "§6 at 0.15x has to be §6 at 1x, more slowly.

The air was stepped by the frame interval scaled by the time
compression, which sounds right and is not.  Semi-Lagrangian advection is
stable at any step and accurate only while a parcel stays near its own
neighbourhood, and a jet offers nothing of the kind: at a sixtieth of a
second the trace runs eighty cells, so cells all over the domain sample
the few near the mouth and copy them.  That does not blur the plume, it
manufactures it — from an identical amount of smoke injected, the field
held twenty-five times more at 1x than over the same two seconds of
simulated time at 0.15x.  Reported from the window as the exhaust only
appearing at full speed.

Neither figure deserves to be called correct without a step fine enough
to resolve the jet, which is some hundred and seventy sub-steps a frame.
What the picture actually requires is weaker and achievable: that it not
depend on how fast the clock is running.  So the air advances in fixed
increments of simulated time with the remainder carried, and this test is
that property."
  (with-gl-or-skip (c :width 64 :height 64)
    (flet ((peak-at (speed)
             (let* ((e pist:*engine*)
                    (frame (/ 1.0d0 60))
                    (elapsed (* frame speed))
                    (frames (round (/ 1.5d0 elapsed)))
                    (f (pist:make-fluid :engine e :cells-x 48))
                    (s (pist:make-state :engine e :rpm 4000))
                    (flux (pist:make-exhaust-flux)))
               (unwind-protect
                    (progn
                      (pist:fluid-voxelise-engine f :engine e)
                      (dotimes (i frames)
                        (pist:run-engine!
                         e s elapsed :controls (list :throttle 0.4d0)
                         :on-step (lambda (st sdt)
                                    (pist:exhaust-flux-accumulate
                                     flux e st sdt :throttle 0.4d0)))
                        (pist:fluid-advance f flux elapsed :engine e))
                      (let ((d (pist:fluid-read f :density)) (mx 0.0))
                        (dotimes (k (length d)) (setf mx (max mx (aref d k))))
                        mx))
                 (pist:destroy-fluid f)))))
      (let ((full (peak-at 1.0d0))
            (slow (peak-at 0.15d0)))
        (is (> full 1.0) "no plume at 1x — nothing was compared")
        (is (> slow 1.0)
            "at 0.15x the densest cell holds ~,3f against ~,3f at 1x — the ~
             plume is gone in slow motion" slow full)
        ;; Not identical: the engine's phase against the fluid's steps
        ;; differs.  Within a factor of two is the claim, against the
        ;; twenty-five it was.
        (is (< 0.5 (/ slow full) 2.0)
            "the plume is ~,1fx denser at 1x than at 0.15x"
            (/ full slow))))))

(test the-gas-follows-the-piston-however-it-was-stepped
  "§5.4's charge fills the cylinder the crank actually made, and does so
whatever step size it was walked there with.

This is the property the field did not have.  The gas following the
piston was written as a *velocity*, and the advection limits its
trace-back to one cell per call so that the scavenge loop does not turn
to mush — while the field is stepped once per frame, and a frame at 60 Hz
covers about two revolutions at 7000 rpm.  The column could not keep up.
Measured at mid-expansion it ended 22.6 mm above the crown with 64% of
the cylinder empty beneath it: on screen, a slab of hot gas hanging under
the head with clear air below, and worse the faster the engine ran.

Step-size independence is the right thing to assert rather than a
tolerance on the gap, because it is what makes the *paused* frame
trustworthy.  A picture that depends on the rate it was drawn at is one
that shows something different from what the model says, and freezing it
freezes the discrepancy.  A remap has this property by construction; a
velocity fighting a limiter cannot."
  (multiple-value-bind (gap1 span) (%run-charge :substeps 1)
    (multiple-value-bind (gap8) (%run-charge :substeps 8)
      (multiple-value-bind (gap64) (%run-charge :substeps 64)
        ;; The gas reaches the piston: within a cell or so, which is as
        ;; close as a cell-centred field can put it.
        (let ((cell (/ span 20)))
          (is (< gap1 (* 4 cell))
              "stepped once a frame, the gas stops ~,1f mm above the crown ~
               with the cylinder ~,1f mm tall"
              (* 1000 gap1) (* 1000 span)))
        ;; And it does not matter how it got there.
        (is (< (abs (- gap1 gap8)) 1.0d-3)
            "one step a frame leaves a ~,2f mm gap and eight leave ~,2f mm ~
             — the picture depends on the frame rate"
            (* 1000 gap1) (* 1000 gap8))
        (is (< (abs (- gap1 gap64)) 1.0d-3)
            "one step a frame leaves a ~,2f mm gap and sixty-four leave ~
             ~,2f mm" (* 1000 gap1) (* 1000 gap64))))))

(test the-throttle-slider-reads-back-where-it-was-drawn
  "§8.2's throttle, as a control rather than a gauge.

The picture and the hit box come from one function on purpose, and this
is the property that being one function is supposed to buy: point at the
place a given throttle is drawn and you get that throttle back.  Written
as two constants in two files it would stay looking right while
responding an inch away, and nothing would complain."
  (dolist (size '((1100 820) (1920 1080) (640 480) (2560 1440)))
    (destructuring-bind (vw vh) size
      (multiple-value-bind (x y w h) (pist:throttle-slider-rect vw vh)
        (is (plusp w) "~dx~d: the slider has no width" vw vh)
        ;; Wholly on screen, or it cannot be grabbed.
        (is (and (<= 0 x) (<= (+ x w) vw) (<= 0 y) (<= (+ y h) vh))
            "~dx~d: the slider at ~,1f,~,1f ~,1fx~,1f is off screen"
            vw vh x y w h)
        (dolist (f '(0.0d0 0.135d0 0.5d0 0.87d0 1.0d0))
          (let* ((px (+ x (* f w)))
                 (py (+ y (* 0.5 h)))
                 (got (pist:throttle-slider-fraction vw vh px py)))
            (is (and got (< (abs (- got f)) 0.02))
                "~dx~d: the point drawn at ~,3f reads back as ~a"
                vw vh f got)))
        ;; And off it, so a click meant for the camera is not swallowed.
        (is (null (pist:throttle-slider-fraction vw vh (- x 60.0) y))
            "~dx~d: a point well left of the slider still hit it" vw vh)
        (is (null (pist:throttle-slider-fraction vw vh (+ x (* 0.5 w))
                                                 (- y 80.0)))
            "~dx~d: a point well above the slider still hit it" vw vh)))))

(test the-kickstart-hint-is-legible-and-out-of-the-way
  "The first-run prompt that tells a newcomer which key starts the engine.

Two things can go wrong with it silently.  The font has no lowercase and
no glyph for most punctuation, and HUD-TEXT draws an unmapped character as
a blank rather than complaining — so a hint could lose half its letters and
still 'work'.  And it is the only thing drawn across the middle of the
window, so it is the only thing that can land on top of the controls."
  ;; Every character has a glyph.  Checked against the ASCII-art table
  ;; rather than the built index, because that is the thing a person edits.
  (loop for ch across (string-upcase pist:*kick-hint*)
        do (is (assoc ch pist:*font-3x5* :test #'char=)
               "the hint wants ~s, which the font has no glyph for" ch))
  (dolist (size '((1100 820) (1920 1080) (640 480) (2560 1440)))
    (destructuring-bind (vw vh) size
      (multiple-value-bind (x y w h)
          (pist:hud-hint-rect pist:*kick-hint* vw vh)
        (is (and (plusp w) (plusp h))
            "~dx~d: the hint box is ~,1fx~,1f" vw vh w h)
        (is (and (<= 0 x) (<= (+ x w) vw) (<= 0 y) (<= (+ y h) vh))
            "~dx~d: the hint at ~,1f,~,1f ~,1fx~,1f is off screen"
            vw vh x y w h)
        ;; Centred, or it does not read as an announcement.
        (is (< (abs (- (+ x (* 0.5 w)) (* 0.5 vw))) 1.0)
            "~dx~d: the hint's centre is at ~,1f, the window's at ~,1f"
            vw vh (+ x (* 0.5 w)) (* 0.5 vw))
        ;; Clear of the throttle, which is a control and must stay
        ;; clickable while the hint is up.
        (multiple-value-bind (sx sy) (pist:throttle-slider-rect vw vh)
          (declare (ignore sx))
          (is (<= (+ y h) sy)
              "~dx~d: the hint reaches ~,1f, the throttle starts at ~,1f"
              vw vh (+ y h) sy))))))

(test no-combustion-makes-no-smoke
  "The rule the smoke model was breaking: a bad burn is smokier, but no
burn at all makes no new smoke.

Visible two-stroke haze is oil turned into an aerosol by being cooked.
Raw mixture pumped through a cold engine leaves as vapour, so an engine
that is turning over without firing emits nothing you can see, however
much unburned charge is going out of the port.

The model had one number answering two questions.  BURNED-FRACTION says
how dirty the exhaust is, and it was also being read as whether there was
any smoke — so an engine that had never fired scored the *maximum*, being
as far from burned as gas can get.  Measured, motored with the spark cut
peaked at 1087 against a running engine's 246, and pumping plain air with
the throttle shut still managed 371: the less it burned the more it
smoked, monotonically, all the way down to an engine that had never run."
  (let ((e pist:*engine*))
    (flet ((peak-smoke (&key (rpm 3000) (throttle 0.25d0) (ignition t)
                             (seconds 0.5d0))
             (let ((s (pist:make-state :engine e :rpm rpm))
                   (dt (/ 1.0d0 240))
                   (peak 0.0d0) (flow 0))
               (dotimes (i (round (/ seconds dt)))
                 (pist:run-engine! e s dt
                                   :controls (list :throttle throttle
                                                   :ignition ignition))
                 (multiple-value-bind (speed tg smoke mdot)
                     (pist:exhaust-jet e s :throttle throttle)
                   (declare (ignore speed tg))
                   (when (plusp mdot) (incf flow))
                   (setf peak (max peak smoke))))
               (values peak flow))))
      ;; Turning over briskly with the spark cut: plenty of exhaust, and
      ;; it must be clean.  The flow count is checked too, because a test
      ;; that passes by having no exhaust at all proves nothing.
      (multiple-value-bind (peak flow) (peak-smoke :ignition nil)
        (is (> flow 10) "no exhaust flow at all — nothing was tested")
        (is (zerop peak)
            "motored with the spark cut, the exhaust still carried ~,2f ~
             of smoke" peak))
      ;; And with the throttle shut as well, which is pure air.
      (multiple-value-bind (peak flow) (peak-smoke :ignition nil :throttle 0.0d0)
        (is (> flow 5) "no exhaust flow at all — nothing was tested")
        (is (zerop peak)
            "pumping plain air, the exhaust carried ~,2f of smoke" peak))
      ;; A stopped engine emits nothing because nothing is moving.
      (is (zerop (peak-smoke :rpm 0))
          "a stopped engine smoked")
      ;; The other half: an engine that *is* burning must still smoke, or
      ;; the gate above has simply turned §6.3 off.
      (is (plusp (peak-smoke :rpm 3000 :ignition t :seconds 2.0d0))
          "a running engine produced no smoke — the combustion gate has ~
           shut off the plume rather than qualifying it"))))

(test combustion-activity-falls-when-the-fire-goes-out
  "The gate has to *decay*, not latch.

BURN-MASS is set at the spark and holds its value until the next one, so
reading it directly would let an engine that fired once go on claiming
that burn for as long as it coasted.  It is latched per cycle instead,
and a misfire explicitly clears it."
  (let* ((e pist:*engine*)
         (s (pist:make-state :engine e :rpm 3000))
         (dt (/ 1.0d0 240)))
    (dotimes (i 480)
      (pist:run-engine! e s dt :controls (list :throttle 0.3d0)))
    (let ((running (pist:state-combustion-activity e s)))
      (is (> running 0.9)
          "a running engine reports combustion activity ~,3f" running)
      ;; Cut the spark and let it coast a couple of cycles.
      (dotimes (i 240)
        (pist:run-engine! e s dt :controls (list :throttle 0.3d0
                                                 :ignition nil)))
      (let ((cut (pist:state-combustion-activity e s)))
        (is (zerop cut)
            "two cycles after the spark was cut, activity is still ~,3f"
            cut)))))

(test smoke-does-not-collect-inside-the-castings
  "§6.2's obstacles are only doing their job if nothing ends up inside
them.  A no-slip cell that still accumulates density is a leak, and on
screen it is a barrel that glows faintly from within."
  (with-gl-or-skip (c :width 64 :height 64)
    (with-plume (f :cells-x 40)
      (pist:fluid-voxelise-engine f)
      (%run-plume f :steps 40)
      (let ((d (pist:fluid-read f :density))
            (s (pist:fluid-read f :solid))
            (worst 0.0) (outside 0.0))
        (dotimes (i (length d))
          (if (> (aref s i) 0.5)
              (setf worst (max worst (aref d i)))
              (setf outside (max outside (aref d i)))))
        (is (> outside 0.01) "no smoke anywhere — nothing was tested")
        (is (< worst (* 0.02 outside))
            "a solid cell holds ~,4f of smoke against ~,4f outside"
            worst outside)))))

(test accumulating-the-exhaust-recovers-the-pulse-a-frame-samples-away
  "§6.3's coupling, sampled at the rate frames actually happen.

A revolution at 7000 rpm is 8.6 ms and a frame at 60 Hz is 16.7 ms, so a
frame spans about two power strokes.  Reading EXHAUST-JET once per frame
therefore lands wherever it lands: the port is shut for most of the
cycle, so about half the frames see no exhaust whatsoever, and the ones
that catch the blowdown see 200 m/s and hold it for the whole frame.  The
mean over many frames is right — it is an unbiased sample — and every
individual frame is wrong, which is the only thing the picture is made
of.

Accumulating over RUN-ENGINE!'s substeps has to fix that *without*
flattening the pulse, and the two claims are checked separately, because
an accumulator that simply returned the long-run average would pass the
first and quietly destroy §6.3."
  (let* ((e pist:*engine*) (fps 60) (dt (/ 1.0d0 fps)) (th 0.25d0))
    (flet ((frames (rpm)
             (let ((sa (pist:make-state :engine e :rpm rpm))
                   (sb (pist:make-state :engine e :rpm rpm))
                   (flux (pist:make-exhaust-flux))
                   (a '()) (b '()))
               (dotimes (i 40)
                 (pist:run-engine! e sa dt :controls (list :throttle th))
                 (push (pist:exhaust-jet e sa :throttle th) a)
                 (pist:exhaust-flux-reset flux)
                 (pist:run-engine!
                  e sb dt :controls (list :throttle th)
                  :on-step (lambda (st sdt)
                             (pist:exhaust-flux-accumulate flux e st sdt
                                                           :throttle th)))
                 (push (/ (pist:exhaust-flux-impulse flux)
                          (max 1d-12 (pist:exhaust-flux-seconds flux)))
                       b))
               (values (coerce (nreverse a) 'vector)
                       (coerce (nreverse b) 'vector))))
           (silent (v) (count-if (lambda (x) (< x 0.5d0)) v))
           (mean (v) (/ (reduce #'+ v) (length v))))
      ;; Two revolutions to a frame: the aliasing is total, and the
      ;; accumulator has to see exhaust in every single frame, because
      ;; every single frame contains two exhaust pulses.
      (multiple-value-bind (a b) (frames 7000)
        (is (> (silent a) 8)
            "the point sample missed only ~d of 40 frames — this test is ~
             not measuring what it thinks it is" (silent a))
        (is (zerop (silent b))
            "~d of 40 frames at 7000 rpm came out with no exhaust, and ~
             every one of them contains two exhaust pulses" (silent b))
        ;; Unbiased in the mean is exactly what makes the aliasing hard
        ;; to notice, so it is worth pinning down that this is the thing
        ;; being fixed and not the average.
        (is (< (abs (- (mean a) (mean b))) (* 0.25 (mean b)))
            "the two means disagree (~,2f vs ~,2f), so something other ~
             than aliasing changed" (mean a) (mean b))
        (is (< (reduce #'max b) (* 0.4 (reduce #'max a)))
            "the accumulated peak ~,1f is no lower than the sampled ~,1f"
            (reduce #'max b) (reduce #'max a)))
      ;; A third of a revolution to a frame: now the port really is shut
      ;; for most frames, and the accumulator must say so.  This is the
      ;; half that stops the fix from being a low-pass filter.
      (multiple-value-bind (a b) (frames 1200)
        (declare (ignore a))
        (is (> (silent b) 8)
            "at 1200 rpm only ~d of 40 frames were quiet — the pulse has ~
             been averaged away, which is §6.3 gone" (silent b))))))

(test the-source-reaches-the-air-at-every-resolution
  "The one test that would have caught the worst bug in §6.

The source is a disc at the stub mouth, and the stub is voxelised solid
through.  Written as a disc *centred* on the mouth plane, half of it lies
inside that solid by construction and is discarded, and whether the other
half lands in an open cell or a solid one is decided by nothing more than
where the grid lines happen to fall: the cells straddling the mouth come
out exactly half metal under the 2x supersample, and the >= in
*OBSTACLE-THRESHOLD* sends the tie to solid.  So the entire injection was
thrown away at cells-x 48 and 72 and survived at 24, 40, 60, 84 and 96 —
and the resolution the live window actually runs at is 72.

Every other plume test ran at 24 or 40, which is how a solver with no
source at all passed all of them.  Nothing was faint or subtly wrong;
the field was zero, and a zero field renders as a clear day.

So: sweep the resolutions, with the castings in place, and require smoke."
  (with-gl-or-skip (c :width 64 :height 64)
    (dolist (n '(48 60 72 84 96))
      (with-plume (f :cells-x n)
        (pist:fluid-voxelise-engine f)
        (%run-plume f :steps 30)
        (let ((d (pist:fluid-read f :density))
              (peak 0.0))
          (dotimes (i (length d)) (setf peak (max peak (aref d i))))
          (is (> peak 0.1)
              "cells-x ~d: the exhaust ran but the air holds ~,5f of smoke"
              n peak))))))

(test the-plume-is-drawn
  "The raymarch reaches the frame.  Checked by drawing the same scene
twice and requiring the plume to have changed it — a volumetric pass that
silently draws nothing looks exactly like a volumetric pass that is
working on an empty field."
  (with-gl-or-skip (c :width 200 :height 160)
    (pist:with-offscreen (o 200 160)
      (let ((sc (pist:make-engine-scene))
            (f (pist:make-fluid :cells-x 40)))
        (unwind-protect
             (let (without with)
               (pist:fluid-voxelise-engine f)
               (let* ((st (%run-plume f :steps 60))
                      (cam (pist:frame-engine-camera pist:*engine*
                                                     :width 200 :height 160)))
                 (setf (pist:camera-distance cam) (* 2.2 (pist:camera-distance cam)))
                 (flet ((shot (plume)
                          (pist:bind-offscreen o)
                          (gl:clear-color 0.05 0.06 0.08 1.0)
                          (gl:clear :color-buffer-bit :depth-buffer-bit)
                          (pist:draw-engine sc pist:*engine*
                                            (pist:engine-state-theta st) cam
                                            :section nil :plume plume)
                          (gl:finish)
                          (copy-seq (pist:read-offscreen o))))
                   (setf without (shot nil)
                         with (shot f))))
               (let ((changed (loop for i below (length with)
                                    count (/= (aref with i) (aref without i)))))
                 (is (> changed (* 0.01 (length with)))
                     "the plume changed only ~d of ~d subpixels"
                     changed (length with))))
          (pist:destroy-fluid f)
          (pist:destroy-scene sc))))))

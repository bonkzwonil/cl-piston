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
  '(:crankcase :barrel :head :crank :flywheel :rod :piston))

(defun build-part (e name)
  (ecase name
    (:crankcase (pist:make-crankcase-mesh e))
    (:barrel (pist:make-barrel-mesh e))
    (:head (pist:make-head-mesh e))
    (:crank (pist:make-crank-mesh e))
    (:flywheel (pist:make-flywheel-mesh e))
    (:rod (pist:make-rod-mesh e))
    (:piston (pist:make-piston-mesh e))))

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

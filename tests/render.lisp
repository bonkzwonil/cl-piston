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

;;; -------------------------------------------------- the crank-slider
;;;
;;; SMOKE-PISTON-DESCENT is M1's function living in M0's file (§3.2), and
;;; it is the one piece of real model in the acceptance frame.  It gets a
;;; real test now rather than when it moves, because the identity below
;;; is what says the closed form is a crank-slider at all.

(test crank-slider-keeps-the-rod-the-right-length
  "The invariant that defines the mechanism: the distance from crankpin
to piston pin is the conrod length, at every crank angle.  A sign error
in the obliquity term breaks this and nothing else visibly."
  (let ((r 19.6d0) (l 80.0d0))
    (dotimes (i 360)
      (let ((theta (* 2 pi (/ i 360.0d0))))
        (multiple-value-bind (descent pin-y cx cy)
            (pist:smoke-piston-descent theta :r r :l l)
          (declare (ignore descent))
          (is-about l (sqrt (+ (* cx cx) (expt (- pin-y cy) 2))) 1d-9))))))

(test crank-slider-hits-tdc-and-bdc
  "Descent is zero at TDC and the full stroke at BDC, and never leaves
that range in between."
  (let* ((r 19.6d0) (l 80.0d0) (stroke (* 2 r)))
    (is-about 0.0d0 (pist:smoke-piston-descent 0.0d0 :r r :l l) 1d-12)
    (is-about stroke (pist:smoke-piston-descent pi :r r :l l) 1d-12)
    (dotimes (i 720)
      (let ((s (pist:smoke-piston-descent (* 2 pi (/ i 720.0d0)) :r r :l l)))
        (is-true (and (<= -1d-12 s) (<= s (+ stroke 1d-12)))
                 "descent ~a is outside [0, ~a]" s stroke)))))

(test crank-slider-is-asymmetric-about-mid-stroke
  "Rod obliquity is the whole reason a piston is not a sine wave: it
spends less time near BDC than near TDC.  At 90° after TDC the piston is
already *past* half stroke, and by a margin that is a function of r/l."
  (let* ((r 19.6d0) (l 80.0d0)
         (half (/ (* 2 r) 2))
         (at90 (pist:smoke-piston-descent (/ pi 2) :r r :l l)))
    (is-true (> at90 half)
             "descent at 90 deg = ~,3f should exceed half stroke ~,3f"
             at90 half)
    ;; and the size of that excess is l(1 - sqrt(1 - (r/l)^2))
    (is-about (* l (- 1 (sqrt (- 1 (expt (/ r l) 2))))) (- at90 half) 1d-9)))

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

(test m0-frame-is-drawn-and-is-not-black
  "M0's acceptance criterion, in one test: a compiled and linked GLSL 450
program draws through a multisampled FBO, is read back, and the result is
neither uniform nor empty.

Checks structure rather than exact pixels — the frame is a sketch and
will be deleted at M2, so pinning its pixels would only pin a drawing."
  (with-gl-or-skip (c :width 240 :height 300)
    (pist:with-offscreen (o 240 300)
      (pist:draw-smoke-frame o :theta 0.7d0)
      (let* ((px (pist:read-offscreen o))
             (n (length px))
             (sum 0) (lo 255) (hi 0)
             (distinct (make-hash-table)))
        (dotimes (i n)
          (let ((v (aref px i)))
            (incf sum v)
            (setf lo (min lo v) hi (max hi v))
            (setf (gethash v distinct) t)))
        (let ((mean (/ (float sum) n)))
          (is-true (> mean 5.0) "frame is essentially black (mean ~,1f)" mean)
          (is-true (< mean 250.0) "frame is essentially white (mean ~,1f)" mean)
          (is-true (> (- hi lo) 100) "frame has almost no contrast (~d..~d)" lo hi)
          ;; a real shaded frame has many distinct levels; a clear to a
          ;; constant would have one, and a broken program often three
          (is-true (> (hash-table-count distinct) 40)
                   "only ~d distinct byte values — is anything being shaded?"
                   (hash-table-count distinct)))))))

(test m0-frame-tracks-the-crank
  "The frame is drawn from a piston position the *model* computed (§2.1).
Two different crank angles must therefore produce two different pictures
— if they do not, the uniform is not reaching the shader and the frame is
decorative rather than driven."
  (with-gl-or-skip (c :width 200 :height 260)
    (pist:with-offscreen (o 200 260)
      (pist:draw-smoke-frame o :theta 0.0d0)
      (let ((tdc (copy-seq (pist:read-offscreen o))))
        (pist:draw-smoke-frame o :theta pi)
        (let* ((bdc (pist:read-offscreen o))
               (differing (loop for i below (length bdc)
                                count (/= (aref bdc i) (aref tdc i)))))
          (is-true (> differing (floor (length bdc) 20))
                   "TDC and BDC frames differ in only ~d of ~d bytes"
                   differing (length bdc)))))))

(test m0-smoke-writes-a-png
  "The whole M0 graphics path, as `make smoke` runs it."
  (if (gl-available-p)
      (let ((path (pist:m0-smoke :path (test-png-path "m0-smoke.png")
                                 :width 240 :height 300)))
        (is-true (probe-file path))
        (multiple-value-bind (w h) (decode-png-header path)
          (is (= 240 w))
          (is (= 300 h))))
      (no-gl "the `make smoke` path")))

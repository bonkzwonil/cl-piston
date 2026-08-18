;;;; math/vec.lisp — three-component vectors, single precision.
;;;;
;;;; Written rather than depended upon (§4.2).  The whole module is a few
;;;; hundred lines and every one of them is checkable against an identity
;;;; that needs no GPU — which is worth more here than the code is worth
;;;; saving, because the core system is meant to have no dependencies at
;;;; all and this is the one piece of it that graphics also needs.
;;;;
;;;; Single-float throughout: these feed vertex buffers and GL uniforms
;;;; (see util.lisp on the two widths).  Physics does not use them.
;;;;
;;;; A vector is a `(simple-array single-float (3))` and not a struct, so
;;;; that an array of them can be one flat buffer later without a
;;;; conversion pass.

(in-package #:cl-piston)

(deftype vec3 () '(simple-array single-float (3)))

(declaim (inline v3 v3x v3y v3z))

(defun v3 (x y z)
  (let ((v (make-array 3 :element-type 'single-float)))
    (setf (aref v 0) (float x 1.0f0)
          (aref v 1) (float y 1.0f0)
          (aref v 2) (float z 1.0f0))
    v))

(defun v3x (v) (declare (type vec3 v)) (aref v 0))
(defun v3y (v) (declare (type vec3 v)) (aref v 1))
(defun v3z (v) (declare (type vec3 v)) (aref v 2))

(defun v3+ (a b)
  (declare (type vec3 a b))
  (v3 (+ (aref a 0) (aref b 0))
      (+ (aref a 1) (aref b 1))
      (+ (aref a 2) (aref b 2))))

(defun v3- (a b)
  (declare (type vec3 a b))
  (v3 (- (aref a 0) (aref b 0))
      (- (aref a 1) (aref b 1))
      (- (aref a 2) (aref b 2))))

(defun v3-neg (a)
  (declare (type vec3 a))
  (v3 (- (aref a 0)) (- (aref a 1)) (- (aref a 2))))

(defun v3* (a s)
  "A scaled by the scalar S."
  (declare (type vec3 a))
  (let ((s (float s 1.0f0)))
    (v3 (* s (aref a 0)) (* s (aref a 1)) (* s (aref a 2)))))

(defun v3-dot (a b)
  (declare (type vec3 a b))
  (+ (* (aref a 0) (aref b 0))
     (* (aref a 1) (aref b 1))
     (* (aref a 2) (aref b 2))))

(defun v3-cross (a b)
  "A × B, right-handed.  The handedness is not a detail: it decides which
way a generated surface faces, and getting it backwards produces a mesh
that is invisible from the outside and lit from within."
  (declare (type vec3 a b))
  (v3 (- (* (aref a 1) (aref b 2)) (* (aref a 2) (aref b 1)))
      (- (* (aref a 2) (aref b 0)) (* (aref a 0) (aref b 2)))
      (- (* (aref a 0) (aref b 1)) (* (aref a 1) (aref b 0)))))

(defun v3-length2 (a)
  "Squared length.  Comparisons and thresholds should use this — a square
root that only feeds a comparison is a square root nobody needed."
  (declare (type vec3 a))
  (v3-dot a a))

(defun v3-length (a)
  (declare (type vec3 a))
  (sqrt (v3-length2 a)))

(defun v3-distance (a b)
  (declare (type vec3 a b))
  (v3-length (v3- a b)))

(defun v3-normalize (a)
  "A scaled to unit length.  A zero vector comes back as zero rather than
as a division by zero: callers here are geometry builders where a
degenerate edge should collapse quietly, not stop the build."
  (declare (type vec3 a))
  (let ((len (v3-length a)))
    (if (< len 1.0f-12) (v3 0 0 0) (v3* a (/ 1.0f0 len)))))

(defun v3-lerp (a b tt)
  (declare (type vec3 a b))
  (let ((tt (float tt 1.0f0)))
    (v3 (lerpf (aref a 0) (aref b 0) tt)
        (lerpf (aref a 1) (aref b 1) tt)
        (lerpf (aref a 2) (aref b 2) tt))))

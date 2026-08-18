;;;; math/mat.lisp — 4x4 matrices and quaternions, single precision.
;;;;
;;;; **Column-major**, which is OpenGL's layout: element (row i, col j)
;;;; lives at index j*4 + i.  That is the one convention decision in this
;;;; file and everything else follows from it — a matrix built here can be
;;;; handed to glUniformMatrix4fv with `transpose` false and no repacking,
;;;; which is the whole reason to accept a storage order that reads
;;;; backwards.
;;;;
;;;; To keep it from reading backwards anyway, M4-REF takes (row, col) in
;;;; the order they are spoken and does the arithmetic itself.  Every
;;;; constructor below is written through it, so the source looks like the
;;;; matrix on paper even though memory does not.
;;;;
;;;; Translation therefore lives at indices 12, 13, 14 — the fourth
;;;; column.  There is a test that says so, because it is the single
;;;; fastest way to discover that a matrix has been transposed somewhere.

(in-package #:cl-piston)

(deftype mat4 () '(simple-array single-float (16)))

(declaim (inline m4-ref (setf m4-ref)))

(defun m4-ref (m row col)
  "Element (ROW, COL).  Column-major storage, spoken-order arguments."
  (declare (type mat4 m) (type (mod 4) row col))
  (aref m (+ (* col 4) row)))

(defun (setf m4-ref) (v m row col)
  (declare (type mat4 m) (type (mod 4) row col))
  (setf (aref m (+ (* col 4) row)) (float v 1.0f0)))

(defun m4 (&rest elements)
  "A matrix from sixteen elements given in **row order**, as written on
paper.  The storage is still column-major; this reorders on the way in so
that a literal in the source can be read as a matrix."
  (let ((m (make-array 16 :element-type 'single-float
                          :initial-element 0.0f0)))
    (assert (= 16 (length elements)) ()
            "M4 wants sixteen elements, got ~d" (length elements))
    (loop for e in elements
          for i from 0
          do (setf (m4-ref m (floor i 4) (mod i 4)) e))
    m))

(defun m4-identity ()
  (m4 1 0 0 0
      0 1 0 0
      0 0 1 0
      0 0 0 1))

(defun m4-copy (m)
  (declare (type mat4 m))
  (copy-seq m))

(defun m4* (a b)
  "A · B — apply B first, then A, as matrix products conventionally read."
  (declare (type mat4 a b))
  (let ((c (make-array 16 :element-type 'single-float
                          :initial-element 0.0f0)))
    (dotimes (col 4 c)
      (dotimes (row 4)
        (setf (m4-ref c row col)
              (loop for k below 4
                    sum (* (m4-ref a row k) (m4-ref b k col))
                      of-type single-float))))))

(defun m4-transpose (m)
  (declare (type mat4 m))
  (let ((r (make-array 16 :element-type 'single-float
                          :initial-element 0.0f0)))
    (dotimes (col 4 r)
      (dotimes (row 4)
        (setf (m4-ref r col row) (m4-ref m row col))))))

;;; Gauss–Jordan with partial pivoting, rather than the sixteen-cofactor
;;; expansion that circulates in graphics code.  It is not in any hot path
;;; — inverses are computed when a camera moves, not per vertex — and this
;;; version is short enough to read and check, where a transcribed
;;; adjugate is sixteen opportunities for a sign error that produces a
;;; matrix which is wrong only for some inputs.
(defun m4-invert (m)
  "The inverse of M.  Signals an error if M is singular."
  (declare (type mat4 m))
  (let ((a (make-array '(4 8) :element-type 'double-float
                              :initial-element 0.0d0)))
    ;; augment with the identity, and work in double: the elimination is
    ;; the one place in this file where single-float cancellation could
    ;; matter, and the result is rounded back on the way out anyway.
    (dotimes (row 4)
      (dotimes (col 4)
        (setf (aref a row col) (float (m4-ref m row col) 1.0d0)))
      (setf (aref a row (+ 4 row)) 1.0d0))
    (dotimes (col 4)
      (let ((pivot col))
        (loop for r from (1+ col) below 4
              when (> (abs (aref a r col)) (abs (aref a pivot col)))
                do (setf pivot r))
        (when (< (abs (aref a pivot col)) 1.0d-12)
          (error "M4-INVERT: matrix is singular"))
        (unless (= pivot col)
          (dotimes (c 8)
            (rotatef (aref a col c) (aref a pivot c))))
        (let ((d (aref a col col)))
          (dotimes (c 8) (setf (aref a col c) (/ (aref a col c) d))))
        (dotimes (r 4)
          (unless (= r col)
            (let ((f (aref a r col)))
              (unless (zerop f)
                (dotimes (c 8)
                  (decf (aref a r c) (* f (aref a col c))))))))))
    (let ((out (make-array 16 :element-type 'single-float
                              :initial-element 0.0f0)))
      (dotimes (row 4 out)
        (dotimes (col 4)
          (setf (m4-ref out row col) (float (aref a row (+ 4 col)) 1.0f0)))))))

;;; --------------------------------------------------------------------
;;; Constructors
;;; --------------------------------------------------------------------

(defun m4-translation (x y z)
  (m4 1 0 0 x
      0 1 0 y
      0 0 1 z
      0 0 0 1))

(defun m4-scaling (x &optional y z)
  "Uniform when only X is given, which is the common case."
  (let ((y (or y x)) (z (or z x)))
    (m4 x 0 0 0
        0 y 0 0
        0 0 z 0
        0 0 0 1)))

(defun m4-rotation (axis angle)
  "Rotation of ANGLE radians about AXIS (a vec3, normalised here).
Rodrigues' formula, right-handed: positive angles turn counter-clockwise
looking back down the axis toward the origin."
  (declare (type vec3 axis))
  (let* ((u (v3-normalize axis))
         (x (v3x u)) (y (v3y u)) (z (v3z u))
         (a (float angle 1.0f0))
         (c (cos a)) (s (sin a)) (t1 (- 1.0f0 c)))
    (m4 (+ (* t1 x x) c)       (- (* t1 x y) (* s z)) (+ (* t1 x z) (* s y)) 0
        (+ (* t1 x y) (* s z)) (+ (* t1 y y) c)       (- (* t1 y z) (* s x)) 0
        (- (* t1 x z) (* s y)) (+ (* t1 y z) (* s x)) (+ (* t1 z z) c)       0
        0 0 0 1)))

(defun m4-perspective (fovy aspect near far)
  "Right-handed perspective, looking down −z, mapping the near and far
planes to −1 and +1 — GL's default depth convention.

FOVY is the *vertical* field of view in radians.  Vertical rather than
horizontal because it is the one that stays fixed when the window is
resized, so a scene framed once stays framed."
  (let* ((f (/ 1.0f0 (tan (* 0.5f0 (float fovy 1.0f0)))))
         (near (float near 1.0f0))
         (far (float far 1.0f0))
         (d (- near far)))
    (m4 (/ f (float aspect 1.0f0)) 0 0 0
        0 f 0 0
        0 0 (/ (+ far near) d) (/ (* 2.0f0 far near) d)
        0 0 -1 0)))

(defun m4-look-at (eye center up)
  "A view matrix placing the camera at EYE looking at CENTER.
Right-handed: the camera looks down its own −z, which is what
M4-PERSPECTIVE above expects."
  (declare (type vec3 eye center up))
  (let* ((f (v3-normalize (v3- center eye)))
         (s (v3-normalize (v3-cross f up)))
         (u (v3-cross s f)))
    (m4 (v3x s) (v3y s) (v3z s) (- (v3-dot s eye))
        (v3x u) (v3y u) (v3z u) (- (v3-dot u eye))
        (- (v3x f)) (- (v3y f)) (- (v3z f)) (v3-dot f eye)
        0 0 0 1)))

;;; --------------------------------------------------------------------
;;; Applying them
;;; --------------------------------------------------------------------

(defun m4-transform-point (m v)
  "M applied to V as a *position*: translation applies, and the result is
divided through by w so a projection matrix works here too."
  (declare (type mat4 m) (type vec3 v))
  (let* ((x (v3x v)) (y (v3y v)) (z (v3z v))
         (w (+ (* (m4-ref m 3 0) x) (* (m4-ref m 3 1) y)
               (* (m4-ref m 3 2) z) (m4-ref m 3 3)))
         (inv (if (< (abs w) 1.0f-12) 1.0f0 (/ 1.0f0 w))))
    (v3 (* inv (+ (* (m4-ref m 0 0) x) (* (m4-ref m 0 1) y)
                  (* (m4-ref m 0 2) z) (m4-ref m 0 3)))
        (* inv (+ (* (m4-ref m 1 0) x) (* (m4-ref m 1 1) y)
                  (* (m4-ref m 1 2) z) (m4-ref m 1 3)))
        (* inv (+ (* (m4-ref m 2 0) x) (* (m4-ref m 2 1) y)
                  (* (m4-ref m 2 2) z) (m4-ref m 2 3))))))

(defun m4-transform-direction (m v)
  "M applied to V as a *direction*: translation does not apply.

Note this is the plain upper 3x3, which is correct for the rigid and
uniformly-scaled transforms this project builds.  A non-uniform scale
would need the inverse transpose for normals, and if one ever appears
this is the function that has to grow a sibling rather than change."
  (declare (type mat4 m) (type vec3 v))
  (let ((x (v3x v)) (y (v3y v)) (z (v3z v)))
    (v3 (+ (* (m4-ref m 0 0) x) (* (m4-ref m 0 1) y) (* (m4-ref m 0 2) z))
        (+ (* (m4-ref m 1 0) x) (* (m4-ref m 1 1) y) (* (m4-ref m 1 2) z))
        (+ (* (m4-ref m 2 0) x) (* (m4-ref m 2 1) y) (* (m4-ref m 2 2) z)))))

;;; --------------------------------------------------------------------
;;; Quaternions
;;; --------------------------------------------------------------------
;;;
;;; Stored (w x y z) in a `(simple-array single-float (4))`.  They are
;;; here for the orbit camera of M2, which composes rotations every frame
;;; and would accumulate shear if it composed matrices instead.

(deftype quat () '(simple-array single-float (4)))

(defun q (w x y z)
  (let ((v (make-array 4 :element-type 'single-float)))
    (setf (aref v 0) (float w 1.0f0) (aref v 1) (float x 1.0f0)
          (aref v 2) (float y 1.0f0) (aref v 3) (float z 1.0f0))
    v))

(defun q-identity () (q 1 0 0 0))

(defun q-from-axis-angle (axis angle)
  (declare (type vec3 axis))
  (let* ((u (v3-normalize axis))
         (h (* 0.5f0 (float angle 1.0f0)))
         (s (sin h)))
    (q (cos h) (* s (v3x u)) (* s (v3y u)) (* s (v3z u)))))

(defun q-mul (a b)
  "A · B — the rotation B followed by the rotation A, matching M4*."
  (declare (type quat a b))
  (let ((aw (aref a 0)) (ax (aref a 1)) (ay (aref a 2)) (az (aref a 3))
        (bw (aref b 0)) (bx (aref b 1)) (by (aref b 2)) (bz (aref b 3)))
    (q (- (* aw bw) (* ax bx) (* ay by) (* az bz))
       (+ (* aw bx) (* ax bw) (* ay bz) (- (* az by)))
       (+ (* aw by) (- (* ax bz)) (* ay bw) (* az bx))
       (+ (* aw bz) (* ax by) (- (* ay bx)) (* az bw)))))

(defun q-normalize (a)
  (declare (type quat a))
  (let ((n (sqrt (+ (sqf (aref a 0)) (sqf (aref a 1))
                    (sqf (aref a 2)) (sqf (aref a 3))))))
    (if (< n 1.0f-12)
        (q-identity)
        (q (/ (aref a 0) n) (/ (aref a 1) n)
           (/ (aref a 2) n) (/ (aref a 3) n)))))

(defun q-conjugate (a)
  (declare (type quat a))
  (q (aref a 0) (- (aref a 1)) (- (aref a 2)) (- (aref a 3))))

(defun m4-from-quat (a)
  "The rotation matrix of the unit quaternion A."
  (declare (type quat a))
  (let* ((n (q-normalize a))
         (w (aref n 0)) (x (aref n 1)) (y (aref n 2)) (z (aref n 3)))
    (m4 (- 1 (* 2 (+ (* y y) (* z z)))) (* 2 (- (* x y) (* w z)))     (* 2 (+ (* x z) (* w y)))     0
        (* 2 (+ (* x y) (* w z)))       (- 1 (* 2 (+ (* x x) (* z z)))) (* 2 (- (* y z) (* w x)))   0
        (* 2 (- (* x z) (* w y)))       (* 2 (+ (* y z) (* w x)))     (- 1 (* 2 (+ (* x x) (* y y)))) 0
        0 0 0 1)))

(defun q-rotate-vector (a v)
  "A applied to V.  Via the matrix, because for a single vector the two
routes cost the same and this one cannot disagree with M4-FROM-QUAT."
  (declare (type quat a) (type vec3 v))
  (m4-transform-direction (m4-from-quat a) v))

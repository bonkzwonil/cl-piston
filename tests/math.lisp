;;;; tests/math.lisp — the vector and matrix module (§4.2).
;;;;
;;;; This is the file that justifies writing the maths rather than
;;;; depending on it.  Every test below is an *identity* — something that
;;;; must hold for any correct implementation, checkable with no GPU and
;;;; no reference library — so the module is pinned by properties rather
;;;; than by a table of numbers somebody typed in.
;;;;
;;;; The two that earn their keep most are the layout test and the
;;;; perspective test.  A transposed matrix is the single most common
;;;; error in this kind of code and it is nearly invisible: it produces a
;;;; picture, just the wrong one, and by the time it is noticed there are
;;;; three other things that could also explain the wrong picture.

(in-package #:cl-piston/test)

(in-suite cl-piston)

;;; A deterministic stream, so a failure is reproducible.  Not the
;;; project's RNG — that arrives with the engine; this is a test fixture.
(defun lcg (state)
  (mod (+ (* 1103515245 state) 12345) 2147483648))

(defmacro with-lcg ((var seed) &body body)
  `(let ((%s ,seed))
     (flet ((,var (&optional (lo -2.0d0) (hi 2.0d0))
              (setf %s (lcg %s))
              (+ lo (* (- hi lo) (/ (float %s 1.0d0) 2147483648.0d0)))))
       ,@body)))

;;; ------------------------------------------------------------- vec3

(test v3-basics
  (let ((a (pist:v3 1 2 3))
        (b (pist:v3 4 5 6)))
    (is (= 32.0f0 (pist:v3-dot a b)))
    (is (= 5.0f0 (pist:v3x (pist:v3+ a b))))
    (is (= -3.0f0 (pist:v3x (pist:v3- a b))))
    (is (= 2.0f0 (pist:v3x (pist:v3* a 2))))
    (is (= -1.0f0 (pist:v3x (pist:v3-neg a))))
    (is (= 14.0f0 (pist:v3-length2 a)))
    (is-about 5.0 (pist:v3-distance (pist:v3 0 0 0) (pist:v3 3 4 0)) 1d-6)))

(test v3-cross-is-right-handed
  "x × y = z, and not −z.  The handedness decides which way a generated
surface faces; backwards, a mesh is invisible from outside and lit from
within, which reads as a lighting bug rather than a maths one."
  (let ((c (pist:v3-cross (pist:v3 1 0 0) (pist:v3 0 1 0))))
    (is-about 0.0 (pist:v3x c) 1d-6)
    (is-about 0.0 (pist:v3y c) 1d-6)
    (is-about 1.0 (pist:v3z c) 1d-6)))

(test v3-cross-is-orthogonal-to-both
  (with-lcg (r 1234)
    (dotimes (i 40)
      (let* ((a (pist:v3 (r) (r) (r)))
             (b (pist:v3 (r) (r) (r)))
             (c (pist:v3-cross a b)))
        (is-about 0.0 (pist:v3-dot c a) 1d-4)
        (is-about 0.0 (pist:v3-dot c b) 1d-4)))))

(test v3-normalize
  (with-lcg (r 99)
    (dotimes (i 40)
      (let ((v (pist:v3 (r) (r) (r))))
        (when (> (pist:v3-length v) 0.1)
          (is-about 1.0 (pist:v3-length (pist:v3-normalize v)) 1d-5)))))
  ;; a degenerate edge must collapse quietly rather than divide by zero
  (is (= 0.0f0 (pist:v3-length (pist:v3-normalize (pist:v3 0 0 0))))))

;;; ------------------------------------------------------------- mat4

(test m4-is-column-major
  "Translation lives in the fourth *column* — indices 12, 13, 14 — which
is what lets a matrix go to glUniformMatrix4fv untransposed.  This is the
fastest way to find out that something has been transposed."
  (let ((m (pist:m4-translation 7 8 9)))
    (is (= 7.0f0 (aref m 12)))
    (is (= 8.0f0 (aref m 13)))
    (is (= 9.0f0 (aref m 14)))
    (is (= 1.0f0 (aref m 15)))
    ;; and M4-REF speaks (row, col) regardless
    (is (= 7.0f0 (pist:m4-ref m 0 3)))
    (is (= 0.0f0 (pist:m4-ref m 3 0)))))

(test m4-identity-is-an-identity
  (with-lcg (r 7)
    (dotimes (i 10)
      (let* ((m (pist:m4* (pist:m4-translation (r) (r) (r))
                          (pist:m4-rotation (pist:v3 (r) (r) 1.0) (r 0.0 6.0))))
             (i1 (pist:m4* m (pist:m4-identity)))
             (i2 (pist:m4* (pist:m4-identity) m)))
        (dotimes (k 16)
          (is-about (aref m k) (aref i1 k) 1d-5)
          (is-about (aref m k) (aref i2 k) 1d-5))))))

(test m4-multiply-is-associative
  (with-lcg (r 31337)
    (dotimes (i 10)
      (let* ((a (pist:m4-rotation (pist:v3 (r) (r) 1.0) (r 0.0 6.0)))
             (b (pist:m4-translation (r) (r) (r)))
             (c (pist:m4-scaling (r 0.5 2.0) (r 0.5 2.0) (r 0.5 2.0)))
             (l (pist:m4* (pist:m4* a b) c))
             (rr (pist:m4* a (pist:m4* b c))))
        (dotimes (k 16) (is-about (aref l k) (aref rr k) 1d-4))))))

(test m4-multiply-applies-right-hand-side-first
  "M4* composes the way matrix products read: (m4* A B) applies B then A.
Getting this backwards builds a model matrix that translates in the
wrong frame, which looks like an object orbiting the origin."
  (let* ((translate (pist:m4-translation 10 0 0))
         (scale (pist:m4-scaling 2))
         (p (pist:v3 1 0 0)))
    ;; scale first, then translate: 1 -> 2 -> 12
    (is-about 12.0 (pist:v3x (pist:m4-transform-point
                              (pist:m4* translate scale) p)) 1d-5)
    ;; translate first, then scale: 1 -> 11 -> 22
    (is-about 22.0 (pist:v3x (pist:m4-transform-point
                              (pist:m4* scale translate) p)) 1d-5)))

(test m4-transpose-is-an-involution
  (with-lcg (r 5)
    (let ((m (pist:m4* (pist:m4-translation (r) (r) (r))
                       (pist:m4-rotation (pist:v3 1 (r) (r)) (r 0.0 6.0)))))
      (dotimes (k 16)
        (is-about (aref m k) (aref (pist:m4-transpose (pist:m4-transpose m)) k)
                  1d-6)))))

(test m4-invert-round-trips
  "M · M⁻¹ = I, over a batch of composed rigid and scaled transforms.
This is the whole reason the inverse is a Gauss–Jordan elimination rather
than a transcribed adjugate: it is short enough that this test failing
points at a line."
  (with-lcg (r 20260818)
    (dotimes (i 25)
      (let* ((m (pist:m4* (pist:m4* (pist:m4-translation (r 10.0 20.0) (r) (r))
                                    (pist:m4-rotation (pist:v3 (r) (r) 1.0)
                                                      (r 0.0 6.0)))
                          (pist:m4-scaling (r 0.5 3.0) (r 0.5 3.0) (r 0.5 3.0))))
             (id (pist:m4* m (pist:m4-invert m))))
        (dotimes (row 4)
          (dotimes (col 4)
            (is-about (if (= row col) 1.0 0.0) (pist:m4-ref id row col)
                      1d-4)))))))

(test m4-invert-refuses-a-singular-matrix
  "A zero scale collapses a dimension and has no inverse.  Signalling
beats returning something plausible: a silently wrong inverse shows up
three subsystems away as geometry in the wrong place."
  (signals error (pist:m4-invert (pist:m4-scaling 1 0 1))))

;;; -------------------------------------------------------- rotations

(test m4-rotation-preserves-length
  (with-lcg (r 808)
    (dotimes (i 30)
      (let* ((v (pist:v3 (r) (r) (r)))
             (m (pist:m4-rotation (pist:v3 (r) (r) 1.0) (r 0.0 6.0)))
             (w (pist:m4-transform-direction m v)))
        (is-about (pist:v3-length v) (pist:v3-length w) 1d-4)))))

(test m4-rotation-is-right-handed
  "90° about +z takes +x to +y.  Same convention as the cross product,
and it has to be, or a rotated normal and a generated one disagree."
  (let ((w (pist:m4-transform-direction
            (pist:m4-rotation (pist:v3 0 0 1) (/ pi 2))
            (pist:v3 1 0 0))))
    (is-about 0.0 (pist:v3x w) 1d-6)
    (is-about 1.0 (pist:v3y w) 1d-6)
    (is-about 0.0 (pist:v3z w) 1d-6)))

(test m4-rotation-inverse-is-the-negative-angle
  (with-lcg (r 4242)
    (dotimes (i 20)
      (let* ((axis (pist:v3 (r) (r) 1.0))
             (a (r 0.0 6.0))
             (id (pist:m4* (pist:m4-rotation axis a)
                           (pist:m4-rotation axis (- a)))))
        (dotimes (row 4)
          (dotimes (col 4)
            (is-about (if (= row col) 1.0 0.0)
                      (pist:m4-ref id row col) 1d-4)))))))

;;; ------------------------------------------------------- projection

(test m4-perspective-maps-the-frustum-to-the-cube
  "The near plane goes to z = −1 and the far plane to z = +1, and the top
of the frustum at the near plane goes to y = +1.  These three are the
whole contract of a projection matrix."
  (let* ((fovy (/ pi 3)) (aspect 16/9) (near 0.1) (far 100.0)
         (p (pist:m4-perspective fovy aspect near far))
         (h (* near (tan (* 0.5 fovy)))))
    (is-about -1.0 (pist:v3z (pist:m4-transform-point p (pist:v3 0 0 (- near))))
              1d-4)
    (is-about 1.0 (pist:v3z (pist:m4-transform-point p (pist:v3 0 0 (- far))))
              1d-4)
    (is-about 1.0 (pist:v3y (pist:m4-transform-point p (pist:v3 0 h (- near))))
              1d-4)
    ;; and the horizontal edge, which is where a forgotten aspect divide
    ;; hides: it only shows on a non-square viewport
    (is-about 1.0 (pist:v3x (pist:m4-transform-point
                             p (pist:v3 (* h aspect) 0 (- near))))
              1d-4)))

(test m4-look-at-puts-the-eye-at-the-origin
  (let* ((eye (pist:v3 3 4 5))
         (target (pist:v3 1 -2 0))
         (v (pist:m4-look-at eye target (pist:v3 0 1 0)))
         (e (pist:m4-transform-point v eye))
         (c (pist:m4-transform-point v target)))
    (is-about 0.0 (pist:v3x e) 1d-4)
    (is-about 0.0 (pist:v3y e) 1d-4)
    (is-about 0.0 (pist:v3z e) 1d-4)
    ;; the target sits straight ahead, down −z, at the true distance
    (is-about 0.0 (pist:v3x c) 1d-4)
    (is-about 0.0 (pist:v3y c) 1d-4)
    (is-about (- (pist:v3-distance eye target)) (pist:v3z c) 1d-3)))

(test m4-look-at-inverts-back-to-the-eye
  (let* ((eye (pist:v3 -2 6 1))
         (v (pist:m4-look-at eye (pist:v3 0 0 0) (pist:v3 0 1 0)))
         (back (pist:m4-transform-point (pist:m4-invert v) (pist:v3 0 0 0))))
    (is-about (pist:v3x eye) (pist:v3x back) 1d-3)
    (is-about (pist:v3y eye) (pist:v3y back) 1d-3)
    (is-about (pist:v3z eye) (pist:v3z back) 1d-3)))

;;; ------------------------------------------------------ quaternions

(test quaternion-matches-the-rotation-matrix
  "The two routes to a rotation must agree exactly, because the camera
composes quaternions and the mesh builder composes matrices, and a
disagreement between them is a drift nobody would look for."
  (with-lcg (r 616)
    (dotimes (i 20)
      (let* ((axis (pist:v3 (r) (r) 1.0))
             (a (r 0.0 6.0))
             (m (pist:m4-rotation axis a))
             (qm (pist:m4-from-quat (pist:q-from-axis-angle axis a))))
        (dotimes (k 16) (is-about (aref m k) (aref qm k) 1d-4))))))

(test quaternion-product-composes-like-the-matrix-product
  (with-lcg (r 1717)
    (dotimes (i 15)
      (let* ((qa (pist:q-from-axis-angle (pist:v3 (r) (r) 1.0) (r 0.0 6.0)))
             (qb (pist:q-from-axis-angle (pist:v3 (r) 1.0 (r)) (r 0.0 6.0)))
             (viaq (pist:m4-from-quat (pist:q-mul qa qb)))
             (viam (pist:m4* (pist:m4-from-quat qa) (pist:m4-from-quat qb))))
        (dotimes (k 16) (is-about (aref viaq k) (aref viam k) 1d-4))))))

(test quaternion-identity-and-conjugate
  (let ((id (pist:m4-from-quat (pist:q-identity))))
    (dotimes (row 4)
      (dotimes (col 4)
        (is-about (if (= row col) 1.0 0.0) (pist:m4-ref id row col) 1d-6))))
  ;; q · q* is the identity rotation for a unit quaternion
  (let* ((q (pist:q-from-axis-angle (pist:v3 1 2 3) 1.1))
         (m (pist:m4-from-quat (pist:q-mul q (pist:q-conjugate q)))))
    (dotimes (row 4)
      (dotimes (col 4)
        (is-about (if (= row col) 1.0 0.0) (pist:m4-ref m row col) 1d-5)))))

(test quaternion-rotate-vector-agrees-with-its-matrix
  (with-lcg (r 2020)
    (dotimes (i 20)
      (let* ((q (pist:q-from-axis-angle (pist:v3 (r) (r) 1.0) (r 0.0 6.0)))
             (v (pist:v3 (r) (r) (r)))
             (a (pist:q-rotate-vector q v))
             (b (pist:m4-transform-direction (pist:m4-from-quat q) v)))
        (is-about (pist:v3x a) (pist:v3x b) 1d-5)
        (is-about (pist:v3y a) (pist:v3y b) 1d-5)
        (is-about (pist:v3z a) (pist:v3z b) 1d-5)))))

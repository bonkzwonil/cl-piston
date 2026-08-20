;;;; util.lisp — shared types and array constructors.
;;;;
;;;; Everything numeric lives in specialised simple-arrays, allocated
;;;; once.  §4.4's rule is that the integrator does not allocate, and
;;;; declaring the element type is not a micro-optimisation towards that:
;;;; an unspecialised array of floats boxes every element, which is both
;;;; slower and a garbage source in the one loop that must produce none.
;;;;
;;;; Carried over from antsim, where it was carried over from waldameisen.
;;;;
;;;; Two float widths, and the split is deliberate (§4.2).  `f32` is the
;;;; graphics width: vertices, matrices and anything that will end up in a
;;;; GL uniform, where single is what the hardware wants and a double
;;;; would only be converted on the way in.  `f64` is the physics width:
;;;; pressures, temperatures and the state vector, where a cylinder going
;;;; from 1 bar to 40 and a temperature spanning 300 K to 2800 K inside
;;;; one integration step is exactly the situation single-float precision
;;;; is bad at.  Mixing them silently is the mistake this comment exists
;;;; to prevent.

(in-package #:cl-piston)

(deftype f32 () 'single-float)
(deftype f64 () 'double-float)
(deftype f32v () '(simple-array single-float (*)))
(deftype f64v () '(simple-array double-float (*)))
(deftype u32v () '(simple-array (unsigned-byte 32) (*)))
(deftype u16v () '(simple-array (unsigned-byte 16) (*)))
(deftype u8v  () '(simple-array (unsigned-byte 8) (*)))
(deftype s16v () '(simple-array (signed-byte 16) (*)))
(deftype fixv () '(simple-array fixnum (*)))

(defun mkf32 (n &optional (v 0.0f0))
  (make-array n :element-type 'single-float :initial-element v))
(defun mkf64 (n &optional (v 0.0d0))
  (make-array n :element-type 'double-float :initial-element v))
(defun mku32 (n &optional (v 0))
  (make-array n :element-type '(unsigned-byte 32) :initial-element v))
(defun mku16 (n &optional (v 0))
  (make-array n :element-type '(unsigned-byte 16) :initial-element v))
(defun mku8 (n &optional (v 0))
  (make-array n :element-type '(unsigned-byte 8) :initial-element v))
(defun mks16 (n &optional (v 0))
  "A signed 16-bit vector — the sample format the WAV writer and every
audio backend in §7.5 agree on."
  (make-array n :element-type '(signed-byte 16) :initial-element v))
(defun mkfix (n &optional (v 0))
  (make-array n :element-type 'fixnum :initial-element v))

(declaim (inline clampf lerpf sqf clampd lerpd sqd))

(defun clampf (x lo hi)
  (declare (type f32 x lo hi))
  (max lo (min hi x)))

(defun lerpf (a b tt)
  (declare (type f32 a b tt))
  (+ a (* tt (- b a))))

(defun sqf (x)
  "X squared.  Named because squared lengths are everywhere in the vector
code and `(* x x)` on a long expression reads badly."
  (declare (type f32 x))
  (* x x))

(defun clampd (x lo hi)
  (declare (type f64 x lo hi))
  (max lo (min hi x)))

(declaim (inline powd))
(defun powd (base power)
  "BASE raised to POWER, for a base that cannot be negative.

A performance helper, and the reason is worth stating because it is
invisible and it is everywhere.  SBCL derives `(expt x y)` on two doubles
as `(or double-float (complex double-float))` — a negative base with a
fractional exponent really does give a complex — and the same for
`(sqrt x)`.  That union type then propagates into every expression built
on the result, so the arithmetic downstream goes generic and each
intermediate is boxed on the heap.

None of the exponentials in §3 can have a negative base: they are
pressure ratios, absolute temperatures, areas and masses.  Saying so once
here is worth about a fifth of the engine's allocation, which at §7.4's
96 kHz step rate was running to megabytes a frame."
  (declare (type (double-float 0.0d0) base) (type f64 power))
  (the f64 (expt base power)))

(defun lerpd (a b tt)
  (declare (type f64 a b tt))
  (+ a (* tt (- b a))))

(defun sqd (x)
  (declare (type f64 x))
  (* x x))

;;;; engine/ignition.lisp — the spark (§3.5).
;;;;
;;;; Combustion begins because something lights it.  This file is the
;;;; something, and its whole content is that a spark has three properties
;;;; rather than one: *when* it happens, *whether* it happens, and *how
;;;; strong* it is.
;;;;
;;;; The third is the one that changes the engine's behaviour, and it is
;;;; there because a 50 cm³ two-stroke has no battery.  Ignition energy
;;;; comes from magnets in the flywheel passing a coil, so the induced EMF
;;;; goes as the rate of flux change and the spark gets weaker the slower
;;;; the engine turns — to nothing, below a threshold.
;;;;
;;;; That is why a gentle kick fails twice over, and the second failure is
;;;; the one a rider actually meets: an engine turned over slowly will not
;;;; fire *however long you keep turning it*.  No argument about flywheel
;;;; energy alone predicts that.

(in-package #:cl-piston)

;;; Compiled for speed.  This file is the simulation's inner loop and the
;;; profile said so plainly: without this declaim a quarter of the runtime
;;; went to SB-KERNEL:TWO-ARG-* and friends — generic arithmetic, boxing
;;; every double-float intermediate, because SBCL will not specialise
;;; arithmetic it has not been asked to.
;;;
;;; Safety stays at 1.  This is a physics model and a type error here is a
;;; result nobody should trust; the cost of keeping the checks is small
;;; next to the cost of not having them.
(declaim (optimize (speed 3) (safety 1) (debug 1)))

(defun spark-angle (e)
  "Where in the revolution the spark fires, radians from TDC.

Measured as an angle *before* TDC and stored as one after it, because the
crank angle runs 0..2π and the spark is late in the compression stroke."
  (declare (type engine e))
  (- (* 2.0d0 pi) (engine-ignition-advance e)))

(defun spark-strength (e omega)
  "How good a spark the magneto makes at this speed, 0 to 1.

Zero below the threshold: there is no weak spark down there, there is no
spark.  Then a ramp to full by twice the threshold, which is around 500
rpm — comfortably below any idle, so a running engine never notices this
term and a cranking one is governed by nothing else."
  (declare (type engine e) (type f64 omega))
  (let ((w (abs omega))
        (w0 (engine-spark-min-omega e)))
    (if (< w w0)
        0.0d0
        (clampd (/ (- w w0) w0) 0.0d0 1.0d0))))

(defun spark-fires-p (e omega)
  (declare (type engine e) (type f64 omega))
  (plusp (spark-strength e omega)))

(defun mixture-lights-p (e residual strength)
  "Whether the kernel takes hold in a charge with this residual fraction.

The tolerated residual scales with spark strength, so a weak spark from a
slow magneto fails on a charge a strong one would have lit.  Both limbs
matter: at small throttle a two-stroke traps a great deal of its own
exhaust, and past some dilution the kernel simply will not propagate.

That is the honest mechanism behind the rough idle.  A slow burn (§3.5's
duration term) makes idle *weak*; intermittent misfire makes it *lumpy*,
and only the second explains the four-stroking anybody who has idled one
has heard."
  (declare (type engine e) (type f64 residual strength))
  (and (plusp strength)
       (< residual (* (engine-misfire-residual e) strength))))

(defun ignition-delay-for (e residual density strength reference-density)
  "Radians between the spark and appreciable heat release.

A spark does not release heat; it starts a kernel that does.  The delay
is longer when the charge is dilute — there is less to burn near the
electrode — and shorter when it is dense, because the kernel is fed
faster.  A weak spark lengthens it too, which is what makes a
just-starting engine fire late and feebly before it clears its throat."
  (declare (type engine e) (type f64 residual density strength reference-density))
  (* (engine-ignition-delay e)
     (+ 1.0d0 (* 1.5d0 (clampd residual 0.0d0 1.0d0)))
     (expt (/ (max reference-density 1.0d-6) (max density 1.0d-6)) 0.35d0)
     (/ 1.0d0 (max 0.25d0 strength))))

;;;; engine/scavenge.lisp — Benson–Brandham (§3.8).
;;;;
;;;; Fresh charge enters the cylinder while the exhaust is still open.
;;;; Some of it pushes the burned gas out, some mixes with it, and some
;;;; goes straight out of the exhaust having done nothing at all.  That is
;;;; the central compromise of the engine type, and this file is the whole
;;;; of it.
;;;;
;;;; The model has two fitted numbers and they are what "loop-scavenged,
;;;; Schnürle ports" means numerically:
;;;;
;;;;   Λ_pd   the scavenge ratio up to which incoming charge *displaces*
;;;;          burned gas ahead of it rather than mixing with it
;;;;   σ      the fraction of incoming charge that bypasses the cylinder
;;;;          contents entirely and leaves through the exhaust
;;;;
;;;; It is the right model here for a reason beyond fidelity: the three
;;;; phases it distinguishes — displacement, mixing, short-circuit — are
;;;; exactly the three things M4's volume rendering has to *show*.  A model
;;;; that lumped them would leave the picture with nothing to draw.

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

(defun scavenge-ratio (e delivered cylinder-volume)
  "Λ: delivered charge as a multiple of the cylinder's current contents,
both measured at ambient density."
  (declare (type engine e) (type f64 delivered cylinder-volume))
  (let ((rho (/ (engine-ambient-pressure e)
                (* +r-air+ (engine-ambient-temperature e)))))
    (if (<= cylinder-volume 0.0d0)
        0.0d0
        (/ delivered (* rho cylinder-volume)))))

(defun exhaust-fresh-fraction (e lambda bulk-fresh)
  "What fraction of the gas leaving the exhaust port is *fresh* charge.

This is the whole of Benson–Brandham in one function.

While Λ is below Λ_pd the incoming charge is displacing burned gas ahead
of it, so what leaves the pipe is burned — the engine is losing nothing.
Past Λ_pd the front has broken up and the cylinder is well stirred, so
what leaves is whatever the cylinder is made of, fresh charge included.

Between them the transition is smoothed rather than stepped, because a
step here is a step in the mass flow of §3.7 and the integrator would
have to be nursed through it once per cycle.  The smoothing is over a
tenth of Λ_pd — narrow enough to still be a transition, wide enough to be
differentiable."
  (declare (type engine e) (type f64 lambda bulk-fresh))
  (let* ((pd (engine-scavenge-displacement e))
         (w (max 1.0d-3 (* 0.10d0 pd)))
         ;; 0 while displacing, 1 once mixing
         (mixed (clampd (/ (- lambda pd) w) 0.0d0 1.0d0)))
    (* mixed bulk-fresh)))

(defun short-circuit-flow (e transfer-inflow exhaust-open-p)
  "The part of the incoming charge that goes straight out of the pipe.

Only while the exhaust is open, which is the only time it *can*: the
short circuit is charge that crosses the cylinder from the transfer to
the exhaust without joining the contents, and if there is nowhere for it
to go it does not happen.

This is the two-stroke's original sin, and it is why one smells."
  (declare (type engine e) (type f64 transfer-inflow))
  (if exhaust-open-p
      (* (engine-short-circuit e) (max 0.0d0 transfer-inflow))
      0.0d0))

;;; --------------------------------------------------------------------
;;; The three numbers (§3.8)
;;; --------------------------------------------------------------------

(defun reference-mass (e)
  "The mass of ambient air that would fill the swept volume — the
denominator every one of §3.8's ratios is measured against."
  (declare (type engine e))
  (* (engine-swept-volume e)
     (/ (engine-ambient-pressure e)
        (* +r-air+ (engine-ambient-temperature e)))))

(defun delivery-ratio (e delivered)
  "How much was pushed in, as a multiple of a cylinder-full of ambient
air."
  (declare (type engine e) (type f64 delivered))
  (/ delivered (max 1.0d-12 (reference-mass e))))

(defun trapping-efficiency (delivered trapped-fresh)
  "How much of what was delivered stayed.  The number that says how much
fuel goes out of the pipe unburned."
  (declare (type f64 delivered trapped-fresh))
  (if (<= delivered 1.0d-12) 0.0d0 (clampd (/ trapped-fresh delivered) 0.0d0 1.0d0)))

(defun scavenging-efficiency (trapped-fresh trapped-total)
  "How clean what stayed is: fresh charge as a fraction of everything
trapped.  1.0 would be a cylinder with no exhaust gas left in it, which
no two-stroke achieves."
  (declare (type f64 trapped-fresh trapped-total))
  (if (<= trapped-total 1.0d-12) 0.0d0
      (clampd (/ trapped-fresh trapped-total) 0.0d0 1.0d0)))

(defun charging-efficiency (e delivered trapped-fresh)
  "DR × TE: trapped fresh charge against a cylinder-full of ambient air.
The one of the four that most directly predicts torque."
  (declare (type engine e) (type f64 delivered trapped-fresh))
  (declare (ignore delivered))
  (/ trapped-fresh (max 1.0d-12 (reference-mass e))))

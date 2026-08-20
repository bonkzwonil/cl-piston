;;;; engine/gas.lisp — the working fluid (§3.4, §3.5, §3.6, §3.7).
;;;;
;;;; Pure functions of their arguments, every one of them.  Nothing here
;;;; knows what a cylinder is; engine/cycle.lisp assembles these into the
;;;; two control volumes and integrates them.  That split is what makes
;;;; this file testable against closed forms — an isentropic nozzle and a
;;;; Wiebe curve both have exact answers to disagree with.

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

;;; See the note in engine/geom.lisp: declaring what these *return* is what
;;; keeps their callers out of generic arithmetic.
(declaim (ftype (function (f64 f64) (values f64 &optional))
                mixture-r gas-gamma gas-cv gas-cp burned-fraction)
         (ftype (function (f64 f64 f64 f64) (values f64 &optional))
                gas-pressure)
         (ftype (function (f64) (values f64 &optional)) critical-pressure-ratio)
         (ftype (function (f64 f64 f64 f64 f64 f64 f64) (values f64 &optional))
                orifice-mass-flow)
         (ftype (function (f64 f64 f64) (values f64 &optional))
                wiebe wiebe-rate)
         (ftype (function (f64 f64 f64 f64) (values f64 &optional))
                woschni-coefficient)
         (ftype (function (engine f64) (values f64 &optional)) chamber-area))


(defconstant +r-air+ 287.0d0
  "J/(kg·K) for the fresh charge.  It is air carrying a little fuel
vapour, and at an air:fuel ratio of 13 the vapour moves this by under a
percent — which is well inside everything else in the model.")

(defconstant +r-burned+ 290.0d0
  "J/(kg·K) for combustion products.  Slightly higher than air: burning a
hydrocarbon splits big molecules into smaller ones, so the mixture ends up
lighter per mole.")

;;; --------------------------------------------------------------------
;;; Mixture properties
;;; --------------------------------------------------------------------

(declaim (inline mixture-r gas-gamma gas-cv gas-cp gas-pressure))

(defun mixture-r (m-fresh m-burned)
  "Mass-weighted gas constant, J/(kg·K)."
  (declare (type f64 m-fresh m-burned))
  (let ((total (+ m-fresh m-burned)))
    (if (<= total 0.0d0)
        +r-air+
        (/ (+ (* m-fresh +r-air+) (* m-burned +r-burned+)) total))))

(defun gas-gamma (temperature burned-fraction)
  "Ratio of specific heats.

Not a constant, and it matters: γ falls from about 1.40 in cool fresh
charge to about 1.25 in hot products, and holding it at 1.4 through
combustion overstates the pressure rise and then the expansion work.  The
linear fit below is the usual engineering approximation over the range an
engine actually visits, clamped so nothing downstream can be handed a
γ that makes cv negative."
  (declare (type f64 temperature burned-fraction))
  (clampd (- 1.400d0
             (* 8.0d-5 (- temperature 300.0d0))
             (* 0.030d0 (clampd burned-fraction 0.0d0 1.0d0)))
          1.220d0 1.400d0))

(defun gas-cv (r gamma)
  (declare (type f64 r gamma))
  (/ r (- gamma 1.0d0)))

(defun gas-cp (r gamma)
  (declare (type f64 r gamma))
  (/ (* gamma r) (- gamma 1.0d0)))

(defun gas-pressure (mass r temperature volume)
  "p = mRT/V, Pa.  Zero mass gives zero pressure rather than a division
by zero: a volume can legitimately be emptied."
  (declare (type f64 mass r temperature volume))
  (if (or (<= mass 0.0d0) (<= volume 0.0d0))
      0.0d0
      (/ (* mass r temperature) volume)))

(defun burned-fraction (m-fresh m-burned)
  (declare (type f64 m-fresh m-burned))
  (let ((total (+ m-fresh m-burned)))
    (if (<= total 0.0d0) 0.0d0 (/ m-burned total))))

;;; --------------------------------------------------------------------
;;; Flow through a restriction (§3.7)
;;; --------------------------------------------------------------------

(defun critical-pressure-ratio (gamma)
  "The downstream/upstream ratio at which the throat goes sonic.  0.528
for γ = 1.4."
  (declare (type f64 gamma))
  (powd (/ 2.0d0 (+ gamma 1.0d0)) (/ gamma (- gamma 1.0d0))))

(defun orifice-mass-flow (area cd p-up t-up p-down r gamma)
  "Compressible flow through AREA, kg/s, from upstream to downstream.

Isentropic nozzle, choked below the critical pressure ratio:

  subcritical   ṁ = Cd·A·p₀/√(R·T₀)·√(2γ/(γ−1))·√( pr^(2/γ) − pr^((γ+1)/γ) )
  choked        ṁ = Cd·A·p₀/√(R·T₀)·√γ·(2/(γ+1))^((γ+1)/(2(γ−1)))

Always non-negative: **the caller decides which side is upstream** by
comparing pressures, and that one decision is what lets blowdown,
transfer, crankcase blow-back and M9's returning pipe pulse all be this
one function with its arguments swapped (§3.7).  A flow model with a
direction built into it needs a separate case for each of them."
  (declare (type f64 area cd p-up t-up p-down r gamma))
  (if (or (<= area 0.0d0) (<= p-up 0.0d0) (<= t-up 0.0d0) (>= p-down p-up))
      0.0d0
      (let* ((pr (clampd (/ p-down p-up) 1.0d-6 1.0d0))
             (crit (critical-pressure-ratio gamma))
             ;; Every radicand below is declared non-negative, and the
             ;; guard clause above is what makes it true: R, T_up and γ
             ;; are all positive there.  Without the declaration SBCL
             ;; derives `(sqrt x)` on a double as
             ;; `(or double-float (complex double-float))` — a negative
             ;; argument would give a complex — and that union spreads
             ;; through the rest of the expression, making the arithmetic
             ;; generic and boxing every intermediate.  This is §3.7's
             ;; orifice equation and runs six times a substep.
             (base (/ (* cd area p-up)
                      (sqrt (the (double-float 0.0d0) (* r t-up))))))
        (if (<= pr crit)
            (* base (sqrt (the (double-float 0.0d0) gamma))
               (powd (/ 2.0d0 (+ gamma 1.0d0))
                     (/ (+ gamma 1.0d0) (* 2.0d0 (- gamma 1.0d0)))))
            (* base
               (sqrt (the (double-float 0.0d0)
                          (/ (* 2.0d0 gamma) (- gamma 1.0d0))))
               (sqrt (max 0.0d0 (- (powd pr (/ 2.0d0 gamma))
                                   (powd pr (/ (+ gamma 1.0d0) gamma))))))))))

;;; --------------------------------------------------------------------
;;; Heat release (§3.5)
;;; --------------------------------------------------------------------

(defconstant +wiebe-a+ 5.0d0
  "99.3% burned at the end of the window.  The conventional value; 6.908
would give 99.9% and a slightly longer tail.")
(defconstant +wiebe-m+ 2.0d0
  "Form factor.  2 is the usual spark-ignition figure and gives the
S-curve — slow start while the kernel grows, fast middle, slow tail.")

(defun wiebe (theta start duration)
  "Burned mass fraction, 0 before START and rising to ~1 over DURATION.

  x_b = 1 − exp( −a·((θ−θ₀)/Δθ)^(m+1) )"
  (declare (type f64 theta start duration))
  (cond ((<= duration 0.0d0) (if (>= theta start) 1.0d0 0.0d0))
        ((<= theta start) 0.0d0)
        (t (let ((u (/ (- theta start) duration)))
             (if (>= u 1.5d0)
                 1.0d0
                 (- 1.0d0 (exp (- (* +wiebe-a+ (powd u (+ +wiebe-m+ 1.0d0)))))))))))

(defun wiebe-rate (theta start duration)
  "dx_b/dθ, per radian — what the first law actually wants.

  dx/dθ = a·(m+1)/Δθ · u^m · exp(−a·u^(m+1))"
  (declare (type f64 theta start duration))
  (if (or (<= duration 0.0d0) (<= theta start))
      0.0d0
      (let ((u (/ (- theta start) duration)))
        (if (>= u 1.5d0)
            0.0d0
            (* (/ (* +wiebe-a+ (+ +wiebe-m+ 1.0d0)) duration)
               (powd u +wiebe-m+)
               (exp (- (* +wiebe-a+ (powd u (+ +wiebe-m+ 1.0d0))))))))))

(defun burn-duration-for (e trapped-mass residual nominal-mass)
  "How long this charge takes to burn, radians (§3.5).

  Δθ = Δθ₀ · (1 + k_r·f_res) · (m_ref/m_trapped)^n

The single modelling choice that makes the throttle behave like a
throttle.  At small openings a two-stroke traps little fresh charge and a
great deal of its own exhaust, so the burn is slow, late and weak; open it
and the residual falls, the burn shortens, and the torque arrives.  With a
fixed duration none of that happens and the throttle is a volume knob.

NOMINAL-MASS is what this engine traps at wide open throttle, *not* a
cylinder-full of ambient air.  The distinction cost a milestone's worth of
confusion: a two-stroke's charging efficiency is around 0.42, so
normalising against a full cylinder makes the load term read 1/0.42 even
at full throttle, inflating every burn by a third — which showed up as a
peak twenty degrees after top dead centre and a pressure well under band,
with nothing in the model obviously wrong."
  (declare (type engine e) (type f64 trapped-mass residual nominal-mass))
  (* (engine-burn-duration e)
     (+ 1.0d0 (* (engine-burn-residual-sensitivity e)
                 (clampd residual 0.0d0 1.0d0)))
     (powd (/ (max nominal-mass 1.0d-9) (max trapped-mass 1.0d-9))
           (engine-burn-load-exponent e))))

;;; --------------------------------------------------------------------
;;; Heat transfer (§3.6)
;;; --------------------------------------------------------------------

(defun woschni-velocity (mean-piston-speed swept-volume p p-motored
                         ref-p ref-v ref-t combusting)
  "The characteristic gas velocity Woschni's correlation is written around.

  w = C₁·S̄ₚ + C₂·(V_s·T_r)/(p_r·V_r)·(p − p_motored)

C₁ is 6.18 during gas exchange and 2.28 while the valves — here the ports —
are shut, because an open cylinder is being swept through and a closed one
is only being squeezed.  The second term is the combustion term and is zero
until there is a pressure rise to drive it."
  (declare (type f64 mean-piston-speed swept-volume p p-motored
                     ref-p ref-v ref-t))
  (let ((c1 (if combusting 2.28d0 6.18d0))
        (c2 (if combusting 3.24d-3 0.0d0)))
    (+ (* c1 mean-piston-speed)
       (if (and combusting (> ref-p 0.0d0) (> ref-v 0.0d0))
           (* c2 (/ (* swept-volume ref-t) (* ref-p ref-v))
              (max 0.0d0 (- p p-motored)))
           0.0d0))))

(defun woschni-coefficient (bore p temperature w)
  "h_c = 3.26·B^−0.2·p^0.8·T^−0.55·w^0.8, W/(m²·K).

**Pressure in kPa**, which is the correlation's own unit and the single
easiest thing to get wrong here: passing pascals inflates h_c by 10^0.8,
about a factor of six, and the expansion line then comes out cold in a way
that looks like a combustion problem."
  (declare (type f64 bore p temperature w))
  (if (or (<= p 0.0d0) (<= temperature 0.0d0))
      0.0d0
      (* 3.26d0
         (powd bore -0.2d0)
         (powd (* 1.0d-3 p) 0.8d0)
         (powd temperature -0.55d0)
         (powd (max w 1.0d-3) 0.8d0))))

(defun chamber-area (e descent)
  "Wetted area of the cylinder above the crown, m²: head, crown, and as
much liner as the piston has uncovered — plus the liner around the
clearance volume, which is there even at TDC."
  (declare (type engine e) (type f64 descent))
  (let* ((b (engine-bore e))
         (face (* 0.25d0 pi b b))
         ;; the clearance volume as an equivalent height of bore
         (h0 (/ (engine-clearance-volume e) (engine-piston-area e))))
    (+ (* 2.0d0 face) (* pi b (+ h0 (max 0.0d0 descent))))))

;;;; engine/cycle.lisp — the equation of motion, and the step (§3.9).
;;;;
;;;; At M1 this is the mechanism alone: inertia, friction, an applied load,
;;;; and a gas force that is computed properly but handed equal pressures
;;;; on both sides of the piston, so it comes out zero.  M3 fills the two
;;;; pressures in and nothing else here changes.
;;;;
;;;; ---------------------------------------------------------------------
;;;; Time is the integration variable, and the step is bounded in crank
;;;; angle.  These are not the same statement.
;;;; ---------------------------------------------------------------------
;;;;
;;;; §3.4 wants steps of fixed *crank angle*, because the stiff part of the
;;;; problem — the pressure rise near TDC — is stiff in crank angle and
;;;; stays exactly as stiff at 1000 rpm as at 8000.  That argument is
;;;; right, and it is about the thermodynamics.
;;;;
;;;; The dynamics cannot be integrated that way.  Rewriting the equation of
;;;; motion with θ as the independent variable gives
;;;;
;;;;     dω/dθ = (τ − ½·J'(θ)·ω²) / (J(θ)·ω)
;;;;
;;;; which divides by ω — and ω is exactly zero in the two situations this
;;;; project is *about*: an engine standing still waiting to be kicked, and
;;;; an engine stalling under load (§3.11).  A formulation that cannot
;;;; represent a stopped engine is no use to a simulation whose whole
;;;; interaction is starting one.
;;;;
;;;; So the state advances in time,
;;;;
;;;;     dθ/dt = ω
;;;;     dω/dt = (τ − ½·J'(θ)·ω²) / J(θ)
;;;;
;;;; with the step chosen as dt = min(dt_max, Δθ_max / ω).  Whenever the
;;;; engine is turning at all this *is* crank-angle stepping — the same
;;;; Δθ per step that §3.4 asks for, and the same stiffness argument holds
;;;; — and when it is not turning, dt_max takes over and nothing divides by
;;;; anything.  The only cost is that the step size is computed rather than
;;;; assumed.
;;;;
;;;; dt_max has a second job from M5: §7.4's audio floor makes it 1/96000 s
;;;; so the pressure trace is sampled above twice Nyquist at any speed.
;;;; Until there is audio it can be looser.

(in-package #:cl-piston)

(defparameter *max-crank-step* (* 0.25d0 (/ pi 180.0d0))
  "Largest crank advance per step, radians.  §3.4's 0.25 °CA.")

(defparameter *max-time-step* 1.0d-4
  "Largest step in seconds, which governs when the engine is turning
slowly or not at all.  §7.4 tightens this to 1/96000 at M5, when the
sample rate of the pressure trace starts to matter; 10 kHz is ample for
a mechanism with no combustion in it.")

(defconstant +atmosphere+ 101325.0d0
  "Pa.  Both faces of the piston see this at M1, so the gas force is zero
— computed rather than assumed, so that M3 changes a caller and not this
file.")

;;; --------------------------------------------------------------------
;;; State
;;; --------------------------------------------------------------------

(defstruct (engine-state (:constructor %make-engine-state))
  (theta 0.0d0 :type f64)               ; crank angle from TDC, radians
  (omega 0.0d0 :type f64)               ; rad/s
  (time 0.0d0 :type f64)                ; seconds since the run began
  (revolutions 0 :type fixnum))         ; completed, for cycle bookkeeping

(defun make-state (&key (theta 0.0d0) (omega 0.0d0) (rpm nil))
  (%make-engine-state :theta (float theta 1.0d0)
                      :omega (if rpm (rpm->omega rpm) (float omega 1.0d0))))

(declaim (inline rpm->omega omega->rpm))
(defun rpm->omega (rpm) (/ (* 2.0d0 pi (float rpm 1.0d0)) 60.0d0))
(defun omega->rpm (omega) (/ (* 60.0d0 (float omega 1.0d0)) (* 2.0d0 pi)))

(defun state-rpm (s) (omega->rpm (engine-state-omega s)))

;;; --------------------------------------------------------------------
;;; Inertia (§3.9)
;;; --------------------------------------------------------------------
;;;
;;; The reciprocating mass moves at a speed that depends on crank angle,
;;; so the kinetic energy of the whole mechanism is ½·J(θ)·ω² with
;;;
;;;     J(θ) = J₀ + m_rec·(ds/dθ)²
;;;
;;; and the equation of motion picks up a term that is *not* decoration:
;;;
;;;     J(θ)·ω̇ + ½·(dJ/dθ)·ω² = τ
;;;
;;; The second term is the torque the engine spends accelerating and
;;; decelerating its own piston twice per revolution.  It is why a single
;;; shakes, and dropping it is not a small approximation — it breaks
;;; conservation of energy, which is what the suite checks.

(defun effective-inertia (e theta)
  "J(θ), kg·m²."
  (declare (type engine e) (type f64 theta))
  (let ((v (piston-descent-rate e theta)))
    (+ (engine-flywheel-inertia e) (* (engine-recip-mass e) v v))))

(defun inertia-gradient (e theta)
  "dJ/dθ, kg·m² per radian."
  (declare (type engine e) (type f64 theta))
  (* 2.0d0 (engine-recip-mass e)
     (piston-descent-rate e theta)
     (piston-descent-accel e theta)))

(defun kinetic-energy (e s)
  "½·J(θ)·ω², joules — crank, flywheel and piston together.

Constant under no applied torque, and the test that says so is the one
that would fail if the ½·J'·ω² term above were missing."
  (declare (type engine e) (type engine-state s))
  (let ((w (engine-state-omega s)))
    (* 0.5d0 (effective-inertia e (engine-state-theta s)) w w)))

;;; --------------------------------------------------------------------
;;; Torques (§3.9, §3.10)
;;; --------------------------------------------------------------------

(defun gas-force (e p-cylinder p-crankcase)
  "Net downward force on the crown, newtons.

Both faces, because this is a two-stroke: the underside of the piston is
not open to atmosphere but to the crankcase pump, which is above ambient
whenever it is being compressed.  Leaving the second term out is a small
error most of the time and a large one during transfer."
  (declare (type engine e) (type f64 p-cylinder p-crankcase))
  (* (- p-cylinder p-crankcase) (engine-piston-area e)))

(defun gas-torque (e theta force)
  "Crank torque from an axial piston force, N·m.

    τ = F · r · sin(θ + φ) / cos φ

Zero at both dead centres regardless of how large F is, which is the
whole reason an engine needs a flywheel to get past them."
  (declare (type engine e) (type f64 theta force))
  (let ((phi (rod-angle e theta)))
    (/ (* force (engine-crank-radius e) (sin (+ theta phi))) (cos phi))))

(defun side-thrust (e theta force)
  "Force pressing the piston into the liner, newtons: F·tan φ (§3.10).

Changes sign as the rod crosses the axis at TDC, and that reversal is
piston slap — the mechanical half of the noise in §7.1, and the reason a
piston has a thrust face and a bore wears oval."
  (declare (type engine e) (type f64 theta force))
  (* force (tan (rod-angle e theta))))

(defun rod-force (e theta force)
  "Force along the conrod, newtons: F / cos φ."
  (declare (type engine e) (type f64 theta force))
  (/ force (cos (rod-angle e theta))))

(defun friction-torque (e omega applied)
  "Friction torque, N·m, signed to oppose motion.

    τ_f = −sgn(ω)·(τ₀ + c₁·|ω| + c₂·ω²)

with stiction: below a whisker of speed, a breakaway torque that the
applied torque cannot overcome holds the crank still rather than letting
it creep.  That is what makes §3.11's 'kick it gently and it never
reaches ignition speed' a result of the model rather than a special case
— and it is why APPLIED has to be passed in."
  (declare (type engine e) (type f64 omega applied))
  (let ((s (engine-friction-static e))
        (v (engine-friction-viscous e))
        (w (engine-friction-windage e)))
    ;; The stiction branch is taken only when there *is* a breakaway
    ;; torque.  Guarding on that matters: with a purely viscous model the
    ;; branch would otherwise swallow the viscous term below 10⁻⁴ rad/s
    ;; and leave the crank creeping forever instead of coming to rest.
    (if (and (plusp s) (< (abs omega) 1.0d-4))
        ;; at rest: hold, unless the applied torque breaks it free
        (if (<= (abs applied) s)
            (- applied)
            (- (* (signum applied) s)))
        (- (* (signum omega) (+ s (* v (abs omega)) (* w omega omega)))))))

(defun net-torque (e s &key (p-cylinder +atmosphere+) (p-crankcase +atmosphere+)
                            (load 0.0d0) (applied 0.0d0))
  "Everything acting on the crank, N·m.

LOAD is the brake of §8.2, always opposing rotation.  APPLIED is an
external torque — the kick-start drag of §6.1 at M8, and a convenience
for tests before then."
  (declare (type engine e) (type engine-state s))
  (let* ((theta (engine-state-theta s))
         (omega (engine-state-omega s))
         (tau-gas (gas-torque e theta (gas-force e p-cylinder p-crankcase)))
         (tau-load (if (< (abs omega) 1.0d-4)
                       0.0d0
                       (- (* (signum omega) (abs load)))))
         (driving (+ tau-gas tau-load applied)))
    (+ driving (friction-torque e omega driving))))

;;; --------------------------------------------------------------------
;;; The step
;;; --------------------------------------------------------------------

(defun state-derivative (e theta omega torque)
  "(values dθ/dt dω/dt) — the equation of motion, solved for ω̇."
  (declare (type engine e) (type f64 theta omega torque))
  (values omega
          (/ (- torque (* 0.5d0 (inertia-gradient e theta) omega omega))
             (effective-inertia e theta))))

(defun choose-dt (e s &key (max-crank *max-crank-step*) (max-dt *max-time-step*))
  "The step for this state: bounded in crank angle while turning, bounded
in time while not.  See the header."
  (declare (type engine e) (type engine-state s) (ignore e))
  (let ((w (abs (engine-state-omega s))))
    (min max-dt (if (< w 1.0d-6) max-dt (/ max-crank w)))))

(defun step-engine! (e s dt &rest torque-args)
  "Advance S by DT seconds.  Classical RK4.

TORQUE-ARGS are passed to NET-TORQUE at every stage, so a load or an
applied torque is held constant across the step — which is what they are:
inputs sampled once per step, not functions of the sub-stage state."
  (declare (type engine e) (type engine-state s) (type f64 dt))
  (let ((th (engine-state-theta s))
        (om (engine-state-omega s)))
    (flet ((deriv (theta omega)
             (let ((probe (%make-engine-state :theta theta :omega omega)))
               (multiple-value-list
                (state-derivative e theta omega
                                  (apply #'net-torque e probe torque-args))))))
      (destructuring-bind (k1t k1w) (deriv th om)
        (destructuring-bind (k2t k2w) (deriv (+ th (* 0.5d0 dt k1t))
                                             (+ om (* 0.5d0 dt k1w)))
          (destructuring-bind (k3t k3w) (deriv (+ th (* 0.5d0 dt k2t))
                                               (+ om (* 0.5d0 dt k2w)))
            (destructuring-bind (k4t k4w) (deriv (+ th (* dt k3t))
                                                 (+ om (* dt k3w)))
              (let ((new-th (+ th (* (/ dt 6.0d0)
                                     (+ k1t (* 2.0d0 k2t) (* 2.0d0 k3t) k4t))))
                    (new-om (+ om (* (/ dt 6.0d0)
                                     (+ k1w (* 2.0d0 k2w) (* 2.0d0 k3w) k4w)))))
                ;; Count revolutions before wrapping, so a caller can ask
                ;; how many cycles have passed without watching for the
                ;; angle to jump.
                (loop while (>= new-th (* 2.0d0 pi))
                      do (decf new-th (* 2.0d0 pi))
                         (incf (engine-state-revolutions s)))
                (loop while (< new-th 0.0d0)
                      do (incf new-th (* 2.0d0 pi))
                         (decf (engine-state-revolutions s)))
                (setf (engine-state-theta s) new-th
                      (engine-state-omega s) new-om)
                (incf (engine-state-time s) dt))))))))
  s)

(defun run-engine! (e s seconds &key on-step (max-crank *max-crank-step*)
                                     (max-dt *max-time-step*) torque-args)
  "Advance S for SECONDS of simulated time, choosing each step.

ON-STEP, if given, is called with (state dt) after each step — the hook
the instruments of §5.7 and the audio of §7.6 will both hang off."
  (declare (type engine e) (type engine-state s))
  (let ((target (+ (engine-state-time s) (float seconds 1.0d0))))
    (loop while (< (engine-state-time s) target)
          do (let ((dt (min (choose-dt e s :max-crank max-crank :max-dt max-dt)
                            (- target (engine-state-time s)))))
               (when (<= dt 0.0d0) (return))
               (apply #'step-engine! e s dt torque-args)
               (when on-step (funcall on-step s dt)))))
  s)

;;;; engine/cycle.lisp — the state, the derivative, and the step (§3.4, §3.9).
;;;;
;;;; This is where the pieces meet: engine/geom gives volumes and port
;;;; areas, engine/gas gives properties and flows, engine/ignition decides
;;;; whether there is a spark, engine/scavenge decides what leaves the
;;;; exhaust — and this file assembles them into two open control volumes
;;;; and integrates.
;;;;
;;;; ---------------------------------------------------------------------
;;;; Time is the integration variable, and the step is bounded in crank
;;;; angle.  These are not the same statement.
;;;; ---------------------------------------------------------------------
;;;;
;;;; §3.4 wants steps of fixed *crank angle*, because the stiff part of the
;;;; problem — the pressure rise near TDC — is stiff in crank angle and
;;;; stays exactly as stiff at 1000 rpm as at 8000.  That argument is right.
;;;;
;;;; The dynamics cannot be integrated that way.  With θ as the independent
;;;; variable the equation of motion divides by ω, and ω is exactly zero in
;;;; the two situations this project is *about*: an engine standing still
;;;; waiting to be kicked, and an engine stalling under load.
;;;;
;;;; So the state advances in time, with dt = min(dt_max, Δθ_max/ω).  While
;;;; the engine turns that *is* crank-angle stepping; when it does not,
;;;; dt_max takes over and nothing divides by anything.
;;;;
;;;; ---------------------------------------------------------------------
;;;; Continuous state versus events
;;;; ---------------------------------------------------------------------
;;;;
;;;; Ten numbers are integrated; everything else about a cycle is set at a
;;;; *discrete moment* and held.  The spark fires at an angle.  The trapped
;;;; charge is what happens to be in the cylinder when the exhaust port
;;;; shuts.  Neither is a differential equation, and trying to make them one
;;;; is how an integrator ends up with a right-hand side that depends on
;;;; which Runge–Kutta stage it is in.
;;;;
;;;; Events are therefore detected once per step, in STEP-ENGINE!, outside
;;;; the derivative — which stays a pure function of the state it is handed.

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

;;; Return types again — see engine/geom.lisp.
(declaim (ftype (function (engine f64) (values f64 &optional))
                effective-inertia inertia-gradient)
         (ftype (function (engine f64 f64) (values f64 &optional))
                gas-force gas-torque side-thrust rod-force friction-torque)
         (ftype (function (engine engine-state) (values f64 &optional))
                cylinder-pressure crankcase-pressure)
         (ftype (function (f64 f64) (values f64 &optional)) burn-elapsed))


(defparameter *max-crank-step* (* 0.50d0 (/ pi 180.0d0))
  "Largest crank advance per step, radians.  Set by SET-SIMULATION-QUALITY;
this is the :normal value.")

(defparameter *combustion-crank-step* (* 0.20d0 (/ pi 180.0d0))
  "And the same while burning, which is where the stiffness is.")

;;; --------------------------------------------------------------------
;;; Resolution, and what it costs
;;; --------------------------------------------------------------------
;;;
;;; The step bound decides both accuracy and speed, and the two pull
;;; against each other in a way that is worth being able to choose
;;; between rather than having chosen once.
;;;
;;; §7.6 needs the simulation to keep up with the sound card: audio only
;;; works near real time, and at 0.25 °CA a 9000 rpm engine runs at about
;;; nine tenths of real time on this machine before anything is drawn.
;;; A coarser step buys the headroom.
;;;
;;; What it costs is measured rather than asserted — see the table in
;;; §4.3 — and the important part is *where* it costs: the coarse setting
;;; is fine for listening and looking, and the fine one is what any
;;; number quoted as a result must come from.  `make test` runs at :fine
;;; regardless of this variable, so an acceptance figure can never be
;;; produced at a resolution nobody would publish.

(defparameter *simulation-quality* :normal
  "One of :fine, :normal or :fast.  See SET-SIMULATION-QUALITY.

**:normal is the default, and that is a measured decision.**  Against
:fine it changes IMEP by 0.03%, peak pressure by 0.3%, and delivery,
trapping and scavenging efficiency by nothing at two decimal places —
while running about two and a half times faster.  M1's convergence test
had already said as much without anyone drawing the conclusion: halving
the step did not move the answer, which means the step was smaller than
it needed to be.

The suite runs at :fine regardless, so an acceptance figure is always
produced at the reference resolution.")

(defparameter *quality-steps*
  ;; name     Δθ_max   Δθ during combustion   (degrees)
  '((:fine    0.25d0   0.10d0)
    (:normal  0.50d0   0.20d0)
    (:fast    1.00d0   0.40d0))
  "Crank-angle bounds per quality setting, in degrees.")

(defun set-simulation-quality (quality)
  "Choose the integrator's step bound.  Returns the two angles in degrees.

:fine is the reference and is what every published number and every test
uses.  :normal and :fast trade accuracy for the headroom §7.6 needs to
keep audio running in real time."
  (let ((row (assoc quality *quality-steps*)))
    (unless row
      (error "Unknown simulation quality ~s; expected one of ~{~s~^, ~}"
             quality (mapcar #'first *quality-steps*)))
    (destructuring-bind (name coarse fine) row
      (setf *simulation-quality* name
            *max-crank-step* (* coarse (/ pi 180.0d0))
            *combustion-crank-step* (* fine (/ pi 180.0d0)))
      (values coarse fine))))

(defmacro with-simulation-quality ((quality) &body body)
  "Run BODY at a given resolution and put the setting back afterwards."
  (let ((old (gensym)))
    `(let ((,old *simulation-quality*))
       (unwind-protect (progn (set-simulation-quality ,quality) ,@body)
         (set-simulation-quality ,old)))))

(defparameter *max-time-step* 1.0d-4
  "Largest step in seconds, governing when the engine turns slowly or not
at all.  §7.4 tightens this to 1/96000 at M5, when the sample rate of the
pressure trace starts to matter.")

(defconstant +atmosphere+ 101325.0d0)

;;; --------------------------------------------------------------------
;;; State
;;; --------------------------------------------------------------------

(defconstant +sv-theta+ 0)
(defconstant +sv-omega+ 1)
(defconstant +sv-cyl-fresh+ 2)
(defconstant +sv-cyl-burned+ 3)
(defconstant +sv-cyl-temp+ 4)
(defconstant +sv-case-fresh+ 5)
(defconstant +sv-case-burned+ 6)
(defconstant +sv-case-temp+ 7)
(defconstant +sv-delivered+ 8)
(defconstant +sv-work+ 9)
(defconstant +sv-count+ 10)

(defstruct (engine-state (:constructor %make-engine-state))
  (y (mkf64 +sv-count+) :type f64v)
  (time 0.0d0 :type f64)
  (revolutions 0 :type fixnum)
  (prev-theta 0.0d0 :type f64)
  ;; --- set at events, held between them
  (burning nil)
  (burn-start 0.0d0 :type f64)
  (burn-duration 0.0d0 :type f64)
  (burn-mass 0.0d0 :type f64)           ; fresh charge this burn converts
  (spark-rev -1 :type fixnum)           ; revolution the last spark fired on
  (trapped-fresh 0.0d0 :type f64)       ; at exhaust closure
  (trapped-total 0.0d0 :type f64)
  (residual 0.0d0 :type f64)
  (ref-p 0.0d0 :type f64)               ; the same moment, for Woschni
  (ref-v 0.0d0 :type f64)
  (ref-t 0.0d0 :type f64)
  ;; --- per-cycle results, latched at the end of each cycle
  (peak-pressure 0.0d0 :type f64)
  (last-peak-pressure 0.0d0 :type f64)
  (last-work 0.0d0 :type f64)
  (last-delivered 0.0d0 :type f64)
  (last-trapped-fresh 0.0d0 :type f64)
  ;; Fresh charge the last cycle's fire actually converted, or zero if it
  ;; did not fire.  Latched like the rest so that it *decays* when the
  ;; engine stops burning: BURN-MASS itself is set at the spark and holds
  ;; its value indefinitely, so a stalled engine would go on claiming the
  ;; last burn it ever had.
  (last-burn-mass 0.0d0 :type f64)
  (fires 0 :type fixnum)
  (misfires 0 :type fixnum))

(macrolet ((slot (name index)
             `(progn
                (declaim (inline ,name (setf ,name)))
                (defun ,name (s) (aref (engine-state-y s) ,index))
                (defun (setf ,name) (v s)
                  (setf (aref (engine-state-y s) ,index) (float v 1.0d0))))))
  (slot engine-state-theta +sv-theta+)
  (slot engine-state-omega +sv-omega+)
  (slot state-cyl-fresh +sv-cyl-fresh+)
  (slot state-cyl-burned +sv-cyl-burned+)
  (slot state-cyl-temp +sv-cyl-temp+)
  (slot state-case-fresh +sv-case-fresh+)
  (slot state-case-burned +sv-case-burned+)
  (slot state-case-temp +sv-case-temp+)
  (slot state-delivered +sv-delivered+)
  (slot state-work +sv-work+))

(declaim (inline rpm->omega omega->rpm))
(defun rpm->omega (rpm) (/ (* 2.0d0 pi (float rpm 1.0d0)) 60.0d0))
(defun omega->rpm (omega) (/ (* 60.0d0 (float omega 1.0d0)) (* 2.0d0 pi)))
(defun state-rpm (s) (omega->rpm (engine-state-omega s)))

(defun make-state (&key (engine *engine*) (theta 0.0d0) (omega 0.0d0) rpm)
  "A stopped engine full of ambient air, unless told otherwise.

Both volumes start at ambient rather than at some contrived operating
point, because §3.11's whole subject is an engine that has to be started —
and an engine that begins the simulation already full of hot products has
been started off-screen."
  (let* ((s (%make-engine-state))
         (e engine)
         (th (float theta 1.0d0))
         (p (engine-ambient-pressure e))
         (tt (engine-ambient-temperature e)))
    (setf (engine-state-theta s) th
          (engine-state-omega s) (if rpm (rpm->omega rpm) (float omega 1.0d0))
          (engine-state-prev-theta s) th
          (state-cyl-temp s) tt
          (state-case-temp s) tt
          (state-cyl-fresh s) (/ (* p (cylinder-volume e th)) (* +r-air+ tt))
          (state-case-fresh s) (/ (* p (crankcase-volume-at e th)) (* +r-air+ tt)))
    s))

;;; --------------------------------------------------------------------
;;; Reading a state
;;; --------------------------------------------------------------------

(defun cylinder-pressure (e s)
  (declare (type engine e) (type engine-state s))
  (let ((f (state-cyl-fresh s)) (b (state-cyl-burned s)))
    (gas-pressure (+ f b) (mixture-r f b) (state-cyl-temp s)
                  (cylinder-volume e (engine-state-theta s)))))

(defun crankcase-pressure (e s)
  (declare (type engine e) (type engine-state s))
  (let ((f (state-case-fresh s)) (b (state-case-burned s)))
    (gas-pressure (+ f b) (mixture-r f b) (state-case-temp s)
                  (crankcase-volume-at e (engine-state-theta s)))))

(defun state-burned-fraction (s)
  (burned-fraction (state-cyl-fresh s) (state-cyl-burned s)))

;;; --------------------------------------------------------------------
;;; Inertia and torque (§3.9, §3.10) — unchanged from M1
;;; --------------------------------------------------------------------

(defun effective-inertia (e theta)
  "J(θ) = J₀ + m_rec·(ds/dθ)², kg·m²."
  (declare (type engine e) (type f64 theta))
  (let ((v (piston-descent-rate e theta)))
    (+ (engine-flywheel-inertia e) (* (engine-recip-mass e) v v))))

(defun inertia-gradient (e theta)
  (declare (type engine e) (type f64 theta))
  (* 2.0d0 (engine-recip-mass e)
     (piston-descent-rate e theta) (piston-descent-accel e theta)))

(defun kinetic-energy (e s)
  (declare (type engine e) (type engine-state s))
  (let ((w (engine-state-omega s)))
    (* 0.5d0 (effective-inertia e (engine-state-theta s)) w w)))

(defun gas-force (e p-cylinder p-crankcase)
  "Net downward force on the crown, newtons — **both faces**, because the
underside of this piston is the crankcase pump and not atmosphere."
  (declare (type engine e) (type f64 p-cylinder p-crankcase))
  (* (- p-cylinder p-crankcase) (engine-piston-area e)))

(defun gas-torque (e theta force)
  "τ = F·r·sin(θ+φ)/cos φ.  Zero at both dead centres however large F is."
  (declare (type engine e) (type f64 theta force))
  (let ((phi (rod-angle e theta)))
    (/ (* force (engine-crank-radius e) (sin (+ theta phi))) (cos phi))))

(defun side-thrust (e theta force)
  (declare (type engine e) (type f64 theta force))
  (* force (tan (rod-angle e theta))))

(defun rod-force (e theta force)
  (declare (type engine e) (type f64 theta force))
  (/ force (cos (rod-angle e theta))))

(defun friction-torque (e omega applied)
  "τ_f = −sgn(ω)·(τ₀ + c₁·|ω| + c₂·ω²), with stiction below 10⁻⁴ rad/s.

The stiction branch is taken only when there *is* a breakaway torque:
guarded otherwise it would swallow the viscous term at low speed and
leave a purely-viscous engine creeping forever instead of stopping."
  (declare (type engine e) (type f64 omega applied))
  (let ((st (engine-friction-static e))
        (v (engine-friction-viscous e))
        (w (engine-friction-windage e)))
    (if (and (plusp st) (< (abs omega) 1.0d-4))
        (if (<= (abs applied) st) (- applied) (- (* (signum applied) st)))
        (- (* (signum omega) (+ st (* v (abs omega)) (* w omega omega)))))))

;;; --------------------------------------------------------------------
;;; Controls
;;; --------------------------------------------------------------------

(defun %ctl (controls key default)
  (getf controls key default))

;;; --------------------------------------------------------------------
;;; The derivative
;;; --------------------------------------------------------------------
;;;
;;; A pure function of (engine, held event state, continuous state), which
;;; is what lets a Runge–Kutta stage evaluate it at a probe point without
;;; anything discrete happening as a side effect.

(defparameter *exhaust-plenum-temperature* 700.0d0
  "K.  What the exhaust side holds when it flows *back* into the cylinder.

A placeholder with a job: M9 replaces the plenum with a pipe that has its
own state, and then this number goes away.  Until then it only matters
during the brief reversals near port opening, and only for the enthalpy
carried back in.")

(defparameter *crankcase-heat-coefficient* 45.0d0
  "W/(m²·K) for the crankcase, as a flat figure.

Woschni's correlation is for a combustion chamber and has no business
being applied to a crankcase, where nothing burns and the gas is barely
above ambient.  A constant is the honest simplification: the crankcase
loses a little heat and the model says so without pretending to know how.")

(defstruct (port-flows (:constructor %make-port-flows))
  "Mass flow through every port at one instant, kg/s, all non-negative.

Six numbers rather than three signed ones, because each direction carries
a *different gas*: what leaves the cylinder for the pipe is cylinder
contents, what comes back is exhaust plenum.  Collapsing each pair into
one signed number throws away the composition, which is exactly what §3.8
needs to keep."
  (exhaust-out 0.0d0 :type f64)
  (exhaust-in 0.0d0 :type f64)
  (transfer-in 0.0d0 :type f64)         ; crankcase -> cylinder
  (transfer-back 0.0d0 :type f64)       ; cylinder -> crankcase
  (inlet-in 0.0d0 :type f64)            ; atmosphere -> crankcase
  (inlet-back 0.0d0 :type f64))         ; crankcase -> atmosphere

(defun compute-port-flows (e theta cf cb ct kf kb kt throttle)
  "Every port flow at one instant (§3.7).

Extracted from the derivative so that the audio of §7.1 reads the *same*
numbers the physics used, rather than a second implementation that could
drift from it.  The source term for the exhaust note is the flow through
the exhaust port, and a sound computed from a private copy of that
calculation would be a plausible noise rather than this engine's."
  (declare (type engine e) (type f64 theta cf cb ct kf kb kt throttle))
  (let* ((cm (+ cf cb)) (cr (mixture-r cf cb))
         (cfrac (burned-fraction cf cb))
         (cgam (gas-gamma ct cfrac))
         (pc (gas-pressure cm cr ct (cylinder-volume e theta)))
         (km (+ kf kb)) (kr (mixture-r kf kb))
         (kfrac (burned-fraction kf kb))
         (kgam (gas-gamma kt kfrac))
         (pk (gas-pressure km kr kt (crankcase-volume-at e theta)))
         (p-ex (port-of e :exhaust)) (p-tr (port-of e :transfer))
         (p-in (port-of e :inlet))
         (a-ex (port-area e p-ex theta))
         (a-tr (port-area e p-tr theta))
         ;; Inlet: the port and the throttled carburettor throat in
         ;; **series**, so whichever is tighter governs.  Two restrictions
         ;; one behind the other combine as 1/A² = 1/A₁² + 1/A₂², which is
         ;; what makes a venturi a venturi — and what gives the throttle
         ;; the authority it had none of when it scaled the port instead.
         (a-carb (* (clampd throttle 0.0d0 1.0d0)
                    0.25d0 pi (engine-carburettor-bore e)
                    (engine-carburettor-bore e)))
         (a-port (port-area e p-in theta))
         (a-in (if (or (<= a-carb 0.0d0) (<= a-port 0.0d0))
                   0.0d0
                   ;; Non-negative by the guard above: both areas are
                   ;; positive here, so the sum of their reciprocal
                   ;; squares is too.  Declared for the same reason as
                   ;; the radicands in §3.7's orifice equation — an
                   ;; underived `sqrt` boxes everything downstream.
                   (/ 1.0d0
                      (sqrt (the (double-float 0.0d0)
                                 (+ (/ 1.0d0 (* a-carb a-carb))
                                    (/ 1.0d0 (* a-port a-port))))))))
         (p-amb (engine-ambient-pressure e))
         (t-amb (engine-ambient-temperature e))
         (p-exh (engine-exhaust-pressure e)))
    (%make-port-flows
     :exhaust-out (if (> pc p-exh)
                      (orifice-mass-flow a-ex (port-cd p-ex) pc ct p-exh cr cgam)
                      0.0d0)
     :exhaust-in (if (> p-exh pc)
                     (orifice-mass-flow a-ex (port-cd p-ex) p-exh
                                        *exhaust-plenum-temperature* pc
                                        +r-burned+ 1.30d0)
                     0.0d0)
     :transfer-in (if (> pk pc)
                      (orifice-mass-flow a-tr (port-cd p-tr) pk kt pc kr kgam)
                      0.0d0)
     :transfer-back (if (> pc pk)
                        (orifice-mass-flow a-tr (port-cd p-tr) pc ct pk cr cgam)
                        0.0d0)
     :inlet-in (if (> p-amb pk)
                   (orifice-mass-flow a-in (port-cd p-in) p-amb t-amb pk
                                      +r-air+ 1.40d0)
                   0.0d0)
     :inlet-back (if (> pk p-amb)
                     (orifice-mass-flow a-in (port-cd p-in) pk kt p-amb kr kgam)
                     0.0d0))))

(defun state-port-flows (e s &key (throttle 0.25d0))
  "The port flows of the state as it stands.  What §7.1 radiates from."
  (declare (type engine e) (type engine-state s))
  (compute-port-flows e (engine-state-theta s)
                      (state-cyl-fresh s) (state-cyl-burned s) (state-cyl-temp s)
                      (state-case-fresh s) (state-case-burned s)
                      (state-case-temp s)
                      (float throttle 1.0d0)))

(defun %derivative (e s y out controls)
  "dy/dt into OUT.  See the file header on continuous state versus events."
  (declare (type engine e) (type engine-state s) (type f64v y out))
  (let* ((theta (aref y +sv-theta+))
         (omega (aref y +sv-omega+))
         (cf (max 0.0d0 (aref y +sv-cyl-fresh+)))
         (cb (max 0.0d0 (aref y +sv-cyl-burned+)))
         (ct (max 150.0d0 (aref y +sv-cyl-temp+)))
         (kf (max 0.0d0 (aref y +sv-case-fresh+)))
         (kb (max 0.0d0 (aref y +sv-case-burned+)))
         (kt (max 150.0d0 (aref y +sv-case-temp+)))
         (delivered (max 0.0d0 (aref y +sv-delivered+)))
         ;; geometry
         (vc (cylinder-volume e theta))
         (vk (crankcase-volume-at e theta))
         (dsdt (* omega (piston-descent-rate e theta)))
         (dvc (* (engine-piston-area e) dsdt))     ; dV_cyl/dt
         (dvk (- dvc))                             ; exactly out of phase
         ;; cylinder gas
         (cm (+ cf cb))
         (cr (mixture-r cf cb))
         (cfrac (burned-fraction cf cb))
         (cgam (gas-gamma ct cfrac))
         (ccv (gas-cv cr cgam))
         (ccp (gas-cp cr cgam))
         (pc (gas-pressure cm cr ct vc))
         ;; crankcase gas
         (km (+ kf kb))
         (kr (mixture-r kf kb))
         (kfrac (burned-fraction kf kb))
         (kgam (gas-gamma kt kfrac))
         (kcv (gas-cv kr kgam))
         (kcp (gas-cp kr kgam))
         (pk (gas-pressure km kr kt vk))
         ;; controls
         (throttle (clampd (float (%ctl controls :throttle 0.25d0) 1.0d0)
                           0.0d0 1.0d0))
         ;; port areas
         (p-ex (port-of e :exhaust))
         (p-tr (port-of e :transfer))
         (p-in (port-of e :inlet))
         (a-ex (port-area e p-ex theta))
         (a-tr (port-area e p-tr theta))
         (a-in (* throttle (port-area e p-in theta)))
         (p-amb (engine-ambient-pressure e))
         (t-amb (engine-ambient-temperature e))
         (p-exh (engine-exhaust-pressure e)))
    (declare (type f64 theta omega))
    ;; ---- flows.  Upstream is whichever side has the higher pressure,
    ;; which is the one decision that makes blowdown, transfer, crankcase
    ;; blow-back and (at M9) a returning pipe pulse the same function.
    (let* ((flows (compute-port-flows e theta cf cb ct kf kb kt throttle))
           (ex-out (port-flows-exhaust-out flows))
           (ex-in (port-flows-exhaust-in flows))
           (tr-in (port-flows-transfer-in flows))
           (tr-back (port-flows-transfer-back flows))
           (in-in (port-flows-inlet-in flows))
           (in-back (port-flows-inlet-back flows))
           ;; ---- §3.8: what actually leaves the exhaust
           (lambda- (scavenge-ratio e delivered vc))
           (sc (short-circuit-flow e tr-in (plusp a-ex)))
           (sc-out (min sc ex-out))
           (rest (- ex-out sc-out))
           (ex-fresh (+ sc-out (* rest (exhaust-fresh-fraction
                                        e lambda- (- 1.0d0 cfrac)))))
           (ex-burned (- ex-out ex-fresh))
           ;; ---- §3.5: heat release
           (rate (if (engine-state-burning s)
                     (* (wiebe-rate (burn-elapsed theta (engine-state-burn-start s))
                                    0.0d0
                                    (engine-state-burn-duration s))
                        (abs omega))
                     0.0d0))
           ;; No arbitrary ceiling here.  An earlier version clamped this
           ;; to `cf × 200`, meaning to stop the burn consuming more fresh
           ;; charge than exists — and instead throttled the heat release
           ;; by a factor of six, which showed up as a fired peak barely
           ;; above the motored one and a flame that never got the charge
           ;; past 1000 K.  The Wiebe curve integrates to exactly
           ;; BURN-MASS over the window, and BURN-MASS is what was trapped,
           ;; so the only guard needed is against burning a cylinder that
           ;; has somehow already emptied.
           (burn (if (> cf 1.0d-9) (* (engine-state-burn-mass s) rate) 0.0d0))
           (fuel-rate (/ burn (+ 1.0d0 (engine-afr e))))
           (q-comb (* fuel-rate (engine-fuel-lhv e)))
           ;; ---- §3.6: heat to the walls
           (w-gas (woschni-velocity
                   (mean-piston-speed e (omega->rpm omega))
                   (engine-swept-volume e) pc
                   ;; motored reference: the trapped state compressed
                   ;; isentropically to here
                   (if (> (engine-state-ref-v s) 0.0d0)
                       (* (engine-state-ref-p s)
                          (powd (/ (engine-state-ref-v s) vc) 1.32d0))
                       pc)
                   (engine-state-ref-p s) (engine-state-ref-v s)
                   (engine-state-ref-t s)
                   (engine-state-burning s)))
           (hc (woschni-coefficient (engine-bore e) pc ct w-gas))
           (q-wall (* hc (chamber-area e (piston-descent e theta))
                      (- ct (engine-wall-temperature e))))
           (q-case (* *crankcase-heat-coefficient*
                      (* 4.0d0 (engine-piston-area e))
                      (- kt (engine-crankcase-wall-temperature e))))
           ;; ---- assemble
           (dcf (- (+ (* tr-in (- 1.0d0 kfrac)))
                   ex-fresh (* tr-back (- 1.0d0 cfrac)) burn))
           (dcb (+ (* tr-in kfrac) ex-in (- ex-burned)
                   (- (* tr-back cfrac)) burn))
           (dkf (- (+ in-in (* tr-back (- 1.0d0 cfrac)))
                   (* tr-in (- 1.0d0 kfrac)) (* in-back (- 1.0d0 kfrac))))
           (dkb (- (+ (* tr-back cfrac)) (* tr-in kfrac) (* in-back kfrac)))
           (dcm (+ dcf dcb))
           (dkm (+ dkf dkb))
           ;; Enthalpy carried across the boundaries.  Inflow brings the
           ;; *upstream* gas's cp and temperature; outflow takes this
           ;; volume's own.  Getting that asymmetry wrong is how a
           ;; filling-and-emptying model quietly gains or loses energy at
           ;; every port event.
           (cp-exh (gas-cp +r-burned+ 1.30d0))
           (h-cyl (+ (* tr-in kcp kt)                          ; in, from case
                     (* ex-in cp-exh *exhaust-plenum-temperature*) ; in, from pipe
                     (- (* ex-out ccp ct))                     ; out, to pipe
                     (- (* tr-back ccp ct))))                  ; out, to case
           (h-case (+ (* in-in (gas-cp +r-air+ 1.40d0) t-amb)  ; in, from carb
                      (* tr-back ccp ct)                       ; in, from cyl
                      (- (* tr-in kcp kt))                     ; out, to cyl
                      (- (* in-back kcp kt))))                 ; out, blow-back
           (du-cyl (+ (- (* pc dvc)) q-comb (- q-wall) h-cyl))
           (du-case (+ (- (* pk dvk)) (- q-case) h-case))
           (dct (if (> cm 1.0d-9)
                    (/ (- du-cyl (* ccv ct dcm)) (* cm ccv))
                    0.0d0))
           (dkt (if (> km 1.0d-9)
                    (/ (- du-case (* kcv kt dkm)) (* km kcv))
                    0.0d0))
           ;; ---- mechanics
           ;;
           ;; :GAS NIL removes the gas force, leaving the bare mechanism.
           ;; Not a fudge: it is the configuration a motored rig runs in
           ;; with the head off, and it is the only way to test §3.9's
           ;; angle-dependent inertia in isolation — with a cylinder
           ;; attached, kinetic energy is not conserved because the gas is
           ;; doing work on the piston, which is the entire point of the
           ;; engine and entirely in the way of that particular test.
           (force (if (%ctl controls :gas t) (gas-force e pc pk) 0.0d0))
           (tau-gas (gas-torque e theta force))
           ;; Two kinds of load, because they are different machines.
           ;;
           ;; :LOAD is a brake — constant torque, what a dynamometer
           ;; applies and what §8.2's slider does.
           ;;
           ;; :FAN is a *quadratic* load, τ = k·ω², which is what almost
           ;; everything an engine actually drives looks like: a
           ;; propeller, a cooling fan, a vehicle against aerodynamic
           ;; drag.  It matters because it is what makes a throttle a
           ;; throttle.  Against a constant brake an engine either pulls
           ;; away or stalls; against a quadratic load every throttle
           ;; opening has a speed where it settles, which is the
           ;; behaviour anyone who has used an engine expects.
           (load (+ (float (%ctl controls :load 0.0d0) 1.0d0)
                    (* (float (%ctl controls :fan 0.0d0) 1.0d0) omega omega)))
           (applied (float (%ctl controls :applied 0.0d0) 1.0d0))
           (tau-load (if (< (abs omega) 1.0d-4)
                         0.0d0
                         (- (* (signum omega) (abs load)))))
           (driving (+ tau-gas tau-load applied))
           (tau (+ driving (friction-torque e omega driving))))
      (setf (aref out +sv-theta+) omega
            (aref out +sv-omega+)
            (/ (- tau (* 0.5d0 (inertia-gradient e theta) omega omega))
               (effective-inertia e theta))
            (aref out +sv-cyl-fresh+) dcf
            (aref out +sv-cyl-burned+) dcb
            (aref out +sv-cyl-temp+) dct
            (aref out +sv-case-fresh+) dkf
            (aref out +sv-case-burned+) dkb
            (aref out +sv-case-temp+) dkt
            ;; delivered: fresh charge that crossed the transfer port
            (aref out +sv-delivered+) (* tr-in (- 1.0d0 kfrac))
            ;; indicated work, ∮p dV over the cylinder
            (aref out +sv-work+) (* pc dvc))))
  out)

;;; --------------------------------------------------------------------
;;; Events (§3.5, §3.8)
;;; --------------------------------------------------------------------

(defun burn-elapsed (theta start)
  "Crank angle since the burn began, radians, **handling the wrap at 2π**.

This exists because of a bug that cost most of the heat release and left
an engine that fired feebly and looked almost plausible while doing it.

Ignition is at 20° BTDC, which on a 0..2π scale is 340°.  The burn then
runs *through* TDC — so a few degrees in, θ wraps to zero and every naive
comparison of the form `θ > burn_start` becomes false for the rest of the
window.  The Wiebe rate returned zero, combustion stopped after about
thirteen degrees, and the symptom was a peak pressure only a little above
motored and a charge that never got past 1100 K.  Nothing errored.

`(mod (θ − start) 2π)` is right for both cases: just after the start it
gives a small positive number whichever side of the wrap θ is on, and
just *before* the start it gives something near 2π, which is far past any
burn duration and so reads as `not burning yet`."
  (declare (type f64 theta start))
  (mod (- theta start) (* 2.0d0 pi)))

(defun burn-fraction (e s)
  "Burned mass fraction of the charge this cycle, 0 to 1.

Not simply `(wiebe (burn-elapsed ...) ...)`, and the difference is a bug
worth keeping a name on.

BURN-ELAPSED returns *nearly 2π* when the burn has not started yet — which
is deliberate, and is what makes it read as `not yet` for a rate.  WIEBE
sees that same number as far past the end of the window and returns 1.0:
fully burned.  So between the spark and the start of heat release, which
is the ignition delay of §3.5, anything asking WIEBE directly was told the
charge had entirely burned.

The physics never noticed, because the first law uses WIEBE-RATE and a
rate is zero at both ends.  The *flame* of §5.5 noticed immediately: it
appeared at full size at the spark and then collapsed to nothing when
combustion actually began.  Same wrap as M3's, in the opposite direction,
and visible only in the picture."
  (declare (type engine e) (type engine-state s) (ignore e))
  (if (not (engine-state-burning s))
      0.0d0
      (let* ((d (engine-state-burn-duration s))
             (elapsed (burn-elapsed (engine-state-theta s)
                                    (engine-state-burn-start s))))
        ;; The burn is cleared at 1.6·duration, so anything past twice it
        ;; is on the far side of the wrap and has not begun.
        (if (> elapsed (min (* 2.0d0 d) 5.0d0))
            0.0d0
            (wiebe elapsed 0.0d0 d)))))

(defun %crossed-p (prev new target)
  "Did the crank pass TARGET going forwards between PREV and NEW?
Handles the wrap through 2π, which is where every angle comparison in a
cycle simulation goes wrong."
  (declare (type f64 prev new target))
  (if (<= prev new)
      (and (< prev target) (<= target new))
      (or (< prev target) (<= target new))))

(defun %fire-spark (e s controls)
  "Decide what the spark does this cycle (§3.5).

Three questions in order, and each can end the cycle: is the magneto
turning fast enough to make a spark at all; will a charge this dilute
take; and if so, how long before there is appreciable heat release."
  (declare (type engine e) (type engine-state s))
  (let* ((omega (engine-state-omega s))
         (strength (spark-strength e omega))
         (residual (engine-state-residual s))
         (trapped (engine-state-trapped-fresh s))
         (density (if (> (engine-state-ref-v s) 0.0d0)
                      (/ (engine-state-trapped-total s) (engine-state-ref-v s))
                      1.0d0))
         (rho-ref (/ (engine-ambient-pressure e)
                     (* +r-air+ (engine-ambient-temperature e)))))
    ;; A misfire converts nothing, and has to say so: BURN-MASS is
    ;; otherwise still holding whatever the last successful ignition set,
    ;; which would let a motored engine report a burn it never had.
    (flet ((misfire ()
             (setf (engine-state-burn-mass s) 0.0d0)
             (incf (engine-state-misfires s))))
      (cond
        ((not (%ctl controls :ignition t)) (misfire))
        ((not (plusp strength)) (misfire))
        ((not (mixture-lights-p e residual strength)) (misfire))
        ((<= trapped 1.0d-9) (misfire))
      (t
       (let ((delay (ignition-delay-for e residual density strength rho-ref)))
         (setf (engine-state-burning s) t
               ;; kept on the 0..2π scale, which is what BURN-ELAPSED
               ;; expects and what makes a burn through TDC work
               (engine-state-burn-start s)
               (mod (+ (engine-state-theta s) delay) (* 2.0d0 pi))
               (engine-state-burn-duration s)
               (burn-duration-for e trapped residual
                                  (* (engine-nominal-charge e)
                                     (reference-mass e)))
               ;; only the fresh charge burns; the residual is already burned
               (engine-state-burn-mass s) trapped)
         (incf (engine-state-fires s))))))))

(defun %handle-events (e s controls)
  "Everything discrete, once per step, outside the derivative."
  (declare (type engine e) (type engine-state s))
  (let ((prev (engine-state-prev-theta s))
        (now (engine-state-theta s)))
    ;; --- exhaust closes: this is what got trapped, and it is the state
    ;; the compression that follows starts from (§3.1's trapped ratio).
    (multiple-value-bind (eo ec) (port-timing e (port-of e :exhaust))
      (declare (ignore eo))
      (when (%crossed-p prev now ec)
        (let* ((f (state-cyl-fresh s)) (b (state-cyl-burned s))
               (total (+ f b)))
          (setf (engine-state-trapped-fresh s) f
                (engine-state-trapped-total s) total
                (engine-state-residual s) (if (> total 0.0d0) (/ b total) 1.0d0)
                (engine-state-ref-v s) (cylinder-volume e now)
                (engine-state-ref-t s) (state-cyl-temp s)
                (engine-state-ref-p s) (cylinder-pressure e s)))))
    ;; --- the spark
    (let ((sa (spark-angle e)))
      (when (and (%crossed-p prev now sa)
                 (/= (engine-state-spark-rev s) (engine-state-revolutions s)))
        (setf (engine-state-spark-rev s) (engine-state-revolutions s))
        (%fire-spark e s controls)))
    ;; --- the burn finishes
    (when (and (engine-state-burning s)
               (let ((elapsed (burn-elapsed now (engine-state-burn-start s))))
                 (and (> elapsed (* 1.6d0 (engine-state-burn-duration s)))
                      ;; and not merely *before* it has started, which the
                      ;; wrap makes look like a very large elapsed angle
                      (< elapsed (* 1.9d0 pi)))))
      (setf (engine-state-burning s) nil))
    ;; --- transfer opens: a new scavenge period, so the per-cycle
    ;; accumulators of §3.8 start again
    (multiple-value-bind (to) (port-timing e (port-of e :transfer))
      (when (%crossed-p prev now to)
        (setf (engine-state-last-delivered s) (state-delivered s)
              (engine-state-last-trapped-fresh s) (engine-state-trapped-fresh s)
              (engine-state-last-work s) (state-work s)
              (engine-state-last-peak-pressure s) (engine-state-peak-pressure s)
              (engine-state-last-burn-mass s) (engine-state-burn-mass s)
              (engine-state-peak-pressure s) 0.0d0
              (state-delivered s) 0.0d0
              (state-work s) 0.0d0))))
  (setf (engine-state-peak-pressure s)
        (max (engine-state-peak-pressure s) (cylinder-pressure e s))
        (engine-state-prev-theta s) (engine-state-theta s))
  s)

;;; --------------------------------------------------------------------
;;; The step
;;; --------------------------------------------------------------------

(defvar *rk-k1* nil) (defvar *rk-k2* nil) (defvar *rk-k3* nil)
(defvar *rk-k4* nil) (defvar *rk-tmp* nil)

(defun %rk-scratch ()
  "Five work vectors, allocated once.  §4.4: the integrator does not cons."
  (unless *rk-k1*
    (setf *rk-k1* (mkf64 +sv-count+) *rk-k2* (mkf64 +sv-count+)
          *rk-k3* (mkf64 +sv-count+) *rk-k4* (mkf64 +sv-count+)
          *rk-tmp* (mkf64 +sv-count+))))

(defun step-engine! (e s dt &rest controls)
  "Advance S by DT seconds.  Classical RK4 over the continuous state, then
the discrete events of §3.5 and §3.8."
  (declare (type engine e) (type engine-state s) (type f64 dt))
  (%rk-scratch)
  (let ((y (engine-state-y s))
        (k1 *rk-k1*) (k2 *rk-k2*) (k3 *rk-k3*) (k4 *rk-k4*) (tmp *rk-tmp*))
    (flet ((probe (k factor)
             (dotimes (i +sv-count+)
               (setf (aref tmp i) (+ (aref y i) (* factor dt (aref k i)))))))
      (%derivative e s y k1 controls)
      (probe k1 0.5d0) (%derivative e s tmp k2 controls)
      (probe k2 0.5d0) (%derivative e s tmp k3 controls)
      (probe k3 1.0d0) (%derivative e s tmp k4 controls)
      (dotimes (i +sv-count+)
        (incf (aref y i)
              (* (/ dt 6.0d0)
                 (+ (aref k1 i) (* 2.0d0 (aref k2 i))
                    (* 2.0d0 (aref k3 i)) (aref k4 i))))))
    ;; Masses and temperatures are physical quantities with floors.  A
    ;; step that takes one slightly negative is the integrator being
    ;; asked to empty a volume faster than it has gas; clamping is the
    ;; honest response, and the alternative — letting it go negative — is
    ;; a NaN two steps later with no clue where it came from.
    (dolist (i (list +sv-cyl-fresh+ +sv-cyl-burned+
                     +sv-case-fresh+ +sv-case-burned+ +sv-delivered+))
      (setf (aref y i) (max 0.0d0 (aref y i))))
    (setf (aref y +sv-cyl-temp+) (clampd (aref y +sv-cyl-temp+) 150.0d0 4000.0d0)
          (aref y +sv-case-temp+) (clampd (aref y +sv-case-temp+) 150.0d0 1200.0d0))
    ;; wrap the crank, counting revolutions before doing so
    (loop while (>= (aref y +sv-theta+) (* 2.0d0 pi))
          do (decf (aref y +sv-theta+) (* 2.0d0 pi))
             (incf (engine-state-revolutions s)))
    (loop while (< (aref y +sv-theta+) 0.0d0)
          do (incf (aref y +sv-theta+) (* 2.0d0 pi))
             (decf (engine-state-revolutions s)))
    (incf (engine-state-time s) dt))
  (apply #'%handle-events e s (list controls))
  s)

(defun choose-dt (e s &key (max-crank *max-crank-step*) (max-dt *max-time-step*))
  "The step for this state: bounded in crank angle while turning, bounded
in time while not — and tightened through combustion, which is where the
stiffness is."
  (declare (type engine e) (type engine-state s) (ignore e))
  (let ((w (abs (engine-state-omega s)))
        (crank (if (engine-state-burning s)
                   (min max-crank *combustion-crank-step*)
                   max-crank)))
    (min max-dt (if (< w 1.0d-6) max-dt (/ crank w)))))

(defun run-engine! (e s seconds &key on-step (max-crank *max-crank-step*)
                                     (max-dt *max-time-step*) controls)
  "Advance S for SECONDS of simulated time, choosing each step.

CONTROLS is a plist: :throttle 0..1, :load and :applied in N·m, :ignition
nil to cut the spark."
  (declare (type engine e) (type engine-state s))
  (let ((target (+ (engine-state-time s) (float seconds 1.0d0))))
    (loop while (< (engine-state-time s) target)
          do (let ((dt (min (choose-dt e s :max-crank max-crank :max-dt max-dt)
                            (- target (engine-state-time s)))))
               (when (<= dt 0.0d0) (return))
               (apply #'step-engine! e s dt controls)
               (when on-step (funcall on-step s dt)))))
  s)

;;; --------------------------------------------------------------------
;;; What a cycle came to (§3.8, §3.12)
;;; --------------------------------------------------------------------

(defparameter *combustion-activity-charge* 0.25d0
  "How much of a full charge has to burn for combustion to count as fully
established, as a fraction.

A quarter rather than all of it, because the question this answers is
whether there is a fire at all — the oil in the chamber is cooked by any
real burn, and a weak one does not cook a quarter of it.  How *dirty* the
result is, is a separate question with a separate term (see
EXHAUST-JET).")

(defun state-combustion-activity (e s)
  "Whether the engine is actually burning anything, 0 to 1.

Measured from the charge the last cycle's fire converted, so it falls to
zero one cycle after the engine stops firing and rises again one cycle
after it starts.  A latched quantity rather than an instantaneous one for
exactly that reason: combustion is a per-cycle event, and asking whether
one is happening *right now* gets the answer `no` through most of every
cycle of a perfectly healthy engine."
  (declare (type engine e) (type engine-state s))
  (let ((full (* *combustion-activity-charge*
                 (engine-nominal-charge e)
                 (reference-mass e))))
    (if (plusp full)
        (max 0.0d0 (min 1.0d0 (/ (engine-state-last-burn-mass s) full)))
        0.0d0)))

(defun state-imep (e s)
  "Indicated mean effective pressure of the last completed cycle, Pa.

Work per cycle over swept volume.  A two-stroke fires every revolution, so
there is no factor of two here — and putting one in is the classic way to
report half the power."
  (declare (type engine e) (type engine-state s))
  (/ (engine-state-last-work s) (engine-swept-volume e)))

(defun state-indicated-power (e s)
  "W, from the last cycle's work at the current speed."
  (declare (type engine e) (type engine-state s))
  (* (engine-state-last-work s) (/ (abs (engine-state-omega s)) (* 2.0d0 pi))))

(defun state-delivery-ratio (e s)
  (delivery-ratio e (engine-state-last-delivered s)))

(defun state-trapping-efficiency (s)
  (trapping-efficiency (engine-state-last-delivered s)
                       (engine-state-last-trapped-fresh s)))

(defun state-scavenging-efficiency (s)
  (scavenging-efficiency (engine-state-last-trapped-fresh s)
                         (engine-state-trapped-total s)))

;;;; tests/engine.lisp — M1's acceptance list, and the structural half of
;;;; §3.12.
;;;;
;;;; No GPU, no sound, no picture.  That is the point of the milestone:
;;;; the mechanism is decided here, numerically, before anything draws it.
;;;;
;;;; The tests fall into four groups and each has one that matters most.
;;;;
;;;;   kinematics  the rod-length invariant — the identity that says the
;;;;               closed form *is* a crank-slider and not an approximation
;;;;               of one.
;;;;   volumes     the two compression ratios agreeing with the volumes
;;;;               they are supposed to describe.
;;;;   ports       the symmetry about BDC, which is §3.3's whole claim
;;;;               about what a piston-ported engine can and cannot do.
;;;;   dynamics    conservation of energy under angle-dependent inertia,
;;;;               which fails outright if the ½·J'·ω² term of §3.9 is
;;;;               missing — and that term is the easiest thing in the
;;;;               project to leave out, because the equation looks
;;;;               complete without it.

(in-package #:cl-piston/test)

(in-suite cl-piston)

(defun test-engine (&rest args)
  (apply #'pist:make-engine args))

(defparameter *e* (pist:make-engine))

(defun deg (radians) (/ (* 180.0d0 radians) pi))
(defun rad (degrees) (/ (* pi (float degrees 1.0d0)) 180.0d0))

;;; ------------------------------------------------------- §3.2 kinematics

(test crank-slider-keeps-the-rod-the-right-length
  "The invariant that defines the mechanism: the distance from crankpin to
piston pin is the conrod length, at every crank angle.  A sign error in
the obliquity term breaks this and, on its own, nothing else visibly."
  (let ((e *e*))
    (dotimes (i 720)
      (let* ((th (rad (/ i 2.0d0)))
             (r (pist:engine-crank-radius e))
             (cx (* r (sin th)))
             (cy (* r (cos th)))
             (pin (pist:pin-height e th)))
        (is-about (pist:engine-rod e)
                  (sqrt (+ (* cx cx) (expt (- pin cy) 2)))
                  1d-12)))))

(test piston-descent-spans-exactly-the-stroke
  (let* ((e *e*) (s (pist:engine-stroke e)))
    (is-about 0.0d0 (pist:piston-descent e 0.0d0) 1d-15)
    (is-about s (pist:piston-descent e pi) 1d-15)
    (is-about 0.0d0 (pist:piston-descent e (* 2 pi)) 1d-12)
    (dotimes (i 720)
      (let ((d (pist:piston-descent e (rad (/ i 2.0d0)))))
        (is-true (and (<= -1d-12 d) (<= d (+ s 1d-12)))
                 "descent ~a outside [0, ~a]" d s)))))

(test descent-rate-matches-a-numeric-derivative
  "The closed form against a central difference of PISTON-DESCENT.  This
is the test that catches an algebra slip in ds/dθ."
  (let ((e *e*) (h 1.0d-6))
    (loop for i from 0 below 360 by 3
          do (let* ((th (rad i))
                    (numeric (/ (- (pist:piston-descent e (+ th h))
                                   (pist:piston-descent e (- th h)))
                                (* 2 h))))
               (is-about numeric (pist:piston-descent-rate e th) 1d-7)))))

(test descent-acceleration-matches-a-numeric-derivative
  "And the second derivative against a central difference of the first —
the term that grows as λ³ and is right at the dead centres even when it
is wrong everywhere between them."
  (let ((e *e*) (h 1.0d-5))
    (loop for i from 0 below 360 by 3
          do (let* ((th (rad i))
                    (numeric (/ (- (pist:piston-descent-rate e (+ th h))
                                   (pist:piston-descent-rate e (- th h)))
                                (* 2 h))))
               (is-about numeric (pist:piston-descent-accel e th) 1d-5)))))

(test descent-matches-the-integral-of-its-rate
  "§3.12's structural check, the other way round: integrate ds/dθ from TDC
and arrive at s(θ).  Simpson over 2000 intervals."
  (let ((e *e*))
    (dolist (target '(45 90 135 180 270 359))
      (let* ((th (rad target))
             (n 2000)
             (h (/ th n))
             (sum 0.0d0))
        (loop for k from 0 to n
              for x = (* k h)
              for w = (cond ((or (= k 0) (= k n)) 1.0d0)
                            ((oddp k) 4.0d0)
                            (t 2.0d0))
              do (incf sum (* w (pist:piston-descent-rate e x))))
        (is-about (pist:piston-descent e th) (* sum (/ h 3.0d0)) 1d-10)))))

(test rod-obliquity-is-the-asymmetry
  "Rod obliquity is why a piston is not a sine wave: at 90° after TDC it
is already past half stroke, by exactly l(1 − √(1 − λ²)).  That excess is
time spent near TDC, which is time at high pressure, which is torque."
  (let* ((e *e*)
         (l (pist:engine-rod e))
         (lam (pist:engine-rod-ratio e))
         (half (* 0.5d0 (pist:engine-stroke e)))
         (at90 (pist:piston-descent e (/ pi 2))))
    (is-true (> at90 half) "descent at 90° = ~,5f is not past half stroke" at90)
    (is-about (* l (- 1.0d0 (sqrt (- 1.0d0 (* lam lam))))) (- at90 half) 1d-12)))

(test rod-angle-follows-the-sine-rule
  (let ((e *e*))
    (is-about 0.0d0 (pist:rod-angle e 0.0d0) 1d-15)
    (is-about 0.0d0 (pist:rod-angle e pi) 1d-15)
    (is-about (asin (pist:engine-rod-ratio e)) (pist:rod-angle e (/ pi 2)) 1d-12)
    (loop for i from 0 below 360 by 7
          do (let ((th (rad i)))
               (is-about (* (pist:engine-rod-ratio e) (sin th))
                         (sin (pist:rod-angle e th)) 1d-12)))))

(test piston-stands-still-at-both-dead-centres
  (let ((e *e*) (w 500.0d0))
    (is-about 0.0d0 (pist:piston-velocity e 0.0d0 w) 1d-12)
    (is-about 0.0d0 (pist:piston-velocity e pi w) 1d-12)
    ;; and nowhere else on the way down
    (is-true (> (pist:piston-velocity e (/ pi 2) w) 0.0d0))))

(test mean-piston-speed-is-in-the-right-decade
  "The oldest sanity check in engine design.  A small two-stroke at 7000
rpm lives around 9 m/s; a number ten times that is a units error, not a
racing engine."
  (let ((v (pist:mean-piston-speed *e* 7000)))
    (is-true (< 8.0d0 v 11.0d0) "mean piston speed ~,2f m/s" v)))

;;; ---------------------------------------------------------- §3.2 volumes

(test the-engine-is-the-size-it-claims
  (let ((e *e*))
    (is-about 49.26d0 (pist:engine-displacement-cc e) 0.02d0)
    (is-about 0.040d0 (pist:engine-bore e) 1d-12)
    (is-about 0.0196d0 (pist:engine-crank-radius e) 1d-12)))

(test cylinder-and-crankcase-volumes-are-exactly-out-of-phase
  "The two-stroke's defining trick: the underside of the same piston is a
pump, so the sum of the two volumes is constant through the revolution."
  (let* ((e *e*)
         (total (+ (pist:cylinder-volume e 0.0d0)
                   (pist:crankcase-volume-at e 0.0d0))))
    (is-about (pist:engine-clearance-volume e) (pist:cylinder-volume e 0.0d0) 1d-15)
    (is-about (+ (pist:engine-clearance-volume e) (pist:engine-swept-volume e))
              (pist:cylinder-volume e pi) 1d-15)
    (is-about (pist:engine-crankcase-volume e)
              (pist:crankcase-volume-at e pi) 1d-15)
    (loop for i from 0 below 360 by 5
          do (is-about total (+ (pist:cylinder-volume e (rad i))
                                (pist:crankcase-volume-at e (rad i)))
                       1d-15))))

(test both-compression-ratios-agree-with-the-volumes
  "§3.12: the derived ratios must match what evaluating the volumes says.
They are two different numbers describing the same cylinder and a block
that let both be typed in would eventually hold a pair that disagreed."
  (let* ((e *e*)
         (vc (pist:engine-clearance-volume e))
         (geom (/ (pist:cylinder-volume e pi) vc))
         (epc (pist:port-threshold (pist:port-of e :exhaust)))
         (trapped (/ (+ vc (* (pist:engine-piston-area e) epc)) vc)))
    (is-about (pist:engine-geometric-cr e) geom 1d-9)
    (is-about (pist:engine-trapped-cr e) trapped 1d-9)
    (is-about (pist:trapped-volume e) (* trapped vc) 1d-15)))

(test the-two-compression-ratios-differ-by-about-the-factor-they-should
  "§3.1 says roughly 1.6 for this class.  If they ever come out equal,
the trapped ratio has silently been computed over the full stroke."
  (let* ((e *e*)
         (ratio (/ (pist:engine-geometric-cr e) (pist:engine-trapped-cr e))))
    (is-true (< 1.4d0 ratio 1.8d0) "CR_geom / CR_trapped = ~,3f" ratio)))

(test crankcase-compression-ratio-is-what-was-asked-for
  (let* ((e *e*)
         (ccr (/ (pist:crankcase-volume-at e 0.0d0)
                 (pist:crankcase-volume-at e pi))))
    (is-about (pist:engine-crankcase-cr e) ccr 1d-12)))

;;; ------------------------------------------------------------ §3.3 ports

(test derived-port-timings-match-the-table-in-section-3-1
  "Heights are primary and timings are what they come out as (§2.1).  This
pins the answers §3.1 publishes: exhaust 95°, transfer 120°, inlet from
70° BTDC to 70° ATDC — each within a degree, because the heights are
rounded to a tenth of a millimetre as a real drawing would be."
  (let ((e *e*))
    (multiple-value-bind (o c d) (pist:port-timing e (pist:port-of e :exhaust))
      (is-about 95.0d0 (deg o) 1.0d0)
      (is-about 265.0d0 (deg c) 1.0d0)
      (is-about 170.0d0 (deg d) 2.0d0))
    (multiple-value-bind (o c d) (pist:port-timing e (pist:port-of e :transfer))
      (is-about 120.0d0 (deg o) 1.0d0)
      (is-about 240.0d0 (deg c) 1.0d0)
      (is-about 120.0d0 (deg d) 2.0d0))
    (multiple-value-bind (o c d) (pist:port-timing e (pist:port-of e :inlet))
      (is-about 290.0d0 (deg o) 1.0d0)
      (is-about 70.0d0 (deg c) 1.0d0)
      (is-about 140.0d0 (deg d) 2.0d0))))

(test every-port-is-symmetric-about-its-dead-centre
  "§3.3's central claim, and the defining constraint of the type: the
piston passes each edge twice, so opening and closing angles are mirror
images and cannot be chosen independently.  This is why the engine needs
a reed or a rotary valve to have asymmetric induction, and why the tuned
pipe of M9 exists at all."
  (let ((e *e*))
    (dolist (name '(:exhaust :transfer))
      (let ((p (pist:port-of e name)))
        (multiple-value-bind (o c) (pist:port-timing e p)
          ;; mirrored about BDC
          (is-about pi (* 0.5d0 (+ o c)) 1d-9))
        ;; and the areas agree either side of BDC
        (loop for i from 1 below 90 by 7
              do (is-about (pist:port-area e p (- pi (rad i)))
                           (pist:port-area e p (+ pi (rad i))) 1d-15))))
    ;; the inlet mirrors about TDC instead
    (let ((p (pist:port-of e :inlet)))
      (loop for i from 1 below 60 by 7
            do (is-about (pist:port-area e p (rad i))
                         (pist:port-area e p (- (* 2 pi) (rad i))) 1d-15)))))

(test the-blowdown-window-is-the-margin-section-3-1-claims
  "Exhaust opens 25° before the transfers do.  That gap is the engine's
entire opportunity to get cylinder pressure below crankcase pressure
before the fresh charge is asked to enter."
  (let ((b (deg (pist:blowdown-angle *e*))))
    (is-true (< 20.0d0 b 30.0d0) "blowdown = ~,2f°" b)))

(test exhaust-opens-first-and-closes-last
  "A consequence of the heights, not a rule imposed on them — and the
reason a piston-ported two-stroke throws away charge at the top end."
  (let ((e *e*))
    (multiple-value-bind (eo ec) (pist:port-timing e (pist:port-of e :exhaust))
      (multiple-value-bind (to tc) (pist:port-timing e (pist:port-of e :transfer))
        (is-true (< eo to) "exhaust opens at ~,1f°, transfer at ~,1f°"
                 (deg eo) (deg to))
        (is-true (< tc ec) "transfer closes at ~,1f°, exhaust at ~,1f°"
                 (deg tc) (deg ec))))))

(test a-closed-port-has-no-area-and-an-open-one-has-all-of-it
  (let ((e *e*))
    (dolist (name '(:exhaust :transfer :inlet))
      (let ((p (pist:port-of e name)))
        (is-about 0.0d0 (pist:port-area-at-depth p 0.0d0) 1d-18)
        (is-about (pist:port-full-area p)
                  (pist:port-area-at-depth p (pist:port-height p)) 1d-15)
        ;; and clamps rather than running past the window
        (is-about (pist:port-full-area p)
                  (pist:port-area-at-depth p (* 3 (pist:port-height p))) 1d-15)))))

(test the-analytic-port-area-matches-integrating-the-window
  "The corners are the only fiddly part of the area, so the closed form is
checked against a numeric integral of the width profile it came from.
This is what makes the analytic version trustworthy rather than merely
plausible."
  (let ((e *e*))
    (dolist (name '(:exhaust :transfer :inlet))
      (let* ((p (pist:port-of e name))
             (h (pist:port-height p))
             (n 20000))
        (dolist (frac '(0.05d0 0.2d0 0.5d0 0.8d0 1.0d0))
          (let* ((d (* frac h))
                 (step (/ d n))
                 (sum 0.0d0))
            (dotimes (k n)
              (incf sum (* step (pist:port-width-at-depth
                                 p (* (+ k 0.5d0) step)))))
            (is-about (pist:port-area-at-depth p d)
                      (* (pist:port-count p) sum)
                      (* 1d-4 (pist:port-full-area p)))))))))

(test port-area-is-continuous-and-monotone-in-crank-angle
  "§3.12: continuous, with a bounded derivative.  A step-function port
would put a discontinuity into the mass flow of §3.7 at every port event
and the integrator would have to be nursed through each one."
  (let* ((e *e*) (steps 3600) (d (/ (* 2 pi) steps)))
    (dolist (name '(:exhaust :transfer :inlet))
      (let* ((p (pist:port-of e name))
             (worst 0.0d0)
             (full (pist:port-full-area p)))
        (dotimes (i steps)
          (let ((a (pist:port-area e p (* i d)))
                (b (pist:port-area e p (* (1+ i) d))))
            (setf worst (max worst (abs (- b a))))))
        ;; No single 0.1° step may move the area by as much as a fiftieth
        ;; of the window.  A jump would show up here as a value near 1.
        (is-true (< worst (* 0.02d0 full))
                 "~a area jumps by ~,1f% of the window in one 0.1° step"
                 name (* 100 (/ worst full)))))))

(test the-port-table-says-what-the-function-says
  "The tables are an optimisation for M3.  They are built *from* these
functions rather than beside them, so a table can be stale but it must
never be different."
  (let* ((e *e*)
         (p (pist:port-of e :exhaust))
         (tbl (pist:make-port-table e p :steps 7200)))
    (loop for i from 0 below 360 by 3
          do (let ((th (rad i)))
               (is-about (pist:port-area e p th)
                         (pist:port-table-area tbl th)
                         (* 1d-3 (pist:port-full-area p)))))
    ;; and it wraps rather than running off the end
    (is-about (pist:port-table-area tbl 0.0d0)
              (pist:port-table-area tbl (* 2 pi)) 1d-15)))

;;; --------------------------------------------------------- §3.9 dynamics

(test effective-inertia-is-least-at-the-dead-centres
  "J(θ) = J₀ + m·(ds/dθ)², and the piston is stationary at both dead
centres, so there the mechanism is just the flywheel."
  (let* ((e *e*) (j0 (pist:engine-flywheel-inertia e)))
    (is-about j0 (pist:effective-inertia e 0.0d0) 1d-15)
    (is-about j0 (pist:effective-inertia e pi) 1d-15)
    (is-true (> (pist:effective-inertia e (/ pi 2)) j0))
    (loop for i from 0 below 360 by 5
          do (is-true (>= (pist:effective-inertia e (rad i)) j0)))))

(test inertia-gradient-matches-a-numeric-derivative
  "dJ/dθ is half of the term that makes energy conserve.  Checked the
same way as the kinematics it is built from."
  (let ((e *e*) (h 1.0d-6))
    (loop for i from 0 below 360 by 3
          do (let* ((th (rad i))
                    (numeric (/ (- (pist:effective-inertia e (+ th h))
                                   (pist:effective-inertia e (- th h)))
                                (* 2 h))))
               (is-about numeric (pist:inertia-gradient e th) 1d-9)))))

(test gas-torque-vanishes-at-both-dead-centres
  "However large the force.  This is why an engine cannot start itself
from TDC and why it needs a flywheel to carry it past."
  (let ((e *e*) (f 5000.0d0))
    (is-about 0.0d0 (pist:gas-torque e 0.0d0 f) 1d-12)
    (is-about 0.0d0 (pist:gas-torque e pi f) 1d-12)
    ;; at 90° the geometry gives back exactly F·r
    (is-about (* f (pist:engine-crank-radius e))
              (pist:gas-torque e (/ pi 2) f) 1d-10)))

(test gas-force-reads-both-faces-of-the-piston
  "A two-stroke's piston has the crankcase pump underneath it, not
atmosphere.  Equal pressures must give exactly zero force, which is what
makes M1's motored engine motored."
  (let ((e *e*))
    (is-about 0.0d0 (pist:gas-force e pist:+atmosphere+ pist:+atmosphere+) 1d-15)
    (is-about (* 1.0d5 (pist:engine-piston-area e))
              (pist:gas-force e (+ pist:+atmosphere+ 1.0d5) pist:+atmosphere+)
              1d-12)))

(test side-thrust-reverses-across-top-dead-centre
  "§3.10: the rod crosses the axis at TDC and the piston is pushed onto
the other side of the bore.  That reversal is piston slap, and at M5 it
is an impulse the audio hears."
  (let* ((e *e*) (f 3000.0d0)
         (before (pist:side-thrust e (rad 350) f))
         (after (pist:side-thrust e (rad 10) f)))
    (is-true (< (* before after) 0.0d0)
             "side thrust did not change sign: ~,2f then ~,2f" before after)
    (is-about 0.0d0 (pist:side-thrust e 0.0d0 f) 1d-12)))

(test rod-force-exceeds-the-axial-force-everywhere-but-the-dead-centres
  (let ((e *e*) (f 1000.0d0))
    (is-about f (pist:rod-force e 0.0d0 f) 1d-12)
    (is-true (> (pist:rod-force e (/ pi 2) f) f))))

;;; ------------------------------------------------ M1's acceptance list

(test a-motored-engine-conserves-energy
  "**The test this milestone exists for.**  With no gas force, no friction
and no load, ½·J(θ)·ω² must be constant — even though both J and ω are
changing throughout the revolution, because the piston is being
accelerated and decelerated twice per turn by the crank.

This is what fails if the ½·(dJ/dθ)·ω² term in §3.9's equation of motion
is missing.  Without it ω comes out constant, which looks entirely
plausible, and the energy then breathes with J(θ) by several percent."
  ;; :GAS NIL leaves the bare mechanism.  With a cylinder attached this
  ;; test could not exist: the gas does work on the piston, which is what
  ;; the engine is for and exactly what has to be absent to see whether
  ;; the *inertia* term is right.
  (let* ((e (test-engine :friction-static 0.0d0 :friction-viscous 0.0d0
                         :friction-windage 0.0d0))
         (s (pist:make-state :rpm 4000))
         (e0 (pist:kinetic-energy e s))
         (worst 0.0d0))
    (pist:run-engine! e s 0.2d0 :controls '(:gas nil)
                      :on-step (lambda (st dt)
                                 (declare (ignore dt))
                                 (setf worst
                                       (max worst (abs (/ (- (pist:kinetic-energy e st) e0)
                                                          e0))))))
    (is-true (> (pist:engine-state-revolutions s) 5)
             "only ~d revolutions — the run was too short to prove anything"
             (pist:engine-state-revolutions s))
    (is-true (< worst 1.0d-9)
             "energy drifted by ~,3e of itself over ~d revolutions"
             worst (pist:engine-state-revolutions s))))

(test speed-actually-fluctuates-within-a-revolution
  "The other half of the same claim.  Conservation would be trivial if ω
never moved, so this checks that it does — which is the flywheel visibly
earning its keep (§3.9), and the reason a single-cylinder engine shakes."
  (let* ((e (test-engine :friction-static 0.0d0 :friction-viscous 0.0d0
                         :friction-windage 0.0d0))
         (s (pist:make-state :rpm 4000))
         (lo 1.0d9) (hi -1.0d9))
    (pist:run-engine! e s 0.05d0 :controls '(:gas nil)
                      :on-step (lambda (st dt)
                                 (declare (ignore dt))
                                 (setf lo (min lo (pist:engine-state-omega st))
                                       hi (max hi (pist:engine-state-omega st)))))
    (let ((swing (/ (- hi lo) (* 0.5d0 (+ hi lo)))))
      (is-true (> swing 1.0d-3)
               "speed varied by only ~,4f% within a revolution — is the ~
                reciprocating mass reaching the inertia?" (* 100 swing)))))

(test coast-down-under-viscous-friction-matches-the-analytic-solution
  "With the reciprocating mass removed J is constant, so J·ω̇ = −c₁·ω has
the exact solution ω(t) = ω₀·exp(−c₁·t/J).  Anything the integrator gets
wrong shows up as a deviation from a closed form rather than as a
plausible-looking curve."
  (let* ((j 5.0d-3) (c1 2.0d-3)
         (e (test-engine :recip-mass-g 0.0d0 :flywheel-inertia j
                         :friction-static 0.0d0 :friction-viscous c1
                         :friction-windage 0.0d0))
         (w0 (pist:rpm->omega 3000))
         (s (pist:make-state :omega w0)))
    (dolist (tt '(0.5d0 1.0d0 2.0d0))
      (pist:run-engine! e s (- tt (pist:engine-state-time s))
                        :controls '(:gas nil))
      (let ((analytic (* w0 (exp (- (/ (* c1 tt) j))))))
        (is-about analytic (pist:engine-state-omega s)
                  (* 1d-6 analytic))))))

(test coast-down-under-coulomb-friction-is-linear-and-then-stops
  "A constant breakaway torque decelerates linearly, ω(t) = ω₀ − τ₀·t/J,
and then the crank must *stay* stopped rather than reversing — which is
the stiction branch of FRICTION-TORQUE doing its job."
  (let* ((j 5.0d-3) (tau0 0.05d0)
         (e (test-engine :recip-mass-g 0.0d0 :flywheel-inertia j
                         :friction-static tau0 :friction-viscous 0.0d0
                         :friction-windage 0.0d0))
         (w0 (pist:rpm->omega 1000))
         (stop (/ (* j w0) tau0))
         (s (pist:make-state :omega w0)))
    (pist:run-engine! e s (* 0.5d0 stop) :controls '(:gas nil))
    (is-about (- w0 (/ (* tau0 (* 0.5d0 stop)) j))
              (pist:engine-state-omega s) (* 1d-6 w0))
    ;; well past the stop, and it must not have turned round
    (pist:run-engine! e s stop :controls '(:gas nil))
    (is-true (< (abs (pist:engine-state-omega s)) 1.0d-3)
             "still turning at ~,6f rad/s long after it should have stopped"
             (pist:engine-state-omega s))))

(test a-torque-below-breakaway-does-not-move-the-crank
  "§3.11's 'kick it gently and nothing happens', as a property of the
friction model rather than as a special case in the interaction."
  (let* ((e (test-engine :friction-static 0.20d0))
         (s (pist:make-state :omega 0.0d0)))
    (pist:run-engine! e s 0.5d0 :controls '(:gas nil :applied 0.1d0))
    (is-about 0.0d0 (pist:engine-state-omega s) 1d-9)
    (is-about 0.0d0 (pist:engine-state-theta s) 1d-9))
  ;; and one above it does
  (let* ((e (test-engine :friction-static 0.20d0))
         (s (pist:make-state :omega 0.0d0)))
    (pist:run-engine! e s 0.5d0 :controls '(:gas nil :applied 1.0d0))
    (is-true (> (pist:engine-state-omega s) 1.0d0)
             "a torque well above breakaway left it at ~,4f rad/s"
             (pist:engine-state-omega s))))

(test a-load-slows-it-and-a-drive-speeds-it-up
  (let* ((e (test-engine :friction-static 0.0d0 :friction-viscous 0.0d0
                         :friction-windage 0.0d0))
         (a (pist:make-state :rpm 3000))
         (b (pist:make-state :rpm 3000)))
    (pist:run-engine! e a 0.2d0 :controls '(:gas nil :load 0.5d0))
    (pist:run-engine! e b 0.2d0 :controls '(:gas nil :applied 0.5d0))
    (is-true (< (pist:state-rpm a) 3000.0d0))
    (is-true (> (pist:state-rpm b) 3000.0d0))))

(test the-step-is-bounded-in-crank-angle-while-turning
  "§4.3 and the header of engine/cycle.lisp: dt = min(dt_max, Δθ_max/ω), so
the advance per step is the crank-angle bound whenever the engine is
turning and the time bound when it is not.  A pure crank-angle
formulation would divide by ω here and cannot represent a stopped
engine at all."
  (let ((e *e*))
    ;; turning fast: the crank-angle bound governs
    (let* ((s (pist:make-state :rpm 7000))
           (dt (pist:choose-dt e s)))
      (is-about pist:*max-crank-step* (* dt (pist:engine-state-omega s)) 1d-12)
      (is-true (< dt pist:*max-time-step*)))
    ;; stopped: the time bound governs, and nothing divides by zero
    (let ((s (pist:make-state :omega 0.0d0)))
      (is-about pist:*max-time-step* (pist:choose-dt e s) 1d-15))))

(test the-integrator-has-converged-at-the-step-it-uses
  "Halving the crank step must not move the answer.  If it does, the
default step is not small enough and every result after it is a function
of the integrator rather than of the engine."
  (let* ((e (test-engine :friction-viscous 5.0d-4))
         (coarse (pist:make-state :rpm 5000))
         (fine (pist:make-state :rpm 5000)))
    (pist:run-engine! e coarse 0.3d0 :controls '(:gas nil))
    (pist:run-engine! e fine 0.3d0 :controls '(:gas nil)
                      :max-crank (* 0.25d0 pist:*max-crank-step*)
                      :max-dt (* 0.25d0 pist:*max-time-step*))
    (is-about (pist:engine-state-omega fine) (pist:engine-state-omega coarse)
              (* 1d-6 (pist:engine-state-omega fine)))))

(test a-run-is-deterministic
  "§2.4.  Same initial state, same inputs, same run — bit for bit."
  (let ((e *e*))
    ;; Not named RUN: FiveAM exports that symbol and its package is
    ;; locked, so binding it as a local function is a compile-time error
    ;; rather than a shadowing.
    (flet ((once () (let ((s (pist:make-state :rpm 2500)))
                      (pist:run-engine! e s 0.1d0 :controls '(:gas nil :load 0.2d0))
                      (list (pist:engine-state-theta s)
                            (pist:engine-state-omega s)
                            (pist:engine-state-time s)))))
      (is (equal (once) (once))))))

(test rpm-and-omega-round-trip
  (dolist (r '(0 750 1500 7000 12000))
    (is-about (float r 1.0d0) (pist:omega->rpm (pist:rpm->omega r)) 1d-9)))

;;; ====================================================================
;;; M3 — the thermodynamics
;;; ====================================================================

;;; ------------------------------------------------------ §3.4 the fluid

(test gamma-falls-with-temperature-and-with-burning
  "γ is not a constant, and holding it at 1.4 through combustion
overstates the pressure rise and then the expansion work."
  (is (> (pist:gas-gamma 300d0 0d0) (pist:gas-gamma 2500d0 0d0)))
  (is (> (pist:gas-gamma 1000d0 0d0) (pist:gas-gamma 1000d0 1d0)))
  ;; and clamped, so nothing downstream is handed a γ that makes cv absurd
  (is (<= (pist:gas-gamma 6000d0 1d0) 1.4d0))
  (is (>= (pist:gas-gamma 6000d0 1d0) 1.22d0))
  (is-about 1.4d0 (pist:gas-gamma 300d0 0d0) 1d-9))

(test ideal-gas-law-round-trips
  (let* ((m 1.0d-4) (r 287d0) (tt 500d0) (v 5.0d-5)
         (p (pist:gas-pressure m r tt v)))
    (is-about (/ (* m r tt) v) p 1d-6)
    (is-about m (/ (* p v) (* r tt)) 1d-12)
    ;; an emptied volume has no pressure rather than a division by zero
    (is (= 0d0 (pist:gas-pressure 0d0 r tt v)))))

(test mixture-gas-constant-lies-between-its-components
  (is-about pist:+r-air+ (pist:mixture-r 1d-4 0d0) 1d-9)
  (is-about pist:+r-burned+ (pist:mixture-r 0d0 1d-4) 1d-9)
  (let ((half (pist:mixture-r 1d-4 1d-4)))
    (is (< pist:+r-air+ half pist:+r-burned+))))

;;; --------------------------------------------------- §3.7 orifice flow

(test critical-pressure-ratio-is-the-textbook-value
  (is-about 0.5283d0 (pist:critical-pressure-ratio 1.4d0) 1d-4))

(test no-flow-without-a-pressure-difference
  (is (= 0d0 (pist:orifice-mass-flow 1d-4 0.8d0 2d5 400d0 2d5 287d0 1.4d0)))
  (is (= 0d0 (pist:orifice-mass-flow 1d-4 0.8d0 1d5 400d0 2d5 287d0 1.4d0)))
  (is (= 0d0 (pist:orifice-mass-flow 0d0 0.8d0 5d5 400d0 1d5 287d0 1.4d0))))

(test flow-chokes-and-then-stops-caring-about-downstream
  "**The defining behaviour of a compressible restriction.**  Below the
critical ratio the throat is sonic and the downstream pressure can no
longer be felt upstream — so blowdown through a just-opened exhaust port
is governed by the cylinder alone.  An incompressible model gets this
wrong in exactly the place a two-stroke lives."
  (let* ((a 1d-4) (cd 0.8d0) (p0 1.0d6) (t0 1200d0)
         (deep (pist:orifice-mass-flow a cd p0 t0 1.0d5 287d0 1.4d0))
         (deeper (pist:orifice-mass-flow a cd p0 t0 0.5d5 287d0 1.4d0)))
    (is-about deep deeper (* 1d-12 deep))
    ;; but above it, lowering the downstream pressure still increases flow
    (let ((near (pist:orifice-mass-flow a cd p0 t0 0.9d6 287d0 1.4d0))
          (mid (pist:orifice-mass-flow a cd p0 t0 0.7d6 287d0 1.4d0)))
      (is (< near mid deep)))))

(test choked-flow-matches-its-closed-form
  (let* ((a 2d-4) (cd 0.75d0) (p0 8d5) (t0 900d0) (r 287d0) (g 1.4d0)
         (analytic (* cd a (/ p0 (sqrt (* r t0))) (sqrt g)
                      (expt (/ 2d0 (+ g 1d0)) (/ (+ g 1d0) (* 2d0 (- g 1d0)))))))
    (is-about analytic (pist:orifice-mass-flow a cd p0 t0 1d5 r g)
              (* 1d-9 analytic))))

(test flow-is-proportional-to-area
  (let ((one (pist:orifice-mass-flow 1d-4 0.8d0 5d5 800d0 1d5 287d0 1.4d0))
        (two (pist:orifice-mass-flow 2d-4 0.8d0 5d5 800d0 1d5 287d0 1.4d0)))
    (is-about (* 2 one) two (* 1d-9 two))))

;;; -------------------------------------------------- §3.5 heat release

(test wiebe-runs-from-nothing-to-almost-everything
  (let ((start 0.2d0) (dur 0.8d0))
    (is (= 0d0 (pist:wiebe 0.1d0 start dur)))
    (is (= 0d0 (pist:wiebe start start dur)))
    (is-about 0.9933d0 (pist:wiebe (+ start dur) start dur) 1d-3)
    ;; monotone
    (loop for i from 0 below 40
          for a = (pist:wiebe (+ start (* dur (/ i 40d0))) start dur)
          for b = (pist:wiebe (+ start (* dur (/ (1+ i) 40d0))) start dur)
          do (is (<= a b)))))

(test the-wiebe-rate-is-the-derivative-of-the-wiebe-curve
  "Integrating the rate must give the curve — it is the rate the first law
actually uses, and a mismatch would release the wrong total heat while
looking entirely plausible."
  (let* ((start 0d0) (dur 0.9d0) (n 4000) (h (/ (* 1.4d0 dur) n)) (sum 0d0))
    (dotimes (i n)
      (incf sum (* h (pist:wiebe-rate (* (+ i 0.5d0) h) start dur))))
    (is-about (pist:wiebe (* 1.4d0 dur) start dur) sum 1d-4)))

(test burn-duration-lengthens-with-residual-and-shortens-with-load
  "§3.5's throttle behaviour, as a property.  A dilute charge burns slowly;
a full one burns fast."
  (let* ((e (pist:make-engine))
         (nominal (* (pist:engine-nominal-charge e) (pist:reference-mass e))))
    (is (< (pist:burn-duration-for e nominal 0.05d0 nominal)
           (pist:burn-duration-for e nominal 0.40d0 nominal)))
    (is (< (pist:burn-duration-for e nominal 0.1d0 nominal)
           (pist:burn-duration-for e (* 0.4d0 nominal) 0.1d0 nominal)))))

(test the-burn-survives-top-dead-centre
  "**A regression, and the most expensive bug in the milestone.**

Ignition is 20° BTDC — 340° on a 0..2π scale — so the burn runs *through*
TDC and the crank angle wraps to zero part-way along it.  Every naive
`θ > burn_start` comparison goes false there, and combustion stopped after
about thirteen degrees: the engine fired feebly, peaked barely above
motored, and nothing errored.

BURN-ELAPSED is what makes it work, and this pins it."
  (let* ((start 5.95d0)                 ; ~341°, just before TDC
         (to-tdc (- (* 2 pi) start)))   ; 0.333 rad, ~19°
    ;; at TDC the burn is TO-TDC old, having wrapped past 2π
    (is-about to-tdc (pist:burn-elapsed 0.0d0 start) 1d-9)
    (is-about (+ to-tdc 0.1d0) (pist:burn-elapsed 0.1d0 start) 1d-9)
    ;; and *before* the start it reads as nearly a full revolution, which
    ;; is far past any burn duration and so correctly means "not yet"
    (is (> (pist:burn-elapsed 5.9d0 start) 6.0d0))
    ;; the Wiebe rate must therefore be alive on the far side of the wrap
    (is (> (pist:wiebe-rate (pist:burn-elapsed 0.2d0 start) 0d0 0.9d0) 0.1d0))))

;;; ------------------------------------------------------- §3.5 the spark

(test the-magneto-makes-no-spark-below-its-threshold
  "§3.5's second reason a gentle kick fails, and the one that matches
experience: an engine turned over slowly will not fire however long you
keep turning it."
  (let ((e (pist:make-engine)))
    (is (= 0d0 (pist:spark-strength e 5d0)))
    (is (= 0d0 (pist:spark-strength e (* 0.99d0 (pist:engine-spark-min-omega e)))))
    (is-false (pist:spark-fires-p e 10d0))
    (is-true (pist:spark-fires-p e (* 1.5d0 (pist:engine-spark-min-omega e))))
    ;; and it is at full strength well below any idle
    (is-about 1d0 (pist:spark-strength e (* 3d0 (pist:engine-spark-min-omega e))) 1d-9)))

(test a-dilute-charge-will-not-light-and-a-weak-spark-tolerates-less
  (let ((e (pist:make-engine)))
    (is-true (pist:mixture-lights-p e 0.10d0 1.0d0))
    (is-false (pist:mixture-lights-p e 0.80d0 1.0d0))
    ;; the same charge that lights from a strong spark fails from a weak one
    (let ((residual (* 0.8d0 (pist:engine-misfire-residual e))))
      (is-true (pist:mixture-lights-p e residual 1.0d0))
      (is-false (pist:mixture-lights-p e residual 0.5d0)))))

;;; -------------------------------------------------------- §3.8 scavenge

(test scavenging-displaces-before-it-mixes
  "Benson–Brandham in one property: while the incoming charge is pushing
burned gas ahead of it, nothing fresh leaves the pipe.  Once the front has
broken up, what leaves is whatever the cylinder is made of."
  (let* ((e (pist:make-engine))
         (pd (pist:engine-scavenge-displacement e)))
    (is-about 0d0 (pist:exhaust-fresh-fraction e (* 0.5d0 pd) 0.8d0) 1d-12)
    (is-about 0.8d0 (pist:exhaust-fresh-fraction e (* 2.0d0 pd) 0.8d0) 1d-9)
    ;; monotone through the transition, and never more than the bulk
    (loop for i from 0 to 20
          for lam = (* pd (/ i 10d0))
          do (is (<= 0d0 (pist:exhaust-fresh-fraction e lam 0.8d0) 0.8d0)))))

(test the-short-circuit-only-happens-with-somewhere-to-go
  (let ((e (pist:make-engine)))
    (is (= 0d0 (pist:short-circuit-flow e 1d-3 nil)))
    (is-about (* (pist:engine-short-circuit e) 1d-3)
              (pist:short-circuit-flow e 1d-3 t) 1d-12)))

;;; ============================ M3's acceptance list (§3.12) ============

(defun run-wot (&key (rpm 7000) (throttle 0.95d0) (seconds 0.35d0)
                     (ignition t) (load 0d0))
  "Settle the engine at a condition and hand back the state."
  (let* ((e (pist:make-engine))
         (s (pist:make-state :rpm rpm)))
    (pist:run-engine! e s seconds
                      :controls (list :throttle throttle :ignition ignition
                                      :load load))
    (values s e)))

(defun %settle (e fan &key (throttle 1.0d0) (seconds 8.0d0) (rpm 2500))
  "Run E to steady state against a quadratic load.  Returns the state."
  (let ((s (pist:make-state :engine e :rpm rpm))
        (dt (/ 1.0d0 500)))
    (dotimes (i (round (/ seconds dt)))
      (pist:run-engine! e s dt :controls (list :throttle throttle :fan fan)))
    s))

(test the-same-physics-runs-a-different-engine
  "The claim that this is a physics program and not a program about one
particular 50 cc single.

MAKE-ENGINE's arguments are a drawing, not a configuration file: change
the bore and the stroke and scale the ports, and the same integrator, the
same orifice equation and the same scavenging model produce an engine of
a different size that runs.  Nothing here is a second code path.

The README says so and quotes numbers, so the numbers are pinned here.
What is asserted is the *shape* — displacement ordering, power ordering,
and delivery ratios that stay close because the ports were scaled — and
not the exact figures, which are free to move when the model improves."
  (let ((results '()))
    (dolist (row (pist:example-engines))
      (destructuring-bind (label e fan) row
        (let* ((s (%settle e fan))
               (rpm (pist:omega->rpm (pist:engine-state-omega s))))
          (is (> rpm 1500.0d0)
              "the ~a settled at ~,0f rpm — it did not run" label rpm)
          (push (list label
                      (* 1d6 (pist:engine-swept-volume e))
                      (/ (pist:state-indicated-power e s) 1000)
                      (pist:state-delivery-ratio e s))
                results))))
    (let* ((r (nreverse results))
           (cc (mapcar #'second r))
           (kw (mapcar #'third r))
           (dr (mapcar #'fourth r)))
      ;; Ordered by size, and the power follows the size.
      (is (apply #'< cc) "displacements are not increasing: ~{~,1f ~}" cc)
      (is (apply #'< kw) "power does not follow displacement: ~{~,2f ~}" kw)
      ;; Scaled ports mean scaled breathing: §3.12's delivery band should
      ;; hold for all three, which is the thing that makes the bands mean
      ;; anything beyond the engine they were fitted to.
      (dolist (d dr)
        (is (< 0.6d0 d 0.9d0)
            "a scaled engine breathes outside §3.12's band: ~,2f" d))
      (is (< (- (reduce #'max dr) (reduce #'min dr)) 0.08d0)
          "the three delivery ratios spread further than scaling explains: ~
           ~{~,2f ~}" dr))))

(test an-engine-too-small-for-its-load-stalls
  "§3.11's loop, applied to an engine it was not fitted to.

The 25 cc runs happily against a load its own size and dies against the
50's — not because anything tests for that, but because the fan law is
quadratic and a small engine asked to hold a big engine's speed cannot
make the torque.  This is the one claim in the README's engine table that
is about failure, and it is the most interesting one, so it is pinned."
  (destructuring-bind (label little own-load) (first (pist:example-engines))
    (let* ((big-load (third (third (pist:example-engines))))
           (ok (%settle little own-load))
           (dead (%settle little big-load)))
      (is (> (pist:omega->rpm (pist:engine-state-omega ok)) 1500.0d0)
          "the ~a would not run even against its own load" label)
      (is (< (pist:omega->rpm (pist:engine-state-omega dead)) 100.0d0)
          "the ~a pulled a load ~,1fx its own and survived at ~,0f rpm"
          label (/ big-load own-load)
          (pist:omega->rpm (pist:engine-state-omega dead))))))

(test it-fires-and-the-numbers-land-in-the-bands
  "**The milestone's acceptance test.**  §3.12's behavioural bands, at
wide open throttle, checked headless with no picture involved.

Bands rather than points, because a model of this class should be asked
for the right order and the right shape, not for three significant
figures."
  (multiple-value-bind (s e) (run-wot)
    (let ((peak (/ (pist:engine-state-last-peak-pressure s) 1d5))
          (imep (/ (pist:state-imep e s) 1d5))
          (power (/ (pist:state-indicated-power e s) 1d3))
          (dr (pist:state-delivery-ratio e s))
          (te (pist:state-trapping-efficiency s))
          (se (pist:state-scavenging-efficiency s)))
      (is-true (< 25d0 peak 45d0) "peak cylinder pressure ~,1f bar" peak)
      (is-true (< 4.0d0 imep 7.0d0) "IMEP ~,2f bar" imep)
      (is-true (< 2.0d0 power 5.0d0) "indicated power ~,2f kW" power)
      (is-true (< 0.55d0 dr 0.95d0) "delivery ratio ~,3f" dr)
      (is-true (< 0.45d0 te 0.80d0) "trapping efficiency ~,3f" te)
      (is-true (< 0.70d0 se 0.95d0) "scavenging efficiency ~,3f" se)
      ;; it kept running rather than dying or running away
      (is-true (< 3000d0 (pist:state-rpm s) 12000d0)
               "settled at ~,0f rpm" (pist:state-rpm s))
      (is-true (> (pist:engine-state-fires s) 10)))))

(test with-the-ignition-cut-it-does-no-work
  "A motored engine.  Every cycle misfires, no heat is released, and the
indicated work goes slightly negative — which is the pumping and heat loss
it costs to turn the thing over."
  (multiple-value-bind (s e) (run-wot :ignition nil :rpm 4000)
    (is (= 0 (pist:engine-state-fires s)))
    (is (> (pist:engine-state-misfires s) 5))
    (is-true (< (/ (pist:state-imep e s) 1d5) 0.5d0)
             "a motored engine made ~,2f bar IMEP" (/ (pist:state-imep e s) 1d5))))

(test cranked-too-slowly-it-never-fires
  "§3.11 and §3.5 together.  Below the magneto's threshold there is no
spark, so no number of revolutions produces a single firing cycle.

The engine here has an unusually high threshold — 4000 rpm rather than the
real 250 — so that it can be *driven* well below it for a long time
without the test having to balance a torque so finely that it becomes
fragile.  What is under test is the rule, not the number."
  (let* ((e (pist:make-engine :spark-min-rpm 4000d0))
         (s (pist:make-state :rpm 2000)))
    (pist:run-engine! e s 0.6d0
                      :controls '(:throttle 0.4d0 :applied 0.5d0))
    (is-true (> (pist:engine-state-revolutions s) 10)
             "it only managed ~d revolutions" (pist:engine-state-revolutions s))
    (is-true (< (pist:state-rpm s) 4000d0)
             "it reached ~,0f rpm and so was allowed to spark after all"
             (pist:state-rpm s))
    (is (= 0 (pist:engine-state-fires s)))
    (is-true (> (pist:engine-state-misfires s) 5))))

(test a-good-kick-with-the-throttle-cracked-starts-it
  (let* ((e (pist:make-engine))
         (s (pist:make-state :rpm 1200)))
    (pist:run-engine! e s 1.5d0 :controls '(:throttle 0.35d0))
    (is-true (> (pist:state-rpm s) 2000d0)
             "it was at ~,0f rpm after a second and a half" (pist:state-rpm s))
    (is-true (> (pist:engine-state-fires s) 20))))

(test enough-load-stalls-it
  (multiple-value-bind (s e) (run-wot :rpm 5000 :load 8.0d0 :seconds 1.5d0)
    (declare (ignore e))
    (is-true (< (pist:state-rpm s) 800d0)
             "8 N·m left it turning at ~,0f rpm" (pist:state-rpm s))))

(test a-shut-throttle-makes-it-misfire
  "§3.5's rough idle, as a measurement.  At a small throttle opening the
engine traps a great deal of its own exhaust and the charge will not
reliably light — so it fires, misfires, fires.  That is the four-stroking
anybody who has idled a two-stroke has heard, and it is the *misfire* that
explains the sound rather than the slow burn."
  (multiple-value-bind (s e) (run-wot :rpm 2200 :throttle 0.04d0 :seconds 1.2d0)
    (declare (ignore e))
    (let* ((total (+ (pist:engine-state-fires s) (pist:engine-state-misfires s)))
           (rate (/ (pist:engine-state-misfires s) (max 1 total))))
      (is-true (> rate 0.10d0)
               "only ~,0f% of cycles misfired at a shut throttle" (* 100 rate))
      (is-true (> (pist:engine-state-fires s) 0)
               "it misfired on every single cycle, which is a stall not an idle")))
  ;; and wide open it does not
  (multiple-value-bind (s e) (run-wot :throttle 0.95d0 :seconds 0.6d0)
    (declare (ignore e))
    (is (= 0 (pist:engine-state-misfires s)))))

(test the-throttle-controls-the-speed
  "It has to be monotone, or the slider of §8.2 is not a throttle."
  (let ((speeds
          (loop for th in '(0.06d0 0.15d0 0.40d0)
                collect (pist:state-rpm
                         (run-wot :rpm 2500 :throttle th :load 0.4d0
                                  :seconds 1.2d0)))))
    (is-true (apply #'< speeds) "throttle sweep gave ~{~,0f ~}rpm" speeds)))

(test advancing-the-spark-moves-the-peak-earlier
  "Ignition timing does what timing does.  Checked on peak pressure rather
than on an angle, because it is the pressure that matters and the angle is
how it gets there."
  (flet ((peak (advance-deg)
           (let* ((e (pist:make-engine :ignition-advance-deg advance-deg))
                  (s (pist:make-state :rpm 6000)))
             (pist:run-engine! e s 0.3d0 :controls '(:throttle 0.95d0))
             (pist:engine-state-last-peak-pressure s))))
    (let ((late (peak 8.0d0)) (early (peak 30.0d0)))
      (is-true (> early late)
               "30° advance peaked at ~,1f bar, 8° at ~,1f bar"
               (/ early 1d5) (/ late 1d5)))))

;;; ------------------------------------------------------------ structure

(test a-sealed-cylinder-keeps-its-mass
  "Every port shut, so nothing may enter or leave.  Between exhaust
closure and exhaust opening the cylinder is a closed system, and a mass
that drifts there is a leak in the integrator rather than in the engine."
  (let* ((e (pist:make-engine))
         (s (pist:make-state :rpm 6000)))
    ;; wind on to just after the exhaust closes, where everything is shut
    (pist:run-engine! e s 0.2d0 :controls '(:throttle 0.9d0 :ignition nil))
    (loop until (let ((th (pist:engine-state-theta s)))
                  (and (> th 4.7d0) (< th 4.9d0)))
          do (pist:run-engine! e s 1.0d-4 :controls '(:throttle 0.9d0
                                                     :ignition nil)))
    (let ((m0 (+ (pist:state-cyl-fresh s) (pist:state-cyl-burned s))))
      ;; a sixth of a revolution, all of it with the ports covered
      (pist:run-engine! e s (/ (* 0.20d0 2 pi) (pist:engine-state-omega s))
                        :controls '(:throttle 0.9d0 :ignition nil))
      (let ((m1 (+ (pist:state-cyl-fresh s) (pist:state-cyl-burned s))))
        (is-about m0 m1 (* 1d-6 m0))))))

(test combustion-conserves-mass-while-converting-it
  "Burning moves mass from fresh to burned and creates none.  A model that
added the fuel's mass twice — once as charge, once as products — would
gain about seven percent per cycle and look almost right."
  (let* ((e (pist:make-engine))
         (s (pist:make-state :rpm 6000)))
    (pist:run-engine! e s 0.25d0 :controls '(:throttle 0.95d0))
    ;; step through a combustion window and watch the total
    (loop until (pist:engine-state-burning s)
          do (pist:run-engine! e s 2.0d-5 :controls '(:throttle 0.95d0)))
    (let ((m0 (+ (pist:state-cyl-fresh s) (pist:state-cyl-burned s))))
      (pist:run-engine! e s 3.0d-4 :controls '(:throttle 0.95d0))
      (let ((m1 (+ (pist:state-cyl-fresh s) (pist:state-cyl-burned s))))
        ;; the ports are shut through the burn, so the total cannot move
        (is-about m0 m1 (* 2d-4 m0))
        ;; but the composition must have
        (is-true (> (pist:state-cyl-burned s) 0d0))))))

;;; ------------------------------------------------- simulation quality

(test the-coarser-steps-agree-with-the-reference
  "**What licenses the resolution knob.**  A setting that trades accuracy
for speed is only offerable if somebody has measured what it trades, so
this compares :normal and :fast against :fine on the numbers §3.12 cares
about.

The tolerances are the claim: :normal is indistinguishable and :fast
costs a few percent of peak pressure and nothing else worth naming.  If
this test starts failing, the knob has stopped being safe and the
defaults need revisiting — not the tolerances."
  (flet ((settle (quality)
           (pist:with-simulation-quality (quality)
             (let* ((e (pist:make-engine))
                    (s (pist:make-state :engine e :rpm 7000)))
               (pist:run-engine! e s 0.4d0 :controls '(:throttle 0.95d0))
               (list (pist:engine-state-last-peak-pressure s)
                     (pist:state-imep e s)
                     (pist:state-delivery-ratio e s)
                     (pist:state-trapping-efficiency s))))))
    (destructuring-bind (peak imep dr te) (settle :fine)
      (destructuring-bind (npeak nimep ndr nte) (settle :normal)
        (is-about peak npeak (* 0.02d0 peak))
        (is-about imep nimep (* 0.02d0 imep))
        (is-about dr ndr 0.02d0)
        (is-about te nte 0.02d0))
      (destructuring-bind (fpeak fimep fdr fte) (settle :fast)
        (is-about peak fpeak (* 0.06d0 peak))
        (is-about imep fimep (* 0.04d0 imep))
        (is-about dr fdr 0.03d0)
        (is-about te fte 0.03d0)))))

(test the-quality-setting-actually-changes-the-step
  (pist:with-simulation-quality (:fine)
    (is-about (* 0.25d0 (/ pi 180)) pist:*max-crank-step* 1d-12))
  (pist:with-simulation-quality (:fast)
    (is-about (* 1.00d0 (/ pi 180)) pist:*max-crank-step* 1d-12))
  ;; and it is restored afterwards
  (let ((before pist:*simulation-quality*))
    (pist:with-simulation-quality (:fast) nil)
    (is (eq before pist:*simulation-quality*)))
  (signals error (pist:set-simulation-quality :ludicrous)))

(test the-tabulated-port-area-matches-the-exact-one
  "§3.3's table is an optimisation, and an optimisation that changes the
answer is a bug wearing a disguise.  The table is what the flow solver
reads a quarter of a million times a simulated second; this is what says
it may."
  (let ((e (pist:make-engine)))
    (dolist (name '(:exhaust :transfer :inlet))
      (let* ((p (pist:port-of e name))
             (full (pist:port-full-area p))
             (worst 0d0))
        (loop for i from 0 below 3600
              for th = (* 2 pi (/ i 3600d0))
              do (setf worst (max worst (abs (- (pist:port-area e p th)
                                                (pist:port-area-exact e p th))))))
        (is-true (< worst (* 2d-3 full))
                 "~a: table and exact differ by up to ~,3f% of the window"
                 name (* 100 (/ worst full)))))))

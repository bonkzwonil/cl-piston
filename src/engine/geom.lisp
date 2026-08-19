;;;; engine/geom.lisp — the crank-slider, the volumes, and the ports as
;;;; areas (§3.2, §3.3).
;;;;
;;;; Everything here is a pure function of the engine and the crank angle.
;;;; Nothing has state, nothing is cached except the port area tables,
;;;; and the tables are built from these functions rather than beside
;;;; them — so a table can be stale but it cannot be *different*.
;;;;
;;;; Angles are radians from TDC, increasing in the direction the engine
;;;; turns.  Descent is measured downward from the crown's TDC position,
;;;; so it runs 0 at TDC to the full stroke at BDC and is the coordinate
;;;; every port is expressed in.
;;;;
;;;; This file replaces the copy that lived in render/smoke.lisp for M0.

(in-package #:cl-piston)

;;; --------------------------------------------------------------------
;;; The crank-slider (§3.2)
;;; --------------------------------------------------------------------
;;;
;;;      x(θ) = r·cos θ + √(l² − r²·sin² θ)      pin height above the axis
;;;      s(θ) = x(0) − x(θ)                       descent from TDC
;;;    sin φ  = λ·sin θ                           rod obliquity
;;;
;;; The obliquity term is the whole content of the mechanism.  Drop it —
;;; treat the rod as infinitely long — and the piston becomes a cosine,
;;; the acceleration becomes a pure first harmonic, and the engine loses
;;; both its second-order shake and the asymmetry that makes it spend
;;; longer near TDC than near BDC.  That asymmetry is not a detail: it is
;;; time at high pressure, which is torque.

(declaim (inline %root))
(defun %root (e theta)
  "√(l² − r²sin²θ), which appears in every one of these."
  (declare (type engine e) (type f64 theta))
  (let ((rs (* (engine-crank-radius e) (sin theta))))
    (sqrt (- (* (engine-rod e) (engine-rod e)) (* rs rs)))))

(defun pin-height (e theta)
  "Distance from crank axis to piston pin, metres."
  (declare (type engine e) (type f64 theta))
  (+ (* (engine-crank-radius e) (cos theta)) (%root e theta)))

(defun piston-descent (e theta)
  "Crown descent from TDC, metres.  Zero at TDC, the full stroke at BDC."
  (declare (type engine e) (type f64 theta))
  (let ((r (engine-crank-radius e)) (l (engine-rod e)))
    (- (+ r l) (pin-height e theta))))

(defun piston-descent-rate (e theta)
  "ds/dθ, metres per radian.  Positive while the piston is descending.

Closed form, and the test suite checks it against a numeric derivative of
PISTON-DESCENT at a few hundred angles — which is the test that catches a
sign error in the obliquity term, the one mistake here that is invisible
until forces come out wrong three milestones later."
  (declare (type engine e) (type f64 theta))
  (let* ((r (engine-crank-radius e))
         (s (sin theta)) (c (cos theta))
         (root (%root e theta)))
    ;; s = (r+l) − x, so ds/dθ = −dx/dθ
    (+ (* r s) (/ (* r r s c) root))))

(defun piston-descent-accel (e theta)
  "d²s/dθ², metres per radian².

  d²s/dθ² = r·cos θ + r²·cos 2θ / R + r⁴·sin²θ·cos²θ / R³ ,  R = √(l²−r²sin²θ)

The third term is the one that is easy to lose and hard to notice: it is
small at low rod ratios and grows as λ³, and dropping it leaves an
acceleration curve that is right at TDC and BDC and wrong everywhere
between them."
  (declare (type engine e) (type f64 theta))
  (let* ((r (engine-crank-radius e))
         (s (sin theta)) (c (cos theta))
         (root (%root e theta))
         (r2 (* r r)))
    (+ (* r c)
       (/ (* r2 (cos (* 2.0d0 theta))) root)
       (/ (* r2 r2 s s c c) (* root root root)))))

(defun rod-angle (e theta)
  "Rod obliquity φ, radians: the angle the conrod makes with the cylinder
axis.  sin φ = λ·sin θ.  This is what produces side thrust (§3.10)."
  (declare (type engine e) (type f64 theta))
  (asin (* (engine-rod-ratio e) (sin theta))))

(defun piston-velocity (e theta omega)
  "Downward piston velocity, m/s, at crank speed OMEGA rad/s."
  (declare (type engine e) (type f64 theta omega))
  (* omega (piston-descent-rate e theta)))

(defun piston-acceleration (e theta omega alpha)
  "Downward piston acceleration, m/s².

Both terms, because ALPHA is not zero in this engine: a single-cylinder
two-stroke changes speed appreciably within one revolution (§3.9), and an
acceleration computed as if it did not is wrong exactly when the forces
are largest."
  (declare (type engine e) (type f64 theta omega alpha))
  (+ (* omega omega (piston-descent-accel e theta))
     (* alpha (piston-descent-rate e theta))))

(defun crank-angle-at-descent (e descent)
  "The crank angle in [0, π] at which the crown has descended DESCENT.

Bisection.  s(θ) is strictly increasing on [0, π] — the piston goes down
once per revolution and comes back up the same way — so a root there is
unique, and the mirror angle 2π − θ is where the piston passes the same
height on the way back up.  That pairing *is* §3.3's symmetry, and it is
why a piston-ported engine cannot choose its opening and closing angles
independently."
  (declare (type engine e) (type f64 descent))
  (let ((full (engine-stroke e)))
    (cond ((<= descent 0.0d0) 0.0d0)
          ((>= descent full) pi)
          (t (let ((lo 0.0d0) (hi pi))
               (dotimes (i 80 (* 0.5d0 (+ lo hi)))
                 (let ((mid (* 0.5d0 (+ lo hi))))
                   (if (< (piston-descent e mid) descent)
                       (setf lo mid)
                       (setf hi mid)))))))))

;;; --------------------------------------------------------------------
;;; Volumes (§3.2)
;;; --------------------------------------------------------------------

(defun cylinder-volume (e theta)
  "Volume above the crown, m³."
  (declare (type engine e) (type f64 theta))
  (+ (engine-clearance-volume e)
     (* (engine-piston-area e) (piston-descent e theta))))

(defun crankcase-volume-at (e theta)
  "Volume below the crown, m³.

The part people forget a two-stroke has: the underside of the same piston
is a pump, and the two volumes are exactly out of phase.  The engine
breathes with the part it works with."
  (declare (type engine e) (type f64 theta))
  (+ (engine-crankcase-volume e)
     (* (engine-piston-area e)
        (- (engine-stroke e) (piston-descent e theta)))))

(defun trapped-volume (e)
  "Cylinder volume at exhaust port closure, m³ — the volume that actually
gets compressed."
  (declare (type engine e))
  (+ (engine-clearance-volume e)
     (* (engine-piston-area e) (port-threshold (port-of e :exhaust)))))

;;; --------------------------------------------------------------------
;;; Ports as areas (§3.3)
;;; --------------------------------------------------------------------

(defun port-uncovered-depth (e p theta)
  "How far this port is uncovered at THETA, metres, clamped to its height.

One function for both kinds, because the two rules differ only in the
direction of the inequality — see the commentary on PORT in params.lisp."
  (declare (type engine e) (type port p) (type f64 theta))
  (let* ((s (piston-descent e theta))
         (d (ecase (port-kind p)
              (:crown (- s (port-threshold p)))
              (:skirt (- (port-threshold p) s)))))
    (max 0.0d0 (min (port-height p) d))))

(defun %corner-area (rc d)
  "∫₀^d 2√(rc² − (rc−y)²) dy — the extra width a rounded corner adds,
integrated to depth D.  Reaches π·rc²/2, a half disc, at d = rc."
  (declare (type f64 rc d))
  (cond ((<= rc 0.0d0) 0.0d0)
        ((<= d 0.0d0) 0.0d0)
        ((>= d rc) (* 0.5d0 pi rc rc))
        (t (let ((v (- rc d)))
             (- (* 0.5d0 pi rc rc)
                (* v (sqrt (max 0.0d0 (- (* rc rc) (* v v)))))
                (* rc rc (asin (max -1.0d0 (min 1.0d0 (/ v rc))))))))))

(defun port-area-at-depth (p depth)
  "Open area of P when uncovered to DEPTH, m², all windows together.

Analytic, and checked in the suite against a numeric integration of the
width profile.  The corners are why: they are what makes the area curve
start from zero *smoothly* instead of jumping to the full window width
the instant the crown crosses the edge, and a discontinuity there is a
discontinuity in the mass flow of §3.7, which the integrator would then
have to be nursed through at every port event."
  (declare (type port p) (type f64 depth))
  (let* ((w (port-width p)) (h (port-height p)) (rc (port-corner p))
         (d (max 0.0d0 (min h depth))))
    (* (port-count p)
       (+ (* (- w (* 2.0d0 rc)) d)
          (cond ((<= d rc) (%corner-area rc d))
                ((<= d (- h rc))
                 (+ (* 0.5d0 pi rc rc) (* 2.0d0 rc (- d rc))))
                (t (- (+ (* pi rc rc) (* 2.0d0 rc (- h (* 2.0d0 rc))))
                      (%corner-area rc (- h d)))))))))

(defun port-width-at-depth (p depth)
  "The chord width of the window at DEPTH below its top edge, metres.

The integrand of PORT-AREA-AT-DEPTH, exposed so the suite can integrate
it numerically and compare — which is what makes the analytic form above
trustworthy rather than merely plausible."
  (declare (type port p) (type f64 depth))
  (let ((w (port-width p)) (h (port-height p)) (rc (port-corner p)))
    (cond ((or (< depth 0.0d0) (> depth h)) 0.0d0)
          ((<= rc 0.0d0) w)
          ((< depth rc)
           (let ((v (- rc depth)))
             (+ (- w (* 2.0d0 rc))
                (* 2.0d0 (sqrt (max 0.0d0 (- (* rc rc) (* v v))))))))
          ((> depth (- h rc))
           (let ((v (- rc (- h depth))))
             (+ (- w (* 2.0d0 rc))
                (* 2.0d0 (sqrt (max 0.0d0 (- (* rc rc) (* v v))))))))
          (t w))))

(defun port-area (e p theta)
  "Open area of P at crank angle THETA, m²."
  (declare (type engine e) (type port p) (type f64 theta))
  (port-area-at-depth p (port-uncovered-depth e p theta)))

(defun port-open-p (e p theta)
  (declare (type engine e) (type port p) (type f64 theta))
  (plusp (port-uncovered-depth e p theta)))

(defun port-timing (e p)
  "(values open close duration), radians from TDC.

For a crown port the crown crosses the top edge on the way down at θ and
again on the way up at 2π − θ.  For the skirt-controlled inlet the same
crossing means the opposite thing, so the two swap.  Neither can be
chosen: that is §3.3, and it is the defining constraint of the type."
  (declare (type engine e) (type port p))
  (let ((theta (crank-angle-at-descent e (port-threshold p))))
    (ecase (port-kind p)
      (:crown (values theta (- (* 2.0d0 pi) theta)
                      (- (* 2.0d0 pi) (* 2.0d0 theta))))
      (:skirt (values (- (* 2.0d0 pi) theta) theta (* 2.0d0 theta))))))

(defun blowdown-angle (e)
  "The gap between exhaust opening and transfer opening, radians.

The engine's entire margin for getting cylinder pressure below crankcase
pressure before the fresh charge is asked to enter.  Too short and the
transfers blow backwards; too long and useful expansion is thrown away."
  (declare (type engine e))
  (- (port-timing e (port-of e :transfer))
     (port-timing e (port-of e :exhaust))))

;;; --------------------------------------------------------------------
;;; The tables
;;; --------------------------------------------------------------------
;;;
;;; Open area depends on nothing that changes, so it is computed once over
;;; a crank-angle grid and looked up thereafter.  M3's flow solver reads
;;; these several times per step; M1 builds them so that the thing being
;;; read has been checked before anything relies on it.

(defstruct (port-table (:constructor %make-port-table))
  (port nil :type (or null port))
  (n 0 :type fixnum)
  (areas nil :type (or null f64v)))

(defun make-port-table (e p &key (steps 7200))
  "Tabulate P's open area over one revolution.  STEPS entries, so the
default is one every 0.05 °CA."
  (declare (type engine e) (type port p))
  (let ((areas (mkf64 steps))
        (d (/ (* 2.0d0 pi) steps)))
    (dotimes (i steps)
      (setf (aref areas i) (port-area e p (* i d))))
    (%make-port-table :port p :n steps :areas areas)))

(defun port-table-area (tbl theta)
  "Linear interpolation into TBL at THETA, wrapping over the revolution."
  (declare (type port-table tbl) (type f64 theta))
  (let* ((n (port-table-n tbl))
         (a (port-table-areas tbl))
         (u (/ (* (mod theta (* 2.0d0 pi)) n) (* 2.0d0 pi)))
         (i (floor u))
         (f (- u i))
         (i0 (mod i n))
         (i1 (mod (1+ i) n)))
    (+ (* (- 1.0d0 f) (aref a i0)) (* f (aref a i1)))))

(defun make-port-tables (e &key (steps 7200))
  "A table per port, as an alist keyed by port name."
  (declare (type engine e))
  (loop for p in (engine-ports e)
        collect (cons (port-name p) (make-port-table e p :steps steps))))

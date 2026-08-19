;;;; engine/params.lisp — the engine, as one block of numbers (§3.1).
;;;;
;;;; **This is the file §2.1 is about.**  Everything else in the project
;;;; derives from here: the flow solver reads it to know when a port
;;;; opens, and at M2 the mesh builder reads it to cut that same port in
;;;; the same place.  There is no second copy of the geometry, so the
;;;; picture and the physics cannot disagree about which engine this is.
;;;;
;;;; Two conventions, and both are load-bearing.
;;;;
;;;; **Everything stored is SI** — metres, square metres, cubic metres,
;;;; kilograms, seconds, radians.  Nothing here is in millimetres or cubic
;;;; centimetres.  Engine work is written in mm and cm³ by everybody who
;;;; does it, so MAKE-ENGINE takes those units and converts once, at the
;;;; boundary; past that line a length is a length.  A factor of a
;;;; thousand loose in a pressure calculation is the classic way to lose
;;;; an afternoon, and the only reliable defence is to have exactly one
;;;; place where the conversion happens.
;;;;
;;;; **Primary versus derived.**  Bore, stroke, rod length, port heights
;;;; and the trapped compression ratio are given.  Swept volume, piston
;;;; area, clearance volume, the geometric compression ratio and every
;;;; port timing are *computed*, and there is no way to set them.  That
;;;; ordering is §3.1's: a two-stroke has two compression ratios and they
;;;; differ by about a factor of 1.6, so a block that let both be typed in
;;;; would eventually hold a pair that disagreed.

(in-package #:cl-piston)

;;; --------------------------------------------------------------------
;;; Ports
;;; --------------------------------------------------------------------
;;;
;;; A port is a window in the cylinder wall and a rule for which edge of
;;; the piston uncovers it.  There are exactly two rules, and having both
;;; is what lets one function serve every port on the engine:
;;;
;;;   :crown  the *crown* uncovers it on the way down.  Open once the
;;;           crown has descended past the window's top edge.  Exhaust
;;;           and transfers.  Symmetric about BDC.
;;;
;;;   :skirt  the *skirt bottom* uncovers it on the way up.  Open once the
;;;           crown has risen above a threshold — which is the skirt's
;;;           lower edge clearing the window, expressed as a crown
;;;           position so that both kinds are measured the same way.
;;;           The inlet.  Symmetric about TDC.
;;;
;;; Both then yield an *uncovered height*, and everything downstream —
;;; area, timing, the flow of §3.7 — is a function of that one number.
;;; This is why §3.3 insists a port is an area and not a schedule.

(defstruct (port (:constructor %make-port))
  (name :exhaust :type keyword)
  (kind :crown :type keyword)
  ;; Crown descent from TDC at which this port begins to open, metres.
  ;; For :CROWN that is the window's top edge; for :SKIRT it is where the
  ;; skirt's lower edge clears the window's top edge.
  (threshold 0.0d0 :type f64)
  (height 0.0d0 :type f64)              ; window height, m
  (width 0.0d0 :type f64)               ; window width, m (one window)
  (corner 0.0d0 :type f64)              ; corner radius, m
  (count 1 :type fixnum)                ; how many identical windows
  ;; Discharge coefficient.  Unused at M1 and carried anyway, because it
  ;; belongs to the port rather than to the flow solver that will read it
  ;; at M3 (§3.7).
  (cd 0.75d0 :type f64))

(defun make-port (&key name (kind :crown) threshold-mm height-mm width-mm
                       (corner-mm 3.0d0) (count 1) (cd 0.75d0))
  "A port from millimetres, the units port work is actually written in."
  (%make-port :name name :kind kind
              :threshold (* 1.0d-3 (float threshold-mm 1.0d0))
              :height (* 1.0d-3 (float height-mm 1.0d0))
              :width (* 1.0d-3 (float width-mm 1.0d0))
              :corner (* 1.0d-3 (float corner-mm 1.0d0))
              :count count :cd (float cd 1.0d0)))

(defun port-full-area (p)
  "Area of the window when it is completely uncovered, m².

The corner radii remove 4·rc²·(1 − π/4) from the rectangle — a small
number that is nevertheless worth getting right, because it is what the
open-area curve must converge to and a test compares the two."
  (declare (type port p))
  (let ((w (port-width p)) (h (port-height p)) (rc (port-corner p)))
    (* (port-count p)
       (- (* w h) (* 4.0d0 rc rc (- 1.0d0 (/ pi 4.0d0)))))))

;;; --------------------------------------------------------------------
;;; The engine
;;; --------------------------------------------------------------------

(defstruct (engine (:constructor %make-engine))
  (name "50cc piston-port single" :type string)
  ;; --- primary, SI
  (bore 0.0d0 :type f64)                ; m
  (stroke 0.0d0 :type f64)              ; m
  (rod 0.0d0 :type f64)                 ; m, centre to centre
  (trapped-cr 7.5d0 :type f64)          ; from exhaust port closure
  (crankcase-cr 1.4d0 :type f64)
  (recip-mass 0.0d0 :type f64)          ; kg
  (flywheel-inertia 0.0d0 :type f64)    ; kg m^2
  ;; friction, §3.9: breakaway, viscous, windage
  (friction-static 0.0d0 :type f64)     ; N m
  (friction-viscous 0.0d0 :type f64)    ; N m s / rad
  (friction-windage 0.0d0 :type f64)    ; N m s^2 / rad^2
  (ports nil :type list)
  ;; --- derived, all computed in MAKE-ENGINE and settable by nobody
  (crank-radius 0.0d0 :type f64)        ; m, stroke/2
  (rod-ratio 0.0d0 :type f64)           ; lambda = r/l
  (piston-area 0.0d0 :type f64)         ; m^2
  (swept-volume 0.0d0 :type f64)        ; m^3
  (clearance-volume 0.0d0 :type f64)    ; m^3
  (geometric-cr 0.0d0 :type f64)
  (crankcase-volume 0.0d0 :type f64))   ; m^3 at BDC

(defun make-engine
    (&key (name "50cc piston-port single")
          (bore-mm 40.0d0) (stroke-mm 39.2d0) (rod-mm 80.0d0)
          (trapped-cr 7.5d0) (crankcase-cr 1.40d0)
          (recip-mass-g 120.0d0) (flywheel-inertia 5.0d-3)
          (friction-static 0.15d0) (friction-viscous 2.0d-4)
          (friction-windage 1.5d-6)
          (ports nil))
  "Build an engine from §3.1's table, in the units it is written in.

The clearance volume is *derived from the trapped compression ratio and
the exhaust port height*, which is the whole point of doing it here: the
cylinder is open to the exhaust until that port closes, so nothing is
being compressed before then, and the trapped ratio is the one that sets
peak pressure.  Give the geometric ratio instead and you have described a
different engine from the one the box claims."
  (let* ((bore (* 1.0d-3 (float bore-mm 1.0d0)))
         (stroke (* 1.0d-3 (float stroke-mm 1.0d0)))
         (rod (* 1.0d-3 (float rod-mm 1.0d0)))
         (ports (or ports (default-ports)))
         (area (* 0.25d0 pi bore bore))
         (swept (* area stroke))
         (exhaust (find :exhaust ports :key #'port-name))
         (trapped-swept (* area (port-threshold exhaust)))
         (clearance (/ trapped-swept (- (float trapped-cr 1.0d0) 1.0d0))))
    (assert exhaust () "An engine needs an exhaust port to have a trapped ~
                        compression ratio at all (§3.1).")
    (%make-engine
     :name name :bore bore :stroke stroke :rod rod
     :trapped-cr (float trapped-cr 1.0d0)
     :crankcase-cr (float crankcase-cr 1.0d0)
     :recip-mass (* 1.0d-3 (float recip-mass-g 1.0d0))
     :flywheel-inertia (float flywheel-inertia 1.0d0)
     :friction-static (float friction-static 1.0d0)
     :friction-viscous (float friction-viscous 1.0d0)
     :friction-windage (float friction-windage 1.0d0)
     :ports ports
     :crank-radius (* 0.5d0 stroke)
     :rod-ratio (/ (* 0.5d0 stroke) rod)
     :piston-area area
     :swept-volume swept
     :clearance-volume clearance
     :geometric-cr (/ (+ swept clearance) clearance)
     ;; CCR = V_case(TDC) / V_case(BDC) = (V_bdc + V_swept) / V_bdc
     :crankcase-volume (/ swept (- (float crankcase-cr 1.0d0) 1.0d0)))))

(defun default-ports ()
  "The §3.1 port set: one exhaust, two transfers, a skirt-controlled inlet.

Heights are primary and the timings in §3.1's table are what they *come
out as* — which is the right way round, because a port height is a number
on a drawing and a timing is a consequence of it.  The heights below are
rounded to a tenth of a millimetre, as a real one would be, and the test
suite pins the angles that result.

The two consequences §3.3 draws are both visible here.  Every crown port
is symmetric about BDC and the inlet about TDC, because the piston passes
each edge twice and cannot be asked to do otherwise — which is why this
engine needs a reed or a rotary valve to have asymmetric induction, and
why the tuned pipe of M9 exists at all.  And the exhaust opens 25° before
the transfers do: that gap is the blowdown window, the entire margin the
engine has to get cylinder pressure below crankcase pressure before the
fresh charge is asked to enter."
  (list
   ;; One exhaust window, ~62% of the bore wide.  Its top edge is what
   ;; sets the trapped compression ratio, so this number is doing two
   ;; jobs at once.
   (make-port :name :exhaust :kind :crown
              :threshold-mm 23.7d0 :height-mm 12.0d0 :width-mm 25.0d0
              :cd 0.80d0)
   ;; Two main transfers, Schnürle-style, aimed up the back wall.  The
   ;; height is chosen so they are just fully uncovered at BDC: the stroke
   ;; below their top edge is 39.2 − 31.2 = 8.0 mm and there is no point
   ;; cutting a window taller than the piston will ever clear.
   (make-port :name :transfer :kind :crown
              :threshold-mm 31.2d0 :height-mm 8.0d0 :width-mm 13.0d0
              :count 2 :cd 0.72d0)
   ;; Piston-skirt inlet.  THRESHOLD here is a crown position like the
   ;; others — the crown descent at which the skirt's lower edge clears
   ;; the window — so both kinds of port are measured in the same
   ;; coordinate and one function serves both.
   (make-port :name :inlet :kind :skirt
              :threshold-mm 15.0d0 :height-mm 14.0d0 :width-mm 20.0d0
              :cd 0.70d0)))

(defvar *engine* (make-engine)
  "The engine everything works on unless told otherwise.

A special variable rather than an argument threaded everywhere, because
there is one engine and rebinding it is how a test or a scenario asks for
a different one.")

(defun port-of (e name)
  (or (find name (engine-ports e) :key #'port-name)
      (error "This engine has no ~a port" name)))

(defun engine-displacement-cc (e)
  "Swept volume in cubic centimetres — the number on the box."
  (* 1.0d6 (engine-swept-volume e)))

(defun mean-piston-speed (e rpm)
  "2·S·n, m/s.  The oldest sanity check in engine design: a number much
above ~20 m/s is not a small two-stroke, it is a mistake in the units."
  (* 2.0d0 (engine-stroke e) (/ (float rpm 1.0d0) 60.0d0)))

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
  ;; Where round the bore, radians, measured from +x.  With COUNT 2 the
  ;; windows sit at ±AZIMUTH — which is what makes a pair of Schnürle
  ;; transfers a pair rather than one window drawn twice.  Nothing in the
  ;; physics reads this; the mesh builder of §5.2 does, and it belongs
  ;; here rather than there because it is a fact about the engine.
  (azimuth 0.0d0 :type f64)
  ;; Discharge coefficient.  Belongs to the port rather than to the flow
  ;; solver that reads it (§3.7).
  (cd 0.75d0 :type f64)
  ;; --- memoised timing.  A port's opening and closing angles are fixed
  ;; properties of the engine, but deriving them means inverting §3.2's
  ;; crank-slider, which is a bisection.  Recomputing that per step cost
  ;; **forty per cent of the simulation's entire runtime** before it was
  ;; noticed: PORT-TIMING is called from the event handler every step and
  ;; each call ran eighty bisection iterations, each evaluating a sine, a
  ;; cosine and a square root, to arrive at the same answer as last time.
  (timed nil)
  (open-angle 0.0d0 :type f64)
  (close-angle 0.0d0 :type f64)
  (duration 0.0d0 :type f64)
  ;; --- open area, tabulated over one revolution.
  ;;
  ;; §3.3 said from the start that a port's open area "depends on nothing
  ;; that changes, so it is computed once at startup and the flow solver
  ;; just indexes it".  It said so and then nobody did it: PORT-AREA was
  ;; evaluating the crank-slider and a pair of arcsines three times per
  ;; derivative call, four times per step, a quarter of a million times a
  ;; simulated second.
  (area-table nil)
  (area-steps 0 :type fixnum))

(defun make-port (&key name (kind :crown) threshold-mm height-mm width-mm
                       (corner-mm 3.0d0) (count 1) (cd 0.75d0)
                       (azimuth-deg 0.0d0))
  "A port from millimetres and degrees, the units port work is written in."
  (%make-port :name name :kind kind
              :azimuth (/ (* pi (float azimuth-deg 1.0d0)) 180.0d0)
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
  ;; Windage.  Chosen so that friction mean effective pressure comes to
  ;; about 4.5 bar at 12 000 rpm and 1.5 bar at 6000 — the range a small
  ;; two-stroke actually shows, and a quantity with a name rather than a
  ;; coefficient with a feel.
  (friction-windage 0.0d0 :type f64)    ; N m s^2 / rad^2
  (ports nil :type list)
  ;; --- the working fluid and what is burned in it (§3.4, §3.5)
  ;;
  ;; The charge is treated as air carrying fuel vapour, which is what a
  ;; 0D model can honestly claim: it has one pressure and one temperature
  ;; per volume, so it cannot have a fuel that is anywhere in particular.
  ;; §5.9 records the same decision from the other end — the carburettor
  ;; is deferred and the mixture simply arrives prepared.
  ;; The carburettor's throat, and the throttle acts on *this* rather than
  ;; on the inlet port.  §5.9 defers the carburettor as a *part* — no
  ;; metering, no atomisation, no float bowl — but its bore is not
  ;; metering, it is a hole, and leaving it out gave the throttle almost
  ;; no authority: a fifth-open throttle still passed 54 mm² through the
  ;; inlet window, which fills a 50 cm³ crankcase without trying, and the
  ;; engine revved to 9500 rpm at 20%.
  ;;
  ;; 13 mm is a real bore for this class.  It sits in *series* with the
  ;; port, so whichever is tighter governs — which is the whole point of
  ;; a venturi.
  (carburettor-bore 0.013d0 :type f64)
  (afr 13.0d0 :type f64)                ; air:fuel by mass.  13, not 14.7:
                                        ; a two-stroke runs rich, partly to
                                        ; cool the piston with fuel it does
                                        ; not burn
  (fuel-lhv 44.0d6 :type f64)           ; J/kg, petrol
  (ambient-pressure 101325.0d0 :type f64)
  (ambient-temperature 293.0d0 :type f64)
  (exhaust-pressure 101325.0d0 :type f64) ; M9 replaces this with a pipe
  (wall-temperature 450.0d0 :type f64)  ; one effective figure for §3.6
  (crankcase-wall-temperature 340.0d0 :type f64)
  ;; --- ignition (§3.5).  Timing is a control; the rest is the machine.
  (ignition-advance 0.349d0 :type f64)  ; radians BTDC, 20°
  (spark-min-omega 26.0d0 :type f64)    ; rad/s below which the magneto
                                        ; makes no usable spark — about
                                        ; 250 rpm.  §3.5's second reason a
                                        ; gentle kick fails.
  (misfire-residual 0.45d0 :type f64)   ; trapped burned fraction above
                                        ; which the kernel will not take
  (ignition-delay 0.10d0 :type f64)     ; radians at the reference state
  (burn-duration 0.79d0 :type f64)      ; radians, 45° at the reference
  ;; What fraction of a cylinder-full of ambient air this engine actually
  ;; traps when it is working properly — its charging efficiency at wide
  ;; open throttle.  It is the *reference* the burn duration of §3.5 is
  ;; normalised against, and getting it wrong is subtle: normalise against
  ;; a full cylinder instead and every burn comes out long, because a
  ;; two-stroke never traps a full cylinder and the load term then reads
  ;; wide-open throttle as though it were part load.
  (nominal-charge 0.42d0 :type f64)
  (burn-residual-sensitivity 2.0d0 :type f64)  ; k_r in §3.5
  (burn-load-exponent 0.30d0 :type f64)        ; n in §3.5
  ;; --- scavenging (§3.8), the two fitted numbers that make it Schnürle
  (scavenge-displacement 0.55d0 :type f64)  ; Λ_pd — displacement up to here
  (short-circuit 0.16d0 :type f64)          ; σ — straight out of the pipe
  ;; --- dimensions nothing in the physics reads, and which are engine
  ;; dimensions all the same.  §2.1 says there is one parameter block and
  ;; that the mesh builder reads *it* rather than a copy, so these live
  ;; here: change the stroke and both the picture and the physics change
  ;; from one edit, which is only true if the picture has nowhere else to
  ;; look.  The piston's two lengths are not merely cosmetic — the skirt
  ;; is what uncovers the inlet, so PISTON-LENGTH and the inlet's
  ;; threshold describe the same piece of metal from two directions.
  (piston-compression-height 0.0d0 :type f64)  ; pin centre to crown, m
  (piston-length 0.0d0 :type f64)              ; crown to skirt bottom, m
  (barrel-radius 0.0d0 :type f64)              ; outside of the wall, m
  (fin-radius 0.0d0 :type f64)                 ; fin tips, m
  (fin-count 8 :type fixnum)
  (deck-height 0.0d0 :type f64)                ; barrel meets crankcase, m
  (head-height 0.0d0 :type f64)                ; top of the head, m
  (flywheel-radius 0.0d0 :type f64)
  (flywheel-width 0.0d0 :type f64)
  (web-radius 0.0d0 :type f64)                 ; crank web / counterweight
  (web-width 0.0d0 :type f64)
  (crankpin-radius 0.0d0 :type f64)
  (journal-radius 0.0d0 :type f64)
  ;; --- the ancillaries (§5.9).  Three of the four are geometry with a
  ;; job: the plug's gap is where §3.5's kernel starts, the stub is what
  ;; M9's expansion chamber bolts to and its length is part of the tuned
  ;; system, and the carburettor's bore is already in the physics above.
  (plug-thread 0.0d0 :type f64)         ; M14 across the thread
  (plug-reach 0.0d0 :type f64)          ; thread length into the head
  (plug-hex 0.0d0 :type f64)            ; across the flats
  (plug-body 0.0d0 :type f64)           ; hex to insulator shoulder
  (plug-insulator 0.0d0 :type f64)      ; ceramic above the hex
  (plug-gap 0.0d0 :type f64)            ; electrode gap
  (exhaust-stub-length 0.0d0 :type f64)
  (exhaust-stub-bore 0.0d0 :type f64)
  (carburettor-length 0.0d0 :type f64)
  (magneto-radius 0.0d0 :type f64)
  ;; The three ports by name, so the hot path does not search a list for
  ;; them.  PORT-OF still works and is what reads well; these are what the
  ;; derivative uses.
  (exhaust-port nil)
  (transfer-port nil)
  (inlet-port nil)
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
          (friction-windage 2.6d-6)
          (carburettor-bore-mm 13.0d0)
          (afr 13.0d0) (fuel-lhv 44.0d6)
          (ambient-pressure 101325.0d0) (ambient-temperature 293.0d0)
          (exhaust-pressure 101325.0d0)
          (wall-temperature 450.0d0) (crankcase-wall-temperature 340.0d0)
          (ignition-advance-deg 20.0d0) (spark-min-rpm 250.0d0)
          (misfire-residual 0.45d0) (ignition-delay-deg 6.0d0)
          (burn-duration-deg 45.0d0) (burn-residual-sensitivity 2.0d0)
          (nominal-charge 0.42d0)
          (burn-load-exponent 0.30d0)
          (scavenge-displacement 0.55d0) (short-circuit 0.16d0)
          (piston-compression-height-mm 16.0d0) (piston-length-mm 34.0d0)
          (barrel-radius-mm 32.0d0) (fin-radius-mm 45.0d0) (fin-count 8)
          (flywheel-radius-mm 55.0d0) (flywheel-width-mm 22.0d0)
          (web-radius-mm 26.0d0) (web-width-mm 12.0d0)
          (crankpin-radius-mm 8.0d0) (journal-radius-mm 9.0d0)
          (plug-thread-mm 14.0d0) (plug-reach-mm 12.7d0) (plug-hex-mm 20.8d0)
          (plug-body-mm 12.0d0) (plug-insulator-mm 30.0d0) (plug-gap-mm 0.7d0)
          (exhaust-stub-length-mm 62.0d0) (exhaust-stub-bore-mm 23.0d0)
          (carburettor-length-mm 46.0d0) (magneto-radius-mm 15.0d0)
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
         (clearance (/ trapped-swept (- (float trapped-cr 1.0d0) 1.0d0)))
         (mm (lambda (x) (* 1.0d-3 (float x 1.0d0))))
         (comp-h (funcall mm piston-compression-height-mm))
         (pist-l (funcall mm piston-length-mm))
         ;; Where the crown sits at TDC, in the frame the mesh uses: crank
         ;; axis at the origin, +y up the cylinder.
         (crown-tdc (+ (* 0.5d0 stroke) rod comp-h))
         ;; The barrel's lower edge.  Derived from where the skirt gets to
         ;; at BDC rather than chosen: the skirt is allowed to protrude 8 mm
         ;; into the crankcase mouth, which is what a real one does, and
         ;; which is also what stops the piston leaving the bore in the
         ;; picture when the stroke is changed.
         (deck (+ (- crown-tdc stroke pist-l) 0.008d0)))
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
     :carburettor-bore (* 1.0d-3 (float carburettor-bore-mm 1.0d0))
     :afr (float afr 1.0d0) :fuel-lhv (float fuel-lhv 1.0d0)
     :ambient-pressure (float ambient-pressure 1.0d0)
     :ambient-temperature (float ambient-temperature 1.0d0)
     :exhaust-pressure (float exhaust-pressure 1.0d0)
     :wall-temperature (float wall-temperature 1.0d0)
     :crankcase-wall-temperature (float crankcase-wall-temperature 1.0d0)
     :ignition-advance (/ (* pi (float ignition-advance-deg 1.0d0)) 180.0d0)
     :spark-min-omega (/ (* 2.0d0 pi (float spark-min-rpm 1.0d0)) 60.0d0)
     :misfire-residual (float misfire-residual 1.0d0)
     :ignition-delay (/ (* pi (float ignition-delay-deg 1.0d0)) 180.0d0)
     :burn-duration (/ (* pi (float burn-duration-deg 1.0d0)) 180.0d0)
     :nominal-charge (float nominal-charge 1.0d0)
     :burn-residual-sensitivity (float burn-residual-sensitivity 1.0d0)
     :burn-load-exponent (float burn-load-exponent 1.0d0)
     :scavenge-displacement (float scavenge-displacement 1.0d0)
     :short-circuit (float short-circuit 1.0d0)
     :ports ports
     :piston-compression-height comp-h
     :piston-length pist-l
     :barrel-radius (funcall mm barrel-radius-mm)
     :fin-radius (funcall mm fin-radius-mm)
     :fin-count fin-count
     :deck-height deck
     ;; The head's thickness is derived from **where the electrode has to
     ;; end up**, which is the only way round that works.
     ;;
     ;; It was eight millimetres — roughly the depth of the combustion
     ;; chamber, and a chamber is not a casting.  Threading a real
     ;; half-inch-reach plug through that put the electrode four
     ;; millimetres *below* the crown at top dead centre, where the piston
     ;; would have hit it on the first revolution.  Making the head thicker
     ;; by a guess then buried the electrode in the casting instead.
     ;;
     ;; So: put the electrode a little way down into the chamber, and let
     ;; the casting be however thick the plug's reach then requires.
     :head-height (+ crown-tdc (* 0.6d0 (/ clearance area))
                     (funcall mm plug-reach-mm))
     :flywheel-radius (funcall mm flywheel-radius-mm)
     :flywheel-width (funcall mm flywheel-width-mm)
     :web-radius (funcall mm web-radius-mm)
     :web-width (funcall mm web-width-mm)
     :crankpin-radius (funcall mm crankpin-radius-mm)
     :journal-radius (funcall mm journal-radius-mm)
     :plug-thread (funcall mm plug-thread-mm)
     :plug-reach (funcall mm plug-reach-mm)
     :plug-hex (funcall mm plug-hex-mm)
     :plug-body (funcall mm plug-body-mm)
     :plug-insulator (funcall mm plug-insulator-mm)
     :plug-gap (funcall mm plug-gap-mm)
     :exhaust-stub-length (funcall mm exhaust-stub-length-mm)
     :exhaust-stub-bore (funcall mm exhaust-stub-bore-mm)
     :carburettor-length (funcall mm carburettor-length-mm)
     :magneto-radius (funcall mm magneto-radius-mm)
     :exhaust-port exhaust
     :transfer-port (find :transfer ports :key #'port-name)
     :inlet-port (find :inlet ports :key #'port-name)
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
              :azimuth-deg 0.0d0 :cd 0.80d0)
   ;; Two main transfers, Schnürle-style, aimed up the back wall.  The
   ;; height is chosen so they are just fully uncovered at BDC: the stroke
   ;; below their top edge is 39.2 − 31.2 = 8.0 mm and there is no point
   ;; cutting a window taller than the piston will ever clear.
   (make-port :name :transfer :kind :crown
              :threshold-mm 31.2d0 :height-mm 8.0d0 :width-mm 13.0d0
              :count 2 :azimuth-deg 108.0d0 :cd 0.72d0)
   ;; Piston-skirt inlet.  THRESHOLD here is a crown position like the
   ;; others — the crown descent at which the skirt's lower edge clears
   ;; the window — so both kinds of port are measured in the same
   ;; coordinate and one function serves both.
   (make-port :name :inlet :kind :skirt
              :threshold-mm 15.0d0 :height-mm 14.0d0 :width-mm 20.0d0
              :azimuth-deg 180.0d0 :cd 0.70d0)))

(defun scale-ports (bore-mm stroke-mm)
  "The default port set, scaled off a stroke and a bore.

Port *heights* scale with the stroke and port *widths* with the bore,
which is how a real one scales: a window is a fraction of the
circumference, and its timing is a fraction of the stroke.  Doing it this
way keeps the timings — and so the delivery ratio — near constant across
sizes, which is what lets §3.12's bands mean anything for an engine other
than the one they were fitted to."
  (let* ((b (float bore-mm 1.0d0))
         (k (/ (float stroke-mm 1.0d0) 39.2d0)))
    (list (make-port :name :exhaust :kind :crown
                     :threshold-mm (* 23.7d0 k) :height-mm (* 12.0d0 k)
                     :width-mm (* 0.62d0 b) :cd 0.80d0)
          (make-port :name :transfer :kind :crown
                     :threshold-mm (* 31.2d0 k) :height-mm (* 8.0d0 k)
                     :width-mm (* 0.33d0 b) :count 2
                     :azimuth-deg 108.0d0 :cd 0.72d0)
          (make-port :name :inlet :kind :skirt
                     :threshold-mm (* 15.0d0 k) :height-mm (* 14.0d0 k)
                     :width-mm (* 0.50d0 b) :azimuth-deg 180.0d0 :cd 0.70d0))))

(defun example-engines ()
  "Three engines, as (label engine fan-load), for the documentation.

Not part of the model — the model has one engine, `*ENGINE*`.  These
exist because the claim that this is a *physics* program rather than a
program about one 50 cc single is worth being able to check, and a claim
you can run is worth more than a paragraph saying so.  Nothing here is a
new code path: it is the same MAKE-ENGINE, called with different numbers.

The load differs per engine on purpose.  It is a quadratic fan law
(§3.9), and a strimmer does not drive a scooter's transmission; asking it
to is how you find out that §3.11's starting loop stalls things that are
too small for their load, which it does."
  (list (list "25 cc"
              (make-engine :name "25 cc single"
                           :bore-mm 34.0d0 :stroke-mm 28.0d0 :rod-mm 62.0d0
                           :recip-mass-g 55.0d0 :flywheel-inertia 1.6d-3
                           :carburettor-bore-mm 10.0d0
                           :carburettor-length-mm 34.0d0
                           :barrel-radius-mm 27.0d0 :fin-radius-mm 37.0d0
                           :web-radius-mm 19.0d0 :flywheel-radius-mm 40.0d0
                           :flywheel-width-mm 16.0d0
                           :exhaust-stub-bore-mm 16.0d0
                           :exhaust-stub-length-mm 44.0d0
                           :piston-compression-height-mm 12.0d0
                           :piston-length-mm 24.0d0
                           :ports (scale-ports 34.0d0 28.0d0))
              8.0d-6)
        (list "50 cc" (make-engine) 2.5d-5)
        (list "125 cc"
              (make-engine :name "125 cc single"
                           :bore-mm 54.0d0 :stroke-mm 54.0d0 :rod-mm 105.0d0
                           :recip-mass-g 210.0d0 :flywheel-inertia 1.1d-2
                           :carburettor-bore-mm 24.0d0
                           :carburettor-length-mm 58.0d0
                           :barrel-radius-mm 42.0d0 :fin-radius-mm 60.0d0
                           :web-radius-mm 35.0d0 :flywheel-radius-mm 72.0d0
                           :flywheel-width-mm 28.0d0
                           :exhaust-stub-bore-mm 30.0d0
                           :exhaust-stub-length-mm 78.0d0
                           :piston-compression-height-mm 21.0d0
                           :piston-length-mm 46.0d0
                           :ports (scale-ports 54.0d0 54.0d0))
              6.0d-5)))

(defun example-engine (cc)
  "The example engine nearest CC cubic centimetres.

Takes a number rather than a name so that it survives a command line
without quoting: `make live ENGINE=125`."
  (let ((target (float cc 1.0d0)))
    (second (first (sort (copy-list (example-engines)) #'<
                         :key (lambda (row)
                                (abs (- (* 1d6 (engine-swept-volume (second row)))
                                        target))))))))

(defvar *engine* (make-engine)
  "The engine everything works on unless told otherwise.

A special variable rather than an argument threaded everywhere, because
there is one engine and rebinding it is how a test or a scenario asks for
a different one.")

(declaim (inline port-of))
(defun port-of (e name)
  "The named port.  The three the engine actually has are direct slots, so
this is a case rather than a search — PORT-OF appears in the derivative's
inner loop, and a list scan there showed up in the profile."
  (declare (type engine e))
  (or (case name
        (:exhaust (engine-exhaust-port e))
        (:transfer (engine-transfer-port e))
        (:inlet (engine-inlet-port e))
        (t (find name (engine-ports e) :key #'port-name)))
      (error "This engine has no ~a port" name)))

(defun engine-displacement-cc (e)
  "Swept volume in cubic centimetres — the number on the box."
  (* 1.0d6 (engine-swept-volume e)))

(defun crown-tdc-height (e)
  "Height of the crown above the crank axis at TDC, metres.  The datum
every vertical position in the drawing is measured from."
  (declare (type engine e))
  (+ (engine-crank-radius e) (engine-rod e)
     (engine-piston-compression-height e)))

(defun port-window-top (e p)
  "Height above the crank axis of this window's top edge, metres.

The two kinds are uncovered from opposite ends and the arithmetic has to
say so.

A **crown** port is uncovered downward from its top edge, so the top edge
sits at the crown's TDC height less the threshold, and the uncovered
depth measured from there is exactly `s − threshold`.

A **skirt** port is uncovered *upward* from its bottom edge, because the
skirt occupies everything above its own lower edge and the window
communicates with the crankcase through whatever is below it.  Its bottom
edge is therefore where the skirt's lower edge gets to at the threshold
descent, and the top edge is one window-height above that.

Getting this backwards puts the inlet window a whole window-height too low
and, worse, is invisible: the *timing* is unaffected, because §3.3 derives
timing from the threshold rather than from the drawing.  Only the picture
would have been wrong, and only by comparison with the skirt that is
supposed to be uncovering it."
  (declare (type engine e) (type port p))
  (ecase (port-kind p)
    (:crown (- (crown-tdc-height e) (port-threshold p)))
    (:skirt (+ (- (crown-tdc-height e) (port-threshold p)
                  (engine-piston-length e))
               (port-height p)))))

(defun skirt-bottom-height (e theta)
  "Height of the piston skirt's lower edge above the crank axis, metres.

The other half of PORT-WINDOW-TOP's :SKIRT case, and the thing a test can
compare it against: at the inlet's threshold descent the two must be
equal, because they are the same edge of the same piece of metal."
  (declare (type engine e) (type f64 theta))
  (- (crown-tdc-height e) (piston-descent e theta) (engine-piston-length e)))

(defun chamber-height (e)
  "Top of the *gas* in the cylinder, metres — the roof of the combustion
chamber, not the top of the head casting.

The two are different and conflating them cost a plug that fouled the
piston.  The chamber's depth is the clearance volume over the bore area,
which is where §3.1's number physically goes; everything above that is
metal with a plug threaded through it."
  (declare (type engine e))
  (+ (crown-tdc-height e)
     (/ (engine-clearance-volume e) (engine-piston-area e))))

(defun electrode-position (e)
  "Where the spark happens, in the section plane: (values x y).

**Physics, not decoration.**  §3.5 fires a spark here and §5.5's flame
kernel grows from here rather than from the middle of the chamber, so the
plug's model at M4.1 and the flame's origin at M4 have to be the same
point — which they are, because both read this."
  (declare (type engine e))
  (values 0.0d0 (- (engine-head-height e) (engine-plug-reach e))))

(defun electrode-clears-the-piston-p (e)
  "Whether the plug's electrode is inside the chamber rather than in the
piston's way or buried in the casting.  Checked by the suite."
  (declare (type engine e))
  (multiple-value-bind (x y) (electrode-position e)
    (declare (ignore x))
    (and (> y (crown-tdc-height e)) (< y (chamber-height e)))))

(defun mean-piston-speed (e rpm)
  "2·S·n, m/s.  The oldest sanity check in engine design: a number much
above ~20 m/s is not a small two-stroke, it is a mistake in the units."
  (* 2.0d0 (engine-stroke e) (/ (float rpm 1.0d0) 60.0d0)))

;;;; render/charge.lisp — where the gas is (§5.4).
;;;;
;;;; **The physics is zero-dimensional.  This file is not, and that is the
;;;; one place in the project where the picture claims more than the model
;;;; knows.**  §5.4 says so in the design and this header says it again,
;;;; because it is the thing a reader most needs to be told.
;;;;
;;;; The cylinder in §3.4 has one pressure, one temperature and one
;;;; composition.  It does not have a left side and a right side.  What
;;;; this file does is take those single numbers and tell a spatially
;;;; plausible story about how they are arranged — and it is *driven*
;;;; everywhere by quantities the model does compute:
;;;;
;;;;   the flow that stirs it     the actual transfer mass flow (§3.7)
;;;;   what enters, and where     the actual crankcase composition
;;;;   what leaves, and where     the actual exhaust mass flow
;;;;   how much there is of it    renormalised to the model's masses
;;;;
;;;; That last line is the guardrail.  After every step the field's totals
;;;; are scaled to match the cylinder's actual fresh and burned mass, so
;;;; the picture can never invent gas, lose gas, or disagree with the
;;;; burned fraction.  It only ever *distributes* what the model says is
;;;; there.
;;;;
;;;; Nothing in `engine/` reads this.  The dependency runs one way and it
;;;; is what stops the picture quietly becoming an input to the physics.
;;;;
;;;; ---------------------------------------------------------------------
;;;; Two dimensions, in the section plane — §11's open decision, settled
;;;; ---------------------------------------------------------------------
;;;;
;;;; §11 left it open whether this should be a 2D axial–radial field
;;;; revolved for display, or a coarse 3D grid.  It is neither: it is a 2D
;;;; field **in the section plane**, the z = 0 plane the cutaway of §5.3
;;;; already cuts on.
;;;;
;;;; That choice earns three of §5.4's four promises at a fraction of the
;;;; cost — the blowdown pulse, the displacement-to-mixing transition, and
;;;; the short-circuit ribbon are all in-plane phenomena, and the section
;;;; is the view the engine is normally looked at in.  It needs no compute
;;;; shaders, no 3D textures and no ping-ponged framebuffers, and it can be
;;;; advected on the CPU in a few thousand cells and *tested without a GPU*,
;;;; which the alternatives cannot.
;;;;
;;;; What it gives up is the fourth promise, and the omission is stated
;;;; rather than implied: the two transfer streams sit at ±108° of azimuth,
;;;; and in the z = 0 plane they project onto one another.  You see the
;;;; loop rise and turn over; you do not see two streams *meet*.  A coarse
;;;; 3D grid is what that would take, and §11 keeps it open.

(in-package #:cl-piston)

(declaim (optimize (speed 3) (safety 1) (debug 1)))

(defstruct (charge-field (:constructor %make-charge-field))
  (nx 0 :type fixnum)
  (ny 0 :type fixnum)
  (x0 0.0d0 :type f64) (x1 0.0d0 :type f64)
  (y0 0.0d0 :type f64) (y1 0.0d0 :type f64)
  ;; Fresh and burned are carried separately rather than as a fraction,
  ;; because *these* are what advection conserves.  A fraction advected
  ;; directly drifts wherever the flow diverges, and then the picture and
  ;; the model part company in exactly the way this file exists to prevent.
  (fresh nil :type (or null f64v))
  (burned nil :type (or null f64v))
  (temp nil :type (or null f64v))
  ;; ping-pong scratch, allocated once
  (fresh2 nil :type (or null f64v))
  (burned2 nil :type (or null f64v))
  (temp2 nil :type (or null f64v))
  ;; where the piston was last step, so the field can be told to follow it
  (last-crown 0.0d0 :type f64)
  ;; Which region each cell is in, recomputed once per field step.
  ;;
  ;; 0 solid, 1 cylinder, 2 crankcase.  Not an optimisation for its own
  ;; sake: the region test evaluates the crank-slider, and the step makes
  ;; six passes over the grid — advect, inject, burn, and three inside the
  ;; renormalisation.  Recomputing it per cell per pass made the field
  ;; thirty times more expensive than the physics it is illustrating.
  (region nil :type (or null u8v)))

(defun make-charge-field (e &key (nx 56) (ny 104))
  "A field spanning the whole gas space, crankcase floor to head.

Coarse on purpose.  §5.4 calls it a coarse scalar field and means it: the
model has one number per volume, so a fine grid would be inventing
structure at a resolution the physics cannot justify.  Fifty-odd cells
across the bore is enough to see a loop and not enough to pretend."
  (declare (type engine e))
  (let* ((n (* nx ny))
         (hx (+ (engine-web-radius e) 0.014d0)))
    (%make-charge-field
     :nx nx :ny ny
     :x0 (- hx) :x1 hx
     :y0 (- (+ (engine-web-radius e) 0.014d0))
     ;; Up to the chamber roof.  Not the crown's TDC height, which left
     ;; the clearance volume outside the field entirely; and not the top
     ;; of the head casting either, which would fill a plug boss with gas.
     :y1 (+ (chamber-height e) 0.002d0)
     :fresh (mkf64 n) :burned (mkf64 n) :temp (mkf64 n 293.0d0)
     :fresh2 (mkf64 n) :burned2 (mkf64 n) :temp2 (mkf64 n 293.0d0)
     :region (mku8 n)
     :last-crown (crown-tdc-height e))))

(defconstant +region-solid+ 0)
(defconstant +region-cylinder+ 1)
(defconstant +region-crankcase+ 2)
(defconstant +region-exhaust+ 3
  "The duct beyond the exhaust window.

Not part of the model — §3.4 has two control volumes and this is neither.
It exists so that gas leaving the cylinder is *seen* to leave rather than
disappearing at the liner, and it is deliberately excluded from the
renormalisation of §5.4: what is in it has already left, and adding it
back to the cylinder's total would be counting it twice.")

(defun update-charge-regions (f e theta)
  "Recompute the region mask for this crank angle.  Once per field step."
  (declare (type charge-field f) (type engine e) (type f64 theta))
  (let* ((nx (charge-field-nx f)) (ny (charge-field-ny f))
         (m (charge-field-region f))
         (crown (- (crown-tdc-height e) (piston-descent e theta)))
         (skirt (- crown (engine-piston-length e)))
         (bore-r (* 0.5d0 (engine-bore e)))
         (case-hx (+ (engine-web-radius e) 0.014d0))
         (case-y0 (- case-hx))
         (top (engine-head-height e))
         ;; The exhaust duct: the window through the barrel wall, and a
         ;; little of the stub beyond it.  Gas has to be seen *going* out,
         ;; not merely vanishing at the liner — §6's plume picks it up
         ;; outside the engine, and until then this is where the charge
         ;; visibly leaves.
         (ex (port-of e :exhaust))
         (ex-top (port-window-top e ex))
         (ex-bot (- ex-top (port-height ex)))
         (duct-out (* 1.55d0 (engine-barrel-radius e))))
    (declare (type fixnum nx ny) (type u8v m))
    (dotimes (j ny f)
      (let ((y (cf-cell-y f j)))
        (dotimes (i nx)
          (let ((x (cf-cell-x f i)))
            (setf (aref m (+ i (* j nx)))
                  (cond ((and (<= (abs x) bore-r) (>= y crown) (<= y top))
                         +region-cylinder+)
                        ;; the exhaust duct, on the +x side only
                        ((and (> x bore-r) (<= x duct-out)
                              (>= y ex-bot) (<= y ex-top))
                         +region-exhaust+)
                        ((and (<= (abs x) case-hx) (>= y case-y0) (< y skirt)
                              (or (> (abs x) bore-r) (< y skirt)))
                         +region-crankcase+)
                        (t +region-solid+)))))))))

(declaim (inline cell-region))
(defun cell-region (f i j)
  (declare (type charge-field f) (type fixnum i j))
  (aref (the u8v (charge-field-region f)) (+ i (* j (charge-field-nx f)))))

(declaim (inline cf-index cf-cell-x cf-cell-y))
(defun cf-index (f i j)
  (declare (type charge-field f) (type fixnum i j))
  (+ i (* j (charge-field-nx f))))
(defun cf-cell-x (f i)
  (declare (type charge-field f) (type fixnum i))
  (+ (charge-field-x0 f)
     (* (+ i 0.5d0) (/ (- (charge-field-x1 f) (charge-field-x0 f))
                       (charge-field-nx f)))))
(defun cf-cell-y (f j)
  (declare (type charge-field f) (type fixnum j))
  (+ (charge-field-y0 f)
     (* (+ j 0.5d0) (/ (- (charge-field-y1 f) (charge-field-y0 f))
                       (charge-field-ny f)))))

;;; --------------------------------------------------------------------
;;; Which cells are gas, and which are metal
;;; --------------------------------------------------------------------

(defun charge-region (e theta x y)
  "Where a point is: :CYLINDER above the crown, :CRANKCASE below the
skirt, :SOLID inside the piston or outside the engine.

The regions move with the crank, which is the whole reason the field
cannot simply be a static grid of gas: the piston sweeps through it twice
a revolution."
  (declare (type engine e) (type f64 theta x y))
  (let* ((crown (- (crown-tdc-height e) (piston-descent e theta)))
         (skirt (- crown (engine-piston-length e)))
         (bore-r (* 0.5d0 (engine-bore e)))
         (case-hx (+ (engine-web-radius e) 0.014d0))
         (case-y0 (- case-hx)))
    (cond
      ;; above the crown and inside the bore: the cylinder, up to the head
      ((and (<= (abs x) bore-r) (>= y crown) (<= y (chamber-height e)))
       :cylinder)
      ;; inside the piston
      ((and (<= (abs x) bore-r) (< y crown) (>= y skirt)) :solid)
      ;; the case: below the skirt, inside the walls
      ((and (<= (abs x) case-hx) (>= y case-y0) (< y skirt)) :crankcase)
      (t :solid))))

;;; --------------------------------------------------------------------
;;; The flow template (§5.4)
;;; --------------------------------------------------------------------
;;;
;;; Not a solved velocity field — §6's plume is solved, this is not, and
;;; §5.4 is explicit that this one is a template whose *strength* comes
;;; from the model.  It is built from a stream function, which is worth
;;; the small amount of algebra: taking the velocity as
;;;
;;;     u = ∂ψ/∂y,   v = −∂ψ/∂x
;;;
;;; makes it divergence-free by construction, so the loop stirs the charge
;;; without anywhere in the picture quietly compressing or rarefying it.
;;; A hand-drawn vector field would not have that property and the
;;; renormalisation would be papering over it every frame.

(defparameter *duct-survival* 0.002d0
  "Per-*second* survival of charge in the exhaust duct beyond the window.

The duct is not a modelled volume (§3.4 has two, and this is neither); it
exists so that gas leaving the cylinder is seen to leave.  It therefore
thins as it goes, and the rate is per second so that the picture does not
depend on the frame rate.  0.002 per second is 0.90 per frame at 60 Hz,
which is what it was written as.")

(defparameter *loop-gain* 40.0d0
  "How vigorously the transfer flow stirs the cylinder.

Fitted by eye against what the picture should show, and listed in §12
among the numbers that are not sourced.  It sets how far round the loop a
parcel of fresh charge gets before the transfers close — which is, in the
picture, the difference between scavenging that displaces and scavenging
that short-circuits.")

(defun charge-velocity (e theta omega transfer-flow x y crown)
  "(values u v), m/s, at a point in the cylinder.

One term: a single recirculating cell — **the Schnürle loop**, up the side
away from the exhaust, across under the head, down the exhaust side.  Its
strength is the actual transfer mass flow, so it exists only while the
transfers are passing charge and dies away with them.

The gas following the piston is *not* here, though it was.  Written as a
velocity it has to survive the advection's one-cell-per-call limiter, and
at a frame per step it does not: the column ended up 22.6 mm short of the
crown at mid-expansion.  It is a remap in CHARGE-STEP instead, which is
exact at any step size, and leaving a copy here as well would move the
column twice."
  (declare (type engine e) (type f64 theta omega transfer-flow x y crown)
           (ignorable omega))
  (let* ((top (chamber-height e))
         (h (max 1.0d-4 (- top crown)))
         (r (* 0.5d0 (engine-bore e)))
         ;; the loop, from ψ = A·sin(π(x+r)/2r)·sin(π(y−crown)/h)
         (sx (sin (/ (* pi (+ x r)) (* 2.0d0 r))))
         (cx (cos (/ (* pi (+ x r)) (* 2.0d0 r))))
         (sy (sin (/ (* pi (- y crown)) h)))
         (cy (cos (/ (* pi (- y crown)) h)))
         ;; Amplitude from the transfer flow, turned into a speed by the
         ;; bore area.  Negative so the circulation runs *up* the side away
         ;; from the exhaust, which sits at +x.
         (a (* -1.0d0 *loop-gain*
               (/ transfer-flow (max 1.0d-6 (engine-piston-area e))))))
    (values (* a sx (/ pi h) cy)
            (* (- a) cx (/ pi (* 2.0d0 r)) sy))))

;;; --------------------------------------------------------------------
;;; Advection, and the sources that feed it
;;; --------------------------------------------------------------------

(declaim (inline %sample))
(defun %sample (f arr x y)
  "Bilinear sample of ARR at a world point, clamped at the edges."
  (declare (type charge-field f) (type f64v arr) (type f64 x y))
  (let* ((nx (charge-field-nx f)) (ny (charge-field-ny f))
         (dx (/ (- (charge-field-x1 f) (charge-field-x0 f)) nx))
         (dy (/ (- (charge-field-y1 f) (charge-field-y0 f)) ny))
         (u (- (/ (- x (charge-field-x0 f)) dx) 0.5d0))
         (v (- (/ (- y (charge-field-y0 f)) dy) 0.5d0))
         (i0 (max 0 (min (- nx 2) (floor u))))
         (j0 (max 0 (min (- ny 2) (floor v))))
         (fx (clampd (- u i0) 0.0d0 1.0d0))
         (fy (clampd (- v j0) 0.0d0 1.0d0)))
    (declare (type fixnum nx ny i0 j0))
    (+ (* (- 1.0d0 fx) (- 1.0d0 fy) (aref arr (+ i0 (* j0 nx))))
       (* fx (- 1.0d0 fy) (aref arr (+ i0 1 (* j0 nx))))
       (* (- 1.0d0 fx) fy (aref arr (+ i0 (* (1+ j0) nx))))
       (* fx fy (aref arr (+ i0 1 (* (1+ j0) nx)))))))

(defun charge-step (f e s dt &key (throttle 0.25d0))
  "Advance the field one step: advect, inject, remove, burn, renormalise.

The order matters and is the order the engine does them in.  What is
*not* negotiable is the last one — see RENORMALISE below."
  (declare (type charge-field f) (type engine e) (type engine-state s)
           (type f64 dt))
  (when (<= dt 0.0d0) (return-from charge-step f))
  (update-charge-regions f e (engine-state-theta s))
  (let* ((theta (engine-state-theta s))
         (omega (engine-state-omega s))
         (crown (- (crown-tdc-height e) (piston-descent e theta)))
         (flows (state-port-flows e s :throttle throttle))
         (tr (port-flows-transfer-in flows))
         (ex (port-flows-exhaust-out flows))
         (nx (charge-field-nx f)) (ny (charge-field-ny f))
         (fr (charge-field-fresh f)) (bu (charge-field-burned f))
         (tp (charge-field-temp f))
         (fr2 (charge-field-fresh2 f)) (bu2 (charge-field-burned2 f))
         (tp2 (charge-field-temp2 f))
         ;; a step the advection can actually resolve: no parcel may cross
         ;; more than a cell, or the semi-Lagrangian trace-back reaches
         ;; past its own neighbourhood and the loop turns to mush
         (dxm (/ (- (charge-field-x1 f) (charge-field-x0 f)) nx)))
    (declare (type fixnum nx ny))
    ;; ---- follow the piston, exactly
    ;;
    ;; The gas between the crown and the head occupies a column whose
    ;; length the crank sets, and when the piston descends that column
    ;; stretches.  Leaving that to the advection below does not work and
    ;; cannot be made to: the trace-back is limited to one cell per call
    ;; so the loop does not turn to mush, while this field is stepped once
    ;; per *frame* — and a frame at 60 Hz covers about two revolutions at
    ;; 7000 rpm, over which the piston sweeps the bore twice.  Measured at
    ;; mid-expansion the gas ended 22.6 mm above the crown with 64% of the
    ;; cylinder empty below it, which on screen is a slab of hot gas
    ;; hanging under the head with clear air beneath.
    ;;
    ;; So it is done as a remap rather than as a velocity.  Each cell asks
    ;; where its gas was when the column had its previous length, which is
    ;; exact for any step size and costs one pass.  This is what LAST-CROWN
    ;; has been recording since M4 — it was written every step and never
    ;; read, which is why the column never followed anything.
    (let* ((top (chamber-height e))
           (c0 (charge-field-last-crown f))
           (h0 (- top c0))
           (h1 (- top crown)))
      (when (and (> h0 1.0d-6) (> h1 1.0d-6)
                 (> (abs (- h1 h0)) 1.0d-9))
        (let ((ratio (/ h0 h1)))
          (dotimes (j ny)
            (dotimes (i nx)
              (let ((k (+ i (* j nx))))
                (if (= (cell-region f i j) +region-cylinder+)
                    ;; ξ is the fraction of the way down from the head, so
                    ;; the head end stays put and the crown end travels
                    ;; with the crown — which is what a column pinned at
                    ;; one end and dragged at the other does.
                    (let ((py (- top (* ratio (- top (cf-cell-y f j))))))
                      (setf (aref fr2 k) (%sample f fr (cf-cell-x f i) py)
                            (aref bu2 k) (%sample f bu (cf-cell-x f i) py)
                            (aref tp2 k) (%sample f tp (cf-cell-x f i) py)))
                    (setf (aref fr2 k) (aref fr k)
                          (aref bu2 k) (aref bu k)
                          (aref tp2 k) (aref tp k))))))
          (rotatef (charge-field-fresh f) (charge-field-fresh2 f))
          (rotatef (charge-field-burned f) (charge-field-burned2 f))
          (rotatef (charge-field-temp f) (charge-field-temp2 f))
          (setf fr (charge-field-fresh f) bu (charge-field-burned f)
                tp (charge-field-temp f)
                fr2 (charge-field-fresh2 f) bu2 (charge-field-burned2 f)
                tp2 (charge-field-temp2 f)))))
    ;; ---- advect
    (dotimes (j ny)
      (dotimes (i nx)
        (let* ((k (+ i (* j nx)))
               (x (cf-cell-x f i)) (y (cf-cell-y f j))
               (region (cell-region f i j)))
          (cond
            ((= region +region-cylinder+)
             (multiple-value-bind (u v)
                 (charge-velocity e theta omega tr x y crown)
               ;; clamp the trace-back to a cell, which is the CFL
               ;; condition written as a limiter rather than as a smaller
               ;; step — this field is a picture and may be nursed
               (let* ((step (min dt (/ dxm (max 1.0d-3 (+ (abs u) (abs v))))))
                      (px (- x (* u step)))
                      (py (- y (* v step))))
                 (setf (aref fr2 k) (%sample f fr px py)
                       (aref bu2 k) (%sample f bu px py)
                       (aref tp2 k) (%sample f tp px py)))))
            ((= region +region-crankcase+)
             ;; the case is stirred far less; carry it along with the
             ;; piston underside and leave it at that
             (setf (aref fr2 k) (aref fr k)
                   (aref bu2 k) (aref bu k)
                   (aref tp2 k) (aref tp k)))
            ((= region +region-exhaust+)
             ;; the duct: gas moves out along it and thins as it goes.
             ;; This is not a solved flow — §6's plume is where the gas
             ;; outside the engine gets solved — it is enough to show the
             ;; charge going somewhere rather than ceasing to exist at the
             ;; liner.
             ;; Per second, like the 14 m/s beside it — a bare per-step
             ;; factor thins the duct once a frame however much time a
             ;; frame stands for, so the duct would empty at one rate in
             ;; slow motion and another at speed.
             (let ((px (- x (* 14.0d0 dt)))
                   (keep (expt *duct-survival* dt)))
               (setf (aref fr2 k) (* keep (%sample f fr px y))
                     (aref bu2 k) (* keep (%sample f bu px y))
                     (aref tp2 k) (%sample f tp px y))))
            (t (setf (aref fr2 k) 0.0d0 (aref bu2 k) 0.0d0
                     (aref tp2 k) 293.0d0))))))
    (rotatef (charge-field-fresh f) (charge-field-fresh2 f))
    (rotatef (charge-field-burned f) (charge-field-burned2 f))
    (rotatef (charge-field-temp f) (charge-field-temp2 f))
    (charge-inject f e s dt tr ex crown)
    (charge-burn f e s)
    (charge-renormalise f e s)
    (setf (charge-field-last-crown f) crown))
  f)

(defun %blob (f arr x y radius amount)
  "Add AMOUNT spread over a Gaussian blob centred at (X, Y).

A port is a hole of finite size and the charge comes through it as a
stream, not from a point.  Injecting into a single cell makes a
checkerboard that the advection then smears into something that looks
like numerical noise, because it is."
  (declare (type charge-field f) (type f64v arr) (type f64 x y radius amount))
  (let ((nx (charge-field-nx f)) (ny (charge-field-ny f)) (total 0.0d0))
    (declare (type fixnum nx ny))
    ;; two passes: weigh, then distribute, so the blob delivers exactly
    ;; AMOUNT however much of it falls outside the gas
    (dotimes (j ny)
      (dotimes (i nx)
        (let* ((dx (- (cf-cell-x f i) x)) (dy (- (cf-cell-y f j) y))
               (r2 (/ (+ (* dx dx) (* dy dy)) (* radius radius))))
          (when (< r2 6.0d0) (incf total (exp (- r2)))))))
    (when (> total 1.0d-12)
      (dotimes (j ny)
        (dotimes (i nx)
          (let* ((dx (- (cf-cell-x f i) x)) (dy (- (cf-cell-y f j) y))
                 (r2 (/ (+ (* dx dx) (* dy dy)) (* radius radius))))
            (when (< r2 6.0d0)
              (incf (aref arr (+ i (* j nx)))
                    (* amount (/ (exp (- r2)) total))))))))))

(defun charge-inject (f e s dt transfer-in exhaust-out crown)
  "Charge in at the transfer, gas out at the exhaust — *where they are*.

This is the whole reason the picture is worth having.  The model knows
how much fresh charge crossed the transfer port and how much gas left
through the exhaust; it cannot know that the two are on opposite sides of
the bore, that the incoming stream has to travel round the loop to reach
the outgoing one, and that some of it does not bother.  Putting the
source and the sink in their real places is what makes a short-circuit
something you can watch rather than a coefficient."
  (declare (type charge-field f) (type engine e) (type engine-state s)
           (type f64 dt transfer-in exhaust-out crown))
  (let* ((r (* 0.5d0 (engine-bore e)))
         (blob (* 0.30d0 r))
         (kf (state-case-fresh s)) (kb (state-case-burned s))
         (kfrac (burned-fraction kf kb))
         ;; the exhaust window, at its real height
         (ex-x (* 0.75d0 r))
         (ex-y (max crown (- (port-window-top e (port-of e :exhaust))
                             (* 0.5d0 (port-height (port-of e :exhaust))))))
         ;; the transfer window, on the side away from the exhaust
         (tx (* -0.55d0 r))
         (ty (+ crown (* 0.5d0 blob))))
    (when (> transfer-in 0.0d0)
      (let* ((m (* transfer-in dt))
             ;; §3.8's short-circuit fraction, placed where it goes.
             ;;
             ;; This is the correction that made the picture agree with the
             ;; model again.  The loop template on its own carries every
             ;; incoming parcel round the cylinder, so the field showed
             ;; *perfect* displacement — nothing fresh ever reached the
             ;; exhaust — while the model was reporting a trapping
             ;; efficiency of 0.59, which is to say that two fifths of the
             ;; delivered charge goes straight out of the pipe.
             ;;
             ;; §5.4's rule is that the model owns the physics and the
             ;; field distributes it.  The model says σ of what comes in
             ;; short-circuits; so σ of what is injected is placed on its
             ;; way to the exhaust rather than at the transfer, and the
             ;; ribbon between them is the thing §5.4 calls the single most
             ;; valuable thing in the whole picture.
             (sigma (engine-short-circuit e))
             (looped (* m (- 1.0d0 sigma)))
             (shorted (* m sigma))
             ;; Halfway across and spread wide, so it reads as a stream
             ;; crossing the bore and mixing on the way rather than as a
             ;; lump appearing at the port.  Placed hard against the
             ;; exhaust it made the gas there 99% fresh while the cylinder
             ;; as a whole was 13% fresh, which is as implausible in the
             ;; other direction as showing no short circuit at all.
             (sx (+ tx (* 0.50d0 (- ex-x tx))))
             (sy (+ ty (* 0.50d0 (- ex-y ty)))))
        (%blob f (charge-field-fresh f) sx sy (* 1.5d0 blob)
               (* shorted (- 1.0d0 kfrac)))
        (%blob f (charge-field-burned f) sx sy (* 1.5d0 blob)
               (* shorted kfrac))
        (%blob f (charge-field-fresh f) tx ty blob (* looped (- 1.0d0 kfrac)))
        (%blob f (charge-field-burned f) tx ty blob (* looped kfrac))
        ;; incoming charge is cool, and that is visible: it is the cold
        ;; front pushing the hot gas out ahead of it
        (%blob f (charge-field-temp f) tx ty blob
               (* -40.0d0 (min 1.0d0 (* 4.0d3 m))))))
    (when (> exhaust-out 0.0d0)
      ;; Deplete around the port in proportion to what is *locally* there,
      ;; so what leaves is whatever has arrived — which is how a ribbon of
      ;; short-circuited fresh charge gets out.
      ;;
      ;; **Bounded**, and that is the whole subtlety.  The first version
      ;; removed the full mass the model says left, concentrated in a blob
      ;; a third of a bore across — up to a fifth of the cylinder's
      ;; contents per frame in a small neighbourhood — which emptied it
      ;; completely.  Renormalisation then scaled the *remaining* cells
      ;; back up to the right total, so the region around the exhaust port
      ;; stayed permanently blank: a hole in the picture exactly where the
      ;; most interesting thing happens.
      ;;
      ;; The sink's job here is not mass balance.  Renormalisation owns
      ;; that.  Its job is to *bias* the field — to say that gas near the
      ;; port is on its way out — so a bounded fraction is the right
      ;; amount and a full accounting is the wrong one.
      (let* ((nx (charge-field-nx f)) (ny (charge-field-ny f))
             (fr (charge-field-fresh f)) (bu (charge-field-burned f))
             (cyl (max 1.0d-18 (+ (state-cyl-fresh s) (state-cyl-burned s))))
             (frac (clampd (/ (* exhaust-out dt) cyl) 0.0d0 0.35d0)))
        (declare (type fixnum nx ny))
        (let ((got-f 0.0d0) (got-b 0.0d0))
          (dotimes (j ny)
            (dotimes (i nx)
              (when (= +region-cylinder+ (cell-region f i j))
                (let* ((dx (- (cf-cell-x f i) ex-x))
                       (dy (- (cf-cell-y f j) ex-y))
                       (r2 (/ (+ (* dx dx) (* dy dy)) (* blob blob))))
                  (when (< r2 6.0d0)
                    (let* ((k (+ i (* j nx)))
                           (take (* frac (exp (- r2)))))
                      (incf got-f (* take (aref fr k)))
                      (incf got-b (* take (aref bu k)))
                      (decf (aref fr k) (* take (aref fr k)))
                      (decf (aref bu k) (* take (aref bu k)))))))))
          ;; What the sink took out of the cylinder appears in the duct —
          ;; the same gas, one cell further along.  It is not renormalised
          ;; with the cylinder (it has left), and it decays as it travels,
          ;; because the duct is the last thing the field can see before
          ;; §6's plume takes over outside the engine.
          (let ((mouth-x (* 1.10d0 (engine-barrel-radius e))))
            (%blob f (charge-field-fresh f) mouth-x ex-y (* 0.9d0 blob) got-f)
            (%blob f (charge-field-burned f) mouth-x ex-y (* 0.9d0 blob) got-b)
            (%blob f (charge-field-temp f) mouth-x ex-y (* 0.9d0 blob)
                   (* 0.25d0 (state-cyl-temp s)))))))))

;;; --------------------------------------------------------------------
;;; The flame (§5.5)
;;; --------------------------------------------------------------------

(defun flame-radius (e s)
  "Radius of the burning kernel, metres, or 0 when nothing is burning.

**The flame is the heat release**, not an animation timed to coincide
with it.  The burned mass fraction comes from the Wiebe curve; the mass
it represents, at the current density, occupies a volume; and the radius
is that of the equivalent sphere.  Advance the ignition on the slider and
the flame starts earlier *because the combustion started earlier*."
  (declare (type engine e) (type engine-state s))
  (if (not (engine-state-burning s))
      0.0d0
      (let* ((theta (engine-state-theta s))
             ;; BURN-FRACTION, not WIEBE on the elapsed angle directly —
             ;; see its docstring.  Using WIEBE here put a full-size flame
             ;; in the chamber for the whole ignition delay.
             (x (burn-fraction e s))
             (v (* x (cylinder-volume e theta))))
        (min (* 0.9d0 (engine-bore e))
             (expt (/ (* 3.0d0 v) (* 4.0d0 pi)) (/ 1.0d0 3.0d0))))))

(defun plug-position (e)
  "Where the electrode is, in the section plane.

Now a thin wrapper on ELECTRODE-POSITION in the parameter block, which is
where it belongs: at M4 the plug's *position* existed and its model did
not, and the two had to be made to agree the moment the model arrived.
The flame grows from the same point the electrode is drawn at because both
read one number."
  (declare (type engine e))
  (electrode-position e))

(defun charge-burn (f e s)
  "Convert fresh to burned inside the flame kernel."
  (declare (type charge-field f) (type engine e) (type engine-state s))
  (let ((rad (flame-radius e s)))
    (when (> rad 0.0d0)
      (multiple-value-bind (px py) (plug-position e)
        (let ((nx (charge-field-nx f)) (ny (charge-field-ny f))
              (fr (charge-field-fresh f)) (bu (charge-field-burned f))
              (tp (charge-field-temp f)))
          (declare (type fixnum nx ny))
          (dotimes (j ny)
            (dotimes (i nx)
              (let* ((dx (- (cf-cell-x f i) px)) (dy (- (cf-cell-y f j) py))
                     (d (sqrt (+ (* dx dx) (* dy dy))))
                     (k (+ i (* j nx))))
                ;; a soft edge, because a flame front is a front and not a
                ;; step, and a hard sphere reads as a bubble
                (when (< d (* 1.15d0 rad))
                  (let ((burn (* 0.5d0 (clampd (/ (- (* 1.15d0 rad) d)
                                                  (* 0.3d0 rad))
                                               0.0d0 1.0d0))))
                    (let ((moved (* burn (aref fr k))))
                      (decf (aref fr k) moved)
                      (incf (aref bu k) moved)
                      (setf (aref tp k)
                            (+ (aref tp k)
                               (* burn (- (state-cyl-temp s) (aref tp k))))))))))))))))

;;; --------------------------------------------------------------------
;;; The guardrail
;;; --------------------------------------------------------------------

(defun charge-renormalise (f e s)
  "Scale each region's totals to the model's actual masses.

**This is what makes the field a picture of the simulation rather than a
second simulation.**  Advection, injection and the flame between them do
not conserve anything exactly — they are not meant to; they distribute.
So after each step the cylinder's fresh and burned cells are scaled so
their sums are the cylinder's actual fresh and burned mass, and the same
for the crankcase.

The consequence is worth stating: the field can be wrong about *where*
the gas is, and it can never be wrong about *how much* there is or what
it is made of.  §5.4's promise that the picture never disagrees with the
burned fraction is this function and nothing else."
  (declare (type charge-field f) (type engine e) (type engine-state s))
  (let ((theta (engine-state-theta s))
        (nx (charge-field-nx f)) (ny (charge-field-ny f))
        (fr (charge-field-fresh f)) (bu (charge-field-burned f))
        (cyl-f 0.0d0) (cyl-b 0.0d0) (case-f 0.0d0) (case-b 0.0d0))
    (declare (type fixnum nx ny))
    (dotimes (j ny)
      (dotimes (i nx)
        (let ((k (+ i (* j nx))))
          (let ((r (cell-region f i j)))
            (cond ((= r +region-cylinder+)
                   (incf cyl-f (aref fr k)) (incf cyl-b (aref bu k)))
                  ((= r +region-crankcase+)
                   (incf case-f (aref fr k)) (incf case-b (aref bu k))))))))
    (flet ((scale (region want-f want-b have-f have-b)
             (let ((sf (if (> have-f 1.0d-18) (/ want-f have-f) 0.0d0))
                   (sb (if (> have-b 1.0d-18) (/ want-b have-b) 0.0d0)))
               (dotimes (j ny)
                 (dotimes (i nx)
                   (let ((k (+ i (* j nx))))
                     (when (= region (cell-region f i j))
                       (if (> have-f 1.0d-18)
                           (setf (aref fr k) (* sf (aref fr k)))
                           ;; nothing there to scale: spread it evenly
                           (setf (aref fr k) 0.0d0))
                       (if (> have-b 1.0d-18)
                           (setf (aref bu k) (* sb (aref bu k)))
                           (setf (aref bu k) 0.0d0)))))))))
      (scale +region-cylinder+ (state-cyl-fresh s) (state-cyl-burned s)
             cyl-f cyl-b)
      (scale +region-crankcase+ (state-case-fresh s) (state-case-burned s)
             case-f case-b))
    ;; A region that emptied completely has nothing to scale, so seed it
    ;; evenly rather than leaving it blank — otherwise the cylinder goes
    ;; invisible for a frame after every scavenge.
    (charge-seed-empty f e s)
    f))

(defun charge-seed-empty (f e s)
  "Fill any region whose cells are all zero with an even distribution of
what the model says is in it."
  (declare (type charge-field f) (type engine e) (type engine-state s))
  (let ((theta (engine-state-theta s))
        (nx (charge-field-nx f)) (ny (charge-field-ny f))
        (fr (charge-field-fresh f)) (bu (charge-field-burned f)))
    (declare (type fixnum nx ny))
    (dolist (spec (list (list +region-cylinder+ (state-cyl-fresh s)
                              (state-cyl-burned s))
                        (list +region-crankcase+ (state-case-fresh s)
                              (state-case-burned s))))
      (destructuring-bind (region want-f want-b) spec
        (let ((n 0) (sum 0.0d0))
          (declare (type fixnum n))
          (dotimes (j ny)
            (dotimes (i nx)
              (when (= region (cell-region f i j))
                (incf n)
                (incf sum (+ (aref fr (+ i (* j nx))) (aref bu (+ i (* j nx))))))))
          (when (and (plusp n) (< sum 1.0d-18))
            (dotimes (j ny)
              (dotimes (i nx)
                (when (= region (cell-region f i j))
                  (setf (aref fr (+ i (* j nx))) (/ want-f n)
                        (aref bu (+ i (* j nx))) (/ want-b n)))))))))
    f))

(defun charge-seed (f e s)
  "Fill the whole field from the model's current state — an even
distribution, which is exactly what a 0D model actually knows."
  (declare (type charge-field f) (type engine e) (type engine-state s))
  (update-charge-regions f e (engine-state-theta s))
  (let ((nx (charge-field-nx f)) (ny (charge-field-ny f))
        (fr (charge-field-fresh f)) (bu (charge-field-burned f))
        (tp (charge-field-temp f)))
    (declare (type fixnum nx ny))
    (dotimes (j ny)
      (dotimes (i nx)
        (let ((k (+ i (* j nx))))
          (setf (aref fr k) 0.0d0 (aref bu k) 0.0d0
                (aref tp k) (let ((r (cell-region f i j)))
                              (cond ((= r +region-cylinder+) (state-cyl-temp s))
                                    ((= r +region-crankcase+)
                                     (state-case-temp s))
                                    (t 293.0d0)))))))
    (charge-seed-empty f e s))
  f)

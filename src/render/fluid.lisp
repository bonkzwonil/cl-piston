;;;; fluid.lisp — §6, the exhaust plume.
;;;;
;;;; The engine does not end at the exhaust port.  What leaves it is hot,
;;;; dirty and buoyant, and what it then does is a fluid dynamics problem
;;;; in its own right — one that is *visible*, unlike everything inside
;;;; the cylinder.  So it is simulated rather than faked: no sprites, no
;;;; particle system with a hand-drawn curve, no scrolling noise.  A
;;;; velocity field over the air around the engine, solved.
;;;;
;;;; This file owns the grid and the order of the stages.  The arithmetic
;;;; is in fluid-glsl.lisp, one compute shader per stage.
;;;;
;;;; Everything here can be read back.  That is not a debugging
;;;; convenience but the reason the milestone is testable at all: §2 says
;;;; headless is the test path, and a fluid solver whose only output is a
;;;; picture is a fluid solver nobody can check.  FLUID-READ pulls any
;;;; field into a Lisp array, and the tests measure the divergence the
;;;; projection leaves behind rather than trusting that it ran.

(in-package #:cl-piston)

;;; --------------------------------------------------------------------
;;; The domain
;;; --------------------------------------------------------------------
;;;
;;; Sized from the engine rather than typed in, like everything else here.
;;; The box has to hold three things: the engine itself, enough room in
;;; +x for the jet to leave the stub and lose its momentum, and enough
;;; height above it for the plume to rise and spread — §6.3's "it fills
;;; the screen" is a claim about this box being big enough that filling it
;;; is what happens rather than something arranged.

(defparameter *fluid-cells-x* 72
  "Grid resolution along x.  The other two axes are *derived* from the
domain so that the cells come out cubic, and that is not a convenience:
every gradient in every kernel divides by a single cell size, so a
non-cubic cell makes each one wrong by a different factor per axis, and
the result still looks like a plume.  Chosen so the stub bore spans about
six cells — fewer and the jet is a square.  §6.1's 128 is the shape to
grow into once there is a frame budget to measure it against.")

(defstruct (fluid (:constructor %make-fluid))
  (nx 0 :type fixnum) (ny 0 :type fixnum) (nz 0 :type fixnum)
  (origin (v3 0 0 0) :type vec3)        ; metres, corner of cell (0,0,0)
  (h 0.0d0 :type double-float)          ; cell size, metres
  ;; ping-pong pairs: every kernel reads one and writes the other
  (vel 0 :type unsigned-byte) (vel2 0 :type unsigned-byte)
  (dens 0 :type unsigned-byte) (dens2 0 :type unsigned-byte)
  (temp 0 :type unsigned-byte) (temp2 0 :type unsigned-byte)
  (press 0 :type unsigned-byte) (press2 0 :type unsigned-byte)
  (diverg 0 :type unsigned-byte)
  (solid 0 :type unsigned-byte)
  ;; Simulated time owed to the air but not yet walked — see FLUID-ADVANCE.
  (clock 0.0d0 :type double-float)
  ;; programs
  ;; Two variants of each, because a GLSL image binding carries its
  ;; format and an r16f texture cannot be written through an rgba16f
  ;; one.  Same source, one substitution.
  (p-advect-v 0 :type unsigned-byte) (p-advect-s 0 :type unsigned-byte)
  (p-maccormack-v 0 :type unsigned-byte) (p-maccormack-s 0 :type unsigned-byte)
  (p-forces 0 :type unsigned-byte)
  (p-divergence 0 :type unsigned-byte)
  (p-jacobi 0 :type unsigned-byte)
  (p-project 0 :type unsigned-byte)
  (p-inject 0 :type unsigned-byte)
  (p-clear 0 :type unsigned-byte))

(defparameter *fluid-ambient-temperature* 293.0d0
  "Air around the engine, K.  Buoyancy is driven by the difference from
this, so it is the zero of the only force that matters.")

(defparameter *fluid-jacobi-iterations* 40
  "Jacobi sweeps per projection.

A frame-budget number, not a convergence one.  Jacobi is a local
smoother, so the sweeps needed grow with the grid: at a fixed forty the
residual falls 87x at cells-x 48, 53x at 72 and 38x at 96, while at
cells-x 72 going 10 -> 40 -> 120 -> 400 sweeps gives 12x, 53x, 175x,
359x.  Forty is where the picture stops improving faster than the frame
time gets worse.  The tests measure what is left rather than assuming
this is enough, and they check the *trend* — a solver with inconsistent
operators stalls near 1x however long it runs.")

(defparameter *fluid-buoyancy* 0.0022d0
  "beta, m/s^2 per kelvin.  Exhaust leaves at 500-700 C against 20 C air
(§3.12), so this is a rise of order 1 m/s^2 on the freshest gas — enough
to turn the jet upward within a few stub lengths, which is what standing
behind a two-stroke looks like.")

(defparameter *fluid-weight* 0.12d0
  "alpha, m/s^2 per unit density.  Soot loading pulls down against the
heat; without it a smoky plume rises exactly as fast as a clean one,
which is wrong in the direction that matters — a rich two-stroke's
haze hangs.")

(defparameter *fluid-confinement* 12.0d0
  "epsilon for vorticity confinement.  Large-looking because it is
multiplied by the cell size, which is millimetres.")

(defparameter *fluid-dissipation* 0.835d0
  "Per-*second* survival of the smoke density.  Not physics — the real
thing disperses below the grid rather than disappearing — but a field
that only ever accumulates eventually whites out the screen, and
dispersal this coarse grid cannot represent has to go somewhere.

Per second, and the unit is the whole point.  Written as a per-*step*
constant, which it was, decay happens once a frame however much time a
frame stands for, while everything else in the solver — advection,
buoyancy, confinement, and the injection itself — scales with the step
as a rate should.  Slowing the simulation down then shrinks what goes in
without shrinking what comes out, and the plume starves: over the same
two seconds of simulated time the peak density went 45.2 at 1x, 2.5 at
0.15x and 0.30 at 0.05x, which on screen is an engine that stops smoking
as soon as you slow it down to look at it.

0.835 per second is 0.997 per frame at 60 Hz, so a window at 1x sees
what it always saw.")

(defun fluid-domain (e)
  "The box the plume lives in, as (values origin size), metres.

Derived from the stub outlet: the jet leaves there along +x, so the box
runs from behind the engine to well past the mouth, and from below the
crankcase to well above the head."
  (let* ((mouth-x (+ (* 0.92d0 (engine-barrel-radius e))
                     (engine-exhaust-stub-length e)))
         (top (engine-head-height e))
         ;; Three stub-lengths of clear air past the mouth for the jet to
         ;; spend itself in, and twice the engine's height above it for
         ;; the plume to climb.
         (x0 (- (* 2.2d0 (engine-barrel-radius e))))
         (x1 (+ mouth-x (* 3.0d0 (engine-exhaust-stub-length e))))
         (y0 (- (* 1.6d0 (engine-barrel-radius e))))
         (y1 (+ top (* 1.8d0 top)))
         (z (* 2.6d0 (engine-barrel-radius e))))
    (values (v3 x0 y0 (- z)) (v3 (- x1 x0) (- y1 y0) (* 2 z)))))

(defun %substitute-format (source format)
  "Replace @FORMAT@ in SOURCE.  The image format qualifier in GLSL is part
of the declaration and cannot be a uniform, so the one kernel that has to
serve both a vec4 field and a scalar one is compiled twice."
  (let ((tag "@FORMAT@") (out source))
    (loop for i = (search tag out)
          while i
          do (setf out (concatenate 'string (subseq out 0 i) format
                                    (subseq out (+ i (length tag))))))
    out))

(defun %fluid-texture (nx ny nz format &key (filter :linear))
  (let ((tex (gl:gen-texture)))
    (gl:bind-texture :texture-3d tex)
    (%gl:tex-storage-3d :texture-3d 1 format nx ny nz)
    (gl:tex-parameter :texture-3d :texture-min-filter filter)
    (gl:tex-parameter :texture-3d :texture-mag-filter filter)
    ;; Clamp on every axis.  A wrapped read at the domain edge would hand
    ;; the far side of the box back as though it were next door, and the
    ;; plume would leave the top and arrive at the bottom.
    (gl:tex-parameter :texture-3d :texture-wrap-s :clamp-to-edge)
    (gl:tex-parameter :texture-3d :texture-wrap-t :clamp-to-edge)
    (gl:tex-parameter :texture-3d :texture-wrap-r :clamp-to-edge)
    tex))

(defun fluid-grid-for (engine nx)
  "The cell counts that make cubic cells over ENGINE's domain, given NX."
  (multiple-value-bind (origin size) (fluid-domain engine)
    (declare (ignore origin))
    (let ((h (/ (v3x size) nx)))
      (list nx
            (max 1 (round (/ (v3y size) h)))
            (max 1 (round (/ (v3z size) h)))))))

(defun make-fluid (&key (engine *engine*) (cells-x *fluid-cells-x*) cells)
  "Allocate the grid and compile the kernels.  Requires a current context.

CELLS-X sets the resolution and the rest is derived; CELLS overrides the
lot, which only the tests want."
  (destructuring-bind (nx ny nz) (or cells (fluid-grid-for engine cells-x))
    (multiple-value-bind (origin size) (fluid-domain engine)
      ;; VEC3 is single-float — it is a graphics type — and every length
      ;; in the engine model is double.  The cell size is used as both, so
      ;; it is pinned to double here rather than left to whichever
      ;; expression touched it last.
      (let* ((h (float (/ (v3x size) nx) 1.0d0))
             (f (%make-fluid
                 :nx nx :ny ny :nz nz :origin origin :h h
                 :vel   (%fluid-texture nx ny nz :rgba16f)
                 :vel2  (%fluid-texture nx ny nz :rgba16f)
                 :dens  (%fluid-texture nx ny nz :r16f)
                 :dens2 (%fluid-texture nx ny nz :r16f)
                 :temp  (%fluid-texture nx ny nz :r16f)
                 :temp2 (%fluid-texture nx ny nz :r16f)
                 :press (%fluid-texture nx ny nz :r16f)
                 :press2 (%fluid-texture nx ny nz :r16f)
                 :diverg (%fluid-texture nx ny nz :r16f)
                 ;; Nearest on the obstacle: a casting either is or is not
                 ;; there, and an interpolated half-solid cell is a wall
                 ;; the fluid can partly flow through.
                 :solid (%fluid-texture nx ny nz :r16f :filter :nearest))))
        (flet ((compute (body &optional (format "rgba16f"))
                 (link-compute-program
                  (concatenate 'string *fluid-preamble*
                               (%substitute-format body format)))))
          (setf (fluid-p-advect-v f)     (compute *fluid-advect-glsl* "rgba16f")
                (fluid-p-advect-s f)     (compute *fluid-advect-glsl* "r16f")
                (fluid-p-maccormack-v f) (compute *fluid-maccormack-glsl* "rgba16f")
                (fluid-p-maccormack-s f) (compute *fluid-maccormack-glsl* "r16f")
                (fluid-p-forces f)     (compute *fluid-forces-glsl*)
                (fluid-p-divergence f) (compute *fluid-divergence-glsl*)
                (fluid-p-jacobi f)     (compute *fluid-jacobi-glsl*)
                (fluid-p-project f)    (compute *fluid-project-glsl*)
                (fluid-p-inject f)     (compute *fluid-inject-glsl*)
                (fluid-p-clear f)      (compute *fluid-clear-glsl*)))
        ;; The cell is cubic by construction on x; check the other two
        ;; agree, because a non-cubic cell silently makes every gradient
        ;; in every kernel wrong by a different factor per axis.
        (let ((hy (float (/ (v3y size) ny) 1.0d0))
              (hz (float (/ (v3z size) nz) 1.0d0)))
          ;; An integer cell count cannot divide an arbitrary length
          ;; exactly, so the achievable tolerance is half a cell spread
          ;; over the axis — 0.5/n relative.  Anything worse than that
          ;; means the caller passed CELLS by hand and got it wrong.
          (unless (and (< (abs (- hy h)) (* (/ 0.5d0 ny) h 1.1d0))
                       (< (abs (- hz h)) (* (/ 0.5d0 nz) h 1.1d0)))
            (warn "fluid: cells are not cubic (~,4f ~,4f ~,4f m) — every ~
                   gradient assumes they are" h hy hz)))
        ;; The obstacle field is *not* touched by FLUID-RESET — it is
        ;; geometry, not state — so this is the only place it gets an
        ;; initial value, and it has to have one.  TEX-STORAGE-3D
        ;; allocates without defining the contents, and IS_SOLID reads
        ;; whatever was in that memory: the symptom is a domain with
        ;; obstacles scattered randomly through it, differing per run and
        ;; per machine, which does not look like a bug in a fluid solver.
        (fluid-clear-solid f)
        (fluid-reset f)
        f))))

(defun fluid-clear-solid (f)
  "No obstacles: open air everywhere."
  (declare (type fluid f))
  (%fluid-clear-scalar f (fluid-solid f) 0.0f0))

(defun destroy-fluid (f)
  (declare (type fluid f))
  (gl:delete-textures (list (fluid-vel f) (fluid-vel2 f)
                            (fluid-dens f) (fluid-dens2 f)
                            (fluid-temp f) (fluid-temp2 f)
                            (fluid-press f) (fluid-press2 f)
                            (fluid-diverg f) (fluid-solid f)))
  (dolist (p (list (fluid-p-advect-v f) (fluid-p-advect-s f)
                   (fluid-p-maccormack-v f) (fluid-p-maccormack-s f)
                   (fluid-p-forces f) (fluid-p-divergence f)
                   (fluid-p-jacobi f) (fluid-p-project f)
                   (fluid-p-inject f) (fluid-p-clear f)))
    (gl:delete-program p))
  (values))

;;; --------------------------------------------------------------------
;;; Dispatch
;;; --------------------------------------------------------------------

(defconstant +fluid-barrier+ #x28
  "GL_SHADER_IMAGE_ACCESS_BARRIER_BIT | GL_TEXTURE_FETCH_BARRIER_BIT.

Every stage writes an image and the next stage reads it as a texture, so
without this the next dispatch is free to read what was there before.
The failure is not a crash: it is a solver that is right on one machine
and subtly wrong on another, which is the worst kind.")

(defun %fluid-uniforms (f prog dt)
  (gl:use-program prog)
  (let ((loc (gl:get-uniform-location prog "u_size")))
    (when (>= loc 0)
      (%gl:uniform-3i loc (fluid-nx f) (fluid-ny f) (fluid-nz f))))
  (let ((loc (gl:get-uniform-location prog "u_h")))
    (when (>= loc 0) (gl:uniformf loc (float (fluid-h f) 1.0f0))))
  (let ((loc (gl:get-uniform-location prog "u_dt")))
    (when (>= loc 0) (gl:uniformf loc (float dt 1.0f0))))
  ;; The obstacle field is on the same unit in every kernel, because every
  ;; kernel needs it and a unit that moves is a unit that gets forgotten.
  (gl:active-texture :texture7)
  (gl:bind-texture :texture-3d (fluid-solid f))
  (let ((loc (gl:get-uniform-location prog "u_solid")))
    (when (>= loc 0) (gl:uniformi loc 7))))

(defun %bind-in (unit tex)
  (gl:active-texture (nth unit '(:texture0 :texture1 :texture2 :texture3
                                 :texture4 :texture5 :texture6)))
  (gl:bind-texture :texture-3d tex))

(defun %bind-out (unit tex format)
  (%gl:bind-image-texture unit tex 0 t 0 :write-only format))

(defun %fluid-dispatch (f)
  (%gl:dispatch-compute (ceiling (fluid-nx f) 8)
                        (ceiling (fluid-ny f) 8)
                        (ceiling (fluid-nz f) 4))
  (%gl:memory-barrier +fluid-barrier+))

(defmacro %swap (a b) `(rotatef ,a ,b))

(defun fluid-reset (f &key (ambient *fluid-ambient-temperature*))
  "Still air at ambient everywhere.  Leaves the obstacle field alone —
that is geometry, not state."
  (declare (type fluid f))
  (setf (fluid-clock f) 0.0d0)
  (%fluid-uniforms f (fluid-p-clear f) 0.0d0)
  (let ((loc (gl:get-uniform-location (fluid-p-clear f) "u_ambient")))
    (when (>= loc 0) (gl:uniformf loc (float ambient 1.0f0))))
  (dolist (set (list (list (fluid-vel f) (fluid-dens f) (fluid-temp f))
                     (list (fluid-vel2 f) (fluid-dens2 f) (fluid-temp2 f))))
    (%bind-out 0 (first set) :rgba16f)
    (%bind-out 1 (second set) :r16f)
    (%bind-out 2 (third set) :r16f)
    (%fluid-dispatch f))
  ;; Pressure starts at zero and is re-solved every step anyway, but a
  ;; NaN left in an uninitialised texture would survive every one of them.
  (%fluid-clear-scalar f (fluid-press f))
  (%fluid-clear-scalar f (fluid-press2 f))
  (%fluid-clear-scalar f (fluid-diverg f))
  (values))

(defun %fluid-clear-scalar (f tex &optional (value 0.0f0))
  "glClearTexImage, which is GL 4.4 and exactly this operation.  Filling a
buffer host-side and uploading it would move a megabyte across the bus
once per projection for the sake of writing zeros."
  (declare (ignore f))
  (cffi:with-foreign-object (v :float)
    (setf (cffi:mem-ref v :float) (float value 1.0f0))
    (%gl:clear-tex-image tex 0 :red :float v)))

;;; --------------------------------------------------------------------
;;; One step
;;; --------------------------------------------------------------------

(defun %uniform-inflow (prog value)
  "What the advection kernels find outside the box.

Zero for velocity and for smoke, ambient for temperature: the air around
the domain is still and clean and at room temperature, and saying so is
the difference between a boundary that lets the plume leave and one that
paints the edge cell across the whole grid."
  (let ((l (gl:get-uniform-location prog "u_inflow")))
    (when (>= l 0)
      (let ((v (float value 1.0f0)))
        (gl:uniformf l v v v v)))))

(defun %fluid-advect-velocity (f dt)
  "Velocity advected by itself.  Plain semi-Lagrangian rather than
MacCormack: the correction needs the field before advection while writing
the field after it, and for velocity those are the same buffer.  The
accuracy this costs is what the confinement term is there to put back."
  (let ((prog (fluid-p-advect-v f)))
    (%fluid-uniforms f prog dt)
    (gl:uniformf (gl:get-uniform-location prog "u_dissipate") 1.0f0)
    (gl:uniformi (gl:get-uniform-location prog "u_staggered") 1)
    (%uniform-inflow prog 0.0d0)
    (%bind-in 0 (fluid-vel f)) (gl:uniformi (gl:get-uniform-location prog "u_vel") 0)
    (%bind-in 1 (fluid-vel f)) (gl:uniformi (gl:get-uniform-location prog "u_src") 1)
    (%bind-out 0 (fluid-vel2 f) :rgba16f)
    (%fluid-dispatch f)
    (%swap (fluid-vel f) (fluid-vel2 f))))

(defmacro %advect-scalar (f dt field field2 dissipate inflow)
  "Advect one carried scalar, MacCormack-corrected, updating FIELD.

A macro because it has to *assign* the struct slot at the end, and the
correction cannot write into any of the three buffers it is reading.  The
round trip therefore borrows two scratch textures — the pressure and
divergence buffers, both of which are recomputed from scratch later in
the same step and hold nothing worth keeping.  Every scalar field here is
r16f, so passing them around by name is only ever a permutation of which
texture answers to which slot."
  (let ((prog (gensym)) (mc (gensym)))
    `(let ((,prog (fluid-p-advect-s ,f))
           (,mc (fluid-p-maccormack-s ,f)))
       ;; forward: FIELD -> FIELD2
       (%fluid-uniforms ,f ,prog ,dt)
       (gl:uniformf (gl:get-uniform-location ,prog "u_dissipate") 1.0f0)
       (gl:uniformi (gl:get-uniform-location ,prog "u_staggered") 0)
       (%uniform-inflow ,prog ,inflow)
       (%bind-in 0 (fluid-vel ,f)) (gl:uniformi (gl:get-uniform-location ,prog "u_vel") 0)
       (%bind-in 1 (,field ,f))    (gl:uniformi (gl:get-uniform-location ,prog "u_src") 1)
       (%bind-out 0 (,field2 ,f) :r16f)
       (%fluid-dispatch ,f)
       ;; backward: FIELD2 -> pressure scratch
       (%fluid-uniforms ,f ,prog (- ,dt))
       (gl:uniformf (gl:get-uniform-location ,prog "u_dissipate") 1.0f0)
       (gl:uniformi (gl:get-uniform-location ,prog "u_staggered") 0)
       (%uniform-inflow ,prog ,inflow)
       (%bind-in 0 (fluid-vel ,f))  (gl:uniformi (gl:get-uniform-location ,prog "u_vel") 0)
       (%bind-in 1 (,field2 ,f))    (gl:uniformi (gl:get-uniform-location ,prog "u_src") 1)
       (%bind-out 0 (fluid-press2 ,f) :r16f)
       (%fluid-dispatch ,f)
       ;; correct: reads FIELD, FIELD2, scratch -> writes the divergence buffer
       (%fluid-uniforms ,f ,mc ,dt)
       (gl:uniformf (gl:get-uniform-location ,mc "u_dissipate") (float ,dissipate 1.0f0))
       (%uniform-inflow ,mc ,inflow)
       (%bind-in 0 (fluid-vel ,f))    (gl:uniformi (gl:get-uniform-location ,mc "u_vel") 0)
       (%bind-in 1 (,field ,f))       (gl:uniformi (gl:get-uniform-location ,mc "u_src") 1)
       (%bind-in 2 (,field2 ,f))      (gl:uniformi (gl:get-uniform-location ,mc "u_fwd") 2)
       (%bind-in 3 (fluid-press2 ,f)) (gl:uniformi (gl:get-uniform-location ,mc "u_back") 3)
       (%bind-out 0 (fluid-diverg ,f) :r16f)
       (%fluid-dispatch ,f)
       ;; the answer is in the divergence buffer; make FIELD name it
       (rotatef (,field ,f) (fluid-diverg ,f)))))

(defun fluid-inject (f dt &key mouth axis (radius 0.01d0) (speed 0.0d0)
                               (density 0.0d0)
                               (temperature *fluid-ambient-temperature*))
  "Put gas into the field at MOUTH, heading along AXIS.

Every argument is a number the engine model produced this step — see
FLUID-INJECT-EXHAUST, which is where they come from.  This function only
knows how to place them."
  (declare (type fluid f))
  (let ((prog (fluid-p-inject f))
        (o (fluid-origin f)))
    (%fluid-uniforms f prog dt)
    (flet ((u1 (name v) (let ((l (gl:get-uniform-location prog name)))
                          (when (>= l 0) (gl:uniformf l (float v 1.0f0)))))
           (u3 (name v) (let ((l (gl:get-uniform-location prog name)))
                          (when (>= l 0)
                            (gl:uniformf l (float (v3x v) 1.0f0)
                                         (float (v3y v) 1.0f0)
                                         (float (v3z v) 1.0f0))))))
      (u3 "u_origin" o)
      (u3 "u_mouth" mouth)
      (u3 "u_axis" axis)
      (u1 "u_radius" radius)
      (u1 "u_speed" speed)
      (u1 "u_smoke" density)
      (u1 "u_temp_gas" temperature))
    (%bind-in 0 (fluid-vel f))  (gl:uniformi (gl:get-uniform-location prog "u_vel") 0)
    (%bind-in 1 (fluid-dens f)) (gl:uniformi (gl:get-uniform-location prog "u_dens") 1)
    (%bind-in 2 (fluid-temp f)) (gl:uniformi (gl:get-uniform-location prog "u_temp") 2)
    (%bind-out 0 (fluid-vel2 f) :rgba16f)
    (%bind-out 1 (fluid-dens2 f) :r16f)
    (%bind-out 2 (fluid-temp2 f) :r16f)
    (%fluid-dispatch f)
    (%swap (fluid-vel f) (fluid-vel2 f))
    (%swap (fluid-dens f) (fluid-dens2 f))
    (%swap (fluid-temp f) (fluid-temp2 f)))
  (values))

(defun fluid-step (f dt &key (confine *fluid-confinement*)
                             (ambient *fluid-ambient-temperature*)
                             (iterations *fluid-jacobi-iterations*))
  "Advance the fluid by DT seconds: advect, force, project.

The order is not interchangeable.  Forcing before projection means the
projection removes the divergence buoyancy just introduced; the other way
round leaves it in, and a field with sources in it grows."
  (declare (type fluid f))
  (let ((dt (float dt 1.0d0)))
    (when (<= dt 0.0d0) (return-from fluid-step (values)))

    ;; 1. advect velocity by itself, then the carried fields by it
    (%fluid-advect-velocity f dt)
    ;; Survival over *this* step, from the per-second rate.
    (%advect-scalar f dt fluid-dens fluid-dens2
                    (expt *fluid-dissipation* dt) 0.0d0)
    (%advect-scalar f dt fluid-temp fluid-temp2 1.0d0
                    *fluid-ambient-temperature*)

    ;; 2. buoyancy and vorticity confinement
    (let ((prog (fluid-p-forces f)))
      (%fluid-uniforms f prog dt)
      (flet ((u1 (name v) (let ((l (gl:get-uniform-location prog name)))
                            (when (>= l 0) (gl:uniformf l (float v 1.0f0))))))
        (u1 "u_ambient" ambient)
        (u1 "u_buoy" *fluid-buoyancy*)
        (u1 "u_weight" *fluid-weight*)
        (u1 "u_confine" confine))
      (%bind-in 0 (fluid-vel f))  (gl:uniformi (gl:get-uniform-location prog "u_vel") 0)
      (%bind-in 1 (fluid-dens f)) (gl:uniformi (gl:get-uniform-location prog "u_dens") 1)
      (%bind-in 2 (fluid-temp f)) (gl:uniformi (gl:get-uniform-location prog "u_temp") 2)
      (%bind-out 0 (fluid-vel2 f) :rgba16f)
      (%fluid-dispatch f)
      (%swap (fluid-vel f) (fluid-vel2 f)))

    ;; 3. projection
    (fluid-project f dt :iterations iterations))
  (values))

(defun fluid-project (f dt &key (iterations *fluid-jacobi-iterations*))
  "Make the velocity field divergence-free."
  (declare (type fluid f))
  ;; divergence
  (let ((prog (fluid-p-divergence f)))
    (%fluid-uniforms f prog dt)
    (%bind-in 0 (fluid-vel f)) (gl:uniformi (gl:get-uniform-location prog "u_vel") 0)
    (%bind-out 0 (fluid-diverg f) :r16f)
    (%fluid-dispatch f))
  ;; pressure, by Jacobi
  (%fluid-clear-scalar f (fluid-press f))
  (let ((prog (fluid-p-jacobi f)))
    (%fluid-uniforms f prog dt)
    ;; Everything that does not change is set once.
    ;;
    ;; GL:GET-UNIFORM-LOCATION is a *name* lookup — it builds a foreign
    ;; string and asks the driver to find it in the program's symbol
    ;; table — and the sweep loop was doing two per iteration to re-learn
    ;; numbers that had not moved.  The sampler *values* do not change
    ;; either: only the texture bound to a unit ping-pongs, not which
    ;; unit the shader reads.  The divergence field is fixed for the
    ;; whole solve, so its binding is invariant too.
    ;;
    ;; Measured at nothing on this driver, which evidently caches the
    ;; lookup; kept because what is left inside the loop is then the
    ;; pressure texture, the output image and the dispatch, which is the
    ;; entire content of a Jacobi sweep and nothing else.
    (gl:uniformi (gl:get-uniform-location prog "u_press") 0)
    (gl:uniformi (gl:get-uniform-location prog "u_diverg") 1)
    (%bind-in 1 (fluid-diverg f))
    (dotimes (i iterations)
      (%bind-in 0 (fluid-press f))
      (%bind-out 0 (fluid-press2 f) :r16f)
      (%fluid-dispatch f)
      (%swap (fluid-press f) (fluid-press2 f))))
  ;; subtract the gradient
  (let ((prog (fluid-p-project f)))
    (%fluid-uniforms f prog dt)
    (%bind-in 0 (fluid-vel f))   (gl:uniformi (gl:get-uniform-location prog "u_vel") 0)
    (%bind-in 1 (fluid-press f)) (gl:uniformi (gl:get-uniform-location prog "u_press") 1)
    (%bind-out 0 (fluid-vel2 f) :rgba16f)
    (%fluid-dispatch f)
    (%swap (fluid-vel f) (fluid-vel2 f)))
  (values))

;;; --------------------------------------------------------------------
;;; Reading it back
;;; --------------------------------------------------------------------

(defun fluid-read (f which)
  "Pull a field into a Lisp array: (values array components).

WHICH is :velocity, :density, :temperature, :pressure, :divergence or
:solid.  Indexing is (+ x (* y nx) (* z nx ny)) times COMPONENTS.

This is the milestone's whole test surface.  A solver that can only be
looked at is a solver that will be wrong in ways nobody notices."
  (declare (type fluid f))
  (multiple-value-bind (tex components format)
      (ecase which
        (:velocity   (values (fluid-vel f) 4 :rgba))
        (:density    (values (fluid-dens f) 1 :red))
        (:temperature (values (fluid-temp f) 1 :red))
        (:pressure   (values (fluid-press f) 1 :red))
        (:divergence (values (fluid-diverg f) 1 :red))
        (:solid      (values (fluid-solid f) 1 :red)))
    (let* ((n (* (fluid-nx f) (fluid-ny f) (fluid-nz f) components))
           (out (make-array n :element-type 'single-float)))
      (gl:finish)
      (gl:bind-texture :texture-3d tex)
      (cffi:with-foreign-object (buf :float n)
        (%gl:get-tex-image :texture-3d 0 format :float buf)
        (dotimes (i n) (setf (aref out i) (cffi:mem-aref buf :float i))))
      (values out components))))

(defun fluid-cell-index (f x y z)
  (+ x (* y (fluid-nx f)) (* z (fluid-nx f) (fluid-ny f))))

(defun fluid-max-divergence (f)
  "The largest |div u| left in the field, in 1/s.  The number the
projection exists to make small, and therefore the number worth
asserting on."
  (declare (type fluid f))
  ;; Recomputed from the current velocity rather than read out of the
  ;; divergence buffer, which holds the value from *before* the pressure
  ;; was subtracted and would report the problem instead of the result.
  (let ((prog (fluid-p-divergence f)))
    (%fluid-uniforms f prog 0.0d0)
    (%bind-in 0 (fluid-vel f)) (gl:uniformi (gl:get-uniform-location prog "u_vel") 0)
    (%bind-out 0 (fluid-diverg f) :r16f)
    (%fluid-dispatch f))
  (let ((a (fluid-read f :divergence)) (m 0.0))
    (dotimes (i (length a) m)
      (setf m (max m (abs (aref a i)))))))

;;; --------------------------------------------------------------------
;;; §6.3 — the coupling, which is where the honesty is
;;; --------------------------------------------------------------------
;;;
;;; The source at the pipe outlet is **not** a constant emitter, and that
;;; is the entire point of the section.  Every quantity injected comes
;;; from the engine model on this step:
;;;
;;;   mass flux      the exhaust port mass flow of §3.7
;;;   jet velocity   that flow through the outlet area
;;;   temperature    the cylinder gas temperature as it leaves
;;;   smoke density  the unburned fraction going with it — short-circuited
;;;                  fresh charge (§3.8) plus the oil in the fuel
;;;
;;; Four things fall out of that for free, and they are the four things
;;; that make the plume worth simulating at all.  It **pulses**, once per
;;; revolution, because the port opens once per revolution — nothing in
;;; this file says "make puffs".  It **smokes when the engine is running
;;; badly**, because the opacity is the unburned fraction and the blue
;;; haze of a two-stroke *is* the short-circuit loss seen from outside.
;;; It **rises harder when it is hotter**, because buoyancy reads the gas
;;; temperature and that is a model output.  And it fills the screen,
;;; because a 50 cc engine at full throttle really does move that much gas.

(defparameter *plume-oil-fraction* 0.02d0
  "Oil in the petroil mix, as a fraction of the charge.  A two-stroke
burns its lubricant, so even perfectly scavenged it leaves a haze — this
is the floor under the smoke that no amount of tuning removes.")

(defparameter *plume-smoke-gain* 42.0d0
  "Smoke units per unit of soot loading in the leaving gas.

A *concentration* scale, not a rate.  The shape of the smoke is still the
engine's output — the unburned fraction leaving the port, gated on there
being a fire — and this turns that into a number the raymarch can use
without underflowing or saturating.  How much of it reaches the air comes
from the jet that carries it, which the fluid already solves.

Paired with *PLUME-OPACITY*, which is how dark a unit of it looks; the
product is the only thing that matters and the split is so that one can
be adjusted without relearning the other.")

(defun exhaust-mouth (e)
  "Centre of the stub outlet, metres — where the gas enters the air."
  (v3 (+ (* 0.92d0 (engine-barrel-radius e))
         (engine-exhaust-stub-length e))
      (exhaust-stub-centre e)
      0.0d0))

(defun exhaust-jet (e s &key (throttle 0.25d0))
  "What is leaving the exhaust port right now, as
(values speed temperature smoke-rate mass-flow).

SPEED is the bulk velocity through the stub bore, which is the flow
divided by the gas density and the area — so it is high and brief during
blowdown and low between pulses, without anything having to say so."
  (declare (type engine e) (type engine-state s))
  (let* ((flows (state-port-flows e s :throttle throttle))
         (mdot (max 0.0d0 (port-flows-exhaust-out flows)))
         (tg (max 200.0d0 (state-cyl-temp s)))
         (area (* pi (expt (* 0.5d0 (engine-exhaust-stub-bore e)) 2)))
         ;; Density of what is actually in the pipe: the gas leaves at
         ;; roughly the plenum pressure and at the cylinder's temperature,
         ;; which is why a hot pulse is a fast one for the same mass.
         (rho (/ (engine-exhaust-pressure e) (* +r-burned+ tg)))
         (speed (if (plusp mdot) (/ mdot (* rho area)) 0.0d0))
         ;; The unburned share of what is going out.  BURNED-FRACTION is
         ;; the cylinder's composition, so this is the short-circuited
         ;; charge of §3.8 measured where it leaves rather than modelled
         ;; separately — the same mass §5.4 draws crossing the cylinder.
         (fresh (- 1.0d0 (burned-fraction (state-cyl-fresh s)
                                          (state-cyl-burned s))))
         ;; And the gate: **visible smoke requires a fire.**
         ;;
         ;; Without this the two terms above say that the less an engine
         ;; burns the more it smokes, which taken to its limit is an
         ;; engine that has never fired at all producing the most smoke of
         ;; any — and it did: motored with the spark cut, the peak came to
         ;; 1087 against a running engine's 246, and pumping plain air
         ;; with the throttle shut still gave 371.
         ;;
         ;; A dirtier burn *is* smokier, and FRESH above is right to say
         ;; so.  But what makes a two-stroke's haze visible is the oil,
         ;; and oil only becomes an aerosol you can see by being cooked:
         ;; raw mixture pumped through a cold engine leaves as vapour.  So
         ;; the composition terms set how dirty the smoke is and this one
         ;; sets whether there is any, which are different questions and
         ;; were being answered by the same number.
         (combustion (state-combustion-activity e s))
         ;; A *concentration* — the soot loading of the gas leaving right
         ;; now — and not a rate, so there is no MDOT in it.  How much
         ;; smoke reaches the air is this loading times the gas that
         ;; carries it, and the gas that carries it is the jet, which the
         ;; fluid already has.  Multiplying here as well would count the
         ;; flow twice, and expressing it as an amount per second makes
         ;; what the domain holds depend on the step size (see the inject
         ;; kernel).
         (smoke (if (plusp mdot)
                    (* *plume-smoke-gain* combustion
                       (+ fresh *plume-oil-fraction*))
                    0.0d0)))
    (values speed tg smoke mdot)))

(defparameter *fluid-step* (/ 1.0d0 60)
  "The simulated interval the air advances in, seconds.

Fixed, and that is the point.  Semi-Lagrangian advection is stable at any
step but only *accurate* while a parcel stays near its own neighbourhood,
and an exhaust jet offers nothing of the kind: at a sixtieth of a second
and a 4.8 mm cell, a 24 m/s bulk flow traces back eighty cells.  Cells
all over the domain then sample the handful near the mouth and copy it,
which does not merely blur the plume, it *manufactures* it — the field
held 25 times more smoke at 1x than the same two seconds of simulated
time held at 0.15x, from an identical amount injected.

Neither answer can be called the right one without a step small enough to
resolve the jet, and that is roughly a hundred and seventy sub-steps a
frame, which is not on offer.  What is on offer, and is what the picture
actually needs, is that the plume look the same however fast the clock is
running.  So the air advances in fixed increments of simulated time with
the remainder carried, exactly as §4.3's engine does against the wall
clock — one step a frame at 1x, so what the window has always shown is
unchanged, and one step every few frames in slow motion instead of a
smaller step every frame.")

(defparameter *fluid-max-steps-per-frame* 3
  "The most the air will walk in one call.  A frame-time budget: each step
costs a few milliseconds, and a plume is not worth dropping the frame
rate for.  The interval is always covered in full — what a low cap buys
is fewer, coarser steps, never a plume that lags the engine.")

(defparameter *fluid-steps-per-revolution* 12
  "How finely the air would like to resolve one turn of the crank.

The exhaust port is open for something like a quarter of a revolution, so
a dozen steps to the turn puts about three inside the open phase — enough
for the plume to leave in a puff bounded by the port rather than by the
renderer's own clock.

This is the number that ties the plume to the *piston*.  Stepping the air
on a fixed wall of simulated time instead — which is what it did — means
that in slow motion a step lands every few frames wherever the crank
happens to be, so the plume pulses on a timer of its own at a rate that
has nothing to do with the engine.  At 1x it cannot be honoured, because
a frame at 4000 rpm covers more than one revolution and eleven fluid
steps a frame is not affordable; that costs nothing worth having, since
at 1x a frame spans more than a whole exhaust event and individual puffs
are not on the screen to be seen anyway.  Slow the simulation down to
watch, and there is budget to resolve it, which is precisely when it
matters.")

(defun %fluid-target-step (state)
  "The step the air would like, from how fast the crank is turning."
  (let* ((omega (abs (engine-state-omega state)))
         (revolution (if (> omega 1.0d-3)
                         (/ (* 2.0d0 pi) omega)
                         *fluid-step*)))
    (max 1.0d-5 (min *fluid-step*
                     (/ revolution *fluid-steps-per-revolution*)))))

(defstruct (exhaust-flux (:constructor make-exhaust-flux))
  "What went out of the exhaust over an interval, accumulated.

Sampling EXHAUST-JET once a frame and treating the answer as the frame's
exhaust is aliasing, and at engine speeds it is total aliasing: a
revolution at 7000 rpm is 8.6 ms and a frame at 60 Hz is 16.7 ms, so a
frame spans about two power strokes and the single sample lands wherever
it happens to land.  The port is shut for most of the cycle, so most
frames sample zero and see no exhaust at all; the occasional frame that
catches the blowdown gets 300 m/s and holds it for the whole 16.7 ms.
Neither is the frame's exhaust, and §6.3's claim that the plume pulses
once per revolution cannot survive a sampler that misses most of the
revolutions.

So the flux is accumulated inside RUN-ENGINE!'s own substeps, which are
chosen small enough to resolve the pressure rise at TDC and are therefore
far more than small enough to resolve a port.  What the plume is then
handed is the frame's *average*, which is the correct boundary condition
for a step of that length — and which pulses by itself when the frame is
short next to a revolution and smooths out when it is not, without
anything deciding which regime it is in."
  (seconds 0.0d0 :type double-float)      ; interval covered
  (impulse 0.0d0 :type double-float)      ; ∫ speed dt, m
  (smoke 0.0d0 :type double-float)        ; ∫ mdot × loading dt, kg
  (mass 0.0d0 :type double-float)         ; ∫ mdot dt, kg
  (heat 0.0d0 :type double-float))        ; ∫ mdot T dt, kg·K

(defun exhaust-flux-reset (flux)
  (setf (exhaust-flux-seconds flux) 0.0d0
        (exhaust-flux-impulse flux) 0.0d0
        (exhaust-flux-smoke flux) 0.0d0
        (exhaust-flux-mass flux) 0.0d0
        (exhaust-flux-heat flux) 0.0d0)
  flux)

(defun exhaust-flux-accumulate (flux e s dt &key (throttle 0.25d0))
  "One substep's worth.  Suitable as RUN-ENGINE!'s :ON-STEP."
  (declare (type exhaust-flux flux) (type engine e) (type engine-state s))
  (multiple-value-bind (speed tg smoke mdot) (exhaust-jet e s :throttle throttle)
    (incf (exhaust-flux-seconds flux) dt)
    (incf (exhaust-flux-impulse flux) (* speed dt))
    ;; Mass-weighted, like the heat below: what is wanted is the loading
    ;; of the gas that actually left, not of the crank angles it left at.
    (incf (exhaust-flux-smoke flux) (* smoke mdot dt))
    (incf (exhaust-flux-mass flux) (* mdot dt))
    (incf (exhaust-flux-heat flux) (* mdot tg dt)))
  flux)

(defun fluid-inject-flux (f flux dt &key (engine *engine*) (reset t))
  "Inject an accumulated FLUX over a fluid step of DT.  Returns the mean
jet speed, m/s, and clears the flux.

The averages are over the interval the flux covers, not over the part of
it the port was open: a boundary condition applied for a whole frame has
to carry the whole frame's momentum, and dividing by the open time
instead would inject a blowdown that lasted all frame.

DT is the *fluid's* step and is not the same number: the live window
clamps the air's step where it does not clamp the engine's (§6.3), and
what crosses between them is a rate per second, which is the one form
that survives the two clocks running at different speeds."
  (declare (type fluid f) (type exhaust-flux flux))
  (let ((secs (exhaust-flux-seconds flux)))
    (when (<= secs 0.0d0) (return-from fluid-inject-flux 0.0d0))
    (let* ((speed (/ (exhaust-flux-impulse flux) secs))
           (mass (exhaust-flux-mass flux))
           (smoke (if (plusp mass) (/ (exhaust-flux-smoke flux) mass) 0.0d0))
           ;; Mass-weighted, so the temperature is that of the gas that
           ;; actually left rather than of the crank angles it left at.
           (tg (if (plusp mass)
                   (/ (exhaust-flux-heat flux) mass)
                   *fluid-ambient-temperature*)))
      (fluid-inject f dt
                    :mouth (exhaust-mouth engine)
                    :axis (v3 1 0 0)
                    :radius (* 0.5d0 (engine-exhaust-stub-bore engine))
                    :speed (min speed 340.0d0)
                    :density smoke
                    :temperature tg)
      (when reset (exhaust-flux-reset flux))
      speed)))

(defun fluid-advance (f flux elapsed &key (engine *engine*) state)
  "Advance the air by ELAPSED seconds of simulated time.

Injects the accumulated FLUX and returns the number of steps taken.

STATE, when given, ties the step to the crank rather than to a clock of
the renderer's own — see *FLUID-STEPS-PER-REVOLUTION*.  Without it the
step is *FLUID-STEP*.

The interval is always covered in full: the cap on steps per call makes
them coarser, never fewer than the elapsed time requires, so the plume
cannot fall behind the engine.

The flux is *not* reset until a step actually happens.  In deep slow
motion several frames go by between steps, and the exhaust that left the
engine during them belongs to the next one; dropping it would make the
plume thinner the slower the simulation ran, which is the bug this
function exists to end rather than a second version of it."
  (declare (type fluid f) (type exhaust-flux flux))
  (incf (fluid-clock f) (max 0.0d0 (float elapsed 1.0d0)))
  (let* ((owed (fluid-clock f))
         (target (if state (%fluid-target-step state) *fluid-step*)))
    (when (< owed (min target *fluid-step*))
      ;; Not enough simulated time yet to be worth a step.  The flux keeps
      ;; accumulating and the clock keeps it, so nothing is lost — this is
      ;; what lets deep slow motion take one proper step every few frames
      ;; instead of a vanishingly small one every frame.
      (return-from fluid-advance 0))
    (let* ((n (max 1 (min *fluid-max-steps-per-frame*
                          (ceiling owed target))))
           ;; The interval is covered in full whatever the cap allows, so
           ;; the plume never falls behind the engine; a low cap makes the
           ;; steps coarser, not fewer than the clock requires.
           (step (/ owed n)))
      (setf (fluid-clock f) 0.0d0)
      (dotimes (i n)
        ;; RESET only on the last, or the second sub-step would find an
        ;; empty flux and inject nothing: the rate has to stay put so that
        ;; each of the N steps contributes rate x step and the interval
        ;; delivers rate x owed, which is what was actually exhausted.
        (fluid-inject-flux f flux step :engine engine
                                       :reset (= i (1- n)))
        (fluid-step f step))
      n)))

(defun fluid-inject-exhaust (f e s dt &key (throttle 0.25d0))
  "Put this step's exhaust into the air.  Returns the jet speed, m/s."
  (declare (type fluid f) (type engine e) (type engine-state s))
  (multiple-value-bind (speed tg smoke) (exhaust-jet e s :throttle throttle)
    (fluid-inject f dt
                  :mouth (exhaust-mouth e)
                  :axis (v3 1 0 0)
                  :radius (* 0.5d0 (engine-exhaust-stub-bore e))
                  ;; Clamped, and the clamp is a numerical guard rather
                  ;; than a physical claim: during blowdown the orifice
                  ;; equation can hand back a bulk velocity above the
                  ;; speed of sound for one step, and a semi-Lagrangian
                  ;; trace that long simply leaves the domain.
                  :speed (min speed 340.0d0)
                  :density smoke
                  :temperature tg)
    speed))

;;; ---------------------------------------------------------------------
;;; Framing
;;;
;;; FRAME-ENGINE-CAMERA sizes the view from the castings, which is right
;;; until the engine is smoking: the domain runs three stub-lengths past
;;; the mouth and nearly twice the head height above it, so an
;;; engine-sized frame puts almost the whole plume off the right-hand
;;; edge and shows a smudge at the border.  Framing the plume's box costs
;;; some engine and is the difference between a smoking engine and an
;;; engine with a stain beside it.

(defparameter *plume-frame-reach* 0.68d0
  "How much of the plume's box the live camera frames: 0 is the engine
alone, 1 the whole domain.

Two thirds rather than all of it, because most of the domain is
deliberately empty air for the jet to spend itself in — §6.1 sizes it for
the *solver*, not for the picture — and framing all of that would put the
engine at a sixth of the width to show air that is nearly always clear.")

(defun frame-plume-camera (e &key (width 960) (height 720) (azimuth 0.35)
                                  (elevation 0.25)
                                  (reach *plume-frame-reach*))
  "A camera framing the engine and the air it smokes into.

The box is the engine's own framing box grown towards the plume domain by
REACH, so at REACH 0 this is FRAME-ENGINE-CAMERA and at 1 it is the whole
solver domain."
  (declare (type engine e))
  (multiple-value-bind (o size) (fluid-domain e)
    (let* ((base (frame-engine-camera e :width width :height height
                                        :azimuth azimuth
                                        :elevation elevation))
           (tgt (camera-target base))
           (fovy (camera-fovy base))
           (r (float (engine-flywheel-radius e) 1.0d0))
           (top (float (engine-head-height e) 1.0d0))
           (bottom (- (+ (float (engine-web-radius e) 1.0d0) 0.014d0)))
           (k (float reach 1.0d0)))
      ;; Each face of the engine's box walks towards the matching face of
      ;; the plume's.
      (flet ((lerp (a b) (+ a (* k (- b a)))))
        (let* ((x0 (lerp (- r) (float (v3x o) 1.0d0)))
               (x1 (lerp r (float (+ (v3x o) (v3x size)) 1.0d0)))
               (y0 (lerp bottom (float (v3y o) 1.0d0)))
               (y1 (lerp top (float (+ (v3y o) (v3y size)) 1.0d0)))
               (z1 (lerp r (float (+ (v3z o) (v3z size)) 1.0d0)))
               (half-w (* 0.5d0 (- x1 x0)))
               (half-h (* 0.5d0 (- y1 y0)))
               (radius (sqrt (+ (* half-w half-w) (* half-h half-h)))))
          (declare (ignorable z1))
          (setf (camera-target base)
                (v3 (* 0.5d0 (+ x0 x1)) (* 0.5d0 (+ y0 y1)) (v3z tgt))
                (camera-distance base)
                (float (* 1.2d0 (/ radius (tan (* 0.5d0 fovy)))) 1.0f0))
          base)))))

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
  "Jacobi sweeps per projection.  Forty removes the great majority of the
divergence on a grid this size; the tests measure what is left rather
than assuming this is enough.")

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

(defparameter *fluid-dissipation* 0.997d0
  "Per-step survival of the smoke density.  Not physics — the real thing
disperses below the grid rather than disappearing — but a field that
only ever accumulates eventually whites out the screen, and dispersal
this coarse grid cannot represent has to go somewhere.")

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

(defun %fluid-advect-velocity (f dt)
  "Velocity advected by itself.  Plain semi-Lagrangian rather than
MacCormack: the correction needs the field before advection while writing
the field after it, and for velocity those are the same buffer.  The
accuracy this costs is what the confinement term is there to put back."
  (let ((prog (fluid-p-advect-v f)))
    (%fluid-uniforms f prog dt)
    (gl:uniformf (gl:get-uniform-location prog "u_dissipate") 1.0f0)
    (gl:uniformi (gl:get-uniform-location prog "u_staggered") 1)
    (%bind-in 0 (fluid-vel f)) (gl:uniformi (gl:get-uniform-location prog "u_vel") 0)
    (%bind-in 1 (fluid-vel f)) (gl:uniformi (gl:get-uniform-location prog "u_src") 1)
    (%bind-out 0 (fluid-vel2 f) :rgba16f)
    (%fluid-dispatch f)
    (%swap (fluid-vel f) (fluid-vel2 f))))

(defmacro %advect-scalar (f dt field field2 dissipate)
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
       (%bind-in 0 (fluid-vel ,f)) (gl:uniformi (gl:get-uniform-location ,prog "u_vel") 0)
       (%bind-in 1 (,field ,f))    (gl:uniformi (gl:get-uniform-location ,prog "u_src") 1)
       (%bind-out 0 (,field2 ,f) :r16f)
       (%fluid-dispatch ,f)
       ;; backward: FIELD2 -> pressure scratch
       (%fluid-uniforms ,f ,prog (- ,dt))
       (gl:uniformf (gl:get-uniform-location ,prog "u_dissipate") 1.0f0)
       (gl:uniformi (gl:get-uniform-location ,prog "u_staggered") 0)
       (%bind-in 0 (fluid-vel ,f))  (gl:uniformi (gl:get-uniform-location ,prog "u_vel") 0)
       (%bind-in 1 (,field2 ,f))    (gl:uniformi (gl:get-uniform-location ,prog "u_src") 1)
       (%bind-out 0 (fluid-press2 ,f) :r16f)
       (%fluid-dispatch ,f)
       ;; correct: reads FIELD, FIELD2, scratch -> writes the divergence buffer
       (%fluid-uniforms ,f ,mc ,dt)
       (gl:uniformf (gl:get-uniform-location ,mc "u_dissipate") (float ,dissipate 1.0f0))
       (%bind-in 0 (fluid-vel ,f))    (gl:uniformi (gl:get-uniform-location ,mc "u_vel") 0)
       (%bind-in 1 (,field ,f))       (gl:uniformi (gl:get-uniform-location ,mc "u_src") 1)
       (%bind-in 2 (,field2 ,f))      (gl:uniformi (gl:get-uniform-location ,mc "u_fwd") 2)
       (%bind-in 3 (fluid-press2 ,f)) (gl:uniformi (gl:get-uniform-location ,mc "u_back") 3)
       (%bind-out 0 (fluid-diverg ,f) :r16f)
       (%fluid-dispatch ,f)
       ;; the answer is in the divergence buffer; make FIELD name it
       (rotatef (,field ,f) (fluid-diverg ,f)))))

(defun fluid-inject (f dt &key mouth axis (radius 0.01d0) (speed 0.0d0)
                               (density-rate 0.0d0)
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
      (u1 "u_dens_rate" density-rate)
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
    (%advect-scalar f dt fluid-dens fluid-dens2 *fluid-dissipation*)
    (%advect-scalar f dt fluid-temp fluid-temp2 1.0d0)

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
    (dotimes (i iterations)
      (%bind-in 0 (fluid-press f))
      (gl:uniformi (gl:get-uniform-location prog "u_press") 0)
      (%bind-in 1 (fluid-diverg f))
      (gl:uniformi (gl:get-uniform-location prog "u_diverg") 1)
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

(defparameter *plume-smoke-gain* 30000.0d0
  "Smoke units per kilogram of unburned charge leaving the port.

Chosen so that the field is O(1) where the plume is thick, which is the
only thing it is for: the *shape* of the smoke is the engine's output —
it is mass flow times unburned fraction, every step — and this turns that
into a number the raymarch can use without either underflowing or
saturating.  Paired with *PLUME-OPACITY*, which is how dark a unit of it
looks; the product is the only thing that matters and the split is so
that one of them can be adjusted without relearning the other.")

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
         (smoke (* *plume-smoke-gain* mdot
                   (+ fresh *plume-oil-fraction*))))
    (values speed tg smoke mdot)))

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
                  :density-rate smoke
                  :temperature tg)
    speed))

;;;; obstacle.lisp — §6.2, the engine as a boundary for the air.
;;;;
;;;; The plume does not float through the cylinder.  The engine's own
;;;; castings are no-slip obstacles in the fluid grid, and that is what
;;;; makes the exhaust wrap the barrel, catch on the fins and climb the
;;;; back of it rather than passing through.
;;;;
;;;; The shapes come from `engine/params.lisp`, not from the meshes.  That
;;;; is the same rule the rest of the project follows — the drawing and
;;;; the model cannot drift apart because they are the same numbers — and
;;;; it is also far less work than voxelising triangles.  The cost is that
;;;; this file has to be kept honest against `render/mesh.lisp` by hand:
;;;; both describe the same castings from the same parameters, and
;;;; nothing but attention stops them diverging.  The tests pin the places
;;;; where a divergence would matter — inside the barrel, inside the case,
;;;; the open air past the stub mouth — rather than claiming to compare
;;;; the two constructions, which they do not.

(in-package #:cl-piston)

(defun %inside-cylinder-y (x z r)
  (<= (+ (* x x) (* z z)) (* r r)))

(defun %inside-cylinder-x (y z cy r)
  (let ((dy (- y cy)))
    (<= (+ (* dy dy) (* z z)) (* r r))))

(defun engine-solid-p (e x y z)
  "Is the point (X Y Z), in metres, inside one of the engine's castings?

Only the parts the *outside* air can touch.  The piston, rod, crank and
flywheel are sealed inside the crankcase and the bore, so as far as the
plume is concerned the case is a solid block and the barrel is a solid
cylinder — which is also why nothing here moves with the crank."
  (declare (type engine e) (type double-float x y z))
  (let* ((barrel-r (engine-barrel-radius e))
         (deck (engine-deck-height e))
         (crown-tdc (crown-tdc-height e))
         (head-top (engine-head-height e)))
    (or
     ;; the crankcase, as the closed box it is from outside
     (let ((hx (+ (engine-web-radius e) 0.014d0))
           (hz (+ (* 0.5d0 (rod-web-gap e)) (engine-web-width e) 0.010d0))
           (y0 (- (+ (engine-web-radius e) 0.014d0))))
       (and (<= (abs x) hx) (<= (abs z) hz) (<= y0 y deck)))
     ;; the barrel
     (and (<= deck y crown-tdc) (%inside-cylinder-y x z barrel-r))
     ;; the cooling fins: rings out to the fin radius, in the same places
     ;; make-barrel-mesh puts them
     (let* ((n (engine-fin-count e))
            (thick 0.0022d0)
            (top (- crown-tdc 0.004d0))
            (bottom (+ deck 0.006d0))
            (pitch (/ (- top bottom) (max 1 (1- n)))))
       (and (%inside-cylinder-y x z (engine-fin-radius e))
            (<= bottom y (+ top thick))
            (let ((k (floor (- y bottom) pitch)))
              (and (<= 0 k (1- n))
                   (<= (+ bottom (* k pitch)) y
                       (+ bottom (* k pitch) thick))))))
     ;; the head
     (and (<= crown-tdc y head-top)
          (%inside-cylinder-y x z (+ barrel-r 0.004d0)))
     ;; the exhaust stub — solid through, bore and all.  The gas in the
     ;; picture does not come *through* this pipe, it is injected at the
     ;; mouth from the port flow of §3.7, so an open bore would only give
     ;; the plume somewhere to fall back into.
     (let ((x0 (* 0.92d0 barrel-r)))
       (and (<= x0 x (+ x0 (engine-exhaust-stub-length e)))
            (%inside-cylinder-x y z (exhaust-stub-centre e)
                                (+ (* 0.5d0 (engine-exhaust-stub-bore e))
                                   0.0025d0))))
     ;; the carburettor, on the inlet side
     (let* ((x1 (* -0.92d0 barrel-r))
            (x0 (- x1 (engine-carburettor-length e))))
       (and (<= x0 x x1)
            (%inside-cylinder-x y z (carburettor-centre e)
                                (+ (* 0.5d0 (engine-carburettor-bore e))
                                   0.006d0))))
     ;; the plug, sticking out of the head
     (and (<= head-top y (+ head-top (engine-plug-hex e) (engine-plug-body e)))
          (%inside-cylinder-y x z (* 0.5d0 (engine-plug-hex e)))))))

(defparameter *obstacle-samples* 2
  "Sub-samples per axis when measuring a cell's solid fraction.  Two gives
eight points per cell, which is enough to tell a cell that clips a fin
from one that is inside the barrel, and cheap enough to do over a
million-cell grid without anybody noticing.")

(defun engine-solid-fraction (e x0 y0 z0 h &key (samples *obstacle-samples*))
  "What fraction of the cell at (X0 Y0 Z0) of side H is metal.

Point-sampling the centre is the usual thing and is wrong here: a cooling
fin is 2.2 mm thick and a cell is 3.6 mm, so a centre sample decides the
entire fin stack on which side of a fin each centre happens to fall."
  (declare (type engine e) (type double-float x0 y0 z0 h))
  (let ((hit 0)
        (step (/ h samples)))
    (dotimes (k samples)
      (dotimes (j samples)
        (dotimes (i samples)
          (when (engine-solid-p e
                                (+ x0 (* (+ i 0.5d0) step))
                                (+ y0 (* (+ j 0.5d0) step))
                                (+ z0 (* (+ k 0.5d0) step)))
            (incf hit)))))
    (/ (float hit 1.0d0) (expt samples 3))))

(defparameter *obstacle-threshold* 0.5d0
  "How much of a cell has to be metal before the fluid treats it as a
wall.  A half is the honest place for a binary field: below it the cell
is mostly air and blocking it would invent a wall, above it the cell is
mostly metal and opening it would invent a hole.")

(defun fluid-voxelise-engine (f &key (engine *engine*)
                                     (threshold *obstacle-threshold*))
  "Fill F's obstacle field from ENGINE's castings.  Returns the number of
solid cells, which is the one number worth watching: zero means the
plume will sail straight through the engine, and everything means the
domain is a brick."
  (declare (type fluid f))
  (let* ((nx (fluid-nx f)) (ny (fluid-ny f)) (nz (fluid-nz f))
         (h (fluid-h f))
         (o (fluid-origin f))
         (ox (float (v3x o) 1.0d0))
         (oy (float (v3y o) 1.0d0))
         (oz (float (v3z o) 1.0d0))
         (n (* nx ny nz))
         (solid 0))
    (cffi:with-foreign-object (buf :float n)
      (dotimes (k nz)
        (dotimes (j ny)
          (dotimes (i nx)
            (let* ((frac (engine-solid-fraction engine
                                                (+ ox (* i h))
                                                (+ oy (* j h))
                                                (+ oz (* k h))
                                                h))
                   (v (if (>= frac threshold) 1.0f0 0.0f0)))
              (when (plusp v) (incf solid))
              (setf (cffi:mem-aref buf :float
                                   (+ i (* j nx) (* k nx ny)))
                    v)))))
      (gl:bind-texture :texture-3d (fluid-solid f))
      (%gl:tex-sub-image-3d :texture-3d 0 0 0 0 nx ny nz :red :float buf))
    ;; A field the fluid never sees is a field that silently does nothing,
    ;; so the caller gets told what went in.
    solid))

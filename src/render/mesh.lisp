;;;; render/mesh.lisp — the engine, as geometry (§5.2).
;;;;
;;;; **Every part is generated from engine/params.lisp.**  Nothing here
;;;; carries a dimension of its own: change the stroke and both the picture
;;;; and the physics change from one edit, because the picture has nowhere
;;;; else to look.  That is §2.1, and it matters more here than it did in
;;;; antsim, whose ant mesh had only itself to agree with.  This engine's
;;;; geometry *is* its valve timing, so a barrel drawn from separate
;;;; numbers would be showing a different engine from the one being
;;;; simulated — and the ports would open at the wrong moment in a picture
;;;; whose entire purpose is that you can see when they open.
;;;;
;;;; The frame, and it is the one the whole renderer uses:
;;;;
;;;;   origin   the crank axis
;;;;   +y       up the cylinder
;;;;   +x       toward the exhaust port
;;;;   +z       out of the section plane
;;;;
;;;; so the mechanism lies in the z = 0 plane and the section of §5.3 is a
;;;; clip at z > 0.  The crank turns about +z.
;;;;
;;;; Parts are separate meshes rather than one, because four of them move.
;;;; Each carries its own model matrix, computed from the crank angle by
;;;; the functions at the foot of this file — which read engine/geom.lisp
;;;; rather than repeating it.
;;;;
;;;; Winding is counter-clockwise seen from outside, and every part is a
;;;; **closed** solid.  Both are load-bearing: the section cap of §5.3
;;;; needs closed geometry to have an inside to fill, and the test suite
;;;; checks closure by computing the enclosed volume — which comes out
;;;; positive only if the surface closes *and* the winding is outward.
;;;; One number catches both mistakes.

(in-package #:cl-piston)

(defconstant +mesh-vertex-floats+ 6
  "position xyz, normal xyz.  Material is per *part*, not per vertex:
this engine is made of a handful of materials and a float per vertex to
say so would be three floats of waste on every one of them.")

(defstruct (mesh (:constructor %make-mesh))
  (vertices nil :type (or null f32v))
  (indices nil :type (or null u32v))
  (name :part :type keyword))

(defun mesh-vertex-count (m) (floor (length (mesh-vertices m)) +mesh-vertex-floats+))
(defun mesh-triangle-count (m) (floor (length (mesh-indices m)) 3))

;;; --------------------------------------------------------------------
;;; Building
;;; --------------------------------------------------------------------

(defstruct (mesh-builder (:constructor %make-mesh-builder))
  (verts nil) (idx nil))

(defun make-mesh-builder ()
  (%make-mesh-builder
   :verts (make-array 4096 :element-type 'single-float :adjustable t :fill-pointer 0)
   :idx (make-array 4096 :element-type '(unsigned-byte 32) :adjustable t :fill-pointer 0)))

(defun mb-vertex (mb x y z nx ny nz)
  "Push a vertex, returning its index."
  (let ((v (mesh-builder-verts mb)))
    (prog1 (floor (fill-pointer v) +mesh-vertex-floats+)
      (vector-push-extend (float x 1.0f0) v)
      (vector-push-extend (float y 1.0f0) v)
      (vector-push-extend (float z 1.0f0) v)
      (vector-push-extend (float nx 1.0f0) v)
      (vector-push-extend (float ny 1.0f0) v)
      (vector-push-extend (float nz 1.0f0) v))))

(defun mb-tri (mb a b c)
  (let ((i (mesh-builder-idx mb)))
    (vector-push-extend a i) (vector-push-extend b i) (vector-push-extend c i)))

(defun mb-quad (mb a b c d)
  "A B C D counter-clockwise seen from outside."
  (mb-tri mb a b c) (mb-tri mb a c d))

(defun mb-finish (mb &optional (name :part))
  (%make-mesh
   :name name
   :vertices (make-array (fill-pointer (mesh-builder-verts mb))
                         :element-type 'single-float
                         :initial-contents (mesh-builder-verts mb))
   :indices (make-array (fill-pointer (mesh-builder-idx mb))
                        :element-type '(unsigned-byte 32)
                        :initial-contents (mesh-builder-idx mb))))

;;; --------------------------------------------------------------------
;;; Primitives
;;; --------------------------------------------------------------------

(defun mb-lathe (mb profile &key (segments 64))
  "Revolve a **closed** PROFILE about the y axis.

PROFILE is a list of (radius . height) conses traversed so that the
material stays on the left: up the outside, inward across the top, down
the inside, outward across the bottom.  The list is closed automatically —
the last point joins the first.

Normals come out as (dy·cos a, −dr, dy·sin a), which is the cross product
of the profile tangent with the circumferential one.  A vertical wall
traversed upward therefore faces outward, which is the rule that decides
which way round the profile has to be written."
  (let* ((n (length profile))
         (pts (coerce profile 'vector))
         (dtheta (/ (* 2.0d0 pi) segments)))
    (dotimes (i n)
      (let* ((p0 (aref pts i))
             (p1 (aref pts (mod (1+ i) n)))
             (r0 (car p0)) (y0 (cdr p0))
             (r1 (car p1)) (y1 (cdr p1))
             (dr (- r1 r0)) (dy (- y1 y0)))
        ;; a zero-length profile segment contributes nothing
        (unless (and (< (abs dr) 1.0d-12) (< (abs dy) 1.0d-12))
          (dotimes (k segments)
            (let* ((a0 (* k dtheta)) (a1 (* (1+ k) dtheta))
                   (c0 (cos a0)) (s0 (sin a0)) (c1 (cos a1)) (s1 (sin a1))
                   (len (sqrt (+ (* dy dy) (* dr dr))))
                   (ny (if (zerop len) 0.0d0 (/ (- dr) len)))
                   (nr (if (zerop len) 1.0d0 (/ dy len)))
                   (v00 (mb-vertex mb (* r0 c0) y0 (* r0 s0) (* nr c0) ny (* nr s0)))
                   (v10 (mb-vertex mb (* r0 c1) y0 (* r0 s1) (* nr c1) ny (* nr s1)))
                   (v11 (mb-vertex mb (* r1 c1) y1 (* r1 s1) (* nr c1) ny (* nr s1)))
                   (v01 (mb-vertex mb (* r1 c0) y1 (* r1 s0) (* nr c0) ny (* nr s0))))
              ;; Round the profile first, then round the circumference.
              ;; The other order — v00 v10 v11 v01, which reads more
              ;; naturally — winds every face inward, and the only symptom
              ;; is that MESH-VOLUME comes out negative.  Which is exactly
              ;; why the suite measures it.
              (mb-quad mb v00 v01 v11 v10))))))))

(defun mb-box (mb x0 y0 z0 x1 y1 z1)
  "An axis-aligned box, outward-wound."
  (flet ((face (nx ny nz &rest corners)
           (let ((idx (mapcar (lambda (c)
                                (mb-vertex mb (first c) (second c) (third c)
                                           nx ny nz))
                              corners)))
             (mb-quad mb (first idx) (second idx) (third idx) (fourth idx)))))
    (face 0 0 1  (list x0 y0 z1) (list x1 y0 z1) (list x1 y1 z1) (list x0 y1 z1))
    (face 0 0 -1 (list x1 y0 z0) (list x0 y0 z0) (list x0 y1 z0) (list x1 y1 z0))
    (face 1 0 0  (list x1 y0 z1) (list x1 y0 z0) (list x1 y1 z0) (list x1 y1 z1))
    (face -1 0 0 (list x0 y0 z0) (list x0 y0 z1) (list x0 y1 z1) (list x0 y1 z0))
    (face 0 1 0  (list x0 y1 z1) (list x1 y1 z1) (list x1 y1 z0) (list x0 y1 z0))
    (face 0 -1 0 (list x0 y0 z0) (list x1 y0 z0) (list x1 y0 z1) (list x0 y0 z1))))

;;; --------------------------------------------------------------------
;;; The barrel, with real windows
;;; --------------------------------------------------------------------
;;;
;;; The ports are holes, not painted rectangles.  That costs a grid
;;; instead of a lathe and it is worth it twice over: the section view of
;;; §5.3 looks through them, and at M4 the charge has to be seen leaving
;;; through one.  A port you cannot see through is a port you cannot watch
;;; scavenge.
;;;
;;; The construction is a tube built as a grid over (azimuth × height),
;;; omitting the cells a window occupies and then walling the window's
;;; four edges from bore to outside so the solid stays closed.  Window
;;; angular extents are quantised to whole azimuth segments, which is why
;;; the reveals line up exactly with the missing cells.

(defstruct (window-spec (:constructor make-window-spec (k0 k1 y0 y1)))
  (k0 0 :type fixnum) (k1 0 :type fixnum)   ; azimuth segments [k0, k1)
  (y0 0.0d0 :type f64) (y1 0.0d0 :type f64))

(defun %port-windows (e p segments)
  "The window-specs one port contributes.  COUNT 2 puts one at +azimuth
and one at −azimuth, which is what makes a pair of transfers a pair."
  (let* ((ri (* 0.5d0 (engine-bore e)))
         (top (port-window-top e p))
         (bot (- top (port-height p)))
         (half (asin (min 1.0d0 (/ (* 0.5d0 (port-width p)) ri))))
         (dtheta (/ (* 2.0d0 pi) segments)))
    (loop for sign in (if (> (port-count p) 1) '(1.0d0 -1.0d0) '(1.0d0))
          for az = (* sign (port-azimuth p))
          collect (let ((k0 (round (/ (- az half) dtheta)))
                        (k1 (round (/ (+ az half) dtheta))))
                    (make-window-spec k0 k1 bot top)))))

(defun %cell-in-window-p (windows k y0 y1 segments)
  (loop for w in windows
        thereis (and (loop for kk from (window-spec-k0 w) below (window-spec-k1 w)
                           thereis (= (mod kk segments) (mod k segments)))
                     (>= y0 (- (window-spec-y0 w) 1.0d-9))
                     (<= y1 (+ (window-spec-y1 w) 1.0d-9)))))

(defun mb-ported-tube (mb ri ro y-bottom y-top windows &key (segments 96))
  "A tube from Y-BOTTOM to Y-TOP with WINDOWS cut through the wall."
  (let* ((dtheta (/ (* 2.0d0 pi) segments))
         (bands (sort (remove-duplicates
                       (append (list y-bottom y-top)
                               (loop for w in windows
                                     append (list (window-spec-y0 w)
                                                  (window-spec-y1 w))))
                       :test (lambda (a b) (< (abs (- a b)) 1.0d-9)))
                      #'<)))
    (flet ((ring (r y k normal-sign)
             (let* ((a (* k dtheta)) (c (cos a)) (s (sin a)))
               (mb-vertex mb (* r c) y (* r s)
                          (* normal-sign c) 0 (* normal-sign s)))))
      ;; walls, cell by cell
      (loop for (yb yt) on bands
            while yt
            do (dotimes (k segments)
                 (unless (%cell-in-window-p windows k yb yt segments)
                   ;; outside
                   (mb-quad mb (ring ro yb k 1) (ring ro yt k 1)
                            (ring ro yt (1+ k) 1) (ring ro yb (1+ k) 1))
                   ;; bore: normals point inward, toward the axis, and the
                   ;; winding reverses with them
                   (mb-quad mb (ring ri yb (1+ k) -1) (ring ri yt (1+ k) -1)
                            (ring ri yt k -1) (ring ri yb k -1))))))
    ;; top and bottom annuli
    (dotimes (k segments)
      (let* ((a0 (* k dtheta)) (a1 (* (1+ k) dtheta))
             (c0 (cos a0)) (s0 (sin a0)) (c1 (cos a1)) (s1 (sin a1)))
        (mb-quad mb
                 (mb-vertex mb (* ri c1) y-top (* ri s1) 0 1 0)
                 (mb-vertex mb (* ro c1) y-top (* ro s1) 0 1 0)
                 (mb-vertex mb (* ro c0) y-top (* ro s0) 0 1 0)
                 (mb-vertex mb (* ri c0) y-top (* ri s0) 0 1 0))
        (mb-quad mb
                 (mb-vertex mb (* ri c0) y-bottom (* ri s0) 0 -1 0)
                 (mb-vertex mb (* ro c0) y-bottom (* ro s0) 0 -1 0)
                 (mb-vertex mb (* ro c1) y-bottom (* ro s1) 0 -1 0)
                 (mb-vertex mb (* ri c1) y-bottom (* ri s1) 0 -1 0))))
    ;; the reveals: four walls per window, so the solid closes again
    (dolist (w windows)
      (let ((yb (window-spec-y0 w)) (yt (window-spec-y1 w)))
        ;; top and bottom of the opening, one strip per azimuth segment
        (loop for k from (window-spec-k0 w) below (window-spec-k1 w)
              do (let* ((a0 (* k dtheta)) (a1 (* (1+ k) dtheta))
                        (c0 (cos a0)) (s0 (sin a0)) (c1 (cos a1)) (s1 (sin a1)))
                   ;; underside of the material above the window: faces down
                   (mb-quad mb
                            (mb-vertex mb (* ro c0) yt (* ro s0) 0 -1 0)
                            (mb-vertex mb (* ro c1) yt (* ro s1) 0 -1 0)
                            (mb-vertex mb (* ri c1) yt (* ri s1) 0 -1 0)
                            (mb-vertex mb (* ri c0) yt (* ri s0) 0 -1 0))
                   ;; top of the material below it: faces up
                   (mb-quad mb
                            (mb-vertex mb (* ri c0) yb (* ri s0) 0 1 0)
                            (mb-vertex mb (* ri c1) yb (* ri s1) 0 1 0)
                            (mb-vertex mb (* ro c1) yb (* ro s1) 0 1 0)
                            (mb-vertex mb (* ro c0) yb (* ro s0) 0 1 0))))
        ;; the two sides
        (dolist (spec (list (cons (window-spec-k0 w) -1.0d0)
                            (cons (window-spec-k1 w) 1.0d0)))
          (let* ((k (car spec)) (sgn (cdr spec))
                 (a (* k dtheta)) (c (cos a)) (s (sin a))
                 ;; tangential normal, pointing into the opening
                 (nx (* sgn (- (sin a)))) (nz (* sgn (cos a))))
            (let ((p00 (mb-vertex mb (* ri c) yb (* ri s) nx 0 nz))
                  (p10 (mb-vertex mb (* ro c) yb (* ro s) nx 0 nz))
                  (p11 (mb-vertex mb (* ro c) yt (* ro s) nx 0 nz))
                  (p01 (mb-vertex mb (* ri c) yt (* ri s) nx 0 nz)))
              (if (plusp sgn)
                  (mb-quad mb p01 p11 p10 p00)
                  (mb-quad mb p00 p10 p11 p01)))))))))

;;; --------------------------------------------------------------------
;;; Measuring a mesh
;;; --------------------------------------------------------------------

(defun mesh-volume (m)
  "Enclosed volume by the divergence theorem, m³:  V = ⅙·Σ (a × b)·c.

Positive only if the surface is **closed** and wound **outward**, so one
number catches both of the mistakes a generated mesh actually makes.  A
hole leaves it wrong by roughly the hole; a reversed part comes out
negative.  This is why the suite measures volume rather than counting
shared edges — the parts here duplicate vertices at every seam, so edge
counting would report every crisp mechanical edge as a crack."
  (declare (type mesh m))
  (let ((v (mesh-vertices m)) (idx (mesh-indices m)) (sum 0.0d0))
    (flet ((vx (i k) (float (aref v (+ (* i +mesh-vertex-floats+) k)) 1.0d0)))
      (loop for tri from 0 below (floor (length idx) 3)
            do (let* ((i0 (aref idx (* tri 3)))
                      (i1 (aref idx (+ 1 (* tri 3))))
                      (i2 (aref idx (+ 2 (* tri 3))))
                      (ax (vx i0 0)) (ay (vx i0 1)) (az (vx i0 2))
                      (bx (vx i1 0)) (by (vx i1 1)) (bz (vx i1 2))
                      (cx (vx i2 0)) (cy (vx i2 1)) (cz (vx i2 2)))
                 (incf sum (+ (* ax (- (* by cz) (* bz cy)))
                              (* ay (- (* bz cx) (* bx cz)))
                              (* az (- (* bx cy) (* by cx))))))))
    (/ sum 6.0d0)))

(defun mesh-bounds (m)
  "(values min-x min-y min-z max-x max-y max-z)."
  (declare (type mesh m))
  (let ((v (mesh-vertices m))
        (lo (list 1d9 1d9 1d9)) (hi (list -1d9 -1d9 -1d9)))
    (loop for i from 0 below (mesh-vertex-count m)
          do (dotimes (k 3)
               (let ((x (float (aref v (+ (* i +mesh-vertex-floats+) k)) 1.0d0)))
                 (setf (nth k lo) (min (nth k lo) x)
                       (nth k hi) (max (nth k hi) x)))))
    (values-list (append lo hi))))

(defun mesh-normals-are-unit-p (m &optional (tol 1.0d-4))
  (let ((v (mesh-vertices m)))
    (loop for i from 0 below (mesh-vertex-count m)
          always (let* ((b (* i +mesh-vertex-floats+))
                        (nx (aref v (+ b 3))) (ny (aref v (+ b 4)))
                        (nz (aref v (+ b 5))))
                   (< (abs (- 1.0d0 (sqrt (+ (* nx nx) (* ny ny) (* nz nz)))))
                      tol)))))

;;; --------------------------------------------------------------------
;;; A cylinder about z, which is the crankshaft's axis
;;; --------------------------------------------------------------------

(defun mb-cylinder-z (mb cx cy z0 z1 r &key (segments 48))
  "A closed cylinder about the z axis, centred at (CX, CY)."
  (let ((dtheta (/ (* 2.0d0 pi) segments)))
    (dotimes (k segments)
      (let* ((a0 (* k dtheta)) (a1 (* (1+ k) dtheta))
             (c0 (cos a0)) (s0 (sin a0)) (c1 (cos a1)) (s1 (sin a1))
             (x0 (+ cx (* r c0))) (y0 (+ cy (* r s0)))
             (x1 (+ cx (* r c1))) (y1 (+ cy (* r s1))))
        ;; wall
        (mb-quad mb
                 (mb-vertex mb x0 y0 z0 c0 s0 0)
                 (mb-vertex mb x1 y1 z0 c1 s1 0)
                 (mb-vertex mb x1 y1 z1 c1 s1 0)
                 (mb-vertex mb x0 y0 z1 c0 s0 0))
        ;; caps
        (mb-tri mb (mb-vertex mb cx cy z1 0 0 1)
                (mb-vertex mb x0 y0 z1 0 0 1)
                (mb-vertex mb x1 y1 z1 0 0 1))
        (mb-tri mb (mb-vertex mb cx cy z0 0 0 -1)
                (mb-vertex mb x1 y1 z0 0 0 -1)
                (mb-vertex mb x0 y0 z0 0 0 -1))))))

;;; --------------------------------------------------------------------
;;; The parts
;;; --------------------------------------------------------------------

(defun rod-web-gap (e)
  "Axial room between the crank webs, which is where the big end goes."
  (* 0.9d0 (engine-web-width e)))

(defun make-barrel-mesh (e &key (segments 96))
  "The cylinder: a ported tube with cooling fins.

The fins are separate lathed rings rather than part of the tube's
profile, because the tube is a grid (it has holes in it) and the fins are
a solid of revolution (they do not).  Two constructions, one part."
  (let ((mb (make-mesh-builder))
        (ri (* 0.5d0 (engine-bore e)))
        (ro (engine-barrel-radius e))
        (y0 (engine-deck-height e))
        (y1 (crown-tdc-height e)))
    (mb-ported-tube mb ri ro y0 y1
                    (loop for p in (engine-ports e)
                          append (%port-windows e p segments))
                    :segments segments)
    ;; fins, evenly spaced up the barrel and stopping short of the ports
    (let* ((n (engine-fin-count e))
           (thick 0.0022d0)
           (top (- y1 0.004d0))
           (bottom (+ y0 0.006d0))
           (pitch (/ (- top bottom) (max 1 (1- n)))))
      (dotimes (i n)
        (let ((y (+ bottom (* i pitch))))
          (mb-lathe mb (list (cons ro y)
                             (cons (engine-fin-radius e) y)
                             (cons (engine-fin-radius e) (+ y thick))
                             (cons ro (+ y thick)))
                    :segments segments))))
    (mb-finish mb :barrel)))

(defun make-head-mesh (e &key (segments 96))
  "The head, closing the top of the bore.  A lathe, because it has no
holes in it — the plug boss is a separate stub on the same mesh."
  (let* ((mb (make-mesh-builder))
         (y0 (crown-tdc-height e))
         (y1 (engine-head-height e))
         ;; Slightly proud of the barrel, not out to the fin tips: a head
         ;; drawn at fin radius reads as a plate sitting on the engine
         ;; rather than as the top of it.
         (ro (+ (engine-barrel-radius e) 0.004d0)))
    ;; a squat cylinder with a shallow dome underneath it, which is where
    ;; the clearance volume of §3.1 physically lives
    (mb-lathe mb (list (cons 0.0d0 y0)
                       (cons (* 0.5d0 (engine-bore e)) y0)
                       (cons (* 0.5d0 (engine-bore e)) (+ y0 0.004d0))
                       (cons ro (+ y0 0.004d0))
                       (cons ro y1)
                       (cons 0.0d0 y1))
              :segments segments)
    (mb-cylinder-z mb 0.0d0 (+ y1 0.010d0) -0.006d0 0.006d0 0.006d0
                   :segments 24)
    (mb-finish mb :head)))

(defun make-piston-mesh (e &key (segments 64))
  "The piston, in a frame whose origin is the **crown**, extending down.

Built at the crown rather than at the pin because the crown is what the
ports are measured against (§3.3): the part and the port table then share
a datum, and the model matrix is a translation by the descent §3.2
computes and nothing else."
  (let* ((mb (make-mesh-builder))
         (r (- (* 0.5d0 (engine-bore e)) 0.0004d0))   ; running clearance
         (len (engine-piston-length e))
         (comp (engine-piston-compression-height e)))
    ;; Profile: hollow underside, up the skirt past two ring grooves, in
    ;; across the crown.  Written bottom-upward because MB-LATHE's
    ;; convention is that the material stays on the left — the same
    ;; profile written crown-downward describes a piston turned inside
    ;; out, and the only symptom is a negative volume.
    (mb-lathe mb (list (cons 0.0d0 (- (* 0.42d0 len)))
                       (cons (* 0.62d0 r) (- (* 0.55d0 len)))
                       (cons (* 0.62d0 r) (- len))
                       (cons r (- len))
                       (cons r -0.0100d0)
                       (cons (- r 0.0012d0) -0.0100d0)      ; ring 2
                       (cons (- r 0.0012d0) -0.0085d0)
                       (cons r -0.0085d0)
                       (cons r -0.0050d0)
                       (cons (- r 0.0012d0) -0.0050d0)      ; ring 1
                       (cons (- r 0.0012d0) -0.0035d0)
                       (cons r -0.0035d0)
                       (cons r 0.0d0)
                       (cons 0.0d0 0.0d0))
              :segments segments)
    ;; the gudgeon pin, on the axis at the compression height
    (mb-cylinder-z mb 0.0d0 (- comp) (- (* 0.62d0 r)) (* 0.62d0 r) 0.0055d0
                   :segments 24)
    (mb-finish mb :piston)))

(defun make-rod-mesh (e &key (segments 32))
  "The conrod, in a frame whose origin is the **big end** with +y toward
the small end.  Its length is the engine's rod length, so a rod that
disagreed with §3.2 would be visibly the wrong size."
  (let* ((mb (make-mesh-builder))
         (l (engine-rod e))
         (w (* 0.5d0 (rod-web-gap e)))
         (big (* 1.55d0 (engine-crankpin-radius e)))
         (small 0.0090d0)
         (shank (* 0.42d0 big)))
    (mb-cylinder-z mb 0.0d0 0.0d0 (- w) w big :segments segments)
    (mb-cylinder-z mb 0.0d0 l (* -0.55d0 w) (* 0.55d0 w) small :segments segments)
    ;; the shank: a tapering slab between them
    (mb-box mb (- shank) (* 0.35d0 big) (* -0.40d0 w)
            shank (- l (* 0.6d0 small)) (* 0.40d0 w))
    (mb-finish mb :rod)))

(defun make-crank-mesh (e &key (segments 48))
  "Crank webs, crankpin and journals, in a frame that rotates with θ.

The crankpin sits at (0, r) in this frame, so a rotation of −θ about z
carries it to (r·sin θ, r·cos θ) — which is where §3.2 says it is."
  (let* ((mb (make-mesh-builder))
         (r (engine-crank-radius e))
         (wr (engine-web-radius e))
         (ww (engine-web-width e))
         (g (* 0.5d0 (rod-web-gap e)))
         (z0 (+ g ww)))
    ;; two webs
    (mb-cylinder-z mb 0.0d0 0.0d0 (- z0) (- g) wr :segments segments)
    (mb-cylinder-z mb 0.0d0 0.0d0 g z0 wr :segments segments)
    ;; the crankpin, through both of them
    (mb-cylinder-z mb 0.0d0 r (- (+ g (* 0.5d0 ww))) (+ g (* 0.5d0 ww))
                   (engine-crankpin-radius e) :segments segments)
    ;; main journals, out either side
    (mb-cylinder-z mb 0.0d0 0.0d0 (- (+ z0 0.020d0)) (- z0)
                   (engine-journal-radius e) :segments segments)
    (mb-cylinder-z mb 0.0d0 0.0d0 z0 (+ z0 0.020d0)
                   (engine-journal-radius e) :segments segments)
    (mb-finish mb :crank)))

(defun make-flywheel-mesh (e &key (segments 64))
  "The flywheel, on the crank axis.  Its radius and width are §3.1's, so
the thing you watch smoothing the torque is the same object whose inertia
appears in §3.9's equation of motion."
  (let* ((mb (make-mesh-builder))
         (z0 (+ (* 0.5d0 (rod-web-gap e)) (engine-web-width e) 0.020d0)))
    (mb-cylinder-z mb 0.0d0 0.0d0 z0 (+ z0 (engine-flywheel-width e))
                   (engine-flywheel-radius e) :segments segments)
    (mb-finish mb :flywheel)))

(defun make-crankcase-mesh (e)
  "The case, as four walls and a floor.

A shell rather than a solid, and open at the top where the barrel meets
it, because a solid box would hide the mechanism it exists to contain —
which at M2 is the only thing there is to look at."
  (let* ((mb (make-mesh-builder))
         (hx (+ (engine-web-radius e) 0.014d0))
         (hz (+ (* 0.5d0 (rod-web-gap e)) (engine-web-width e) 0.010d0))
         (y0 (- (+ (engine-web-radius e) 0.014d0)))
         (y1 (engine-deck-height e))
         (tk 0.005d0))
    (mb-box mb (- hx) y0 (- hz) hx (+ y0 tk) hz)                    ; floor
    (mb-box mb (- hx) y0 (- hz) (+ (- hx) tk) y1 hz)                ; -x wall
    (mb-box mb (- hx tk) y0 (- hz) hx y1 hz)                        ; +x wall
    (mb-box mb (- hx) y0 (- hz) hx y1 (+ (- hz) tk))                ; -z wall
    (mb-box mb (- hx) y0 (- hz tk) hx y1 hz)                        ; +z wall
    (mb-finish mb :crankcase)))

;;; --------------------------------------------------------------------
;;; Where each part is, at a given crank angle
;;; --------------------------------------------------------------------
;;;
;;; These read engine/geom.lisp rather than repeating it.  That is the
;;; whole of §2.1 in four functions: the renderer never computes a
;;; position, it only asks where one is.

(defun piston-matrix (e theta)
  (declare (type engine e) (type f64 theta))
  (m4-translation 0.0 (- (crown-tdc-height e) (piston-descent e theta)) 0.0))

(defun crank-matrix (e theta)
  (declare (type engine e) (type f64 theta) (ignore e))
  (m4-rotation (v3 0 0 1) (- theta)))

(defun rod-matrix (e theta)
  "Big end at the crankpin, leaning by the rod obliquity of §3.2.

A rotation of φ about z takes the rod's local +y to (−sin φ, cos φ, 0),
and sin φ = λ·sin θ is exactly the lean the crank-slider requires — so
the drawn rod reaches the piston pin without anyone arranging that it
should."
  (declare (type engine e) (type f64 theta))
  (let ((r (engine-crank-radius e)))
    (m4* (m4-translation (* r (sin theta)) (* r (cos theta)) 0.0)
         (m4-rotation (v3 0 0 1) (rod-angle e theta)))))

(defun static-matrix (e theta)
  (declare (ignore e theta))
  (m4-identity))

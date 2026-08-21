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
    ;; The chamber first, at bore radius, then the casting out to the
    ;; barrel's diameter.  The chamber's depth is §3.1's clearance volume
    ;; over the bore area — which is where that number physically goes.
    (mb-lathe mb (list (cons 0.0d0 y0)
                       (cons (* 0.5d0 (engine-bore e)) y0)
                       (cons (* 0.5d0 (engine-bore e)) (chamber-height e))
                       (cons ro (chamber-height e))
                       (cons ro y1)
                       (cons 0.0d0 y1))
              :segments segments)
    ;; No plug boss here any more: M4.1 bolts a real plug in, and two
    ;; representations of the same fitting is one more than the project
    ;; allows itself.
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

(defun piston-matrix (e theta &optional throttle)
  (declare (type engine e) (type f64 theta) (ignore throttle))
  (m4-translation 0.0 (- (crown-tdc-height e) (piston-descent e theta)) 0.0))

(defun crank-matrix (e theta &optional throttle)
  (declare (type engine e) (type f64 theta) (ignore e throttle))
  (m4-rotation (v3 0 0 1) (- theta)))

(defun rod-matrix (e theta &optional throttle)
  "Big end at the crankpin, leaning by the rod obliquity of §3.2.

A rotation of φ about z takes the rod's local +y to (−sin φ, cos φ, 0),
and sin φ = λ·sin θ is exactly the lean the crank-slider requires — so
the drawn rod reaches the piston pin without anyone arranging that it
should."
  (declare (type engine e) (type f64 theta) (ignore throttle))
  (let ((r (engine-crank-radius e)))
    (m4* (m4-translation (* r (sin theta)) (* r (cos theta)) 0.0)
         (m4-rotation (v3 0 0 1) (rod-angle e theta)))))

(defun static-matrix (e theta &optional throttle)
  (declare (ignore e theta throttle))
  (m4-identity))

(defun throttle-slide-matrix (e theta &optional (throttle 0.0d0))
  "The slide rises as the throttle opens.

The only part in the engine whose position comes from a *control* rather
than from the crank, which is exactly why §5.9 said it earns its place:
without it §8.2's throttle moves a number and nothing else."
  (declare (type engine e) (ignore theta))
  (m4-translation 0.0 (* (float (or throttle 0.0d0) 1.0f0)
                         (float (engine-carburettor-bore e) 1.0f0))
                  0.0))

;;; --------------------------------------------------------------------
;;; A cylinder about x, for the things that stick out sideways
;;; --------------------------------------------------------------------

(defun mb-cylinder-x (mb cy cz x0 x1 r &key (segments 32) (cap t))
  "A cylinder about the x axis, centred at (CY, CZ) in the other two.

The stub and the carburettor both leave the engine sideways, and building
them along y and rotating would mean either a transform stack the builder
does not have or a second copy of the lathe.  One more primitive is
cheaper than either."
  (let ((dtheta (/ (* 2.0d0 pi) segments)))
    (dotimes (k segments)
      (let* ((a0 (* k dtheta)) (a1 (* (1+ k) dtheta))
             (c0 (cos a0)) (s0 (sin a0)) (c1 (cos a1)) (s1 (sin a1))
             (y0 (+ cy (* r c0))) (z0 (+ cz (* r s0)))
             (y1 (+ cy (* r c1))) (z1 (+ cz (* r s1))))
        (mb-quad mb
                 (mb-vertex mb x0 y0 z0 0 c0 s0)
                 (mb-vertex mb x0 y1 z1 0 c1 s1)
                 (mb-vertex mb x1 y1 z1 0 c1 s1)
                 (mb-vertex mb x1 y0 z0 0 c0 s0))
        (when cap
          (mb-tri mb (mb-vertex mb x1 cy cz 1 0 0)
                  (mb-vertex mb x1 y0 z0 1 0 0)
                  (mb-vertex mb x1 y1 z1 1 0 0))
          (mb-tri mb (mb-vertex mb x0 cy cz -1 0 0)
                  (mb-vertex mb x0 y1 z1 -1 0 0)
                  (mb-vertex mb x0 y0 z0 -1 0 0)))))))

;;; --------------------------------------------------------------------
;;; The ancillaries (§5.9)
;;; --------------------------------------------------------------------

(defun make-plug-mesh (e &key (segments 32))
  "The spark plug, threaded into the head on the cylinder axis.

Its electrode is at ELECTRODE-POSITION, which is the same point §5.5's
flame kernel grows from — the plug's model and the flame's origin read one
number, so they cannot drift apart."
  (let* ((mb (make-mesh-builder))
         (top (engine-head-height e))
         (thr (* 0.5d0 (engine-plug-thread e)))
         (hex (* 0.577d0 (engine-plug-hex e)))   ; flats to circumradius
         (reach (engine-plug-reach e))
         (body (engine-plug-body e))
         (ins (engine-plug-insulator e))
         (y0 (- top reach)))
    ;; thread, hex, insulator shoulder and terminal, as one solid of
    ;; revolution.  Up the outside, in across the top, down the axis.
    (mb-lathe mb (list (cons 0.0d0 y0)
                       (cons thr y0)
                       (cons thr top)
                       (cons hex top)
                       (cons hex (+ top body))
                       (cons (* 0.72d0 hex) (+ top body))
                       (cons (* 0.72d0 hex) (+ top body (* 0.18d0 ins)))
                       (cons (* 0.50d0 hex) (+ top body (* 0.30d0 ins)))
                       (cons (* 0.42d0 hex) (+ top body (* 0.86d0 ins)))
                       (cons (* 0.26d0 hex) (+ top body ins))
                       (cons 0.0d0 (+ top body ins)))
              :segments segments)
    ;; the centre electrode, down the bore of the thread, and the earth
    ;; strap bent across it with the gap between them
    (let ((gap (engine-plug-gap e)))
      (mb-lathe mb (list (cons 0.0d0 (- y0 (* 4.0d0 gap)))
                         (cons (* 0.13d0 thr) (- y0 (* 4.0d0 gap)))
                         (cons (* 0.13d0 thr) (+ y0 (* 0.3d0 reach)))
                         (cons 0.0d0 (+ y0 (* 0.3d0 reach))))
                :segments 12)
      (mb-box mb (* -0.55d0 thr) (- y0 (* 9.0d0 gap)) (* -0.16d0 thr)
              (* 0.55d0 thr) (- y0 (* 6.0d0 gap)) (* 0.16d0 thr))
      (mb-box mb (* -0.55d0 thr) (- y0 (* 9.0d0 gap)) (* -0.16d0 thr)
              (* -0.34d0 thr) y0 (* 0.16d0 thr)))
    (mb-finish mb :plug)))

(defun exhaust-stub-centre (e)
  "Height of the exhaust stub's axis above the crank axis, metres."
  (let ((p (port-of e :exhaust)))
    (- (port-window-top e p) (* 0.5d0 (port-height p)))))

(defun make-exhaust-stub-mesh (e &key (segments 32))
  "The stub the exhaust port breathes through, and what M9's expansion
chamber bolts to.

Its length is not decoration: at M9 the pipe is a tuned system and the
stub is the first section of it."
  (let* ((mb (make-mesh-builder))
         (y (exhaust-stub-centre e))
         (ri (* 0.5d0 (engine-exhaust-stub-bore e)))
         (ro (+ ri 0.0025d0))
         (rf (+ ro 0.008d0))            ; the flange, wider than the wall
         (x0 (* 0.92d0 (engine-barrel-radius e)))
         (x1 (+ x0 (engine-exhaust-stub-length e)))
         (xf (- x1 0.006d0)))           ; where the flange begins
    ;; A pipe with a flange at the mouth and a hole all the way through:
    ;; wall to the shoulder, flange, and the bore running the whole length
    ;; back the other way so its winding is inside-out with respect to the
    ;; wall.  Nothing caps either end — the two rings below close it.
    (mb-cylinder-x mb y 0.0d0 x0 xf ro :segments segments :cap nil)
    (mb-cylinder-x mb y 0.0d0 xf x1 rf :segments segments :cap nil)
    (mb-cylinder-x mb y 0.0d0 x1 x0 ri :segments segments :cap nil)
    (flet ((annulus (x nx r0 r1)
             ;; Wound to face along NX.  The two ends of a tube are mirror
             ;; images and one vertex order cannot serve both: used at both
             ;; ends unchanged it turns one of them inside out, which
             ;; MESH-VOLUME reports as a hole rather than as a wrong-way
             ;; face, and the picture goes on looking fine.
             (let ((dt (/ (* 2.0d0 pi) segments)))
               (dotimes (k segments)
                 (let* ((a0 (* (if (plusp nx) k (1+ k)) dt))
                        (a1 (* (if (plusp nx) (1+ k) k) dt)))
                   (mb-quad mb
                            (mb-vertex mb x (+ y (* r0 (cos a0))) (* r0 (sin a0)) nx 0 0)
                            (mb-vertex mb x (+ y (* r1 (cos a0))) (* r1 (sin a0)) nx 0 0)
                            (mb-vertex mb x (+ y (* r1 (cos a1))) (* r1 (sin a1)) nx 0 0)
                            (mb-vertex mb x (+ y (* r0 (cos a1))) (* r0 (sin a1)) nx 0 0)))))))
      ;; The mouth: a ring from the bore out to the rim of the flange, and
      ;; the hole in the middle of it is the whole point.  This used to be
      ;; a solid disc — MB-CYLINDER-X caps by default and the flange was
      ;; built without :cap nil — so the engine's one opening to the
      ;; outside read as a blanking plug.
      (annulus x1 1.0d0 ri rf)
      ;; the shoulder where the flange stands proud of the wall
      (annulus xf -1.0d0 ro rf)
      ;; and the ring that closes the inner end against the barrel
      (annulus x0 -1.0d0 ri ro))
    (mb-finish mb :exhaust-stub)))

(defun carburettor-centre (e)
  "Height of the carburettor's axis above the crank axis, metres."
  (let ((p (port-of e :inlet)))
    (- (port-window-top e p) (* 0.5d0 (port-height p)))))

(defun make-carburettor-mesh (e &key (segments 32))
  "The carburettor body, on the inlet side.

§5.9 defers the carburettor as a *model* — no metering, no atomisation, no
float bowl — and its **bore is already in the physics** (§3.7), where it is
what gives the throttle its authority.  So this is the one ancillary that
is mostly scenery, and the scenery has a job: §8.2's throttle should be
seen to move something."
  (let* ((mb (make-mesh-builder))
         (y (carburettor-centre e))
         (ri (* 0.5d0 (engine-carburettor-bore e)))
         (ro (+ ri 0.006d0))
         (x1 (* -0.92d0 (engine-barrel-radius e)))
         (x0 (- x1 (engine-carburettor-length e))))
    (mb-cylinder-x mb y 0.0d0 x0 x1 ro :segments segments :cap nil)
    (mb-cylinder-x mb y 0.0d0 x1 x0 ri :segments segments :cap nil)
    (flet ((annulus (x nx)
             (let ((dt (/ (* 2.0d0 pi) segments)))
               (dotimes (k segments)
                 (let* ((a0 (* k dt)) (a1 (* (1+ k) dt)))
                   (mb-quad mb
                            (mb-vertex mb x (+ y (* ri (cos a0))) (* ri (sin a0)) nx 0 0)
                            (mb-vertex mb x (+ y (* ro (cos a0))) (* ro (sin a0)) nx 0 0)
                            (mb-vertex mb x (+ y (* ro (cos a1))) (* ro (sin a1)) nx 0 0)
                            (mb-vertex mb x (+ y (* ri (cos a1))) (* ri (sin a1)) nx 0 0)))))))
      (annulus x0 -1.0d0)
      (annulus x1 1.0d0))
    ;; the slide tower, which the slide rides up and down inside
    (mb-box mb (- (* 0.5d0 (+ x0 x1)) ro) (+ y ro) (- ro)
            (+ (* 0.5d0 (+ x0 x1)) ro) (+ y ro 0.030d0) ro)
    ;; and a float bowl hung underneath, so it reads as a carburettor
    (mb-cylinder-z mb (* 0.5d0 (+ x0 x1)) (- y ro 0.011d0) -0.011d0 0.011d0
                   0.013d0 :segments segments)
    (mb-finish mb :carburettor)))

(defun make-throttle-slide-mesh (e)
  "The slide itself — the one part in the engine that moves with a control
rather than with the crank.  §8.2's throttle is what raises it."
  (let* ((mb (make-mesh-builder))
         (y (carburettor-centre e))
         (ri (* 0.5d0 (engine-carburettor-bore e)))
         (x (* 0.5d0 (+ (- (* -0.92d0 (engine-barrel-radius e))
                           (engine-carburettor-length e))
                        (* -0.92d0 (engine-barrel-radius e))))))
    ;; a flat slide across the throat, tall enough to shut it completely
    (mb-box mb (- x (* 0.55d0 ri)) (- y ri) (- (* 0.92d0 ri))
            (+ x (* 0.55d0 ri)) (+ y ri 0.026d0) (* 0.92d0 ri))
    (mb-finish mb :throttle-slide)))

(defun make-magneto-mesh (e &key (segments 24))
  "The ignition coil, beside the flywheel.

Cosmetic — but the *term* it stands for is not: §3.5's spark energy scales
with crank speed because magnets in that flywheel are passing this coil,
and below a threshold there is no spark at all.  It is worth being able to
point at the thing that is the reason a gentle kick fails."
  (let* ((mb (make-mesh-builder))
         (r (engine-flywheel-radius e))
         (z0 (+ (* 0.5d0 (rod-web-gap e)) (engine-web-width e) 0.020d0))
         (z1 (+ z0 (engine-flywheel-width e)))
         (mr (engine-magneto-radius e)))
    ;; a laminated core just clear of the rim, at the top
    (mb-box mb (* -0.7d0 mr) (+ r 0.002d0) (+ z0 0.003d0)
            (* 0.7d0 mr) (+ r 0.002d0 mr) (- z1 0.003d0))
    ;; and the coil wound round it
    (mb-cylinder-z mb 0.0d0 (+ r 0.002d0 (* 0.5d0 mr))
                   (+ z0 0.006d0) (- z1 0.006d0) (* 0.62d0 mr)
                   :segments segments)
    (mb-finish mb :magneto)))

;;; --------------------------------------------------------------------
;;; A banana, for scale
;;; --------------------------------------------------------------------
;;;
;;; Not a joke at the reader's expense — it is doing a job no number on
;;; the HUD can.  The camera of §5.1 frames each engine from that engine's
;;; own dimensions, so a 25 cc single and a 125 fill the viewport
;;; identically and nothing on screen says which one you are looking at.
;;; A familiar object of fixed size is the cheapest possible fix, and the
;;; internet settled on which object a long time ago.
;;;
;;; 180 mm long, which is a real one.  It does not scale with anything;
;;; that is the entire point of it.

(defparameter *banana-length* 0.180d0
  "Metres, tip to tip along the curve.  A supermarket banana.")

(defparameter *banana-thickness* 0.019d0
  "Maximum cross-section radius, metres.")

(defun make-banana-mesh (e &key (segments 44) (ring 14))
  "A banana, swept along an arc, placed beside E.

Built in world coordinates and drawn with the identity matrix, because
unlike every other part here it does not move with the crank and has no
business having a matrix function."
  (declare (type engine e))
  (let* ((mb (make-mesh-builder))
         (sweep 1.25d0)                            ; radians of bend
         (rc (/ *banana-length* sweep))            ; arc radius
         ;; Beside the engine and below it, clear of the flywheel, on the
         ;; side the camera opens on.  Derived from the engine so that a
         ;; bigger one does not have a banana inside its crankcase.
         (ox 0.0d0)
         (oy (- (+ (engine-web-radius e) 0.014d0)))
         ;; **Negative** z, which is the side the section keeps.  The clip
         ;; distance is `section - z`, so everything at positive z is what
         ;; a cutaway removes — and a scale reference that disappears the
         ;; moment you open the engine up is no use at all.
         (oz (- (+ (engine-flywheel-radius e) 0.055d0)))
         (rows '()))
    (flet ((radius (u)
             ;; Fat in the middle, tapering both ends, with the last
             ;; tenth left as a stalk.
             (if (< u 0.92d0)
                 (max 0.0015d0
                      (* *banana-thickness*
                         (expt (sin (* pi (/ u 0.92d0))) 0.55d0)))
                 0.0035d0)))
      (dotimes (i (1+ segments))
        (let* ((u (/ (float i 1.0d0) segments))
               (a (* (- u 0.5d0) sweep))
               (ca (cos a)) (sa (sin a))
               ;; centre line of the sweep
               (px (+ ox (* rc sa)))
               (py (+ oy (* rc (- (cos (* 0.5d0 sweep)) ca)) *banana-thickness*))
               (pz oz)
               ;; The frame.  The tangent is (cos a, sin a, 0), so the
               ;; in-plane normal is (-sin a, cos a, 0) and *not*
               ;; (sin a, cos a, 0) — which is not perpendicular to it at
               ;; all, and sweeping a circle along a frame that is not
               ;; orthogonal shears every cross-section into an ellipse
               ;; that grows with the bend.  The first version did that
               ;; and produced a canoe.
               (nx (- sa)) (ny ca)
               (r (radius u))
               (row '()))
          (dotimes (j ring)
            (let* ((th (* 2.0d0 pi (/ (float j 1.0d0) ring)))
                   (ct (cos th)) (st (sin th))
                   ;; radial direction = ct*(in-plane normal) + st*z
                   (dx (* ct nx)) (dy (* ct ny)) (dz st))
              (push (mb-vertex mb (+ px (* r dx)) (+ py (* r dy)) (+ pz (* r dz))
                               dx dy dz)
                    row)))
          (push (nreverse row) rows))))
    (setf rows (nreverse rows))
    ;; skin it
    (loop for (a b) on rows
          while b
          do (dotimes (j ring)
               (let ((j2 (mod (1+ j) ring)))
                 (mb-quad mb (nth j a) (nth j2 a) (nth j2 b) (nth j b)))))
    ;; cap the two ends so it is closed
    (let ((first-row (first rows)) (last-row (car (last rows))))
      (dotimes (j (- ring 2))
        (mb-tri mb (nth 0 first-row) (nth (+ j 2) first-row) (nth (+ j 1) first-row))
        (mb-tri mb (nth 0 last-row) (nth (+ j 1) last-row) (nth (+ j 2) last-row))))
    (mb-finish mb :banana)))

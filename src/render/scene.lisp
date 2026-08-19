;;;; render/scene.lisp — the frame (§5.1).
;;;;
;;;; Surface-agnostic on purpose: this draws into whatever framebuffer is
;;;; bound.  The headless path binds an FBO, the live window binds 0, and
;;;; neither knows about the other.  That is what keeps the tested path
;;;; and the watched path the same path — antsim's rule, and it is the
;;;; reason a visual regression here is catchable by a test at all.
;;;;
;;;; A scene owns GPU objects and therefore has to be destroyed.  It is
;;;; built once per context, not per frame: the meshes are static, and
;;;; only the model matrices change as the crank turns.

(in-package #:cl-piston)

(defconstant +gl-clip-distance0+ #x3000)

(defstruct (scene-part (:constructor %make-scene-part))
  (name :part :type keyword)
  (vao 0 :type unsigned-byte)
  (vbo 0 :type unsigned-byte)
  (ebo 0 :type unsigned-byte)
  (count 0 :type fixnum)                ; indices, not triangles
  (albedo (v3 0.6 0.6 0.6) :type vec3)
  (gloss 0.5f0 :type f32)
  ;; Radius at which this part's rim marks reach full scale, metres, or 0
  ;; for a part that carries none.  Only the axisymmetric parts need them
  ;; — see the commentary in the fragment shader.
  (mark 0.0f0 :type f32)
  ;; How this part moves.  A function of (engine, theta) returning a mat4,
  ;; and every one of them is in render/mesh.lisp reading engine/geom —
  ;; so the renderer never computes a position, it only asks for one.
  (matrix-fn #'static-matrix :type function))

(defstruct (scene (:constructor %make-scene))
  (solid-program 0 :type unsigned-byte)
  (background-program 0 :type unsigned-byte)
  (empty-vao 0 :type unsigned-byte)
  (parts nil :type list))

(defun upload-mesh (m albedo gloss matrix-fn &optional (mark 0.0))
  "Put M on the GPU.  Requires a current context."
  (declare (type mesh m))
  (let ((vao (gl:gen-vertex-array))
        (vbo (gl:gen-buffer))
        (ebo (gl:gen-buffer))
        (verts (mesh-vertices m))
        (idx (mesh-indices m))
        (stride (* +mesh-vertex-floats+ 4)))
    (gl:bind-vertex-array vao)
    (gl:bind-buffer :array-buffer vbo)
    (cffi:with-foreign-object (buf :float (length verts))
      (dotimes (i (length verts))
        (setf (cffi:mem-aref buf :float i) (aref verts i)))
      (%gl:buffer-data :array-buffer (* 4 (length verts)) buf :static-draw))
    (gl:bind-buffer :element-array-buffer ebo)
    (cffi:with-foreign-object (buf :unsigned-int (length idx))
      (dotimes (i (length idx))
        (setf (cffi:mem-aref buf :unsigned-int i) (aref idx i)))
      (%gl:buffer-data :element-array-buffer (* 4 (length idx)) buf :static-draw))
    (gl:enable-vertex-attrib-array 0)
    (gl:vertex-attrib-pointer 0 3 :float nil stride (cffi:null-pointer))
    (gl:enable-vertex-attrib-array 1)
    (gl:vertex-attrib-pointer 1 3 :float nil stride
                              (cffi:make-pointer (* 3 4)))
    (gl:bind-vertex-array 0)
    (%make-scene-part :name (mesh-name m) :vao vao :vbo vbo :ebo ebo
                      :count (length idx) :albedo albedo
                      :gloss (float gloss 1.0f0) :matrix-fn matrix-fn
                      :mark (float mark 1.0f0))))

(defparameter *materials*
  ;; name        albedo r g b        gloss
  '((:crankcase  0.40 0.42 0.45      0.20)
    (:barrel     0.52 0.54 0.57      0.28)
    (:head       0.46 0.48 0.52      0.30)
    (:piston     0.74 0.75 0.78      0.72)
    (:rod        0.62 0.64 0.68      0.65)
    (:crank      0.50 0.52 0.56      0.55)
    (:flywheel   0.33 0.34 0.38      0.40))
  "One entry per part.  Deliberately all grey: the engine is aluminium and
steel and pretending otherwise would be the first lie the picture told.
Legibility comes from the rim light in the fragment shader and from the
section, not from colouring parts to tell them apart.")

(defun %material (name)
  (let ((m (assoc name *materials*)))
    (if m
        (values (v3 (second m) (third m) (fourth m)) (fifth m))
        (values (v3 0.6 0.6 0.6) 0.4))))

(defun make-engine-scene (&optional (e *engine*))
  "Build every part of E and put it on the GPU.  Requires a context."
  (declare (type engine e))
  (let ((s (%make-scene
            :solid-program (link-program *solid-vertex-glsl*
                                         *solid-fragment-glsl*)
            :background-program (link-program *background-vertex-glsl*
                                              *background-fragment-glsl*)
            :empty-vao (gl:gen-vertex-array))))
    (setf (scene-parts s)
          (loop for (mesh fn mark)
                  in (list (list (make-crankcase-mesh e) #'static-matrix 0.0)
                           (list (make-barrel-mesh e) #'static-matrix 0.0)
                           (list (make-head-mesh e) #'static-matrix 0.0)
                           (list (make-crank-mesh e) #'crank-matrix
                                 (engine-web-radius e))
                           (list (make-flywheel-mesh e) #'crank-matrix
                                 (engine-flywheel-radius e))
                           (list (make-rod-mesh e) #'rod-matrix 0.0)
                           (list (make-piston-mesh e) #'piston-matrix 0.0))
                collect (multiple-value-bind (albedo gloss)
                            (%material (mesh-name mesh))
                          (upload-mesh mesh albedo gloss fn mark))))
    s))

(defun destroy-scene (s)
  (declare (type scene s))
  (dolist (p (scene-parts s))
    (gl:delete-vertex-arrays (list (scene-part-vao p)))
    (gl:delete-buffers (list (scene-part-vbo p) (scene-part-ebo p))))
  (gl:delete-program (scene-solid-program s))
  (gl:delete-program (scene-background-program s))
  (gl:delete-vertex-arrays (list (scene-empty-vao s)))
  (setf (scene-parts s) nil)
  (values))

(defun %uniform-matrix (program name m)
  (declare (type mat4 m))
  (let ((loc (gl:get-uniform-location program name)))
    (when (>= loc 0)
      (cffi:with-foreign-object (buf :float 16)
        (dotimes (i 16) (setf (cffi:mem-aref buf :float i) (aref m i)))
        ;; transpose = false: math/mat.lisp is already column-major, which
        ;; is the whole reason it is column-major.
        (%gl:uniform-matrix-4fv loc 1 nil buf)))))

(defun %uniform-v3 (program name v)
  (declare (type vec3 v))
  (let ((loc (gl:get-uniform-location program name)))
    (when (>= loc 0)
      (gl:uniformf loc (v3x v) (v3y v) (v3z v)))))

(defun draw-engine (s e theta camera &key section)
  "Draw the engine at crank angle THETA.  Requires a bound framebuffer
and a viewport; the caller owns those, because the caller knows whether
it is a window or an offscreen target.

SECTION is the z coordinate of the cutting plane, or NIL for a whole
engine.  Everything with z greater than it is discarded (§5.3)."
  (declare (type scene s) (type engine e) (type camera camera))
  (let ((theta (float theta 1.0d0)))
    ;; background first, with depth writes off so it never occludes
    (gl:disable :depth-test)
    (gl:use-program (scene-background-program s))
    (gl:bind-vertex-array (scene-empty-vao s))
    (gl:draw-arrays :triangles 0 3)
    (gl:enable :depth-test)
    (gl:depth-func :less)

    ;; Back-face culling stays OFF.  With a section plane the inside of
    ;; the far wall is exactly what should be visible, and culling it is
    ;; what makes a naive cutaway look like a hole rather than a cut.
    (gl:disable :cull-face)
    (if section
        (%gl:enable +gl-clip-distance0+)
        (%gl:disable +gl-clip-distance0+))

    (let ((prog (scene-solid-program s))
          (viewproj (m4* (camera-projection-matrix camera)
                         (camera-view-matrix camera))))
      (gl:use-program prog)
      (%uniform-matrix prog "u_viewproj" viewproj)
      (%uniform-v3 prog "u_eye" (camera-eye camera))
      (let ((loc (gl:get-uniform-location prog "u_section")))
        (when (>= loc 0)
          (gl:uniformf loc 0.0 0.0 1.0 (float (or section 1.0d3) 1.0f0))))
      (dolist (p (scene-parts s))
        (%uniform-matrix prog "u_model"
                         (funcall (scene-part-matrix-fn p) e theta))
        (%uniform-v3 prog "u_albedo" (scene-part-albedo p))
        (let ((loc (gl:get-uniform-location prog "u_gloss")))
          (when (>= loc 0) (gl:uniformf loc (scene-part-gloss p))))
        (let ((loc (gl:get-uniform-location prog "u_mark")))
          (when (>= loc 0) (gl:uniformf loc (scene-part-mark p))))
        (gl:bind-vertex-array (scene-part-vao p))
        (%gl:draw-elements :triangles (scene-part-count p)
                           :unsigned-int (cffi:null-pointer)))
      (gl:bind-vertex-array 0)
      (gl:use-program 0)
      (%gl:disable +gl-clip-distance0+)))
  (values))

;;; --------------------------------------------------------------------
;;; The headless path
;;; --------------------------------------------------------------------

(defun render-engine-png (path &key (engine *engine*) (theta 0.9d0)
                                    (width 960) (height 720)
                                    (section 0.0d0) camera)
  "Draw one frame into an offscreen target and write it.  Requires a
current context; use ENGINE-GALLERY to get one."
  (let ((cam (or camera (frame-engine-camera engine :width width
                                                    :height height))))
    (setf (camera-width cam) width (camera-height cam) height)
    (with-offscreen (o width height)
      (let ((s (make-engine-scene engine)))
        (unwind-protect
             (progn
               (bind-offscreen o)
               (gl:clear-color 0.03 0.033 0.04 1.0)
               (gl:clear :color-buffer-bit :depth-buffer-bit)
               (draw-engine s engine theta cam :section section)
               (gl:finish)
               (capture-offscreen o path))
          (destroy-scene s))))))

(defparameter *gallery-directory* #p"docs/images/"
  "Where RENDER-GALLERY writes.  Under docs/ because these are the
documentation's pictures, and they are generated rather than screenshot
so they cannot drift away from what the engine is.")

(defun render-gallery (&key (engine *engine*) (width 800) (height 600)
                            (directory *gallery-directory*))
  "Regenerate the documentation's images.

Brings up its own headless context, unlike RENDER-ENGINE-PNG which
expects the caller to own one.  The split is deliberate: the *frame* is
drawn wherever the caller says, so the window and the tests can share it,
while the *gallery* is a top-level command and has nobody to inherit a
context from.

The crank angles are not decorative.  Four of the six are the port events
§3.1 derives — the frames where you can check by eye that the crown is
where the timing table says it is, which is the whole argument for
building the renderer before the thermodynamics."
  (with-headless-gl (c :width width :height height)
   (unless (getf (gl-info) :version)
     (error "GL reports no version string — the libGL trap (§5.8)."))
   (multiple-value-bind (eo) (port-timing engine (port-of engine :exhaust))
    (multiple-value-bind (to) (port-timing engine (port-of engine :transfer))
      (let ((shots
              (list (list "10-tdc" 0.0d0 0.0d0
                          "top dead centre — the trapped volume of §3.1")
                    (list "11-exhaust-opens" eo 0.0d0
                          "the crown uncovers the exhaust, 94.9° ATDC")
                    (list "12-transfer-opens" to 0.0d0
                          "the transfers follow 25° later — the blowdown window")
                    (list "13-bdc" pi 0.0d0
                          "bottom dead centre, every port open")
                    (list "14-mid-stroke" 2.2d0 0.0d0
                          "mid-stroke, the rod at its most oblique")
                    (list "15-whole" 0.9d0 nil
                          "the engine, uncut"))))

        (ensure-directories-exist directory)
        (dolist (shot shots)
          (destructuring-bind (name theta section caption) shot
            (let ((path (merge-pathnames (format nil "~a.png" name) directory)))
              (render-engine-png path :engine engine :theta theta
                                      :width width :height height
                                      :section section)
              (format t "~&~a  ~a~%" (namestring path) caption))))
        ;; And the live view, HUD and all, so the README can show what the
        ;; window looks like without anyone taking a screenshot — which
        ;; would be the one picture in the documentation able to drift
        ;; away from the program that made it.
        (let ((path (merge-pathnames "16-live.png" directory)))
          (with-offscreen (o width height)
            (let ((sc (make-engine-scene engine))
                  (h (make-hud))
                  (st (make-state :engine engine :rpm 6500)))
              (unwind-protect
                   (let ((cam (frame-engine-camera engine :width width
                                                          :height height)))
                     ;; Run it first, so the panel is showing a *running*
                     ;; engine rather than a set of zeros — the readouts
                     ;; come from completed cycles and there have to be
                     ;; some.  Then stop on a moment mid-combustion, which
                     ;; is the one the picture is worth taking at.
                     (run-engine! engine st 0.30d0 :controls '(:throttle 0.90d0))
                     (loop repeat 60000
                           until (engine-state-burning st)
                           do (run-engine! engine st 2.0d-5
                                           :controls '(:throttle 0.90d0)))
                     (run-engine! engine st 1.5d-4 :controls '(:throttle 0.90d0))
                     (bind-offscreen o)
                     (gl:clear-color 0.03 0.033 0.04 1.0)
                     (gl:clear :color-buffer-bit :depth-buffer-bit)
                     (draw-engine sc engine (engine-state-theta st) cam
                                  :section 0.0d0)
                     (draw-engine-hud h engine st width height
                                      :fps 60.0 :speed 0.002 :section 0.0d0
                                      :throttle 0.90d0)
                     (gl:finish)
                     (capture-offscreen o path)
                     (format t "~&~a  the window, telemetry and keys~%"
                             (namestring path)))
                (destroy-hud h)
                (destroy-scene sc)))))
        (1+ (length shots)))))))

(defun headless-frame (&key (path #p"out/m2-frame.png") (engine *engine*)
                            (theta 0.9d0) (width 1000) (height 750)
                            (section 0.0d0))
  "Bring up a headless context, report what GL answered, draw one frame,
write a PNG.  This is what `make smoke` runs — and it is the same
DRAW-ENGINE the window calls, into an FBO instead of framebuffer 0."
  (with-headless-gl (c :width width :height height)
    (let ((info (gl-info)))
      (unless (getf info :version)
        (error "GL reports no version string.  This is the libGL trap — ~
                see src/render/preload.lisp.  Run under: guix shell nvda@580 -- ..."))
      (format t "~&GL       ~a~@
                 renderer ~a~@
                 vendor   ~a~@
                 GLSL     ~a~%"
              (getf info :version) (getf info :renderer)
              (getf info :vendor) (getf info :glsl))
      (let ((out (render-engine-png path :engine engine :theta theta
                                         :width width :height height
                                         :section section)))
        (format t "~&wrote ~a (~dx~d) at ~,1f° ATDC~a~%"
                (namestring (truename out)) width height
                (/ (* theta 180) pi)
                (if section ", sectioned" ""))
        out))))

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
  (gloss 0.5f0 :type f32)                ; roughness, 0 mirror to 1 matte
  (metal 1.0f0 :type f32)
  (cast 0.3f0 :type f32)
  ;; Brown speckle.  Exactly one part has any.
  (freckle 0.0f0 :type f32)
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
  (parts nil :type list)
  ;; §5.4's gas, drawn on the section plane
  (gas-program 0 :type unsigned-byte)
  (gas-vao 0 :type unsigned-byte)
  (gas-vbo 0 :type unsigned-byte)
  (gas-tex 0 :type unsigned-byte)
  (gas-w 0 :type fixnum)
  (gas-h 0 :type fixnum)
  (gas-scratch nil :type (or null f32v))
  ;; §5.9's ambient occlusion.  Allocated on first use and reallocated
  ;; when the viewport changes, because the window is resizable and the
  ;; gallery draws at half a dozen different sizes from one scene.
  (depth-program 0 :type unsigned-byte)
  (ao-program 0 :type unsigned-byte)
  (ao nil :type (or null ao-target))
  ;; §6.4's raymarch over the plume's density field
  (plume-program 0 :type unsigned-byte))

(defun upload-mesh (m albedo gloss matrix-fn &optional (mark 0.0)
                                                 (metal 1.0) (cast 0.3)
                                                 (freckle 0.0))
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
                      :mark (float mark 1.0f0)
                      :metal (float metal 1.0f0) :cast (float cast 1.0f0)
                      :freckle (float freckle 1.0f0))))

(defparameter *materials*
  ;;  name             albedo r g b        rough  metal  cast
  '((:crankcase        0.44 0.45 0.47      0.86   1.00   1.00)
    (:barrel           0.50 0.51 0.54      0.78   1.00   0.90)
    (:head             0.53 0.54 0.57      0.62   1.00   0.65)
    (:piston           0.72 0.72 0.74      0.34   1.00   0.12)
    (:rod              0.58 0.59 0.62      0.42   1.00   0.20)
    (:crank            0.60 0.61 0.65      0.26   1.00   0.05)
    (:flywheel         0.38 0.38 0.41      0.64   1.00   0.70)
    (:plug             0.66 0.67 0.70      0.30   1.00   0.05)
    (:exhaust-stub     0.46 0.44 0.42      0.58   1.00   0.45)
    (:carburettor      0.52 0.51 0.48      0.52   1.00   0.60)
    (:throttle-slide   0.78 0.79 0.82      0.10   1.00   0.00)
    (:magneto          0.26 0.25 0.27      0.74   0.20   0.55)
    ;; Not metal, and the only thing here that never was.
    (:banana           0.86 0.72 0.20      0.62   0.00   0.15))
  "Albedo, roughness, metalness and *cast fraction* per part.

Still one entry per part rather than a texture, and that is the right
resolution for a machine whose parts are each made of one thing.  What
changed at M4.1 is that they are no longer all the same entry.

**Roughness is what separates them**, not colour.  An engine is aluminium
and steel throughout, so tinting parts to tell them apart would be the lie
§5.9 warned about; but sand-cast aluminium and a machined crown genuinely
scatter light differently, and that difference is information the engine
was already carrying and the picture was throwing away.

**Cast fraction** is the third axis and the one that does most of the
work.  On an engine the material is largely *where the finish is*: the
same alloy sand-cast, honed and machined looks like three things.  It
perturbs the normal with a little value noise, which is what a sand-cast
surface does to a reflection and what a machined one does not.

Metalness is 1.0 almost everywhere because almost everything here is
metal.  The magneto is the exception — it is mostly windings and lacquer.")

(defun %material (name)
  "(values albedo roughness metalness cast)."
  (let ((m (assoc name *materials*)))
    (if m
        (values (v3 (second m) (third m) (fourth m))
                (fifth m) (sixth m) (seventh m))
        (values (v3 0.6 0.6 0.6) 0.5 1.0 0.3))))

(defun setup-gas (s field)
  "The quad the gas is painted on, and the texture it is painted from."
  (declare (type scene s) (type charge-field field))
  (let* ((x0 (charge-field-x0 field)) (x1 (charge-field-x1 field))
         (y0 (charge-field-y0 field)) (y1 (charge-field-y1 field))
         (verts (make-array 12 :element-type 'single-float
                               :initial-contents
                               (mapcar (lambda (x) (float x 1.0f0))
                                       (list x0 y0  x1 y0  x1 y1
                                             x0 y0  x1 y1  x0 y1))))
         (vao (gl:gen-vertex-array))
         (vbo (gl:gen-buffer))
         (tex (gl:gen-texture))
         (nx (charge-field-nx field)) (ny (charge-field-ny field)))
    (gl:bind-vertex-array vao)
    (gl:bind-buffer :array-buffer vbo)
    (cffi:with-foreign-object (buf :float 12)
      (dotimes (i 12) (setf (cffi:mem-aref buf :float i) (aref verts i)))
      (%gl:buffer-data :array-buffer 48 buf :static-draw))
    (gl:enable-vertex-attrib-array 0)
    (gl:vertex-attrib-pointer 0 2 :float nil 8 (cffi:null-pointer))
    (gl:bind-vertex-array 0)
    (gl:bind-texture :texture-2d tex)
    (gl:tex-image-2d :texture-2d 0 :rgba32f nx ny 0 :rgba :float
                     (cffi:null-pointer))
    ;; LINEAR, so a coarse field reads as gas rather than as a mosaic.  The
    ;; field is deliberately coarse (§5.4) and interpolating it is honest:
    ;; the model has one number per volume, so any structure between cells
    ;; is invention either way — smooth invention at least looks like gas.
    (gl:tex-parameter :texture-2d :texture-min-filter :linear)
    (gl:tex-parameter :texture-2d :texture-mag-filter :linear)
    (gl:tex-parameter :texture-2d :texture-wrap-s :clamp-to-edge)
    (gl:tex-parameter :texture-2d :texture-wrap-t :clamp-to-edge)
    (setf (scene-gas-vao s) vao (scene-gas-vbo s) vbo (scene-gas-tex s) tex
          (scene-gas-w s) nx (scene-gas-h s) ny
          (scene-gas-scratch s) (mkf32 (* 4 nx ny)))
    s))

(defun upload-charge (s field)
  "Put the field on the GPU: fresh, burned, temperature, region."
  (declare (type scene s) (type charge-field field))
  (let* ((nx (charge-field-nx field)) (ny (charge-field-ny field))
         (buf (scene-gas-scratch s))
         (fr (charge-field-fresh field)) (bu (charge-field-burned field))
         (tp (charge-field-temp field)) (rg (charge-field-region field)))
    (dotimes (i (* nx ny))
      (setf (aref buf (* 4 i)) (float (aref fr i) 1.0f0)
            (aref buf (+ 1 (* 4 i))) (float (aref bu i) 1.0f0)
            (aref buf (+ 2 (* 4 i))) (float (aref tp i) 1.0f0)
            ;; the region itself, not merely gas-or-not: the shader draws
            ;; the crankcase much more faintly, and needs to know which is
            ;; which
            (aref buf (+ 3 (* 4 i))) (float (aref rg i) 1.0f0)))
    (gl:bind-texture :texture-2d (scene-gas-tex s))
    (cffi:with-foreign-object (p :float (* 4 nx ny))
      (dotimes (i (* 4 nx ny)) (setf (cffi:mem-aref p :float i) (aref buf i)))
      (%gl:tex-sub-image-2d :texture-2d 0 0 0 nx ny :rgba :float p)))
  s)

(defun draw-gas (s e state field viewproj z)
  "Paint the charge onto the section plane.  Blended, no depth writes.

Every uniform is set *after* `use-program`, which is not a style point:
setting a uniform on a program that is not current is a
GL_INVALID_OPERATION, and the error surfaces at whichever call happens to
check next rather than at the one that caused it."
  (declare (type scene s) (type engine e) (type engine-state state)
           (type charge-field field) (type mat4 viewproj) (type f64 z))
  (let ((prog (scene-gas-program s))
        (peak 0.0d0) (duct-peak 0.0d0))
    (let ((fr (charge-field-fresh field)) (bu (charge-field-burned field))
          (rg (charge-field-region field)))
      (dotimes (i (length fr))
        (let ((v (+ (aref fr i) (aref bu i))))
          (if (= (aref rg i) +region-exhaust+)
              (setf duct-peak (max duct-peak v))
              (setf peak (max peak v))))))
    (gl:use-program prog)
    (%uniform-matrix prog "u_viewproj" viewproj)
    (let ((loc (gl:get-uniform-location prog "u_z")))
      (when (>= loc 0) (gl:uniformf loc (float z 1.0))))
    (gl:enable :blend)
    (gl:blend-func :src-alpha :one-minus-src-alpha)
    (gl:depth-mask nil)
    (gl:active-texture :texture0)
    (gl:bind-texture :texture-2d (scene-gas-tex s))
    (let ((loc (gl:get-uniform-location prog "u_field")))
      (when (>= loc 0) (gl:uniformi loc 0)))
    (let ((loc (gl:get-uniform-location prog "u_bounds")))
      (when (>= loc 0)
        (gl:uniformf loc (float (charge-field-x0 field) 1.0)
                     (float (charge-field-y0 field) 1.0)
                     (float (charge-field-x1 field) 1.0)
                     (float (charge-field-y1 field) 1.0))))
    (let ((loc (gl:get-uniform-location prog "u_peak")))
      (when (>= loc 0) (gl:uniformf loc (float peak 1.0))))
    (let ((loc (gl:get-uniform-location prog "u_duct_peak")))
      (when (>= loc 0) (gl:uniformf loc (float duct-peak 1.0))))
    (multiple-value-bind (px py) (plug-position e)
      (let ((loc (gl:get-uniform-location prog "u_plug")))
        (when (>= loc 0) (gl:uniformf loc (float px 1.0) (float py 1.0)))))
    (let ((loc (gl:get-uniform-location prog "u_flame")))
      (when (>= loc 0) (gl:uniformf loc (float (flame-radius e state) 1.0))))
    (gl:bind-vertex-array (scene-gas-vao s))
    (%gl:draw-arrays :triangles 0 6)
    (gl:bind-vertex-array 0)
    (gl:depth-mask t)
    (gl:disable :blend)
    (gl:use-program 0))
  (values))

(defun make-engine-scene (&optional (e *engine*))
  "Build every part of E and put it on the GPU.  Requires a context."
  (declare (type engine e))
  (let ((s (%make-scene
            :solid-program (link-program *solid-vertex-glsl*
                                         *solid-fragment-glsl*)
            :background-program (link-program *background-vertex-glsl*
                                              *background-fragment-glsl*)
            :gas-program (link-program *gas-vertex-glsl* *gas-fragment-glsl*)
            :depth-program (link-program *depth-vertex-glsl*
                                         *depth-fragment-glsl*)
            :ao-program (link-program *ao-vertex-glsl* *ao-fragment-glsl*)
            :plume-program (link-program *plume-vertex-glsl*
                                         *plume-fragment-glsl*)
            :empty-vao (gl:gen-vertex-array))))
    (setup-gas s (make-charge-field e))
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
                           (list (make-piston-mesh e) #'piston-matrix 0.0)
                           ;; §5.9's ancillaries
                           (list (make-plug-mesh e) #'static-matrix 0.0)
                           (list (make-exhaust-stub-mesh e) #'static-matrix 0.0)
                           (list (make-carburettor-mesh e) #'static-matrix 0.0)
                           (list (make-throttle-slide-mesh e)
                                 #'throttle-slide-matrix 0.0)
                           (list (make-magneto-mesh e) #'static-matrix 0.0)
                           ;; The scale reference, off unless asked for.
                           (list (make-banana-mesh e) #'static-matrix 0.0))
                collect (multiple-value-bind (albedo rough metal cast)
                            (%material (mesh-name mesh))
                          (upload-mesh mesh albedo rough fn mark metal cast
                                       (if (eq (mesh-name mesh) :banana)
                                           1.0 0.0)))))
    s))

(defun destroy-scene (s)
  (declare (type scene s))
  (dolist (p (scene-parts s))
    (gl:delete-vertex-arrays (list (scene-part-vao p)))
    (gl:delete-buffers (list (scene-part-vbo p) (scene-part-ebo p))))
  (gl:delete-program (scene-solid-program s))
  (gl:delete-program (scene-background-program s))
  (gl:delete-program (scene-gas-program s))
  (gl:delete-program (scene-depth-program s))
  (gl:delete-program (scene-ao-program s))
  (gl:delete-program (scene-plume-program s))
  (when (scene-ao s)
    (destroy-ao-target (scene-ao s))
    (setf (scene-ao s) nil))
  (gl:delete-vertex-arrays (list (scene-gas-vao s)))
  (gl:delete-buffers (list (scene-gas-vbo s)))
  (gl:delete-textures (list (scene-gas-tex s)))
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

(defparameter *show-banana* nil
  "Whether to draw the scale reference of MAKE-BANANA-MESH.

Off by default, because it is not part of the engine.  On when you want
to know how big the thing you are looking at actually is — the camera
frames every engine from its own dimensions, so a 25 cc and a 125 fill
the viewport identically and nothing else on screen tells you which.")

(defun visible-parts (s)
  "The parts to draw this frame.

DESTROY-SCENE deliberately does not go through here: a part that is not
being drawn still has buffers to free."
  (declare (type scene s))
  (if *show-banana*
      (scene-parts s)
      (remove :banana (scene-parts s) :key #'scene-part-name)))

(defun %draw-depth-only (s e theta throttle section viewproj)
  "The prepass.  Same geometry, same camera, same clip plane, no
fragment work."
  (let ((prog (scene-depth-program s)))
    (gl:use-program prog)
    (%uniform-matrix prog "u_viewproj" viewproj)
    (let ((loc (gl:get-uniform-location prog "u_section")))
      (when (>= loc 0)
        (gl:uniformf loc 0.0 0.0 1.0 (float (or section 1.0d3) 1.0f0))))
    (dolist (p (visible-parts s))
      (%uniform-matrix prog "u_model"
                       (funcall (scene-part-matrix-fn p) e theta throttle))
      (gl:bind-vertex-array (scene-part-vao p))
      (%gl:draw-elements :triangles (scene-part-count p)
                         :unsigned-int (cffi:null-pointer)))
    (gl:bind-vertex-array 0)))

(defun %render-ao (s e theta camera throttle section viewport)
  "Fill the scene's AO texture for this frame and leave the caller's
framebuffer and viewport exactly as they were.  Returns the target."
  (destructuring-bind (vx vy vw vh) viewport
    (let ((a (scene-ao s))
          (fbo (gl:get-integer :draw-framebuffer-binding)))
      (when (and a (or (/= (ao-target-width a) vw)
                       (/= (ao-target-height a) vh)))
        (destroy-ao-target a)
        (setf a nil (scene-ao s) nil))
      (unless a
        (setf a (make-ao-target vw vh)
              (scene-ao s) a))

      ;; Depth prepass.
      (gl:bind-framebuffer :framebuffer (ao-target-depth-fbo a))
      (gl:viewport 0 0 vw vh)
      (gl:clear-depth 1.0)
      (gl:enable :depth-test)
      (gl:depth-mask t)
      (gl:depth-func :less)
      (gl:clear :depth-buffer)
      (if section
          (%gl:enable +gl-clip-distance0+)
          (%gl:disable +gl-clip-distance0+))
      (%draw-depth-only s e theta throttle section
                        (m4* (camera-projection-matrix camera)
                             (camera-view-matrix camera)))
      (%gl:disable +gl-clip-distance0+)

      ;; The estimate itself.  No depth, no blend — one value per pixel.
      (gl:bind-framebuffer :framebuffer (ao-target-ao-fbo a))
      (gl:viewport 0 0 vw vh)
      (gl:disable :depth-test)
      (let ((prog (scene-ao-program s)))
        (gl:use-program prog)
        (gl:active-texture :texture0)
        (gl:bind-texture :texture-2d (ao-target-depth-tex a))
        (let ((loc (gl:get-uniform-location prog "u_depth")))
          (when (>= loc 0) (gl:uniformi loc 0)))
        (let ((loc (gl:get-uniform-location prog "u_viewport")))
          (when (>= loc 0)
            (gl:uniformf loc (float vw 1.0f0) (float vh 1.0f0))))
        (let ((loc (gl:get-uniform-location prog "u_near")))
          (when (>= loc 0) (gl:uniformf loc (camera-near camera))))
        (let ((loc (gl:get-uniform-location prog "u_far")))
          (when (>= loc 0) (gl:uniformf loc (camera-far camera))))
        (let ((loc (gl:get-uniform-location prog "u_proj")))
          (when (>= loc 0)
            (gl:uniformf loc (/ 1.0f0 (tan (* 0.5f0 (camera-fovy camera)))))))
        (let ((loc (gl:get-uniform-location prog "u_radius")))
          (when (>= loc 0) (gl:uniformf loc (float *ao-radius* 1.0f0))))
        (gl:bind-vertex-array (scene-empty-vao s))
        (gl:draw-arrays :triangles 0 3)
        (gl:bind-vertex-array 0))
      (gl:enable :depth-test)

      (gl:bind-framebuffer :framebuffer fbo)
      (gl:viewport vx vy vw vh)
      a)))

(defparameter *plume-steps* 96
  "Samples along a ray through the domain.  The domain is about a third of
a metre across and the cells are a few millimetres, so this is roughly
one sample per cell on the long diagonal — fewer and the plume bands.")

(defparameter *plume-opacity* 50.0d0
  "Extinction per unit density per metre.  The other half of
*PLUME-SMOKE-GAIN*, and kept separate from it because one is how much
soot the engine makes and this is how dark soot looks.

At unit density two centimetres of plume comes to an optical depth of
one.  That sounds aggressive and is not: the plume is geometrically thin
— measured, about four centimetres through the thickest part a few stub
lengths downstream — so a smaller number gives a column depth around 0.1,
which is a plume that is technically present and effectively invisible.
It was 0.106 before this was measured rather than guessed.")

(defun draw-plume (s f camera &key ao)
  "§6.4.  Raymarch the density field and blend it over the scene.

Drawn last of everything, because it is the only thing in the picture
that is in front of all of it and behind all of it at once."
  (declare (type scene s) (type fluid f) (type camera camera))
  (let ((prog (scene-plume-program s))
        (viewproj (m4* (camera-projection-matrix camera)
                       (camera-view-matrix camera)))
        (o (fluid-origin f)))
    (gl:use-program prog)
    (%uniform-matrix prog "u_inv_viewproj" (m4-invert viewproj))
    (%uniform-v3 prog "u_eye" (camera-eye camera))
    (flet ((u1 (name v) (let ((l (gl:get-uniform-location prog name)))
                          (when (>= l 0) (gl:uniformf l (float v 1.0f0)))))
           (u3 (name x y z) (let ((l (gl:get-uniform-location prog name)))
                              (when (>= l 0)
                                (gl:uniformf l (float x 1.0f0) (float y 1.0f0)
                                             (float z 1.0f0))))))
      (u3 "u_lo" (v3x o) (v3y o) (v3z o))
      (u3 "u_hi" (+ (v3x o) (* (fluid-nx f) (fluid-h f)))
                 (+ (v3y o) (* (fluid-ny f) (fluid-h f)))
                 (+ (v3z o) (* (fluid-nz f) (fluid-h f))))
      (u1 "u_near" (camera-near camera))
      (u1 "u_far" (camera-far camera))
      (u1 "u_ambient" *fluid-ambient-temperature*)
      (u1 "u_density" *plume-opacity*)
      (u1 "u_has_depth" (if ao 1.0 0.0))
      (let ((l (gl:get-uniform-location prog "u_steps")))
        (when (>= l 0) (gl:uniformi l *plume-steps*)))
      (when ao
        (let ((l (gl:get-uniform-location prog "u_viewport")))
          (when (>= l 0)
            (gl:uniformf l (float (ao-target-width ao) 1.0f0)
                         (float (ao-target-height ao) 1.0f0))))))
    (gl:active-texture :texture0)
    (gl:bind-texture :texture-3d (fluid-dens f))
    (gl:uniformi (gl:get-uniform-location prog "u_dens") 0)
    (gl:active-texture :texture1)
    (gl:bind-texture :texture-3d (fluid-temp f))
    (gl:uniformi (gl:get-uniform-location prog "u_temp") 1)
    (when ao
      (gl:active-texture :texture2)
      (gl:bind-texture :texture-2d (ao-target-depth-tex ao))
      (gl:uniformi (gl:get-uniform-location prog "u_depth") 2))
    (gl:active-texture :texture0)

    ;; Blended, and writing no depth: it is a participating medium, not a
    ;; surface, and anything drawn after it would be wrong either way.
    (gl:enable :blend)
    (gl:blend-func :src-alpha :one-minus-src-alpha)
    (gl:depth-mask nil)
    (gl:disable :depth-test)
    (gl:bind-vertex-array (scene-empty-vao s))
    (gl:draw-arrays :triangles 0 3)
    (gl:bind-vertex-array 0)
    (gl:enable :depth-test)
    (gl:depth-mask t)
    (gl:disable :blend)
    (gl:use-program 0))
  (values))

(defun draw-engine (s e theta camera &key section charge state plume
                                          (throttle 0.0d0)
                                          (ambient-occlusion *ambient-occlusion*))
  "Draw the engine at crank angle THETA.  Requires a bound framebuffer
and a viewport; the caller owns those, because the caller knows whether
it is a window or an offscreen target.

SECTION is the z coordinate of the cutting plane, or NIL for a whole
engine.  Everything with z greater than it is discarded (§5.3)."
  (declare (type scene s) (type engine e) (type camera camera))
  (let ((theta (float theta 1.0d0)))
    ;; §5.9's occlusion runs before anything is drawn into the caller's
    ;; target, because it wants its own framebuffer and a clean depth
    ;; buffer, and because the main pass then has the texture to sample.
    (let ((ao (when ambient-occlusion
                (%render-ao s e theta camera throttle section
                            (coerce (gl:get-integer :viewport) 'list)))))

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
      (let ((loc (gl:get-uniform-location prog "u_ao_on")))
        (when (>= loc 0) (gl:uniformf loc (if ao 1.0 0.0))))
      (when ao
        (gl:active-texture :texture1)
        (gl:bind-texture :texture-2d (ao-target-ao-tex ao))
        (gl:active-texture :texture0)
        (let ((loc (gl:get-uniform-location prog "u_ao")))
          (when (>= loc 0) (gl:uniformi loc 1)))
        (let ((loc (gl:get-uniform-location prog "u_viewport")))
          (when (>= loc 0)
            (gl:uniformf loc (float (ao-target-width ao) 1.0f0)
                             (float (ao-target-height ao) 1.0f0)))))
      (let ((loc (gl:get-uniform-location prog "u_section")))
        (when (>= loc 0)
          (gl:uniformf loc 0.0 0.0 1.0 (float (or section 1.0d3) 1.0f0))))
      (dolist (p (visible-parts s))
        (%uniform-matrix prog "u_model"
                         (funcall (scene-part-matrix-fn p) e theta throttle))
        (%uniform-v3 prog "u_albedo" (scene-part-albedo p))
        (let ((loc (gl:get-uniform-location prog "u_rough")))
          (when (>= loc 0) (gl:uniformf loc (scene-part-gloss p))))
        (let ((loc (gl:get-uniform-location prog "u_mark")))
          (when (>= loc 0) (gl:uniformf loc (scene-part-mark p))))
        (let ((loc (gl:get-uniform-location prog "u_metal")))
          (when (>= loc 0) (gl:uniformf loc (scene-part-metal p))))
        (let ((loc (gl:get-uniform-location prog "u_freckle")))
          (when (>= loc 0) (gl:uniformf loc (scene-part-freckle p))))
        (let ((loc (gl:get-uniform-location prog "u_cast")))
          (when (>= loc 0) (gl:uniformf loc (scene-part-cast p))))
        (gl:bind-vertex-array (scene-part-vao p))
        (%gl:draw-elements :triangles (scene-part-count p)
                           :unsigned-int (cffi:null-pointer)))
      (gl:bind-vertex-array 0)
      (gl:use-program 0)
      (%gl:disable +gl-clip-distance0+)
      ;; §5.4's gas, last and blended, and only when the engine is open:
      ;; the field lives in the section plane and with the engine whole
      ;; there is nothing to see through.
      (when (and charge state section)
        (upload-charge s charge)
        (draw-gas s e state charge viewproj (float section 1.0d0)))
      ;; §6.4's plume, after everything: it is the only thing in the
      ;; picture that is in front of the engine and behind it at once.
      (when plume (draw-plume s plume camera :ao ao)))
    ;; The AO texture stays bound on unit 1 for the whole solid pass and
    ;; is released here; unit 0 belongs to the gas.
    (when ao
      (gl:active-texture :texture1)
      (gl:bind-texture :texture-2d 0)
      (gl:active-texture :texture0))))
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
        ;; §5.9's occlusion, shown the only way it can honestly be shown:
        ;; the same frame twice.  On its own the effect reads as "the
        ;; render got slightly darker"; against its own control it is the
        ;; difference between a crankcase with an inside and a flat grey
        ;; slab with a rod painted on it.
        (dolist (shot '(("50-with-occlusion" t
                         "the barrel stands on the case, the fins separate")
                        ("51-without-occlusion" nil
                         "the same frame, and the same geometry, flat")))
          (destructuring-bind (name on caption) shot
            (let ((*ambient-occlusion* on)
                  (path (merge-pathnames (format nil "~a.png" name) directory)))
              (render-engine-png path :engine engine :theta 1.9d0
                                      :width width :height height
                                      :section 0.0d0)
              (format t "~&~a  ~a~%" (namestring path) caption))))

        ;; The gas (§5.4).  Four moments, chosen because each is one of
        ;; §5.4's promises: the blowdown pulse leaving while the transfers
        ;; are still shut, the loop carrying fresh charge up the far wall,
        ;; the short-circuit ribbon crossing to the exhaust, and the flame.
        (with-offscreen (o width height)
          (let ((sc (make-engine-scene engine))
                (st (make-state :engine engine :rpm 5000))
                (fld (make-charge-field engine))
                (cam (frame-engine-camera engine :width width :height height
                                                 :azimuth 0.0 :elevation 0.08)))
            (unwind-protect
                 (progn
                   (run-engine! engine st 0.3d0 :controls '(:throttle 0.9d0))
                   (charge-seed fld engine st)
                   (dolist (shot '(("40-blowdown" 108 "the exhaust cracks open and the pulse leaves, transfers still shut")
                                   ("41-scavenge" 175 "the loop carries fresh charge up the far wall")
                                   ("42-short-circuit" 205 "and some of it crosses straight to the exhaust")
                                   ("43-flame" 8 "the kernel at the plug — the heat release, not an animation of it")))
                     (destructuring-bind (name deg caption) shot
                       (loop repeat 40000
                             until (let ((d (/ (* 180 (engine-state-theta st)) pi)))
                                     (and (> d (- deg 3)) (< d (+ deg 6))))
                             do (run-engine! engine st 2.0d-4
                                             :controls '(:throttle 0.9d0))
                                (charge-step fld engine st 2.0d-4 :throttle 0.9d0))
                       (let ((path (merge-pathnames (format nil "~a.png" name)
                                                    directory)))
                         (bind-offscreen o)
                         (gl:clear-color 0.03 0.033 0.04 1.0)
                         (gl:clear :color-buffer-bit :depth-buffer-bit)
                         (draw-engine sc engine (engine-state-theta st) cam
                                      :section 0.0d0 :charge fld :state st
                                      :throttle 0.9d0)
                         (gl:finish)
                         (capture-offscreen o path)
                         (format t "~&~a  ~a~%" (namestring path) caption)))))
              (destroy-scene sc))))
        ;; And the live view, HUD and all, so the README can show what the
        ;; window looks like without anyone taking a screenshot — which
        ;; would be the one picture in the documentation able to drift
        ;; away from the program that made it.
        ;; §6's plume.  It needs the engine and the air run *together*
        ;; for a while before there is anything to photograph — the
        ;; puffs are the port opening, so a cold start has none.
        (let ((f (make-fluid :engine engine :cells-x 96))
              (sc (make-engine-scene engine))
              (st (make-state :engine engine :rpm 3500)))
          (unwind-protect
               (let ((dt (/ 1.0d0 120)))
                 (fluid-voxelise-engine f :engine engine)
                 (dotimes (i 60)
                   (run-engine! engine st (/ 1.0d0 200)
                                :controls (list :throttle 0.55d0)))
                 (let ((flux (make-exhaust-flux)))
                   (dotimes (i 240)
                     (run-engine! engine st dt
                                  :controls (list :throttle 0.55d0)
                                  :on-step
                                  (lambda (s sdt)
                                    (exhaust-flux-accumulate flux engine s sdt
                                                             :throttle 0.55d0)))
                     (fluid-advance f flux dt :engine engine :state st)))
                 (with-offscreen (o width height)
                   (let ((cam (frame-plume-camera engine :width width
                                                         :height height
                                                         :azimuth 0.75
                                                         :elevation 0.22)))
                     ;; Exactly the framing the window opens on, so the
                     ;; documentation picture is a picture of what running
                     ;; the program looks like.
                     (bind-offscreen o)
                     (gl:clear-color 0.05 0.06 0.08 1.0)
                     (gl:clear :color-buffer :depth-buffer)
                     (draw-engine sc engine (engine-state-theta st) cam
                                  :section nil :plume f)
                     (resolve-offscreen o)
                     (let ((path (merge-pathnames "60-plume.png" directory)))
                       (capture-offscreen o path)
                       (format t "~&~a  the exhaust, four seconds after ~
                                  starting~%" (namestring path))))))
            (destroy-fluid f)
            (destroy-scene sc)))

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

;;; --------------------------------------------------------------------
;;; The animation
;;; --------------------------------------------------------------------
;;;
;;; A running engine, in slow motion, as a loop — the one picture in the
;;; documentation that shows the thing this project is actually about,
;;; which is that all of it moves together.  A still frame can show the
;;; piston somewhere and the plume somewhere; only a moving one shows that
;;; the puff leaves *because* the port opened.
;;;
;;; Sampled at equal crank angles over exactly one revolution rather than
;;; at equal times, and for two reasons.  A two-stroke's cycle *is* one
;;; revolution, so a turn of the crank is the whole story; and the engine
;;; speeds up and slows down within a cycle (§3.9), so equal time steps
;;; would linger through the power stroke and hurry the compression, which
;;; is exactly backwards from what anyone wants to look at.

(defparameter *animation-frames* 48
  "Frames in one revolution.  Forty-eight is 7.5 degrees a frame, which
is fine enough that the crank does not jump and few enough that the file
stays small.")

(defun render-engine-family (&key (directory *gallery-directory*)
                                  (width 460) (height 560))
  "The three engines of EXAMPLE-ENGINES, drawn at one scale, with a banana.

One camera, sized for the largest and used for all of them, so that the
difference on the page is the difference in the engines and not a
difference in framing.  The meshes are generated from the same parameter
block the physics reads, so this picture cannot show a size the
simulation is not running.

The banana is forced on here, whatever the live window's toggle happens
to be set to.  One camera makes the engines comparable *with each other*;
it does not say how big any of them is, and these three pictures are the
one place in the documentation where that is the whole question."
  (let ((*show-banana* t))
   (with-headless-gl (c :width width :height height)
    c
    (unless (getf (gl-info) :version)
      (error "GL reports no version string — the libGL trap (§5.8)."))
    (let* ((family (example-engines))
           (biggest (second (car (last family))))
           (cam (frame-engine-camera biggest :width width :height height
                                             :azimuth 0.5 :elevation 0.18)))
      (setf (camera-distance cam) (* 1.15 (camera-distance cam)))
      (dolist (row family)
        (destructuring-bind (label engine fan) row
          (declare (ignore fan))
          (let ((path (merge-pathnames
                       (format nil "70-family-~a.png"
                               (substitute #\- #\Space label))
                       directory)))
            (render-engine-png path :engine engine :theta 1.6d0
                                    :width width :height height
                                    :section 0.0d0 :camera cam)
            (format t "~&~a  ~a, ~,1f cc~%" (namestring path) label
                    (* 1d6 (engine-swept-volume engine)))))))))
  (values))

(defun render-animation (&key (engine *engine*) (width 480) (height 380)
                              (directory #p"out/animation/")
                              (rpm 3000) (throttle 0.50d0)
                              ;; A quadratic load, as §3.9's note says
                              ;; almost everything an engine drives is.
                              ;; Without one it simply revs until friction
                              ;; stops it — the first cut of this ran at
                              ;; 8900 rpm, where a revolution is 6.7 ms and
                              ;; the exhaust is a continuous jet rather
                              ;; than the puffs the animation exists to
                              ;; show.
                              ;; 2.5e-5 against half throttle settles at
                              ;; about 3150 rpm and 4.4 bar IMEP — inside
                              ;; §3.12's band, so what the teaser shows is
                              ;; an engine running properly rather than one
                              ;; posed to look good.  A revolution is then
                              ;; 19 ms, which is slow enough that the
                              ;; exhaust leaves in separate puffs.
                              (fan 2.5d-5)
                              (frames *animation-frames*)
                              (settle 1.2d0)
                              (reach 0.26d0))
  "Render one revolution of a running engine as numbered PNG frames.

No HUD and no readouts: this is a teaser, and the point of it is the
machine.  SETTLE is how long the engine and the air run before the first
frame is kept, because a plume has to exist before it can be filmed."
  (ensure-directories-exist directory)
  (with-headless-gl (c :width width :height height)
    c
    (unless (getf (gl-info) :version)
      (error "GL reports no version string — the libGL trap (§5.8)."))
    (let ((sc (make-engine-scene engine))
          (cf (make-charge-field engine))
          (fl (make-fluid :engine engine))
          (flux (make-exhaust-flux))
          (st (make-state :engine engine :rpm rpm))
          (dt (/ 1.0d0 240)))
      (unwind-protect
           (progn
             (fluid-voxelise-engine fl :engine engine)
             (charge-seed cf engine st)
             ;; Let it run: the charge field has to fill and the plume has
             ;; to reach the far end of the domain, or the first frames
             ;; show an engine that has just been switched on.
             (loop repeat (round (/ settle dt))
                   do (run-engine! engine st dt
                                   :controls (list :throttle throttle
                                                   :fan fan)
                                   :on-step
                                   (lambda (s sdt)
                                     (exhaust-flux-accumulate flux engine s sdt
                                                              :throttle throttle)))
                      (charge-step cf engine st dt :throttle throttle)
                      (fluid-advance fl flux dt :engine engine :state st))
             (with-offscreen (o width height)
               (let ((cam (frame-plume-camera engine :width width :height height
                                                     :azimuth 0.62
                                                     :elevation 0.19
                                                     :reach reach))
                     (step (/ (* 2.0d0 pi) frames)))
                 (dotimes (i frames)
                   ;; Walk to this frame's crank angle.  The engine picks
                   ;; its own sub-steps, so this only has to stop close
                   ;; enough that the picture does not stutter.
                   (let ((target (* i step)))
                     (loop repeat 4000
                           until (let ((d (- (engine-state-theta st) target)))
                                   (< (abs (atan (sin d) (cos d))) (* 0.4d0 step)))
                           do (run-engine! engine st (/ dt 8)
                                           :controls (list :throttle throttle
                                                           :fan fan)
                                           :on-step
                                           (lambda (s sdt)
                                             (exhaust-flux-accumulate
                                              flux engine s sdt
                                              :throttle throttle)))
                              (charge-step cf engine st (/ dt 8) :throttle throttle)
                              (fluid-advance fl flux (/ dt 8)
                                             :engine engine :state st)))
                   (bind-offscreen o)
                   (gl:clear-color 0.03 0.033 0.04 1.0)
                   (gl:clear :color-buffer :depth-buffer)
                   (draw-engine sc engine (engine-state-theta st) cam
                                :section 0.0d0 :charge cf :state st
                                :plume fl :throttle throttle)
                   (resolve-offscreen o)
                   (capture-offscreen
                    o (merge-pathnames (format nil "frame-~3,'0d.png" i)
                                       directory)))))
             (format t "~&~a  ~d frames, one revolution at ~,0f rpm~%"
                     (namestring directory) frames
                     (omega->rpm (engine-state-omega st))))
        (destroy-fluid fl)
        (destroy-scene sc))))
  (values))

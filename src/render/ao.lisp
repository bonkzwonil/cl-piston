;;;; ao.lisp — screen-space ambient occlusion (§5.9)
;;;;
;;;; Why this exists at all: the engine is a machine of nested cylinders,
;;;; and nested cylinders under a single key light read as a flat cluster
;;;; of similar greys.  Contact darkening is what separates the barrel
;;;; from the case it stands on, the fin from the fin below it, and the
;;;; piston from the bore it sits in.  §5.9 calls it the largest single
;;;; legibility win available here, and it is.
;;;;
;;;; Why it waited for M4: the chamber glows.  An occlusion term applied
;;;; to *everything* would dim the flame's own light, which is wrong —
;;;; so the pass had to exist alongside a lit chamber before it could be
;;;; tuned against one.  It multiplies the ambient terms only.
;;;;
;;;; Why a second framebuffer: the main target is multisampled and
;;;; attaches its depth as a *renderbuffer*, which is not sampleable.
;;;; Reading depth back therefore needs its own single-sample target
;;;; with depth as a texture.  Drawing the geometry twice is the cost;
;;;; the depth-only program has an empty fragment shader, so the second
;;;; pass is vertex-bound and cheap.

(in-package #:cl-piston)

(defstruct (ao-target (:constructor %make-ao-target))
  (depth-fbo 0 :type unsigned-byte)
  (depth-tex 0 :type unsigned-byte)
  (ao-fbo 0 :type unsigned-byte)
  (ao-tex 0 :type unsigned-byte)
  (width 0 :type fixnum)
  (height 0 :type fixnum))

(defun make-ao-target (width height)
  "A depth texture to read and a single-channel buffer to write.  Both
at full resolution: the geometry here is thin — fins, rings, a plug gap
— and a half-resolution depth prepass loses exactly the edges the effect
is being asked to find."
  (declare (type fixnum width height))
  (let ((dtex (gl:gen-texture))
        (dfbo (gl:gen-framebuffer))
        (atex (gl:gen-texture))
        (afbo (gl:gen-framebuffer)))
    (gl:bind-texture :texture-2d dtex)
    (gl:tex-image-2d :texture-2d 0 :depth-component24 width height 0
                     :depth-component :unsigned-int (cffi:null-pointer))
    (gl:tex-parameter :texture-2d :texture-min-filter :nearest)
    (gl:tex-parameter :texture-2d :texture-mag-filter :nearest)
    ;; Clamp, so the disc taps that fall off the edge of the screen read
    ;; the border pixel rather than wrapping round to the far side and
    ;; occluding the engine with itself.
    (gl:tex-parameter :texture-2d :texture-wrap-s :clamp-to-edge)
    (gl:tex-parameter :texture-2d :texture-wrap-t :clamp-to-edge)
    (gl:bind-framebuffer :framebuffer dfbo)
    (gl:framebuffer-texture-2d :framebuffer :depth-attachment :texture-2d dtex 0)
    ;; No colour attachment at all, so both ends have to be told.
    (gl:draw-buffer :none)
    (gl:read-buffer :none)
    (%check-framebuffer "AO depth")

    (gl:bind-texture :texture-2d atex)
    (gl:tex-image-2d :texture-2d 0 :r8 width height 0 :red :unsigned-byte
                     (cffi:null-pointer))
    (gl:tex-parameter :texture-2d :texture-min-filter :linear)
    (gl:tex-parameter :texture-2d :texture-mag-filter :linear)
    (gl:tex-parameter :texture-2d :texture-wrap-s :clamp-to-edge)
    (gl:tex-parameter :texture-2d :texture-wrap-t :clamp-to-edge)
    (gl:bind-framebuffer :framebuffer afbo)
    (gl:framebuffer-texture-2d :framebuffer :color-attachment0 :texture-2d atex 0)
    (gl:draw-buffer :color-attachment0)
    (%check-framebuffer "AO")
    (gl:bind-framebuffer :framebuffer 0)
    (%make-ao-target :depth-fbo dfbo :depth-tex dtex :ao-fbo afbo :ao-tex atex
                     :width width :height height)))

(defun destroy-ao-target (a)
  (declare (type ao-target a))
  (gl:delete-framebuffers (list (ao-target-depth-fbo a) (ao-target-ao-fbo a)))
  (gl:delete-textures (list (ao-target-depth-tex a) (ao-target-ao-tex a)))
  (values))

(defparameter *ao-radius* 0.012d0
  "Occlusion radius in metres.  Set to roughly a fin pitch: large enough
that a fin is darkened by its neighbour, small enough that the barrel
does not cast a general gloom over the crankcase.  A world-space radius
rather than a pixel one is what keeps the effect from strengthening as
the camera pulls back.")

(defvar *ambient-occlusion* t
  "Whether DRAW-ENGINE runs the §5.9 pass.  A switch rather than a
constant because it is the one effect worth turning off when comparing
frames, and because a driver without depth-texture support should be
able to lose it and still draw.")

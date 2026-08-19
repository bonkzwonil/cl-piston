;;;; render/camera.lisp — the orbit camera (§5.1).
;;;;
;;;; A plain value, in the shape of antsim's view.lisp and for the same
;;;; reason: the renderer takes one of these and does not care whether the
;;;; frame is going to an FBO or a window, which is what keeps the tested
;;;; path and the watched path the same path.
;;;;
;;;; Perspective rather than orthographic, unlike antsim.  An engine is a
;;;; machine of nested cylinders and a parallel projection makes a bore
;;;; and a piston skirt the same shape at every depth, which is exactly
;;;; the cue needed to see that one is inside the other.
;;;;
;;;; Spherical rather than free-flying, and deliberately.  There is one
;;;; object here and it is always the subject; a camera that can get lost
;;;; is a camera someone has to be rescued from.

(in-package #:cl-piston)

(defstruct (camera (:constructor %make-camera))
  (target (v3 0 0 0) :type vec3)
  (distance 0.35f0 :type f32)
  (azimuth 0.35f0 :type f32)            ; radians, 0 looks down −z
  (elevation 0.25f0 :type f32)          ; radians, clamped short of the poles
  (fovy 0.61f0 :type f32)               ; vertical, radians (§4.2)
  (near 0.01f0 :type f32)
  (far 5.0f0 :type f32)
  (width 960 :type fixnum)
  (height 720 :type fixnum))

(defun make-camera (&key (target (v3 0 0 0)) (distance 0.35) (azimuth 0.35)
                         (elevation 0.25) (fovy 0.61) (near 0.01) (far 5.0)
                         (width 960) (height 720))
  (%make-camera :target target :distance (float distance 1.0f0)
                :azimuth (float azimuth 1.0f0)
                :elevation (float elevation 1.0f0)
                :fovy (float fovy 1.0f0) :near (float near 1.0f0)
                :far (float far 1.0f0) :width width :height height))

(defun frame-engine-camera (e &key (width 960) (height 720) (azimuth 0.35)
                                   (elevation 0.25))
  "A camera framing the whole engine, from the engine's own dimensions.

The subject is a machine of known size, so there is no reason to guess a
distance: half the diagonal of what has to be visible, over the tangent
of half the field of view, plus a little air.  Change the stroke and the
camera pulls back by itself."
  (declare (type engine e))
  (let* ((top (float (engine-head-height e) 1.0f0))
         (bottom (float (- (+ (engine-web-radius e) 0.014d0)) 1.0f0))
         (half-height (* 0.5f0 (- top bottom)))
         (half-width (float (engine-flywheel-radius e) 1.0f0))
         (radius (sqrt (+ (* half-height half-height)
                          (* half-width half-width))))
         (fovy 0.61f0))
    (make-camera :target (v3 0 (* 0.5 (+ top bottom)) 0)
                 :distance (* 1.35 (/ radius (tan (* 0.5 fovy))))
                 :azimuth azimuth :elevation elevation :fovy fovy
                 :width width :height height)))

(defun camera-eye (c)
  "Where the camera is, in world metres."
  (declare (type camera c))
  (let* ((d (camera-distance c))
         (az (camera-azimuth c))
         (el (camera-elevation c)))
    (v3+ (camera-target c)
         (v3 (* d (sin az) (cos el))
             (* d (sin el))
             (* d (cos az) (cos el))))))

(defun camera-view-matrix (c)
  (declare (type camera c))
  (m4-look-at (camera-eye c) (camera-target c) (v3 0 1 0)))

(defun camera-projection-matrix (c)
  (declare (type camera c))
  (m4-perspective (camera-fovy c)
                  (/ (float (camera-width c) 1.0f0)
                     (float (camera-height c) 1.0f0))
                  (camera-near c) (camera-far c)))

(defun camera-orbit! (c d-azimuth d-elevation)
  "Turn the camera about its target.

Elevation stops just short of the poles.  Not a nicety: at exactly ±π/2
the view direction is parallel to the up vector, LOOK-AT's cross product
degenerates, and the frame flips over — which reads as a bug in the
renderer rather than as a camera reaching a place it cannot be."
  (declare (type camera c))
  (setf (camera-azimuth c) (+ (camera-azimuth c) (float d-azimuth 1.0f0))
        (camera-elevation c)
        (clampf (+ (camera-elevation c) (float d-elevation 1.0f0))
                -1.5f0 1.5f0))
  c)

(defun camera-dolly! (c factor)
  "Move in or out by FACTOR, bounded so the camera can neither pass
through the engine nor lose it."
  (declare (type camera c))
  (setf (camera-distance c)
        (clampf (* (camera-distance c) (float factor 1.0f0)) 0.06f0 3.0f0))
  c)

(defun camera-pan! (c dx dy)
  "Slide the target across the view plane, in units of the visible height
so that panning feels the same at every zoom level."
  (declare (type camera c))
  (let* ((scale (* (camera-distance c) (tan (* 0.5f0 (camera-fovy c)))))
         (az (camera-azimuth c))
         ;; right and up vectors of the current view
         (right (v3 (cos az) 0 (- (sin az))))
         (up (v3 0 1 0)))
    (setf (camera-target c)
          (v3+ (camera-target c)
               (v3+ (v3* right (* -2.0 scale (float dx 1.0f0)))
                    (v3* up (* 2.0 scale (float dy 1.0f0)))))))
  c)

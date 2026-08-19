;;;; live/window.lisp — the interactive window (§5.1, §8).
;;;;
;;;; A second *consumer* of the frame, never a fork of it.  This file
;;;; creates a window, pumps events and drives the clock; every pixel is
;;;; drawn by the same DRAW-ENGINE the headless gallery uses, into
;;;; framebuffer 0 instead of an FBO.  That is what keeps the watched path
;;;; and the tested path the same path.
;;;;
;;;; The context comes from GLFW, not from EGL — render/egl.lisp is not
;;;; involved.  The libGL preload still is, and still matters: it is what
;;;; makes the window's GL and the process's GL one implementation (§5.8).
;;;;
;;;; **There is no combustion yet.**  M2's engine is a mechanism, so the
;;;; only way to make it turn is to turn it: hold the up arrow and the
;;;; drive torque spins it up, let go and friction brings it down.  That is
;;;; not a placeholder for the physics — it *is* §3.9's equation of motion
;;;; with the gas force at atmosphere, and watching the coast-down is the
;;;; first time the flywheel is visibly doing its job.

(in-package #:cl-piston)

;;; A single window is the whole design, so its state is global rather
;;; than threaded through callbacks GLFW will only ever call with the
;;; arguments it chooses.
(defvar *live-engine* nil)
(defvar *live-state* nil)
(defvar *live-scene* nil)
(defvar *live-camera* nil)
(defvar *live-hud* nil)
(defvar *live-paused* nil)
(defvar *live-speed* 0.25d0
  "Simulated seconds per real second.

Opens at a quarter rather than 1×.  The subject is a mechanism whose
whole interest is *where things are relative to each other* — where the
crown is when a port opens, when the rod is most oblique — and at real
time even a slow idle turns faster than any of that can be read.  §2.6
says slow motion is the working range and this is where that starts.")

(defvar *live-drive* nil)
(defvar *live-brake* nil)
(defvar *live-section* t)
(defvar *live-section-z* 0.0d0)
(defvar *live-help* t)
(defvar *live-dragging* nil)
(defvar *live-panning* nil)
(defvar *live-last-x* 0.0d0)
(defvar *live-last-y* 0.0d0)

(defparameter *live-drive-torque* 2.5d0
  "N·m applied while the up arrow is held.

Comfortably above the breakaway friction of §3.1, so the engine starts
turning at once, and well below what would spin a 50 cc crank to
implausible speed — it settles around where windage balances it, which is
the point: the speed it reaches is a *result* of the friction model
rather than a number typed in.")

(defparameter *live-brake-torque* 1.5d0)

;;; Time compression is read from the *character* rather than the key.
;;;
;;; GLFW reports keys by their physical position on a US layout, not by
;;; the symbol printed on the cap.  On a German QWERTZ the `+` key sits
;;; where US has `]`, so it arrives as :RIGHT-BRACKET and a handler
;;; written for :EQUAL never fires.  The character callback is
;;; layout-aware by definition and needs no table of national layouts, so
;;; everything whose meaning is its *symbol* comes from here, while the
;;; key callback keeps only those whose meaning is their *position*:
;;; space, the arrows, home and escape.  antsim learned this the hard way.
(glfw:def-char-callback live-char (window codepoint)
  (declare (ignore window))
  ;; cl-glfw3 hands this callback a CHARACTER despite the C API passing a
  ;; code point.  Accept either rather than depend on which.
  (let ((ch (if (characterp codepoint) codepoint (code-char codepoint))))
    (case ch
      ((#\+ #\=) (setf *live-speed* (min 4.0d0 (* *live-speed* 2.0d0)))
                 (format t "~&speed ~,4fx~%" *live-speed*))
      ((#\- #\_) (setf *live-speed* (max 1.0d-4 (/ *live-speed* 2.0d0)))
                 (format t "~&speed ~,4fx~%" *live-speed*))
      ((#\s #\S) (setf *live-section* (not *live-section*)))
      ((#\, #\;) (decf *live-section-z* 0.004d0))
      ((#\. #\:) (incf *live-section-z* 0.004d0))
      ((#\r #\R) (setf (engine-state-theta *live-state*) 0.0d0
                       (engine-state-omega *live-state*) 0.0d0))
      ((#\h #\H #\?) (setf *live-help* (not *live-help*)))
      ((#\q #\Q) (glfw:set-window-should-close)))))

(glfw:def-key-callback live-key (window key scancode action mods)
  (declare (ignore window scancode mods))
  (let ((down (or (eq action :press) (eq action :repeat))))
    (case key
      (:escape (when (eq action :press) (glfw:set-window-should-close)))
      (:space (when (eq action :press) (setf *live-paused* (not *live-paused*))))
      (:up (setf *live-drive* down))
      (:down (setf *live-brake* down))
      (:home (when (eq action :press)
               (setf *live-camera*
                     (frame-engine-camera *live-engine*
                                          :width (camera-width *live-camera*)
                                          :height (camera-height *live-camera*)))))
      (t nil))))

(glfw:def-scroll-callback live-scroll (window x y)
  (declare (ignore window x))
  (camera-dolly! *live-camera* (if (plusp y) 0.90 1.111)))

(glfw:def-mouse-button-callback live-mouse (window button action mods)
  (declare (ignore window mods))
  (let ((down (eq action :press)))
    (case button
      (:left (setf *live-dragging* down))
      (:right (setf *live-panning* down))
      (t nil)))
  ;; cl-glfw3 returns a LIST here, not multiple values.  Binding it with
  ;; MULTIPLE-VALUE-BIND silently puts the whole list in the first
  ;; variable and the type error surfaces far from this line.
  (destructuring-bind (x y) (glfw:get-cursor-position)
    (setf *live-last-x* (float x 1.0d0) *live-last-y* (float y 1.0d0))))

(glfw:def-cursor-pos-callback live-cursor (window x y)
  (declare (ignore window))
  (let ((dx (- (float x 1.0d0) *live-last-x*))
        (dy (- (float y 1.0d0) *live-last-y*)))
    (setf *live-last-x* (float x 1.0d0) *live-last-y* (float y 1.0d0))
    (cond (*live-dragging*
           (camera-orbit! *live-camera* (* -0.008 dx) (* 0.008 dy)))
          (*live-panning*
           (camera-pan! *live-camera*
                        (/ dx (float (camera-width *live-camera*) 1.0d0))
                        (/ dy (float (camera-height *live-camera*) 1.0d0)))))))

(defun live-title (e s fps)
  (format nil "cl-piston — ~,0f rpm · ~,1f° ATDC · ~,3fx · ~,0f fps~@[ · paused~]"
          (state-rpm s) (/ (* 180 (engine-state-theta s)) pi)
          *live-speed* fps *live-paused*))

(defun run-live (&key (engine *engine*) (width 1100) (height 820)
                      (title "cl-piston"))
  "Open a window on ENGINE and run it.

Returns the engine state, so a session can keep poking at it afterwards."
  (glfw:with-init-window (:title title :width width :height height
                          :context-version-major 4
                          :context-version-minor 5
                          :opengl-profile :opengl-core-profile
                          ;; The window draws into framebuffer 0 rather
                          ;; than the multisampled offscreen target, so it
                          ;; has to ask for its own samples — and this
                          ;; scene is nothing but thin fins and near-
                          ;; vertical conrod edges, every one of which
                          ;; crawls without them.
                          :samples *msaa-samples*
                          :opengl-forward-compat t)
    (when (plusp *msaa-samples*) (gl:enable :multisample))
    (unless (gl:get-string :version)
      (error "GL reports no version string — the libGL trap (§5.8). ~
              Run under: guix shell glfw nvda@580 -- ..."))
    (format t "~&GL ~a | ~a~%" (gl:get-string :version) (gl:get-string :renderer))
    (format t "~&the key legend is drawn in the window; `h` hides it~%")
    (glfw:set-key-callback 'live-key)
    (glfw:set-char-callback 'live-char)
    (glfw:set-scroll-callback 'live-scroll)
    (glfw:set-mouse-button-callback 'live-mouse)
    (glfw:set-cursor-position-callback 'live-cursor)
    (setf *live-engine* engine
          *live-state* (make-state)
          *live-camera* (frame-engine-camera engine :width width :height height)
          *live-scene* (make-engine-scene engine)
          *live-hud* (make-hud)
          *live-paused* nil
          *live-drive* nil *live-brake* nil)
    (unwind-protect
         (let ((last (glfw:get-time))
               (fps 0.0d0)
               (title-timer 0.0d0))
           (loop until (glfw:window-should-close-p)
                 do (let* ((now (glfw:get-time))
                           (dt (min 0.1d0 (- now last))))
                      (setf last now)
                      (when (plusp dt)
                        (setf fps (+ (* 0.9d0 fps) (* 0.1d0 (/ 1.0d0 dt)))))
                      ;; Advance by wall-clock time times the compression.
                      ;; RUN-ENGINE! chooses its own steps inside that
                      ;; interval (§4.3), so the frame rate cannot change
                      ;; what the engine does — only how much of it you
                      ;; see between two pictures.
                      (unless *live-paused*
                        (run-engine! engine *live-state* (* dt *live-speed*)
                                     :torque-args
                                     (list :applied (if *live-drive*
                                                        *live-drive-torque*
                                                        0.0d0)
                                           :load (if *live-brake*
                                                     *live-brake-torque*
                                                     0.0d0))))
                      (destructuring-bind (fw fh) (glfw:get-framebuffer-size)
                        (setf (camera-width *live-camera*) fw
                              (camera-height *live-camera*) fh)
                        (gl:bind-framebuffer :framebuffer 0)
                        (gl:viewport 0 0 fw fh))
                      (gl:clear-color 0.03 0.033 0.04 1.0)
                      (gl:clear :color-buffer-bit :depth-buffer-bit)
                      (draw-engine *live-scene* engine
                                   (engine-state-theta *live-state*)
                                   *live-camera*
                                   :section (when *live-section* *live-section-z*))
                      (draw-engine-hud *live-hud* engine *live-state*
                                       (camera-width *live-camera*)
                                       (camera-height *live-camera*)
                                       :fps fps :speed *live-speed*
                                       :section (when *live-section*
                                                  *live-section-z*)
                                       :paused *live-paused*
                                       :drive *live-drive*
                                       :brake *live-brake*
                                       :keys *live-help*)
                      (glfw:swap-buffers)
                      (glfw:poll-events)
                      (incf title-timer dt)
                      (when (> title-timer 0.25d0)
                        (setf title-timer 0.0d0)
                        (glfw:set-window-title
                         (live-title engine *live-state* fps))))))
      (when *live-hud* (destroy-hud *live-hud*))
      (when *live-scene* (destroy-scene *live-scene*))
      (setf *live-scene* nil *live-hud* nil)))
  *live-state*)

(defun live-demo (&key (width 1100) (height 820))
  "Open the window on the default engine.  This is what `make live` runs."
  (run-live :engine *engine* :width width :height height))

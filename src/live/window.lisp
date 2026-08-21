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
;;;; **It runs now.**  Set a throttle with the number keys, hold the up arrow
;;;; to crank it, and let go: if the magneto was turning fast enough to
;;;; make a spark and the charge was not too dilute to light, it catches
;;;; (§3.11).  Kick it gently, or with the throttle shut, and it does not
;;;; — for two different reasons, both of them in the model rather than in
;;;; this file.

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
(defvar *live-speed* 1.0d0
  "Simulated seconds per real second.

Opens at 1× now that the engine makes a noise.  M2 opened at a quarter,
which was right when the subject was a mechanism and the whole interest
was *where things are relative to each other*.  The subject is now an
engine, and an engine you cannot hear is missing half of what it is
doing — so the default is the one speed at which the sound is real
(§7.6).

Slow motion is still the working range for *looking* (§2.6); it simply
mutes, and the HUD says so.")

(defvar *live-drive* nil)

(defvar *live-kicked* nil
  "True once the up arrow has been pressed, which retires the hint.

The window opens on a dead engine, and nothing about a dead engine
suggests which key brings it to life — the KEYS panel says so, but it
says twenty other things at the same time and this is the one a newcomer
needs first.  So it is also said once, large, in the middle, and then
never again: a prompt that survives being obeyed is nagging.")

(defvar *live-throttle* 0.25d0)

(defparameter *throttle-nudge* 0.01d0
  "What one press of a fine-throttle key is worth.

A percent.  The digit keys move in ninths, which is the right size for
picking a working point and far too coarse for finding the edge of one —
an idle that holds and an idle that dies are less than a ninth apart.")

(defun %nudge-throttle (delta)
  (setf *live-throttle*
        (max 0.0d0 (min 1.0d0 (+ *live-throttle* delta))))
  (format t "~&throttle ~,1f%~%" (* 100 *live-throttle*)))
(defvar *live-sound* nil)               ; the recorder
(defvar *live-audio* nil)               ; the sink and its writer thread
(defvar *live-muted* nil)
(defvar *live-charge* nil)
(defvar *live-fluid* nil)               ; §6's plume, or NIL
(defvar *live-exhaust-flux* (make-exhaust-flux)
  "§6.3's exhaust, gathered over the simulation substeps of one frame.")
(defvar *live-plume* t
  "Whether the exhaust plume is simulated and drawn.  A switch because it
is the one part of the picture that costs a few milliseconds a frame, and
because §6 is easier to believe when you can turn it off and watch it
stop.")
(defvar *live-gas* t)
(defvar *live-realtime* 1.0d0
  "Achieved simulated seconds per real second, smoothed.

Shown on the HUD because it is the one number that says whether the
engine you are hearing is the engine you are watching.  If the simulation
cannot keep up, the sound is the first thing to suffer (§7.6), and a
window that hid that would be lying quietly.")
(defvar *live-ignition* t)
(defvar *live-brake* nil)
(defvar *live-section* t)
(defvar *live-section-z* 0.0d0)

(defun %section-limit (&optional (e *live-engine*))
  "How far the cut may travel either side of the mechanism, metres.

Derived from the engine, like the camera distance is, so a 125 gets a
longer run than a 25 without anybody writing a second number down."
  (if e
      (+ (engine-barrel-radius e) (engine-flywheel-width e))
      0.05d0))

(defun %clamp-section (z)
  "Keep the cut on the engine.

`,` and `.` stepped an unbounded variable, so holding one down walked the
plane off into space — and §5.4's gas, which is painted *on* the plane
rather than on the engine, went with it.  What you got was a blue sheet
hanging in the dark beside the crankcase, which reads as a bug in the
renderer rather than as a control that has run out of engine."
  (let ((limit (%section-limit)))
    (max (- limit) (min limit (float z 1.0d0)))))
(defvar *live-help* t)
(defvar *live-dragging* nil)
(defvar *live-throttle-dragging* nil
  "True while the pointer is holding §8.2's throttle slider.

Separate from *LIVE-DRAGGING* so that a drag which began on the slider
keeps going to the slider even when the pointer wanders off it, which is
what every slider anyone has ever used does.")
(defvar *live-panning* nil)
(defvar *live-last-x* 0.0d0)
(defvar *live-last-y* 0.0d0)

(defparameter *live-drive-torque* 2.5d0
  "N·m applied while the up arrow is held, *for a 50 cc engine*.

Comfortably above the breakaway friction of §3.1, so the engine starts
turning at once, and well below what would spin a 50 cc crank to
implausible speed — it settles around where windage balances it, which is
the point: the speed it reaches is a *result* of the friction model
rather than a number typed in.

Scaled per engine by SCALED-TORQUE; see there for why.")

(defparameter *live-brake-torque* 1.5d0
  "N·m applied while the down arrow is held, for a 50 cc engine.  Scaled
the same way as the kick, or the brake would be a hand on the flywheel of
a small engine and a feather on a large one.")

(defparameter *torque-reference-displacement*
  (engine-swept-volume (make-engine))
  "The displacement the two torque constants above were fitted to.

Derived from the default engine rather than written down, so that
changing that engine cannot leave this behind.")

(defun scaled-torque (base e)
  "BASE, fitted at *TORQUE-REFERENCE-DISPLACEMENT*, scaled for E.

By **displacement**, and the choice is not arbitrary — the first two
guesses were both wrong.  A fixed torque leaves the 125 unable to start
at all: held for three seconds it never fires once, because 2.5 N·m
cannot push a 54 mm bore through compression.  Scaling by *flywheel
inertia* fixes the 125 and breaks the 25 in the same way, since a small
engine's inertia falls faster than its friction does.

What a kick actually has to overcome is the compression stroke, and that
is a volume.  Scaled by swept volume all three start with much the same
effort: the 25 fires after 0.40 s of holding the key, the 50 after 0.48,
the 125 after 0.31.

This is a stand-in.  §8.1's real answer is dragging the flywheel and
letting go, where how hard you pulled is something you did rather than a
number scaled for you, and that arrives with M8."
  (declare (type engine e))
  (* base (/ (engine-swept-volume e) *torque-reference-displacement*)))

(defparameter *live-fan-loads*
  '((:none    0.0d0     "free — it will rev until friction stops it")
    (:light   3.0d-6    "a light fan")
    (:normal  5.0d-6    "a scooter's transmission and wheel")
    (:heavy   8.0d-6    "geared too tall to pull"))
  "Quadratic load settings, τ = k·ω².

Almost everything an engine actually drives loads it as ω² — a
propeller, a fan, a vehicle against aerodynamic drag — and that is what
makes a throttle behave like one.  Against a *constant* brake an engine
either pulls away or stalls; against a quadratic load every throttle
opening has a speed it settles at, which is what anyone who has used an
engine expects.

Without one the engine has nothing to do but accelerate, and does: it
reached 11 000 rpm at wide open throttle, which is honest for an unloaded
two-stroke and useless to watch.")

(defvar *live-fan* :light)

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
      ((#\p #\P) (setf *live-plume* (not *live-plume*))
                 ;; Turning it back on starts from still air rather than
                 ;; from whatever was hanging there when it went off — a
                 ;; plume that resumes mid-cloud looks like a glitch.
                 (when (and *live-plume* *live-fluid*)
                   (fluid-reset *live-fluid*)
                   (exhaust-flux-reset *live-exhaust-flux*)))
      ((#\, #\;) (setf *live-section-z* (%clamp-section
                                         (- *live-section-z* 0.004d0))))
      ((#\. #\:) (setf *live-section-z* (%clamp-section
                                         (+ *live-section-z* 0.004d0))))
      ((#\r #\R) (setf *live-state* (make-state :engine *live-engine*))
                 (when *live-charge*
                   (charge-seed *live-charge* *live-engine* *live-state*)))
      ((#\i #\I) (setf *live-ignition* (not *live-ignition*))
                 (format t "~&ignition ~:[off~;on~]~%" *live-ignition*))
      ((#\l #\L)
       (let* ((order (mapcar #'first *live-fan-loads*))
              (next (or (second (member *live-fan* order)) (first order))))
         (setf *live-fan* next)
         (format t "~&load: ~a~%" (third (assoc next *live-fan-loads*)))))
      ((#\g #\G) (setf *live-gas* (not *live-gas*))
                 (format t "~&gas ~:[hidden~;shown~]~%" *live-gas*))
      ((#\m #\M) (setf *live-muted* (not *live-muted*))
                 (format t "~&sound ~:[on~;muted~]~%" *live-muted*))
      ;; Step resolution.  Coarser buys the headroom §7.6 needs to keep
      ;; the audio real time; §4.3 has what it costs.
      ((#\k #\K)
       (let* ((order (mapcar #'first *quality-steps*))
              (next (or (second (member *simulation-quality* order))
                        (first order))))
         (multiple-value-bind (coarse fine) (set-simulation-quality next)
           (format t "~&resolution ~(~a~): ~,2f deg, ~,2f deg burning~%"
                   next coarse fine))))
      ;; Number keys set the throttle: 1 is nearly shut, 9 is wide open,
      ;; 0 is closed.  A slider arrives at M8; until then this is the
      ;; control §3.7 actually reads.
      ((#\0 #\1 #\2 #\3 #\4 #\5 #\6 #\7 #\8 #\9)
       (setf *live-throttle* (/ (float (digit-char-p ch) 1.0d0) 9.0d0))
       (format t "~&throttle ~,1f%~%" (* 100 *live-throttle*)))
      ;; A banana, for scale.  Not a joke at the reader's expense: the
      ;; camera frames every engine from its own dimensions, so a 25 cc
      ;; and a 125 fill the window identically.
      ((#\b #\B) (setf *show-banana* (not *show-banana*))
                 (format t "~&banana ~:[hidden~;shown~] (~,0f mm)~%"
                         *show-banana* (* 1000 *banana-length*)))
      ((#\h #\H #\?) (setf *live-help* (not *live-help*)))
      ((#\q #\Q) (glfw:set-window-should-close)))))

(glfw:def-key-callback live-key (window key scancode action mods)
  (declare (ignore window scancode mods))
  (let ((down (or (eq action :press) (eq action :repeat))))
    (case key
      (:escape (when (eq action :press) (glfw:set-window-should-close)))
      (:space (when (eq action :press) (setf *live-paused* (not *live-paused*))))
      ;; The hint retires on the press itself rather than on the engine
      ;; catching: what it is teaching is which key to hold, and that has
      ;; been learned the moment the key goes down, whether or not this
      ;; particular kick starts anything.
      (:up (setf *live-drive* down)
           (when down (setf *live-kicked* t)))
      (:down (setf *live-brake* down))
      ;; Fine throttle.  The digits are presets in ninths and the slider
      ;; is continuous; this is the third thing a throttle needs, which is
      ;; to be nudged a little from wherever it already is without
      ;; reaching for the mouse.  Held down it repeats, so a percent a
      ;; step is a usable sweep rather than a chore.
      (:left (when down (%nudge-throttle (- *throttle-nudge*))))
      (:right (when down (%nudge-throttle *throttle-nudge*)))
      (:home (when (eq action :press)
               (setf *live-camera*
                     (frame-engine-camera *live-engine*
                                          :width (camera-width *live-camera*)
                                          :height (camera-height *live-camera*)))))
      (t nil))))

(glfw:def-scroll-callback live-scroll (window x y)
  (declare (ignore window x))
  (camera-dolly! *live-camera* (if (plusp y) 0.90 1.111)))

(defun %cursor-in-framebuffer (x y)
  "Cursor position in *framebuffer* pixels, which is what the HUD uses.

GLFW reports the cursor in window coordinates and the HUD is laid out in
framebuffer ones.  They are the same number on an ordinary display and
differ by the scale factor on a HiDPI one, so a hit test written against
the raw cursor works on the machine it was written on and misses by half
the screen everywhere else."
  (destructuring-bind (ww wh) (glfw:get-window-size)
    (let ((fw (camera-width *live-camera*))
          (fh (camera-height *live-camera*)))
      (values (* (float x 1.0d0) (if (plusp ww) (/ fw (float ww 1.0d0)) 1.0d0))
              (* (float y 1.0d0) (if (plusp wh) (/ fh (float wh 1.0d0)) 1.0d0))))))

(defun %throttle-at (x y)
  "The throttle the pointer selects, or NIL if it is not on the slider."
  (when *live-camera*
    (multiple-value-bind (px py) (%cursor-in-framebuffer x y)
      (throttle-slider-fraction (camera-width *live-camera*)
                                (camera-height *live-camera*)
                                px py))))

(glfw:def-mouse-button-callback live-mouse (window button action mods)
  (declare (ignore window mods))
  (let ((down (eq action :press)))
    (case button
      (:left
       ;; A press that lands on the slider takes the slider and *not* the
       ;; camera: dragging the throttle must not also swing the view.
       (if down
           (destructuring-bind (cx cy) (glfw:get-cursor-position)
             (let ((f (%throttle-at cx cy)))
               (cond (f (setf *live-throttle-dragging* t
                              *live-throttle* f))
                     (t (setf *live-dragging* t)))))
           (setf *live-dragging* nil *live-throttle-dragging* nil)))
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
    (cond (*live-throttle-dragging*
           ;; Along the track, not merely on it — the fraction comes from
           ;; the pointer's x whether or not it is still inside the box.
           (multiple-value-bind (px py) (%cursor-in-framebuffer x y)
             (declare (ignore py))
             (multiple-value-bind (sx sy sw sh)
                 (throttle-slider-rect (camera-width *live-camera*)
                                       (camera-height *live-camera*))
               (declare (ignore sy sh))
               (setf *live-throttle*
                     (max 0.0d0 (min 1.0d0 (/ (- px sx) (float sw 1.0d0))))))))
          (*live-dragging*
           (camera-orbit! *live-camera* (* -0.008 dx) (* 0.008 dy)))
          (*live-panning*
           (camera-pan! *live-camera*
                        (/ dx (float (camera-width *live-camera*) 1.0d0))
                        (/ dy (float (camera-height *live-camera*) 1.0d0)))))))

(defun live-title (e s fps)
  (format nil "cl-piston — ~,0f rpm · throttle ~,1f% · ~,2f bar IMEP · ~,3fx~@[ · paused~]"
          (state-rpm s) (* 100 *live-throttle*)
          (/ (state-imep e s) 1d5) *live-speed* *live-paused*))

(defun run-live (&key (engine *engine*) (width 1100) (height 820)
                      (title "cl-piston") rpm throttle muted (sound t))
  "Open a window on ENGINE and run it.

Returns the engine state, so a session can keep poking at it afterwards.

RPM, THROTTLE, MUTED and SOUND only set the state the keys would
otherwise have to set by hand.  They exist for the command line of the
shipped binary — see src/app/main.lisp — and every one of them is
reachable from the keyboard once the window is open, which is the
property that keeps this from becoming a second way to drive the
program."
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
    (setf *live-sound* (make-engine-sound :capacity 96000)
          ;; SOUND nil does not open a device at all, which is not the
          ;; same as MUTED: a muted engine is still being synthesised and
          ;; unmutes instantly, and --no-sound is for a machine where
          ;; opening the device is the thing going wrong.
          *live-audio* (when sound (start-live-audio))
          *live-muted* (and muted t))
    (format t "~&sound: ~:[no backend, running silent~;~:*~(~a~)~]~%"
            (and *live-audio* (audio-sink-backend (live-audio-sink *live-audio*))))
    (when throttle (setf *live-throttle* (float throttle 1.0d0)))
    ;; Fresh window, fresh hint — but not if the caller asked for an
    ;; engine that is already turning.  `--rpm 3000` opens on a running
    ;; engine, and telling somebody how to start what is already running
    ;; is worse than saying nothing.
    (setf *live-kicked* (and rpm (plusp rpm)))
    (setf *live-engine* engine
          *live-state* (make-state :engine engine :rpm rpm)
          ;; Framed for the plume when the plume is on, because a frame
          ;; sized to the castings puts the smoke off the right-hand edge
          ;; — which looks exactly like a plume that is not there.
          *live-camera* (if *live-plume*
                            (frame-plume-camera engine :width width
                                                       :height height)
                            (frame-engine-camera engine :width width
                                                        :height height))
          *live-scene* (make-engine-scene engine)
          *live-hud* (make-hud)
          *live-charge* (make-charge-field engine)
          ;; §6's air.  Built once and voxelised once: the castings do
          ;; not move, and the parts that do are sealed inside them.
          *live-fluid* (when *live-plume*
                         (let ((f (make-fluid :engine engine)))
                           (fluid-voxelise-engine f :engine engine)
                           f))
          *live-paused* nil
          *live-drive* nil *live-brake* nil)
    (exhaust-flux-reset *live-exhaust-flux*)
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
                      (let ((sim0 (engine-state-time *live-state*))
                            (wall0 (glfw:get-time))
                            (audible (and *live-audio* (not *live-muted*)
                                          (not *live-paused*)
                                          (audio-playable-p *live-speed*))))
                        (unless *live-paused*
                          (run-engine!
                           engine *live-state* (* dt *live-speed*)
                           ;; §7.4's floor, and only while listening: a run
                           ;; nobody is hearing has no reason to pay for it
                           :max-dt (if audible (/ 1.0d0 96000.0d0)
                                       *max-time-step*)
                           :controls
                           (list :throttle *live-throttle*
                                 :ignition *live-ignition*
                                 :applied (if *live-drive*
                                              (scaled-torque
                                               *live-drive-torque* engine)
                                              0.0d0)
                                 :load (if *live-brake*
                                           (scaled-torque
                                            *live-brake-torque* engine)
                                           0.0d0)
                                 :fan (second (assoc *live-fan*
                                                     *live-fan-loads*)))
                           ;; Two consumers of the substeps, and both for
                           ;; the same reason: a frame is far longer than
                           ;; the events they are sampling.  §7.4's sound
                           ;; would alias into a buzz, and §6.3's plume
                           ;; would miss most of the exhaust pulses
                           ;; outright.
                           :on-step
                           (when (or audible *live-fluid*)
                             (lambda (st sdt)
                               (when audible
                                 (sound-step *live-sound* engine st sdt
                                             :throttle *live-throttle*))
                               (when *live-fluid*
                                 (exhaust-flux-accumulate
                                  *live-exhaust-flux* engine st sdt
                                  :throttle *live-throttle*))))))
                        (if audible
                            (live-audio-push *live-audio*
                                             (sound-drain *live-sound*))
                            ;; keep the recorder from hoarding samples
                            ;; nobody is going to hear
                            (sound-drain *live-sound*))
                        ;; The charge field advances once per frame, not
                        ;; once per simulation step (§5.4) — it is a
                        ;; picture of the gas, at the rate pictures happen.
                        (unless *live-paused*
                          (charge-step *live-charge* engine *live-state*
                                       (* dt *live-speed*)
                                       :throttle *live-throttle*))
                        ;; §6's plume.  The exhaust it is handed is what
                        ;; the substeps above collected — the frame's
                        ;; average rather than whichever instant the frame
                        ;; happened to end on — so the puffs are the
                        ;; engine's and not a timer's.
                        ;;
                        ;; How far it walks is FLUID-ADVANCE's business,
                        ;; and it is given simulated seconds rather than a
                        ;; step: the air moves in fixed increments with the
                        ;; remainder carried, so the plume looks the same
                        ;; at every time compression.  Scaling the step
                        ;; with *LIVE-SPEED* instead, which is what this
                        ;; did, made the plume all but vanish below about
                        ;; a quarter speed.
                        (when (and *live-fluid* (not *live-paused*))
                          (fluid-advance *live-fluid* *live-exhaust-flux*
                                         (* dt *live-speed*) :engine engine
                                         :state *live-state*))
                        ;; What the simulation actually managed, against
                        ;; the wall clock it had to do it in.
                        (let ((spent (- (glfw:get-time) wall0)))
                          (when (> spent 1.0d-6)
                            (setf *live-realtime*
                                  (+ (* 0.9d0 *live-realtime*)
                                     (* 0.1d0 (/ (- (engine-state-time
                                                     *live-state*)
                                                    sim0)
                                                 spent)))))))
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
                                   :section (when *live-section* *live-section-z*)
                                   :charge (when *live-gas* *live-charge*)
                                   :state *live-state*
                                   :plume (when *live-plume* *live-fluid*)
                                   :throttle *live-throttle*)
                      (draw-engine-hud *live-hud* engine *live-state*
                                       (camera-width *live-camera*)
                                       (camera-height *live-camera*)
                                       :fps fps :speed *live-speed*
                                       :section (when *live-section*
                                                  *live-section-z*)
                                       :paused *live-paused*
                                       :drive *live-drive*
                                       :brake *live-brake*
                                       :throttle *live-throttle*
                                       :hint (unless *live-kicked*
                                               *kick-hint*)
                                       :throttle-grabbed *live-throttle-dragging*
                                       :ignition *live-ignition*
                                       :load-name *live-fan*
                                       :quality *simulation-quality*
                                       :realtime *live-realtime*
                                       :sound (cond ((null *live-audio*) "NO SINK")
                                                    (*live-muted* "MUTED")
                                                    ((not (audio-playable-p
                                                           *live-speed*))
                                                     "SPEED")
                                                    (t "ON"))
                                       :keys *live-help*)
                      (glfw:swap-buffers)
                      (glfw:poll-events)
                      (incf title-timer dt)
                      (when (> title-timer 0.25d0)
                        (setf title-timer 0.0d0)
                        (glfw:set-window-title
                         (live-title engine *live-state* fps))))))
      (setf *live-audio* (stop-live-audio *live-audio*)
            *live-charge* nil)
      (when *live-fluid* (destroy-fluid *live-fluid*) (setf *live-fluid* nil))
      (when *live-hud* (destroy-hud *live-hud*))
      (when *live-scene* (destroy-scene *live-scene*))
      (setf *live-scene* nil *live-hud* nil)))
  *live-state*)

(defun live-demo (&key (engine *engine*) (width 1100) (height 820)
                       rpm throttle muted (sound t))
  "Open the window.  This is what `make live` runs.

ENGINE defaults to *ENGINE* and takes any engine — EXAMPLE-ENGINE gives
the other sizes, and everything the window builds is derived from whatever
it is handed, so a different engine brings its own meshes, its own charge
field and its own plume domain with it."
  (run-live :engine engine :width width :height height
            :rpm rpm :throttle throttle :muted muted :sound sound))

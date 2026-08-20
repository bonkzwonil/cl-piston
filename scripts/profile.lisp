;;;; scripts/profile.lisp — where a frame goes.
;;;;
;;;; Runs the live window's per-frame work with no window: the same
;;;; engine stepping, the same charge field, the same fluid, the same
;;;; draw call, into an offscreen target.  Two measurements, because they
;;;; answer different questions.
;;;;
;;;; The *phase breakdown* is wall clock around each stage, and it is the
;;;; one that decides what is worth optimising — it includes the GPU,
;;;; which a Lisp profiler cannot see at all.  GL is asynchronous, so each
;;;; phase that touches it ends with a finish; that makes the numbers
;;;; larger than a real frame's and it makes them *attributable*, which
;;;; is the point of a profile.
;;;;
;;;; The *statistical profile* is sb-sprof over the whole loop and tells
;;;; you which Lisp functions the CPU time went to.  It is blind to the
;;;; GPU, so a stage that is 90% GPU shows up here as almost nothing.
;;;;
;;;; Usage:  make profile
;;;;         make profile FRAMES=600 RPM=6000 QUALITY=fine

(require :sb-sprof)

(let* ((here (uiop:pathname-parent-directory-pathname
              (uiop:pathname-directory-pathname *load-truename*)))
       (sep (if (uiop:os-windows-p) ";" ":"))
       (existing (uiop:getenv "CL_SOURCE_REGISTRY")))
  (push here asdf:*central-registry*)
  (setf (uiop:getenv "CL_SOURCE_REGISTRY")
        (concatenate 'string (namestring here) sep (or existing ""))))

(require :asdf)
;; /audio as well as /render: §7.4's sound is stepped inside the engine's
;; own substeps and forces a 96 kHz floor on them, which is the single
;; largest thing the live loop does.  Profiling without it profiles a
;; program nobody runs.
(funcall (read-from-string "ql:quickload")
         '(:cl-piston/render :cl-piston/audio) :silent t)

(in-package #:cl-piston)

(defun %env (name default)
  (let ((v (uiop:getenv name)))
    (if (and v (plusp (length v))) v default)))

(defun %env-num (name default)
  (let ((v (uiop:getenv name)))
    (if (and v (plusp (length v)))
        (let ((n (read-from-string v))) (if (numberp n) n default))
        default)))

(defmacro with-timing ((table key) &body body)
  "Accumulate the wall time of BODY under KEY."
  (let ((t0 (gensym)) (r (gensym)))
    `(let ((,t0 (get-internal-real-time)))
       (multiple-value-prog1 (progn ,@body)
         (let ((,r (/ (- (get-internal-real-time) ,t0)
                      (float internal-time-units-per-second 1.0d0))))
           (incf (gethash ,key ,table 0.0d0) ,r))))))

(defun report (table frames total)
  (format t "~&~%A frame, averaged over ~d of them~%" frames)
  (format t "~&~a~%" (make-string 58 :initial-element #\-))
  (let ((rows (sort (loop for k being the hash-keys of table
                          using (hash-value v)
                          collect (cons k v))
                    #'> :key #'cdr))
        (sum 0.0d0))
    (dolist (row rows) (incf sum (cdr row)))
    (dolist (row rows)
      (format t "~&  ~18a ~8,3f ms   ~5,1f%~%"
              (car row) (* 1000 (/ (cdr row) frames))
              (* 100 (/ (cdr row) (max 1d-9 sum)))))
    (format t "~&~a~%" (make-string 58 :initial-element #\-))
    (format t "~&  ~18a ~8,3f ms      = ~,1f fps if nothing overlapped~%"
            "measured" (* 1000 (/ sum frames)) (/ frames (max 1d-9 sum)))
    (format t "~&  ~18a ~8,3f ms      = ~,1f fps~%"
            "wall clock" (* 1000 (/ total frames)) (/ frames (max 1d-9 total)))))

(defun profile-frame (&key (frames (%env-num "FRAMES" 240))
                           (rpm (%env-num "RPM" 4000))
                           (width (%env-num "WIDTH" 1100))
                           (height (%env-num "HEIGHT" 820))
                           (throttle 0.45d0)
                           (sound (string/= (%env "SOUND" "1") "0"))
                           (quality (intern (string-upcase (%env "QUALITY" "normal"))
                                            :keyword)))
  (set-simulation-quality quality)
  (let ((e *engine*)
        (table (make-hash-table :test #'equal)))
    (with-headless-gl (c :width width :height height)
      c
      (unless (getf (gl-info) :version)
        (error "GL reports no version string — the libGL trap (§5.8)."))
      (let ((sc (make-engine-scene e))
            (hd (make-hud))
            (cf (make-charge-field e))
            (fl (make-fluid :engine e))
            (flux (make-exhaust-flux))
            (snd (when sound (make-engine-sound :capacity 96000)))
            (st (make-state :engine e :rpm rpm))
            (cam (frame-plume-camera e :width width :height height))
            (dt (/ 1.0d0 60)))
        (unwind-protect
             (with-offscreen (o width height)
               (fluid-voxelise-engine fl :engine e)
               (charge-seed cf e st)
               ;; Warm up: compile caches, fill the plume, settle the
               ;; engine.  Profiling a cold start measures the start.
               (dotimes (i 60)
                 ;; The same controls the measured loop uses, or the engine
                 ;; arrives at the profile at a different speed from the one
                 ;; it is profiled at — and the substep count, which is most
                 ;; of the cost, is set by the speed.
                 (run-engine! e st dt
                              :controls (list :throttle throttle :fan 2.5d-5))
                 (charge-step cf e st dt :throttle throttle)
                 (fluid-advance fl flux dt :engine e :state st))
               (format t "~&cl-piston ~a — profiling ~d frames at ~,0f rpm, ~
                          ~dx~d, quality ~(~a~), sound ~:[off~;on~]~%"
                       (asdf:component-version (asdf:find-system "cl-piston"))
                       frames (omega->rpm (engine-state-omega st))
                       width height quality sound)
               (let ((wall0 (get-internal-real-time)))
                 (sb-sprof:with-profiling (:max-samples 100000 :mode :cpu
                                           :sample-interval 0.001 :report nil)
                   (dotimes (i frames)
                     (with-timing (table "engine")
                       (run-engine!
                        e st dt
                        :max-dt (if sound (/ 1.0d0 96000.0d0) *max-time-step*)
                        :controls (list :throttle throttle :fan 2.5d-5)
                        :on-step
                        (lambda (s sdt)
                          (when snd
                            (sound-step snd e s sdt :throttle throttle))
                          (exhaust-flux-accumulate flux e s sdt
                                                   :throttle throttle))))
                     (when snd
                       (with-timing (table "sound drain") (sound-drain snd)))
                     (with-timing (table "charge field")
                       (charge-step cf e st dt :throttle throttle))
                     (with-timing (table "fluid (plume)")
                       (fluid-advance fl flux dt :engine e :state st)
                       (gl:finish))
                     (with-timing (table "draw")
                       (bind-offscreen o)
                       (gl:clear-color 0.03 0.033 0.04 1.0)
                       (gl:clear :color-buffer :depth-buffer)
                       (draw-engine sc e (engine-state-theta st) cam
                                    :section 0.0d0 :charge cf :state st
                                    :plume fl :throttle throttle)
                       (gl:finish))
                     (with-timing (table "hud")
                       (draw-engine-hud hd e st width height
                                        :throttle throttle :keys t)
                       (gl:finish))
                     (with-timing (table "resolve")
                       (resolve-offscreen o)
                       (gl:finish))))
                 (report table frames
                         (/ (- (get-internal-real-time) wall0)
                            (float internal-time-units-per-second 1.0d0))))
               (format t "~&~%Where the *Lisp* time went (the GPU is invisible here)~%")
               (sb-sprof:report :type :flat :max 25 :min-percent 0.7))
          (progn (destroy-fluid fl) (destroy-hud hd) (destroy-scene sc)))))))

(profile-frame)

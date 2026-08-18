;;;; audio/backend.lisp — getting samples out (§7.5).
;;;;
;;;; PulseAudio first, ALSA behind it, and **silence if neither answers**.
;;;; That last part is a design decision rather than laziness: a
;;;; simulation that refuses to start because a machine has no sound card
;;;; would be a bad trade, and the headless paths — tests, the WAV
;;;; gallery, CI — must never need an audio server at all.
;;;;
;;;; PulseAudio through the *simple* API rather than the asynchronous one.
;;;; Five foreign functions, and `pa_simple_write` blocks until the server
;;;; has room, which is exactly the behaviour a dedicated writer thread
;;;; wants: the block *is* the flow control, and there is no callback to
;;;; get wrong.  §7.6's ring buffer sits in front of it.
;;;;
;;;; On this machine PipeWire's PulseAudio compatibility layer is what
;;;; will answer.  That is fine and needs no code: it is the same ABI.
;;;;
;;;; The foreign functions are declared unconditionally and the libraries
;;;; are loaded lazily, on the same principle as render/egl.lisp — a
;;;; declaration costs nothing on a machine that never calls it.

(in-package #:cl-piston)

(defparameter *audio-library-paths*
  '("/run/current-system/profile/lib/" "/usr/lib/" "/usr/lib64/"
    "/usr/lib/x86_64-linux-gnu/")
  "Searched after $GUIX_ENVIRONMENT/lib, exactly as the GL loader does.
On this box libpulse-simple lives in the *system* profile, so unlike the
GL path this normally needs no `guix shell` at all.")

(defun %find-audio-lib (names)
  (let* ((env (uiop:getenv "GUIX_ENVIRONMENT"))
         (dirs (append (when env (list (concatenate 'string env "/lib/")))
                       *audio-library-paths*)))
    (loop for d in dirs
          do (loop for n in names
                   for p = (ignore-errors (probe-file (merge-pathnames n d)))
                   when p do (return-from %find-audio-lib (namestring p)))))
  nil)

;;; --------------------------------------------------------------------
;;; PulseAudio
;;; --------------------------------------------------------------------

(defconstant +pa-stream-playback+ 1)
(defconstant +pa-sample-s16le+ 3)

(cffi:defcstruct pa-sample-spec
  (format :int)
  (rate :uint32)
  (channels :uint8))

(cffi:defcfun ("pa_simple_new" %pa-simple-new) :pointer
  (server :pointer) (name :string) (dir :int) (dev :pointer)
  (stream-name :string) (ss :pointer) (map :pointer) (attr :pointer)
  (error :pointer))
(cffi:defcfun ("pa_simple_write" %pa-simple-write) :int
  (s :pointer) (data :pointer) (bytes :unsigned-long) (error :pointer))
(cffi:defcfun ("pa_simple_drain" %pa-simple-drain) :int
  (s :pointer) (error :pointer))
(cffi:defcfun ("pa_simple_free" %pa-simple-free) :void (s :pointer))
(cffi:defcfun ("pa_strerror" %pa-strerror) :string (e :int))

(defvar *pulse-loaded* nil)

(defun %load-pulse ()
  (or *pulse-loaded*
      (let ((lib (%find-audio-lib '("libpulse-simple.so.0"
                                    "libpulse-simple.so"))))
        (when lib
          (cffi:load-foreign-library lib)
          (setf *pulse-loaded* t)))))

;;; --------------------------------------------------------------------
;;; ALSA
;;; --------------------------------------------------------------------

(defconstant +snd-pcm-stream-playback+ 0)
(defconstant +snd-pcm-format-s16-le+ 2)
(defconstant +snd-pcm-access-rw-interleaved+ 3)

(cffi:defcfun ("snd_pcm_open" %snd-pcm-open) :int
  (pcm :pointer) (name :string) (stream :int) (mode :int))
(cffi:defcfun ("snd_pcm_set_params" %snd-pcm-set-params) :int
  (pcm :pointer) (format :int) (access :int) (channels :unsigned-int)
  (rate :unsigned-int) (soft-resample :int) (latency :unsigned-int))
(cffi:defcfun ("snd_pcm_writei" %snd-pcm-writei) :long
  (pcm :pointer) (buffer :pointer) (frames :unsigned-long))
(cffi:defcfun ("snd_pcm_recover" %snd-pcm-recover) :int
  (pcm :pointer) (err :int) (silent :int))
(cffi:defcfun ("snd_pcm_drain" %snd-pcm-drain) :int (pcm :pointer))
(cffi:defcfun ("snd_pcm_close" %snd-pcm-close) :int (pcm :pointer))
(cffi:defcfun ("snd_strerror" %snd-strerror) :string (e :int))

(defvar *alsa-loaded* nil)

(defun %load-alsa ()
  (or *alsa-loaded*
      (let ((lib (%find-audio-lib '("libasound.so.2" "libasound.so"))))
        (when lib
          (cffi:load-foreign-library lib)
          (setf *alsa-loaded* t)))))

;;; --------------------------------------------------------------------
;;; The sink
;;; --------------------------------------------------------------------

(defstruct (audio-sink (:constructor %make-audio-sink))
  (backend nil :type symbol)            ; :pulse, :alsa, or NIL for silence
  (handle (cffi:null-pointer) :type cffi:foreign-pointer)
  (rate +sample-rate+ :type fixnum)
  (channels 1 :type fixnum))

(defun audio-backend-available-p ()
  "Which backend would OPEN-AUDIO-SINK reach for, without opening one.
Answers the library question only — a server that is present but refuses
to accept a stream is discovered at open time, not here."
  (cond ((%find-audio-lib '("libpulse-simple.so.0" "libpulse-simple.so")) :pulse)
        ((%find-audio-lib '("libasound.so.2" "libasound.so")) :alsa)
        (t nil)))

(defun %open-pulse (name rate channels)
  (unless (%load-pulse) (return-from %open-pulse nil))
  (cffi:with-foreign-objects ((ss '(:struct pa-sample-spec)) (err :int))
    (setf (cffi:foreign-slot-value ss '(:struct pa-sample-spec) 'format)
          +pa-sample-s16le+
          (cffi:foreign-slot-value ss '(:struct pa-sample-spec) 'rate)
          rate
          (cffi:foreign-slot-value ss '(:struct pa-sample-spec) 'channels)
          channels)
    (setf (cffi:mem-ref err :int) 0)
    (let ((s (%pa-simple-new (cffi:null-pointer) "cl-piston"
                             +pa-stream-playback+ (cffi:null-pointer)
                             name ss (cffi:null-pointer) (cffi:null-pointer)
                             err)))
      (if (cffi:null-pointer-p s)
          (progn (warn "PulseAudio refused a stream: ~a"
                       (%pa-strerror (cffi:mem-ref err :int)))
                 nil)
          s))))

(defun %open-alsa (rate channels)
  (unless (%load-alsa) (return-from %open-alsa nil))
  (cffi:with-foreign-object (pcm :pointer)
    (let ((rc (%snd-pcm-open pcm "default" +snd-pcm-stream-playback+ 0)))
      (if (minusp rc)
          (progn (warn "ALSA could not open `default': ~a" (%snd-strerror rc))
                 nil)
          (let* ((h (cffi:mem-ref pcm :pointer))
                 ;; 100 ms of latency: enough that a bursty writer does not
                 ;; underrun, short enough that the throttle still feels
                 ;; connected to the sound.
                 (rc (%snd-pcm-set-params h +snd-pcm-format-s16-le+
                                          +snd-pcm-access-rw-interleaved+
                                          channels rate 1 100000)))
            (if (minusp rc)
                (progn (warn "ALSA rejected the format: ~a" (%snd-strerror rc))
                       (%snd-pcm-close h)
                       nil)
                h))))))

(defun open-audio-sink (&key (name "engine") (rate +sample-rate+) (channels 1))
  "Open a playback sink.  Always returns an AUDIO-SINK — one whose backend
is NIL when nothing answered, which writes to nowhere and costs nothing.

Callers therefore never branch on whether audio exists."
  ;; Which backend opened is recorded from *what succeeded*, not from
  ;; which library happened to load: libpulse can be present, load fine
  ;; and still have no server behind it, in which case ALSA is what is
  ;; actually holding the handle and writing to it as though it were
  ;; PulseAudio would be a segfault in a foreign call.
  (multiple-value-bind (handle backend)
      (let ((p (%open-pulse name rate channels)))
        (if p
            (values p :pulse)
            (let ((a (%open-alsa rate channels)))
              (if a (values a :alsa) (values nil nil)))))
    (if (and handle (not (cffi:null-pointer-p handle)))
        (%make-audio-sink :backend backend :handle handle
                          :rate rate :channels channels)
        (progn
          (format *error-output*
                  "~&cl-piston: no audio backend answered; running silent.~%")
          (%make-audio-sink :backend nil :rate rate :channels channels)))))

(defun audio-write (sink samples)
  "Write SAMPLES, a vector of (signed-byte 16), to SINK.  Blocks until the
server has taken them.  A silent sink discards them and returns."
  (declare (type audio-sink sink) (type s16v samples))
  (let ((backend (audio-sink-backend sink))
        (n (length samples)))
    (when (or (null backend) (zerop n))
      (return-from audio-write (values)))
    (cffi:with-foreign-object (buf :int16 n)
      (dotimes (i n) (setf (cffi:mem-aref buf :int16 i) (aref samples i)))
      (ecase backend
        (:pulse
         (cffi:with-foreign-object (err :int)
           (setf (cffi:mem-ref err :int) 0)
           (when (minusp (%pa-simple-write (audio-sink-handle sink) buf
                                           (* n 2) err))
             (error "pa_simple_write failed: ~a"
                    (%pa-strerror (cffi:mem-ref err :int))))))
        (:alsa
         ;; writei counts *frames*, not samples, and an underrun is
         ;; recoverable rather than fatal — snd_pcm_recover is what turns
         ;; a click into a click instead of into a crash.
         (let* ((frames (floor n (audio-sink-channels sink)))
                (rc (%snd-pcm-writei (audio-sink-handle sink) buf frames)))
           (when (minusp rc)
             (let ((rc2 (%snd-pcm-recover (audio-sink-handle sink) rc 1)))
               (when (minusp rc2)
                 (error "snd_pcm_writei failed: ~a" (%snd-strerror rc)))
               (%snd-pcm-writei (audio-sink-handle sink) buf frames)))))))
    (values)))

(defun close-audio-sink (sink)
  (declare (type audio-sink sink))
  (case (audio-sink-backend sink)
    (:pulse (cffi:with-foreign-object (err :int)
              (%pa-simple-drain (audio-sink-handle sink) err))
            (%pa-simple-free (audio-sink-handle sink)))
    (:alsa (%snd-pcm-drain (audio-sink-handle sink))
           (%snd-pcm-close (audio-sink-handle sink))))
  (setf (audio-sink-backend sink) nil
        (audio-sink-handle sink) (cffi:null-pointer))
  (values))

(defmacro with-audio-sink ((var &rest options) &body body)
  `(let ((,var (open-audio-sink ,@options)))
     (unwind-protect (progn ,@body)
       (close-audio-sink ,var))))

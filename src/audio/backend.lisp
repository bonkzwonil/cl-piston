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
;;; winmm — waveOut, which is how Windows makes a noise
;;; --------------------------------------------------------------------
;;;
;;; Neither PulseAudio nor ALSA exists on Windows, so without this the
;;; Windows package would be a silent build of a project whose premise is
;;; that the sound is simulated.  waveOut rather than WASAPI: WASAPI is a
;;; set of COM interfaces, which through CFFI means hand-writing vtables,
;;; and this is a mono 16-bit stream at a fixed rate — the one case the
;;; older API handles without complaint.  winmm.dll is part of Windows and
;;; has been since NT, so there is nothing to bundle and nothing to
;;; install.
;;;
;;; The declarations below are compiled on every platform even though only
;;; one can call them, exactly as the PulseAudio and ALSA ones are.  The
;;; alternative — reader conditionals — would mean this code is never
;;; compiled on the machine it is written on, and would rot unseen.

(defconstant +wave-mapper+ #xFFFFFFFF
  "WAVE_MAPPER: let Windows pick the device.")
(defconstant +wave-format-pcm+ 1)
(defconstant +whdr-done+ 1)

(cffi:defcstruct wave-format-ex
  (format-tag :uint16)
  (channels :uint16)
  (samples-per-sec :uint32)
  (avg-bytes-per-sec :uint32)
  (block-align :uint16)
  (bits-per-sample :uint16)
  (cb-size :uint16))

(cffi:defcstruct wave-hdr
  (data :pointer)
  (buffer-length :uint32)
  (bytes-recorded :uint32)
  (user :pointer)
  (flags :uint32)
  (loops :uint32)
  (next :pointer)
  (reserved :pointer))

(cffi:defcfun ("waveOutGetNumDevs" %wave-out-get-num-devs) :uint32)
(cffi:defcfun ("waveOutOpen" %wave-out-open) :uint32
  (phwo :pointer) (device :uint32) (fmt :pointer)
  (callback :pointer) (instance :pointer) (flags :uint32))
(cffi:defcfun ("waveOutPrepareHeader" %wave-out-prepare-header) :uint32
  (hwo :pointer) (hdr :pointer) (size :uint32))
(cffi:defcfun ("waveOutUnprepareHeader" %wave-out-unprepare-header) :uint32
  (hwo :pointer) (hdr :pointer) (size :uint32))
(cffi:defcfun ("waveOutWrite" %wave-out-write) :uint32
  (hwo :pointer) (hdr :pointer) (size :uint32))
(cffi:defcfun ("waveOutReset" %wave-out-reset) :uint32 (hwo :pointer))
(cffi:defcfun ("waveOutClose" %wave-out-close) :uint32 (hwo :pointer))

(defvar *winmm-loaded* nil)

(defun %load-winmm ()
  (or *winmm-loaded*
      (and (uiop:os-windows-p)
           (ignore-errors
            (cffi:load-foreign-library "winmm.dll")
            (setf *winmm-loaded* t)))))

(defparameter *winmm-block-samples* 1024
  "Samples per waveOut buffer.")

(defparameter *winmm-blocks* 8
  "Buffers in the ring.  Eight blocks of 1024 samples is about 170 ms at
48 kHz — the same order as the 100 ms asked of ALSA, and for the same
reason: long enough that a bursty writer does not underrun, short enough
that the throttle still feels connected to the sound.")

(defstruct (winmm-state (:constructor %make-winmm-state))
  (hwo (cffi:null-pointer) :type cffi:foreign-pointer)
  (headers #() :type simple-vector)
  (buffers #() :type simple-vector)
  (inflight #() :type simple-bit-vector)
  (next 0 :type fixnum))

(defun %open-winmm (rate channels)
  "Open the wave mapper and prepare the ring.  Returns (values hwo state),
or NIL."
  (unless (%load-winmm) (return-from %open-winmm nil))
  (when (zerop (%wave-out-get-num-devs))
    (warn "winmm reports no output device")
    (return-from %open-winmm nil))
  (let ((hwo nil))
    (cffi:with-foreign-objects ((phwo :pointer) (fmt '(:struct wave-format-ex)))
      (macrolet ((f (slot) `(cffi:foreign-slot-value fmt '(:struct wave-format-ex) ,slot)))
        (setf (f 'format-tag) +wave-format-pcm+
              (f 'channels) channels
              (f 'samples-per-sec) rate
              (f 'avg-bytes-per-sec) (* rate channels 2)
              (f 'block-align) (* channels 2)
              (f 'bits-per-sample) 16
              (f 'cb-size) 0))
      (let ((rc (%wave-out-open phwo +wave-mapper+ fmt
                                (cffi:null-pointer) (cffi:null-pointer)
                                0)))                    ; CALLBACK_NULL
        (unless (zerop rc)
          (warn "waveOutOpen failed: ~d" rc)
          (return-from %open-winmm nil))
        (setf hwo (cffi:mem-ref phwo :pointer))))
    (let* ((n *winmm-blocks*)
           (bytes (* *winmm-block-samples* channels 2))
           (headers (make-array n))
           (buffers (make-array n))
           (state (%make-winmm-state
                   :hwo hwo :headers headers :buffers buffers
                   :inflight (make-array n :element-type 'bit
                                           :initial-element 0))))
      (dotimes (i n)
        (let ((hdr (cffi:foreign-alloc '(:struct wave-hdr)))
              (buf (cffi:foreign-alloc :uint8 :count bytes)))
          ;; Zero the header rather than trust the allocator: waveOut reads
          ;; every field, and a stale dwFlags is how a buffer is queued as
          ;; though it were already prepared.
          (dotimes (b (cffi:foreign-type-size '(:struct wave-hdr)))
            (setf (cffi:mem-aref hdr :uint8 b) 0))
          (setf (cffi:foreign-slot-value hdr '(:struct wave-hdr) 'data) buf
                (cffi:foreign-slot-value hdr '(:struct wave-hdr) 'buffer-length)
                bytes)
          (let ((rc (%wave-out-prepare-header
                     hwo hdr (cffi:foreign-type-size '(:struct wave-hdr)))))
            (unless (zerop rc) (warn "waveOutPrepareHeader failed: ~d" rc)))
          (setf (aref headers i) hdr
                (aref buffers i) buf)))
      (values hwo state))))

(defun %winmm-write (state samples channels)
  "Copy SAMPLES into free ring blocks and queue them, waiting when the
ring is full.  Blocking is the contract AUDIO-WRITE already has, and
waiting here is what makes the sound clock the run rather than the run
outrun the sound."
  (declare (type winmm-state state) (type s16v samples))
  (let* ((hdr-size (cffi:foreign-type-size '(:struct wave-hdr)))
         (per-block (* *winmm-block-samples* channels))
         (n (length samples))
         (pos 0))
    (loop while (< pos n)
          do (let* ((i (winmm-state-next state))
                    (hdr (aref (winmm-state-headers state) i))
                    (buf (aref (winmm-state-buffers state) i)))
               ;; Wait for this block to come back.  Polling rather than a
               ;; callback: waveOut's callback runs on a driver thread with
               ;; a documented ban on calling most of the API from inside
               ;; it, and a millisecond of sleep against a 21 ms block is
               ;; not a cost worth that complexity.
               (loop while (and (= 1 (aref (winmm-state-inflight state) i))
                                (zerop (logand +whdr-done+
                                               (cffi:foreign-slot-value
                                                hdr '(:struct wave-hdr) 'flags))))
                     do (sleep 0.001d0))
               (let ((count (min per-block (- n pos))))
                 (dotimes (k count)
                   (setf (cffi:mem-aref buf :int16 k) (aref samples (+ pos k))))
                 (setf (cffi:foreign-slot-value hdr '(:struct wave-hdr)
                                                'buffer-length)
                       (* count 2))
                 ;; Clear WHDR_DONE by hand: the driver sets it and never
                 ;; unsets it, so a header requeued with the bit still up
                 ;; would look finished the instant it was submitted.
                 (setf (cffi:foreign-slot-value hdr '(:struct wave-hdr) 'flags)
                       (logandc2 (cffi:foreign-slot-value
                                  hdr '(:struct wave-hdr) 'flags)
                                 +whdr-done+))
                 (let ((rc (%wave-out-write (winmm-state-hwo state) hdr hdr-size)))
                   (unless (zerop rc) (error "waveOutWrite failed: ~d" rc)))
                 (setf (aref (winmm-state-inflight state) i) 1
                       (winmm-state-next state) (mod (1+ i) *winmm-blocks*))
                 (incf pos count))))))

(defun %close-winmm (state)
  (declare (type winmm-state state))
  (let ((hwo (winmm-state-hwo state))
        (hdr-size (cffi:foreign-type-size '(:struct wave-hdr))))
    ;; Reset before unpreparing: waveOutUnprepareHeader refuses a buffer
    ;; that is still queued, and waveOutReset is what takes them all back.
    (%wave-out-reset hwo)
    (dotimes (i (length (winmm-state-headers state)))
      (let ((hdr (aref (winmm-state-headers state) i)))
        (%wave-out-unprepare-header hwo hdr hdr-size)
        (cffi:foreign-free (aref (winmm-state-buffers state) i))
        (cffi:foreign-free hdr)))
    (%wave-out-close hwo))
  (values))

;;; --------------------------------------------------------------------
;;; The sink
;;; --------------------------------------------------------------------

(defstruct (audio-sink (:constructor %make-audio-sink))
  (backend nil :type symbol)            ; :pulse, :alsa, or NIL for silence
  (handle (cffi:null-pointer) :type cffi:foreign-pointer)
  (rate +sample-rate+ :type fixnum)
  (channels 1 :type fixnum)
  ;; Only winmm needs more than a handle: PulseAudio and ALSA each hand
  ;; back one opaque pointer, and waveOut hands back a device plus a ring
  ;; of buffers we own.
  (state nil))

(defun audio-backend-available-p ()
  "Which backend would OPEN-AUDIO-SINK reach for, without opening one.
Answers the library question only — a server that is present but refuses
to accept a stream is discovered at open time, not here."
  (cond ((uiop:os-windows-p)
         (and (%load-winmm) (plusp (%wave-out-get-num-devs)) :winmm))
        ((%find-audio-lib '("libpulse-simple.so.0" "libpulse-simple.so")) :pulse)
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
  (multiple-value-bind (handle backend state)
      (if (uiop:os-windows-p)
          (multiple-value-bind (h st) (%open-winmm rate channels)
            (if h (values h :winmm st) (values nil nil nil)))
          (let ((p (%open-pulse name rate channels)))
            (if p
                (values p :pulse nil)
                (let ((a (%open-alsa rate channels)))
                  (if a (values a :alsa nil) (values nil nil nil))))))
    (if (and handle (not (cffi:null-pointer-p handle)))
        (%make-audio-sink :backend backend :handle handle :state state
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
               (%snd-pcm-writei (audio-sink-handle sink) buf frames)))))
        ;; winmm copies out of its own ring rather than out of BUF, so it
        ;; takes the Lisp vector directly and this foreign block goes
        ;; unused.  Not worth a second code path to avoid.
        (:winmm (%winmm-write (audio-sink-state sink) samples
                              (audio-sink-channels sink)))))
    (values)))

(defun close-audio-sink (sink)
  (declare (type audio-sink sink))
  (case (audio-sink-backend sink)
    (:pulse (cffi:with-foreign-object (err :int)
              (%pa-simple-drain (audio-sink-handle sink) err))
            (%pa-simple-free (audio-sink-handle sink)))
    (:alsa (%snd-pcm-drain (audio-sink-handle sink))
           (%snd-pcm-close (audio-sink-handle sink)))
    (:winmm (%close-winmm (audio-sink-state sink))))
  (setf (audio-sink-backend sink) nil
        (audio-sink-state sink) nil
        (audio-sink-handle sink) (cffi:null-pointer))
  (values))

(defmacro with-audio-sink ((var &rest options) &body body)
  `(let ((,var (open-audio-sink ,@options)))
     (unwind-protect (progn ,@body)
       (close-audio-sink ,var))))

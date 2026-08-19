;;;; tests/audio.lisp — the audio path (§7.7).
;;;;
;;;; **No sound card is involved in any test here**, and that is the
;;;; point rather than a limitation.  §7.7's argument is the same one
;;;; §2.3 makes for pictures: a subsystem that can only be checked by a
;;;; human with a speaker is a subsystem that will not be checked.  So
;;;; sound is rendered to a file and the file is measured.
;;;;
;;;; The spectral tests are the interesting half.  A WAV whose bytes are
;;;; swapped, whose samples are unsigned, or whose amplitude has
;;;; overflowed still *is* a WAV, opens in any player, and sounds like
;;;; something — so a round-trip test on the bytes alone would pass while
;;;; the audio was ruined.  Measuring the fundamental catches all three,
;;;; because none of those mistakes leaves the frequency where it was.

(defpackage #:cl-piston/audio-test
  (:use #:cl #:fiveam)
  (:local-nicknames (#:pist #:cl-piston))
  (:export #:audio))

(in-package #:cl-piston/audio-test)

(def-suite audio)
(in-suite audio)

(defun about= (a b &optional (eps 1.0d-5))
  (< (abs (- (float a 1.0d0) (float b 1.0d0))) eps))

(defmacro is-about (a b &optional (eps 1.0d-5))
  `(is (about= ,a ,b ,eps) "~a is not ~a (within ~a)" ,a ,b ,eps))

(defparameter *test-output-directory* #p"out/tests/")

(defun test-wav-path (name)
  (merge-pathnames name (ensure-directories-exist *test-output-directory*)))

;;; ---------------------------------------------------------- the file

(test wav-round-trips-exactly
  "Sample for sample, including the extremes of the range — which is
where a signed/unsigned confusion shows up and nowhere else."
  (let* ((n 1000)
         (v (pist:mks16 n))
         (path (test-wav-path "roundtrip.wav")))
    (dotimes (i n)
      (setf (aref v i) (- (mod (* i 137) 65536) 32768)))
    (setf (aref v 0) 32767
          (aref v 1) -32768
          (aref v 2) 0
          (aref v 3) -1)
    (pist:write-wav path v)
    (multiple-value-bind (back rate channels) (pist:read-wav path)
      (is (= pist:+sample-rate+ rate))
      (is (= 1 channels))
      (is (= n (length back)))
      (is (equalp v back)))))

(test wav-samples-are-little-endian
  "Checked against the bytes on disk rather than against our own reader.
A writer and reader that are wrong the same way round-trip perfectly and
produce a file no other program can play."
  (let* ((v (pist:mks16 2))
         (path (test-wav-path "endian.wav")))
    (setf (aref v 0) #x1234 (aref v 1) -2)
    (pist:write-wav path v)
    (with-open-file (in path :element-type '(unsigned-byte 8))
      (let ((bytes (make-array 48 :element-type '(unsigned-byte 8))))
        (let ((n (read-sequence bytes in)))
          ;; 44-byte canonical header, then the data
          (is (= 48 n))
          (is (equalp #(82 73 70 70) (subseq bytes 0 4)))       ; "RIFF"
          (is (equalp #(87 65 86 69) (subseq bytes 8 12)))      ; "WAVE"
          (is (equalp #(102 109 116 32) (subseq bytes 12 16)))  ; "fmt "
          (is (= 1 (aref bytes 20)))                            ; PCM
          (is (= 16 (aref bytes 34)))                           ; bits
          (is (equalp #(100 97 116 97) (subseq bytes 36 40)))   ; "data"
          (is (= 4 (aref bytes 40)))                            ; 2 samples
          (is (= #x34 (aref bytes 44)))                         ; low byte first
          (is (= #x12 (aref bytes 45)))
          (is (= #xFE (aref bytes 46)))                         ; -2, two's comp
          (is (= #xFF (aref bytes 47))))))))

(test wav-reports-the-declared-rate-and-channels
  (let* ((v (pist:mks16 400))
         (path (test-wav-path "stereo.wav")))
    (pist:write-wav path v :rate 44100 :channels 2)
    (multiple-value-bind (back rate channels) (pist:read-wav path)
      (is (= 44100 rate))
      (is (= 2 channels))
      (is (= 400 (length back))))))

(test wav-refuses-samples-that-do-not-divide-into-channels
  (signals error (pist:write-wav (test-wav-path "bad.wav")
                                 (pist:mks16 5) :channels 2)))

;;; ------------------------------------------------------ the analysis
;;;
;;; Two different questions, and M5 needed both.  DOMINANT-FREQUENCY finds
;;; the loudest partial; FUNDAMENTAL-FREQUENCY finds the period.  For an
;;; engine they are rarely the same number.

(defun synth (freq seconds &key (rate pist:+sample-rate+) (harmonics 1)
                                (amplitude 12000d0) (alternate 1.0d0))
  "A test signal: FREQ with HARMONICS partials at 1/n.

ALTERNATE scales every second period, which is how a misfiring engine
looks and is exactly the shape that fools a naive autocorrelation into
reporting half the speed."
  (let* ((n (round (* rate seconds)))
         (out (pist:mks16 n))
         (period (/ rate freq)))
    (dotimes (i n out)
      (let* ((tt (/ (float i 1d0) rate))
             (cycle (floor i period))
             (scale (if (oddp cycle) alternate 1.0d0))
             (v (loop for h from 1 to harmonics
                      sum (* (/ 1d0 h) (sin (* 2 pi h freq tt))))))
        (setf (aref out i)
              (round (max -32767d0 (min 32767d0 (* amplitude scale v)))))))))

(test dominant-frequency-finds-the-loudest-partial
  (dolist (f '(120d0 440d0 1000d0 4000d0))
    (let ((measured (pist:dominant-frequency (synth f 0.4d0))))
      (is-true (< (abs (- measured f)) (max 2d0 (* 0.02d0 f)))
               "measured ~,2f Hz for a ~,2f Hz tone" measured f))))

(test the-fundamental-is-not-the-loudest-partial
  "**The distinction M5 was built on.**  A signal whose second harmonic is
louder than its first has a fundamental at the first all the same, and an
engine is exactly that signal: the exhaust is a sharply pulsed source and
the structure it shakes rings hundreds of hertz above the firing rate.

Measured as `loudest`, a 6000 rpm engine appears to be doing 960 Hz."
  ;; a fundamental at 100 Hz with a deliberately dominant third harmonic
  (let* ((rate pist:+sample-rate+)
         (n (round (* rate 0.4d0)))
         (v (pist:mks16 n)))
    (dotimes (i n)
      (let ((tt (/ (float i 1d0) rate)))
        (setf (aref v i)
              (round (+ (* 3000 (sin (* 2 pi 100 tt)))
                        (* 12000 (sin (* 2 pi 300 tt))))))))
    (is-about 300d0 (pist:dominant-frequency v) 6d0)
    (is-about 100d0 (pist:fundamental-frequency v) 2d0)))

(test the-fundamental-survives-alternating-cycles
  "**A regression.**  A waveform repeating every T also repeats every 2T,
and if alternate cycles differ at all the correlation at 2T can edge past
the one at T — so the measurement reports exactly half the engine speed,
which is the one wrong answer that looks most like a right one.  Seen at
6000 rpm: 56.8 Hz reported for a 114 Hz firing rate.

A two-stroke *does* have unequal cycles: it misfires, and its speed
fluctuates within a revolution.  So this is not a contrived input."
  (dolist (alt '(1.0d0 0.85d0 0.72d0))
    (let ((measured (pist:fundamental-frequency
                     (synth 110d0 0.5d0 :harmonics 6 :alternate alt))))
      (is-true (< (abs (- measured 110d0)) 4d0)
               "with alternate cycles at ~,2f the period read ~,1f Hz, not 110"
               alt measured)))
  ;; But there is a limit, and it is not a defect — it is the same
  ;; physics.  When alternate cycles are *much* weaker the waveform's
  ;; period genuinely is 2T, and a two-stroke that fires every other
  ;; revolution is four-stroking: its firing rate really is half its
  ;; speed.  Reporting the halved figure there is the right answer, and a
  ;; measurement forced to report 110 Hz regardless would be lying about
  ;; an engine that is audibly doing something else.
  (let ((measured (pist:fundamental-frequency
                   (synth 110d0 0.5d0 :harmonics 6 :alternate 0.05d0))))
    (is-true (< (abs (- measured 55d0)) 3d0)
             "a signal that genuinely repeats every other cycle read ~,1f Hz; ~
              55 is the honest answer" measured)))

(test silence-and-scraps-do-not-explode
  (finishes (pist:fundamental-frequency (pist:mks16 8000)))
  (finishes (pist:fundamental-frequency (pist:mks16 4)))
  (finishes (pist:dominant-frequency (pist:mks16 8000))))

;;; =================== M5's acceptance list (§7.7) ======================

(defun record (&key (rpm 6000) (throttle 0.9d0) (seconds 0.5d0) (ignition t))
  (pist:record-engine :rpm rpm :throttle throttle :seconds seconds
                      :ignition ignition))

(test the-engine-fires-at-one-cycle-per-revolution
  "**M5's acceptance criterion**, and an independent check on the physics:
a two-stroke fires *every* revolution, so the fundamental is rpm/60.  A
four-stroke single would give rpm/120, and reporting one when the model is
the other is the most likely modelling error there is.

This is also a test of *timing* rather than of magnitude — which is worth
having, because M3's worst bug was a timing error that survived precisely
because every pressure looked plausible."
  (dolist (rpm '(2500 4500 7000))
    (multiple-value-bind (samples s) (record :rpm rpm :seconds 0.6d0)
      (let* ((firing (/ (pist:state-rpm s) 60d0))
             (measured (pist:fundamental-frequency samples)))
        (is-true (< (abs (- measured firing)) (max 3d0 (* 0.08d0 firing)))
                 "at ~,0f rpm the firing rate is ~,1f Hz but the recording ~
                  reads ~,1f Hz" (pist:state-rpm s) firing measured)))))

(test opening-the-throttle-raises-the-pitch
  "It has to be monotone, or the sound is not tracking the engine.

Recorded against a *fixed* brake rather than the governor RECORD-ENGINE
normally uses.  The governor holds a set speed, which is exactly what is
wanted for a clean spectrum and exactly wrong here: it would pin the
engine at one rpm and the sweep would measure nothing but its own
setpoint.  The first version of this test did that and reported 43.4,
44.4, 44.3 Hz."
  (let ((tones (loop for th in '(0.08d0 0.30d0 0.95d0)
                     collect (multiple-value-bind (samples s)
                                 (pist:record-engine
                                  :rpm 2500 :throttle th :seconds 0.5d0
                                  :settle 0.8d0 :hold nil :load 1.5d0)
                               (declare (ignore s))
                               (pist:fundamental-frequency samples)))))
    (is-true (apply #'< tones) "throttle sweep gave ~{~,1f ~}Hz" tones)))

(test a-recording-is-clean
  "No clipping, no silence, no DC offset.  Each of the three is a way for
the audio path to be broken while producing a file that plays."
  (multiple-value-bind (samples s snd) (record :seconds 0.5d0)
    (declare (ignore s))
    (is (= 0 (pist:engine-sound-clipped snd)))
    (is-true (> (reduce #'max samples :key #'abs) 500)
             "the recording is essentially silent")
    (is-true (every (lambda (x) (< (abs x) 32767)) samples))
    (let ((mean (/ (reduce #'+ samples :key (lambda (x) (float x 1d0)))
                   (length samples))))
      (is-true (< (abs mean) 900d0)
               "DC offset of ~,0f — the radiation term should average out"
               mean))))

(test nothing-survives-above-nyquist
  "§7.4's decimation filter, measured.  Port opening and blowdown are near
discontinuities with energy far above 24 kHz, and without the low-pass
every one of them folds down into a whistle that tracks engine speed —
and *sounds like an engine*, which is the dangerous part.

Checked as the energy in the top octave against the total: what is left up
there should be a rounding error, not a signal."
  (multiple-value-bind (samples) (record :rpm 7000 :seconds 0.4d0)
    (flet ((energy-at (hz)
             ;; Goertzel over the middle of the recording
             (let* ((n 4096)
                    (start (floor (- (length samples) n) 2))
                    (w (/ (* 2 pi hz) pist:+sample-rate+))
                    (coeff (* 2d0 (cos w)))
                    (s1 0d0) (s2 0d0))
               (dotimes (i n)
                 (let ((s0 (+ (float (aref samples (+ start i)) 1d0)
                              (* coeff s1) (- s2))))
                   (setf s2 s1 s1 s0)))
               (+ (* s1 s1) (* s2 s2) (- (* coeff s1 s2))))))
      (let ((low (+ (energy-at 200d0) (energy-at 400d0) (energy-at 800d0)))
            (high (+ (energy-at 21000d0) (energy-at 22000d0) (energy-at 23000d0))))
        ;; A tenth of a percent.  Not an arbitrary bar: it is roughly
        ;; −30 dB, which is where a whistle stops being audible under the
        ;; engine it is riding on.  A single-pole filter measured 3.2%
        ;; here and that was plainly a signal.
        (is-true (< high (* 1d-3 low))
                 "top-octave energy is ~,4f of the audible band" (/ high low))))))

(test cutting-the-ignition-changes-the-sound
  "A motored engine still pumps, so it is not silent — but it is a
different noise, and much quieter, because the blowdown pulse that makes
most of the bark is not there."
  (multiple-value-bind (fired) (record :rpm 5000 :seconds 0.4d0)
    (multiple-value-bind (motored) (record :rpm 5000 :seconds 0.4d0 :ignition nil)
      (flet ((rms (v) (sqrt (/ (loop for x across v sum (expt (float x 1d0) 2))
                               (max 1 (length v))))))
        (is-true (> (rms fired) (* 1.5d0 (rms motored)))
                 "fired ~,0f rms against motored ~,0f — cutting the spark ~
                  should take most of the noise with it"
                 (rms fired) (rms motored))
        (is-true (> (rms motored) 20d0)
                 "a motored engine is not silent; it still pumps")))))

;;; -------------------------------------------------------- §7.3 the body

(test the-modal-body-rings-and-then-stops
  "Struck once, it should ring at its modes and decay — which is what
distinguishes a lump of metal from a filter."
  (let* ((b (pist:make-modal-body))
         (first-out (pist:modal-body-step b 1.0d0))
         (early 0d0) (late 0d0))
    (declare (ignorable first-out))
    (dotimes (i 400) (setf early (max early (abs (pist:modal-body-step b 0d0)))))
    (dotimes (i 20000) (pist:modal-body-step b 0d0))
    (dotimes (i 400) (setf late (max late (abs (pist:modal-body-step b 0d0)))))
    (is-true (> early 1d-4) "it did not ring at all")
    (is-true (< late (* 0.5d0 early)) "it rang on without decaying")
    ;; and a reset silences it
    (pist:modal-body-reset b)
    (is-about 0d0 (pist:modal-body-step b 0d0) 1d-12)))

;;; --------------------------------------------------------------------
;;; winmm — the backend this machine cannot run
;;; --------------------------------------------------------------------
;;;
;;; Windows has neither PulseAudio nor ALSA, so without waveOut the
;;; Windows package would be a silent build of a project whose whole
;;; premise is that the sound is simulated.  It cannot be exercised from
;;; here — there is no Windows and no winmm.dll — and pretending otherwise
;;; would be worse than admitting it.
;;;
;;; What *can* be checked from here is the part that is pure arithmetic
;;; and is also the part most likely to be silently wrong: the foreign
;;; struct layout.  waveOutPrepareHeader and waveOutWrite are both handed
;;; sizeof(WAVEHDR) and both reject a wrong one, and CFFI computes these
;;; sizes identically under the SysV and Windows x86-64 ABIs because every
;;; field is naturally aligned in both.  So the numbers below are the
;;; numbers Windows will see, and a field added or reordered breaks this
;;; test on Linux rather than in a release nobody can debug.

(test the-winmm-structs-are-the-size-windows-expects
  ;; WAVEFORMATEX: 2+2+4+4+2+2+2 = 18 bytes of fields, padded to 20 by the
  ;; 4-byte alignment its DWORD members impose.
  (is (= 20 (cffi:foreign-type-size '(:struct pist::wave-format-ex))))
  ;; WAVEHDR on 64-bit: three pointers and a DWORD_PTR at 8 bytes each,
  ;; four DWORDs at 4.  8+4+4+8+4+4+8+8 = 48, with no padding needed.
  (is (= 48 (cffi:foreign-type-size '(:struct pist::wave-hdr))))
  ;; And the field the ring depends on being where it is: lpData first,
  ;; so a header can be pointed at a buffer.
  (is (= 0 (cffi:foreign-slot-offset '(:struct pist::wave-hdr) 'pist::data)))
  (is (= 8 (cffi:foreign-slot-offset '(:struct pist::wave-hdr)
                                     'pist::buffer-length))))

(test winmm-is-not-chosen-on-a-machine-that-is-not-windows
  "The dispatch is a runtime test rather than a read-time feature, so that
this code is compiled on the machine it is written on instead of rotting
unseen.  Which means the runtime test is worth asserting."
  (unless (uiop:os-windows-p)
    (is (not (eq :winmm (pist:audio-backend-available-p)))
        "winmm was selected on a machine with no winmm")))

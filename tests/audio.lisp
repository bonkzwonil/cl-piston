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
  (:export #:audio))

(in-package #:cl-piston/audio-test)

(def-suite audio)
(in-suite audio)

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

;;; ------------------------------------------------------ the spectrum

(test synthesised-tone-has-the-right-length-and-does-not-clip
  (let ((v (pist:synth-tone 440.0d0 0.25d0)))
    (is (= (round (* pist:+sample-rate+ 0.25d0)) (length v)))
    (is-true (every (lambda (s) (< (abs s) 32767)) v)
             "a sample reached the rail — the envelope or the sum is wrong")
    ;; and it is not silence
    (is-true (> (reduce #'max v) 1000))))

(test dominant-frequency-finds-a-pure-tone
  "Across the range the engine will actually occupy: idle at 1500 rpm
fires at 25 Hz, 7000 rpm at 117 Hz, and the harmonics run up from there."
  (dolist (f '(25.0d0 117.0d0 440.0d0 1000.0d0 4000.0d0))
    (let* ((n (round (* pist:+sample-rate+ 0.4d0)))
           (v (pist:mks16 n)))
      (dotimes (i n)
        (setf (aref v i)
              (round (* 20000 (sin (/ (* 2 pi f i) pist:+sample-rate+))))))
      (let ((measured (pist:dominant-frequency v)))
        (is-true (< (abs (- measured f)) (max 2.0d0 (* 0.02d0 f)))
                 "measured ~,2f Hz for a ~,2f Hz tone" measured f)))))

(test dominant-frequency-picks-the-fundamental-not-a-harmonic
  "The M0 tone is a 1/n harmonic stack, which is the shape §7.1 says a
pulsed source has.  The fundamental must win — a measurement that locks
onto the second harmonic would report every engine at twice its speed."
  (let ((measured (pist:dominant-frequency (pist:synth-tone 220.0d0 0.5d0))))
    (is-true (< (abs (- measured 220.0d0)) 5.0d0)
             "measured ~,2f Hz, wanted the 220 Hz fundamental" measured)))

(test the-tone-survives-a-trip-through-a-file
  "The end-to-end §7.7 shape: synthesise, write, read, measure.  This is
the test that would catch a byte order or scaling mistake as a *musical*
error rather than as a diff."
  (let* ((path (test-wav-path "tone.wav"))
         (v (pist:synth-tone 440.0d0 0.4d0)))
    (pist:write-wav path v)
    (multiple-value-bind (back rate) (pist:read-wav path)
      (let ((measured (pist:dominant-frequency back :rate rate)))
        (is-true (< (abs (- measured 440.0d0)) 5.0d0)
                 "after a round trip the tone measured ~,2f Hz" measured)))))

(test silence-has-no-dominant-frequency-worth-reporting
  "Degenerate input must not divide by zero or run off the end of the
spectrum — the audio path sees silence every time the engine is stopped."
  (finishes (pist:dominant-frequency (pist:mks16 8000)))
  (finishes (pist:dominant-frequency (pist:mks16 4))))

;;; --------------------------------------------------------- the sink
;;;
;;; The suite deliberately does **not** open a real sink.  A test run
;;; should not make noise, and on a build machine there is nothing to
;;; make noise with.  `make tone` is where a human confirms that sound
;;; actually leaves the box; what is checkable without one is that the
;;; silent path is safe and that the library probe answers.

(test backend-probe-answers-without-opening-anything
  (let ((b (pist:audio-backend-available-p)))
    (is-true (member b '(:pulse :alsa nil))
             "unexpected backend ~a" b)))

(test a-silent-sink-discards-writes-without-complaining
  "§7.5: a machine with no audio server still runs, and callers never
branch on whether sound exists.  That promise is only kept if writing to
a silent sink is a no-op rather than a null-pointer call."
  (let ((sink (cl-piston::%make-audio-sink :backend nil)))
    (finishes (pist:audio-write sink (pist:synth-tone 440.0d0 0.01d0)))
    (finishes (pist:audio-write sink (pist:mks16 0)))
    (finishes (pist:close-audio-sink sink))
    (is (null (pist:audio-sink-backend sink)))))

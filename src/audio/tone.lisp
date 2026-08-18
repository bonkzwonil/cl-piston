;;;; audio/tone.lisp — the M0 acceptance sound, and the analysis that
;;;; checks it.
;;;;
;;;; M0's audio half is "a synthesised tone comes out of PulseAudio and
;;;; also lands in a WAV" (§9).  As with render/smoke.lisp, the cheapest
;;;; thing that satisfies the sentence — a buffer of one repeated value —
;;;; would prove almost nothing, so this synthesises a harmonic stack with
;;;; an envelope: enough structure that a wrong sample format, a byte
;;;; order mistake or a scaling error shows up as a spectrum that is not
;;;; the one asked for.
;;;;
;;;; DOMINANT-FREQUENCY is the half that matters beyond M0.  §7.7 says the
;;;; audio is tested by rendering it to a file and looking at the
;;;; spectrum, and this is the first instance of that: no sound card is
;;;; involved in deciding whether the sound is right.  It graduates to a
;;;; proper spectrum module at M5, when there are real engine notes to
;;;; measure; the interface it presents here is the one that survives.
;;;;
;;;; The synthesis itself is a placeholder and is **deleted at M5**, when
;;;; audio/source.lisp radiates from actual port flow.  Nothing in this
;;;; file models anything.

(in-package #:cl-piston)

(defun synth-tone (freq seconds &key (rate +sample-rate+) (amplitude 0.35d0)
                                     (harmonics 6))
  "A tone at FREQ Hz for SECONDS, as a fresh (signed-byte 16) vector.

HARMONICS partials at 1/n amplitude, which keeps the fundamental
unambiguously the strongest component — so DOMINANT-FREQUENCY below has a
definite right answer — while giving the sample enough structure to be
worth looking at.  Attack and release ramps because a rectangular
envelope on a 16-bit stream is a click at each end, and a click is
broadband: it would smear the very spectrum the test reads."
  (let* ((n (round (* rate seconds)))
         (out (mks16 n))
         (attack (max 1 (round (* rate 0.005d0))))
         (release (max 1 (round (* rate 0.050d0))))
         (norm (loop for h from 1 to harmonics sum (/ 1.0d0 h))))
    (dotimes (i n out)
      (let* ((tt (/ (float i 1.0d0) rate))
             (env (min 1.0d0
                       (/ (float i 1.0d0) attack)
                       (/ (float (- n i) 1.0d0) release)))
             (v (loop for h from 1 to harmonics
                      sum (* (/ 1.0d0 h)
                             (sin (* 2 pi h freq tt))))))
        (setf (aref out i)
              (round (clampd (* 32767.0d0 amplitude env (/ v norm))
                             -32767.0d0 32767.0d0)))))))

(defun dominant-frequency (samples &key (rate +sample-rate+) (window 4096)
                                        (min-hz 20.0d0))
  "The strongest frequency in SAMPLES, in Hz.

Goertzel over every bin of a Hann-windowed frame, with a parabolic fit
across the peak so the answer is not quantised to the bin spacing —
48 kHz over 4096 samples is 11.7 Hz per bin, which would be too coarse to
distinguish a correct answer from a nearly-correct one.

Taken from the middle of the signal, so an attack or release ramp does
not dominate the frame."
  (declare (type s16v samples))
  (let* ((n (min window (length samples))))
    (when (< n 64) (return-from dominant-frequency 0.0d0))
    (let* ((start (max 0 (floor (- (length samples) n) 2)))
           (x (make-array n :element-type 'double-float)))
      ;; Hann window.  Without it a tone that is not exactly on a bin
      ;; leaks across the whole spectrum and the peak is not where the
      ;; tone is.
      (dotimes (i n)
        (setf (aref x i)
              (* (float (aref samples (+ start i)) 1.0d0)
                 (* 0.5d0 (- 1.0d0 (cos (/ (* 2 pi i) (- n 1))))))))
      (let* ((lo (max 1 (floor (* min-hz n) rate)))
             (hi (1- (floor n 2)))
             (best lo) (best-mag -1.0d0)
             (mags (make-array (1+ hi) :element-type 'double-float
                                       :initial-element 0.0d0)))
        (loop for k from lo to hi
              do (let* ((w (/ (* 2 pi k) n))
                        (coeff (* 2.0d0 (cos w)))
                        (s1 0.0d0) (s2 0.0d0))
                   (declare (type double-float coeff s1 s2))
                   (dotimes (i n)
                     (let ((s0 (+ (aref x i) (* coeff s1) (- s2))))
                       (setf s2 s1 s1 s0)))
                   (let ((mag (+ (* s1 s1) (* s2 s2) (- (* coeff s1 s2)))))
                     (setf (aref mags k) mag)
                     (when (> mag best-mag)
                       (setf best-mag mag best k)))))
        ;; Parabolic interpolation on the log magnitudes of the three
        ;; bins around the peak.
        (let ((offset 0.0d0))
          (when (and (> best lo) (< best hi))
            (let ((a (log (max 1.0d-30 (aref mags (1- best)))))
                  (b (log (max 1.0d-30 (aref mags best))))
                  (c (log (max 1.0d-30 (aref mags (1+ best))))))
              (let ((denom (- (* 2.0d0 b) a c)))
                (unless (zerop denom)
                  (setf offset (clampd (/ (* 0.5d0 (- c a)) denom)
                                       -0.5d0 0.5d0))))))
          (/ (* (+ best offset) rate) (float n 1.0d0)))))))

(defun m0-tone (&key (path #p"out/m0-tone.wav") (freq 440.0d0) (seconds 0.75d0)
                     (play t))
  "M0's audio end to end: synthesise, write a WAV, and play it if any
backend answers.  This is what `make tone` runs.

Returns the path.  Playing is best-effort by design (§7.5) — a machine
with no sound server still writes the file and still passes."
  (let ((samples (synth-tone freq seconds)))
    (write-wav path samples)
    (format t "~&wrote ~a (~,2f s, ~d samples at ~d Hz)~%"
            (namestring (truename path)) seconds (length samples) +sample-rate+)
    (format t "~&measured fundamental: ~,1f Hz (asked for ~,1f)~%"
            (dominant-frequency samples) freq)
    (if play
        (let ((sink (open-audio-sink :name "m0 tone")))
          (unwind-protect
               (if (audio-sink-backend sink)
                   (progn (format t "~&playing through ~(~a~)~%"
                                  (audio-sink-backend sink))
                          (audio-write sink samples))
                   (format t "~&no backend; wrote the file only~%"))
            (close-audio-sink sink)))
        (format t "~&not playing (play nil)~%"))
    path))

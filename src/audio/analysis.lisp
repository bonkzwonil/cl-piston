;;;; audio/analysis.lisp — measuring sound without listening to it (§7.7).
;;;;
;;;; §2.3 says headless is the test path, and §7.7 applies the same
;;;; argument to audio: a subsystem that can only be checked by a human
;;;; with a speaker is a subsystem that will not be checked — not in CI,
;;;; not at three in the morning, and not by anyone who has stopped
;;;; listening carefully.  So sound is rendered to a file and the file is
;;;; measured.
;;;;
;;;; This is the half of M0's tone file that survived it.  The synthesis
;;;; was a placeholder and is gone; the measurement was always the part
;;;; that mattered, and it is what the engine's spectra are now checked
;;;; against.

(in-package #:cl-piston)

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

(defun fundamental-frequency (samples &key (rate +sample-rate+) (window 8192)
                                           (min-hz 15.0d0) (max-hz 400.0d0))
  "The frequency of the *period*, by normalised autocorrelation.

Distinct from DOMINANT-FREQUENCY, and the distinction is the point.

An engine note's loudest partial is usually **not** its fundamental.  The
exhaust is a sharply pulsed source with a long harmonic series, and the
structure it shakes (§7.3) rings at frequencies of its own — so the
biggest peak in the spectrum lands wherever the body resonates, several
hundred hertz above the firing rate.  Measured that way a 6000 rpm engine
appears to be doing 960 Hz, which is a harmonic and a resonance, not a
speed.

Autocorrelation asks a different question: at what lag does the waveform
most resemble itself?  That is the *period*, whatever is loudest inside
it.  Normalising by the energy in both windows stops the answer drifting
toward short lags, which is the classic failure of the raw version.

§7.7's assertion — that the fundamental sits at rpm/60 — is about the
period, so this is the function it uses."
  (declare (type s16v samples))
  (let* ((n (min window (length samples))))
    (when (< n 256) (return-from fundamental-frequency 0.0d0))
    (let* ((start (max 0 (floor (- (length samples) n) 2)))
           (x (make-array n :element-type 'double-float))
           (mean 0.0d0))
      (dotimes (i n) (incf mean (float (aref samples (+ start i)) 1.0d0)))
      (setf mean (/ mean n))
      ;; mean removed: a DC offset correlates with itself at every lag and
      ;; would make the answer whatever the longest lag examined is
      (dotimes (i n) (setf (aref x i) (- (float (aref samples (+ start i)) 1.0d0)
                                         mean)))
      (let* ((lo (max 2 (floor rate max-hz)))
             (hi (min (1- (floor n 2)) (ceiling rate min-hz)))
             (best 0) (best-r -2.0d0))
        (when (>= lo hi) (return-from fundamental-frequency 0.0d0))
        (let ((rs (make-array (1+ hi) :element-type 'double-float
                                      :initial-element -2.0d0)))
          (loop for lag from lo to hi
                do (let ((num 0.0d0) (ea 0.0d0) (eb 0.0d0)
                         (m (- n lag)))
                     (dotimes (i m)
                       (let ((a (aref x i)) (b (aref x (+ i lag))))
                         (incf num (* a b)) (incf ea (* a a)) (incf eb (* b b))))
                     (let ((r (if (or (<= ea 0.0d0) (<= eb 0.0d0))
                                  0.0d0
                                  (/ num (sqrt (* ea eb))))))
                       (setf (aref rs lag) r)
                       (when (> r best-r) (setf best-r r best lag)))))
          ;; Sub-harmonic rejection, and it is not optional.
          ;;
          ;; A waveform that repeats every T also repeats every 2T, and if
          ;; alternate cycles differ at all — which they do here, because a
          ;; two-stroke misfires occasionally and its speed fluctuates
          ;; within a revolution — the correlation at 2T can edge past the
          ;; one at T.  The measurement then reports exactly half the
          ;; engine speed, which is the one wrong answer that looks most
          ;; like a real one.  Seen at 6000 rpm: 56.8 Hz reported for a
          ;; 114 Hz firing rate.
          ;;
          ;; So: take the *shortest* lag that is within a whisker of the
          ;; best, rather than the best.  A true period always has a peak
          ;; there; a sub-harmonic does not.
          ;; The shorter lag has to be a *peak*, not merely a value above
          ;; the threshold.  Without that condition the scan finds the
          ;; first point on the flank of the true peak that clears the
          ;; bar — a lag or two short of the right one — and reports a
          ;; frequency a couple of percent high.  Subtle, consistent, and
          ;; exactly the kind of error that would be blamed on the engine.
          (when (plusp best)
            (loop for lag from (1+ lo) below best
                  when (and (>= (aref rs lag) (* 0.92d0 best-r))
                            (> (aref rs lag) (aref rs (1- lag)))
                            (>= (aref rs lag) (aref rs (1+ lag))))
                    do (setf best lag) (return))))
        (if (plusp best) (/ (float rate 1.0d0) best) 0.0d0)))))

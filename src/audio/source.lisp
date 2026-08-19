;;;; audio/source.lisp — radiating the engine (§7.1, §7.4).
;;;;
;;;; **Nothing here is sampled.**  Every sample that reaches the speaker is
;;;; computed from a pressure or a force the model produced for other
;;;; reasons, and the chain from cylinder to loudspeaker has no recording
;;;; anywhere in it (§2.7).
;;;;
;;;; ---------------------------------------------------------------------
;;;; What makes the noise
;;;; ---------------------------------------------------------------------
;;;;
;;;; An engine is loud because a pipe open at one end is being pressure-
;;;; pulsed at the other.  The acoustic source is the **volume velocity**
;;;; at the outlet, and a compact source radiating into half space gives
;;;;
;;;;     p(r, t) = ρ₀/(2π·r) · dQ/dt (t − r/c)
;;;;
;;;; — the far-field pressure is the *time derivative* of the volume flow.
;;;; That derivative is why an engine barks rather than hums: it is the
;;;; sharpness of the blowdown edge, not its size, that you hear.  A model
;;;; that radiated Q itself would produce a much duller engine that was
;;;; otherwise entirely defensible.
;;;;
;;;; The intake is a second source, half a turn out of phase, and it is
;;;; where the honk under load comes from.  Same equation on the inlet flow.
;;;;
;;;; Piston slap is mechanical: §3.10's side thrust reverses as the rod
;;;; crosses the axis at TDC, and the piston crosses its clearance and hits
;;;; the other side of the bore.  The impulse is set by how hard the gas is
;;;; pressing at that moment, which the cycle solver already knows.
;;;;
;;;; ---------------------------------------------------------------------
;;;; Sample rate, which is the part nobody expects
;;;; ---------------------------------------------------------------------
;;;;
;;;; The integrator steps in time with a bound in crank angle (§4.3), so
;;;; its step *rate* is proportional to engine speed and is not uniform.
;;;; Audio needs a fixed 48 kHz grid.  Two things bridge that:
;;;;
;;;;   §7.4's floor — dt_max is set to 1/96000 while recording, so the
;;;;   simulation is sampled above twice Nyquist at any speed, including
;;;;   an idle where the crank-angle bound would otherwise give 36 kHz.
;;;;
;;;;   a resampler — simulation samples arrive at irregular instants, so
;;;;   they are low-passed and then box-averaged into fixed 48 kHz bins.
;;;;
;;;; The low-pass is not optional.  Port opening and blowdown are near
;;;; discontinuities with energy far above 24 kHz, and without it every one
;;;; of them folds down into an audible whistle that tracks engine speed —
;;;; and *sounds like an engine*, which is the dangerous part.

(in-package #:cl-piston)

(defconstant +air-density+ 1.20d0 "kg/m³ at ambient, for the radiation term.")

(defparameter *listener-distance* 1.0d0
  "Metres from the source.  One metre is the convention noise
measurements are made at, so the pressures below are in the same units as
a published figure would be.")

(defparameter *full-scale-pressure* 260.0d0
  "Pa mapped to a full-scale sample.

The one presentation choice in the audio path, and it is *not* physics:
somewhere the pascals a real engine produces have to become numbers a
sound card accepts.  260 Pa is about 142 dB SPL, which is roughly what an
unsilenced two-stroke does at a metre — so a clip here means the model
produced something louder than the real thing, which is worth knowing
rather than hiding.")

(defparameter *intake-gain* 0.45d0
  "The intake radiates less than the exhaust: lower flow, and a mouth that
is not pointed at you.")

(defparameter *slap-gain* 6.0d-4
  "Newtons of gas force to modal excitation.  Fitted by ear, and listed in
§12 among the numbers that are not sourced.")

(defparameter *audio-lowpass-hz* 10000.0d0
  "Corner of the pre-decimation filter, Hz.

Chosen by measuring rather than by taste.  With three poles the top
octave comes to 0.28% of the audible band at a 14 kHz corner, 0.15% at
12 kHz and 0.066% at 10 kHz; the cost is about a quarter of the energy
between 4 and 6 kHz.  10 kHz is the setting that clears §7.7's −30 dB
bar, and the brightness it gives up is the price of not folding blowdown
edges down into a whistle that tracks engine speed.")

(defconstant +audio-lowpass-poles+ 3
  "How many one-poles are cascaded to make that filter.

One is not enough, and the measurement says so: a single pole at 15 kHz
is 6 dB per octave, which from 15 kHz to 24 kHz is about three and a half
decibels of attenuation.  The energy left in the top octave came to 3.2%
of the audible band — a real signal, and one that folds down into a
whistle tracking engine speed, which is the most dangerous kind of
artefact because it *sounds like an engine*.

Three poles at 12 kHz give 18 dB per octave and, with the box-average
decimator's own sinc null at the output rate, put the top octave under a
tenth of a percent.  It is still not a brick wall; it does not need to be,
because the simulation is already sampled at two to four times the output
rate and there is not much up there to fold.")

(defstruct (engine-sound (:constructor %make-engine-sound))
  (rate +sample-rate+ :type fixnum)
  (body nil :type (or null modal-body))
  ;; resampling
  (next-time 0.0d0 :type f64)
  (bin-sum 0.0d0 :type f64)
  (bin-n 0 :type fixnum)
  ;; differentiation of the volume flows
  (prev-q-exhaust 0.0d0 :type f64)
  (prev-q-inlet 0.0d0 :type f64)
  (started nil)
  ;; the pre-decimation filter: a cascade, see +AUDIO-LOWPASS-POLES+
  (lp (mkf64 +audio-lowpass-poles+) :type f64v)
  ;; event detection for the mechanical impulses
  (prev-thrust 0.0d0 :type f64)
  (prev-burning nil)
  ;; output
  (samples nil :type (or null (array (signed-byte 16) (*))))
  (peak 0.0d0 :type f64)
  (clipped 0 :type fixnum))

(defun make-engine-sound (&key (rate +sample-rate+) (capacity 480000))
  (%make-engine-sound
   :rate rate
   :body (make-modal-body :rate rate)
   :samples (make-array capacity :element-type '(signed-byte 16)
                                 :adjustable t :fill-pointer 0)))

(defun %volume-flow (mass-flow pressure temperature r)
  "m³/s at the outlet, from a mass flow and the state the gas leaves in.

Volume rather than mass because a monopole radiates by *displacing* air,
and **the same kilogram of hot gas displaces several times as much of it
as a cold one would**.

That sentence is not decoration; it was the fix for a result that had the
model exactly backwards.  The temperature here was first written as a
constant — the exhaust plenum's — for both a fired engine and a motored
one.  A motored cylinder blows down at around 850 K and a fired one at
some 1500 K, so using one figure for both understated the fired engine by
nearly a factor of two, and a motored engine measured *louder* than a
firing one at the same speed.  Which is absurd, and was believable for
about a minute because a motored two-stroke really does still pump."
  (declare (type f64 mass-flow pressure temperature r))
  (if (or (<= pressure 0.0d0) (<= temperature 0.0d0))
      0.0d0
      (/ mass-flow (/ pressure (* r temperature)))))

(defun sound-step (snd e s dt &key (throttle 0.25d0))
  "Take one simulation step's worth of sound.  Call from RUN-ENGINE!'s
ON-STEP hook, which is where the audio of §7.6 hangs."
  (declare (type engine-sound snd) (type engine e) (type engine-state s)
           (type f64 dt))
  (when (<= dt 0.0d0) (return-from sound-step snd))
  (let* ((flows (state-port-flows e s :throttle throttle))
         ;; The gas leaves the pipe having expanded to atmosphere, so the
         ;; volume it displaces there is what radiates — and it does so at
         ;; the temperature it left the *cylinder* at, not at some fixed
         ;; plenum figure.  Outflow carries the cylinder's state; the much
         ;; rarer backflow carries the plenum's.
         (cyl-f (state-cyl-fresh s)) (cyl-b (state-cyl-burned s))
         (q-ex (- (%volume-flow (port-flows-exhaust-out flows)
                                (engine-exhaust-pressure e)
                                (state-cyl-temp s)
                                (mixture-r cyl-f cyl-b))
                  (%volume-flow (port-flows-exhaust-in flows)
                                (engine-exhaust-pressure e)
                                *exhaust-plenum-temperature* +r-burned+)))
         (q-in (%volume-flow (- (port-flows-inlet-in flows)
                                (port-flows-inlet-back flows))
                             (engine-ambient-pressure e)
                             (engine-ambient-temperature e) +r-air+))
         (k (/ +air-density+ (* 2.0d0 pi *listener-distance*))))
    ;; First step has no previous sample to difference against; a
    ;; backward difference from zero would radiate one enormous click.
    (unless (engine-sound-started snd)
      (setf (engine-sound-prev-q-exhaust snd) q-ex
            (engine-sound-prev-q-inlet snd) q-in
            (engine-sound-started snd) t))
    (let* ((dq-ex (/ (- q-ex (engine-sound-prev-q-exhaust snd)) dt))
           (dq-in (/ (- q-in (engine-sound-prev-q-inlet snd)) dt))
           (radiated (* k (+ dq-ex (* *intake-gain* dq-in))))
           ;; ---- mechanical excitation (§7.1)
           (theta (engine-state-theta s))
           (force (gas-force e (cylinder-pressure e s) (crankcase-pressure e s)))
           (thrust (side-thrust e theta force))
           (impulse 0.0d0))
      ;; Piston slap: the thrust reverses as the rod crosses the axis, and
      ;; the piston crosses its clearance to the other side of the bore.
      ;; How hard it lands is set by the gas force at that moment, which is
      ;; why a firing engine rattles and a motored one only ticks.
      (when (and (< (* thrust (engine-sound-prev-thrust snd)) 0.0d0)
                 (> (abs force) 1.0d0))
        (incf impulse (* *slap-gain* (abs force)
                         (engine-rod-ratio e) (/ 1.0d0 dt) 1.0d-5)))
      ;; and the step at ignition, which is the knock you hear under load
      (when (and (engine-state-burning s) (not (engine-sound-prev-burning snd)))
        (incf impulse (* 0.35d0 *slap-gain* (abs force) (/ 1.0d0 dt) 1.0d-5)))
      (setf (engine-sound-prev-thrust snd) thrust
            (engine-sound-prev-burning snd) (engine-state-burning s)
            (engine-sound-prev-q-exhaust snd) q-ex
            (engine-sound-prev-q-inlet snd) q-in)
      (let* ((body (modal-body-step (engine-sound-body snd) impulse))
             (raw (+ radiated body))
             ;; Cascaded one-poles, each coefficient computed from the
             ;; *actual* step so that a varying dt does not vary the corner
             ;; frequency — which it would, and audibly, since dt tracks
             ;; engine speed (§4.3).
             (a (- 1.0d0 (exp (- (* 2.0d0 pi *audio-lowpass-hz* dt)))))
             (poles (engine-sound-lp snd))
             (lp raw))
        (dotimes (i +audio-lowpass-poles+)
          (setf (aref poles i) (+ (aref poles i) (* a (- lp (aref poles i))))
                lp (aref poles i)))
        (incf (engine-sound-bin-sum snd) lp)
        (incf (engine-sound-bin-n snd))
        (setf (engine-sound-peak snd)
              (max (engine-sound-peak snd) (abs lp)))
        ;; emit whenever simulated time has passed the next sample instant
        (loop while (>= (engine-state-time s) (engine-sound-next-time snd))
              do (let* ((mean (if (plusp (engine-sound-bin-n snd))
                                  (/ (engine-sound-bin-sum snd)
                                     (engine-sound-bin-n snd))
                                  lp))
                        (scaled (* 32767.0d0 (/ mean *full-scale-pressure*))))
                   (when (> (abs scaled) 32767.0d0)
                     (incf (engine-sound-clipped snd)))
                   (vector-push-extend
                    (round (clampd scaled -32767.0d0 32767.0d0))
                    (engine-sound-samples snd))
                   (setf (engine-sound-bin-sum snd) 0.0d0
                         (engine-sound-bin-n snd) 0)
                   (incf (engine-sound-next-time snd)
                         (/ 1.0d0 (engine-sound-rate snd))))))))
  snd)

(defun sound-samples (snd)
  "The recording so far, as a plain (signed-byte 16) vector."
  (declare (type engine-sound snd))
  (let* ((fp (fill-pointer (engine-sound-samples snd)))
         (out (mks16 fp)))
    (dotimes (i fp out)
      (setf (aref out i) (aref (engine-sound-samples snd) i)))))

;;; --------------------------------------------------------------------
;;; Recording a run
;;; --------------------------------------------------------------------

(defparameter *dyno-gain* 0.020d0
  "N·m per rpm of error, for the brake that holds a recording steady.

A dynamometer, which is a real instrument and not a cheat: §8.2 already
has a load control, and this is that control on a proportional governor.
It exists because the engine has no power band yet (M9) and so
accelerates away from any speed it is asked to sit at — and a recording
whose pitch is sliding is a recording whose spectrum means nothing.

It **motors as well as absorbs**, which a real dyno does and which the
first version did not.  That omission made one comparison meaningless:
asked to record a motored engine at 7000 rpm, a brake-only governor could
only watch it fall to 5600 and decelerate, so `fired versus motored`
compared two different operating points and reported the motored engine as
the louder of the two.")

(defun record-engine (&key (engine *engine*) (rpm 6000) (throttle 0.9d0)
                           (seconds 1.0d0) (settle 0.25d0) state
                           (ignition t) (load 0.0d0) (hold rpm))
  "Run the engine and record it.  Returns (values samples state).

**dt_max is tightened to 1/96000 for the duration** — §7.4's floor.  It is
not a global change: a run that is not being listened to has no reason to
pay for it, and a run that is has no choice."
  (let* ((e engine)
         (s (or state (make-state :engine e :rpm rpm)))
         (snd (make-engine-sound
               :capacity (max 4096 (ceiling (* +sample-rate+
                                               (+ seconds 0.05d0))))))
         (controls
           (lambda ()
             (if hold
                 (let ((err (- (state-rpm s) (float hold 1.0d0))))
                   (list :throttle throttle :ignition ignition
                         :load (+ load (max 0.0d0 (* *dyno-gain* err)))
                         :applied (max 0.0d0 (* *dyno-gain* (- err)))))
                 (list :throttle throttle :ignition ignition :load load)))))
    ;; Settle first, unrecorded, so the file does not open with a transient
    ;; that is an artefact of starting the simulation rather than of the
    ;; engine doing anything.  The brake is re-evaluated as it goes, which
    ;; is what a governor is.
    (when (plusp settle)
      (dotimes (i 40)
        (run-engine! e s (/ settle 40.0d0) :controls (funcall controls))))
    (setf (engine-sound-next-time snd) (engine-state-time s))
    (let ((chunk (/ seconds 200.0d0)))
      (dotimes (i 200)
        (run-engine! e s chunk
                     :max-dt (/ 1.0d0 96000.0d0)
                     :controls (funcall controls)
                     :on-step (lambda (st dt)
                                (sound-step snd e st dt :throttle throttle)))))
    (values (sound-samples snd) s snd)))

(defparameter *sound-gallery*
  '(("20-idle"      1800  0.06  "just idling, and misfiring while it does")
    ("21-cruise"    4500  0.35  "a third open")
    ("22-wot"       7000  0.95  "wide open")
    ("23-motored"   5000  0.90  "ignition cut — pumping and nothing else")
    ("24-runup"      nil  0.95  "from a standstill, kicked and running up"))
  "What `make sound-gallery` records.  Each is a condition worth being able
to hear, and the last one is the whole of §3.11 in five seconds.")

(defun render-sound-gallery (&key (engine *engine*) (directory #p"out/sound/")
                                  (seconds 1.6d0))
  "Write the gallery as WAVs.  No sound card is opened (§7.7)."
  (ensure-directories-exist directory)
  (dolist (shot *sound-gallery* (length *sound-gallery*))
    (destructuring-bind (name rpm throttle caption) shot
      (let* ((path (merge-pathnames (format nil "~a.wav" name) directory))
             (motored (string= name "23-motored")))
        (multiple-value-bind (samples s)
            (if rpm
                (record-engine :engine engine :rpm rpm :throttle throttle
                               :seconds seconds :ignition (not motored))
                ;; The run-up: kicked from below idle, no settling and no
                ;; brake, so the recording contains the start itself and
                ;; the whole climb after it.  This is §3.11 in five
                ;; seconds, and the only shot in the gallery whose pitch is
                ;; *supposed* to slide.
                (record-engine :engine engine :rpm 900 :throttle throttle
                               :seconds (* 2.0d0 seconds) :settle 0.0d0
                               :hold nil))
          (write-wav path samples)
          (format t "~&~a  ~,0f rpm, throttle ~,2f — ~a~%"
                  (namestring path) (state-rpm s) throttle caption))))))

(defun listen-to-engine (&key (engine *engine*) (rpm 6000) (throttle 0.9d0)
                              (seconds 2.0d0) (path #p"out/engine.wav")
                              (play t))
  "Run the engine, write what it sounded like, and play it.

This is `make listen`, and it is the only target in the project that needs
a human.  Everything else about the audio path is checked against files by
`make test-audio` (§7.7)."
  (multiple-value-bind (samples s snd)
      (record-engine :engine engine :rpm rpm :throttle throttle
                     :seconds seconds)
    (write-wav path samples)
    (let ((measured (fundamental-frequency samples))
          (loudest (dominant-frequency samples))
          (firing (/ (state-rpm s) 60.0d0)))
      (format t "~&wrote ~a  (~,1f s, ~d samples)~%"
              (namestring (truename path)) seconds (length samples))
      (format t "~&settled at ~,0f rpm — firing every revolution, so ~,1f Hz~%"
              (state-rpm s) firing)
      (format t "~&measured fundamental ~,1f Hz~a~%" measured
              (if (< (abs (- measured firing)) (max 3.0d0 (* 0.08d0 firing)))
                  "  ✓" "  — which does not match, see §7.7"))
      ;; Reported separately because they are different numbers and the
      ;; difference is the point: the loudest partial is the structure
      ;; ringing (§7.3), not the engine's speed.
      (format t "~&loudest partial ~,1f Hz — the body, not the firing rate~%"
              loudest)
      (format t "~&peak ~,1f Pa at ~,1f m~@[, ~d samples clipped~]~%"
              (engine-sound-peak snd) *listener-distance*
              (and (plusp (engine-sound-clipped snd))
                   (engine-sound-clipped snd)))
      (when play
        (let ((sink (open-audio-sink :name "engine")))
          (unwind-protect
               (if (audio-sink-backend sink)
                   (progn (format t "~&playing through ~(~a~)~%"
                                  (audio-sink-backend sink))
                          (audio-write sink samples))
                   (format t "~&no backend; wrote the file only~%"))
            (close-audio-sink sink)))))
    path))

(defun sound-drain (snd)
  "Take everything recorded so far and empty the buffer.

What the live window calls once a frame.  Separate from SOUND-SAMPLES,
which leaves the recording intact for a file."
  (declare (type engine-sound snd))
  (let ((out (sound-samples snd)))
    (setf (fill-pointer (engine-sound-samples snd)) 0)
    out))

;;; --------------------------------------------------------------------
;;; Playing while it runs (§7.6)
;;; --------------------------------------------------------------------
;;;
;;; A writer thread owns the sink and does nothing but write; the
;;; simulation hands it chunks.  `pa_simple_write` blocks until the server
;;; has room, so **the block is the flow control** and there is no
;;; callback to get wrong.
;;;
;;; The honest limitation, which §7.6 half-anticipated: audio only works
;;; near real time.  At 0.25× the simulation produces a quarter of a
;;; second of sound per second of wall clock, and a sink expecting a
;;; continuous 48 kHz stream underruns — which is a click, not a slow
;;; engine.  Playing slow motion properly would need the sink's own clock
;;; to slow down, which no sink will do.
;;;
;;; So the rule is stated rather than fudged: outside roughly half to
;;; double speed the audio mutes, and the HUD says why.  Slow motion
;;; remains the working range for *looking* at the engine (§2.6); it is
;;; simply not a range you can listen to.

(defparameter *audio-speed-range* '(0.5d0 2.0d0)
  "Time-compression range within which sound plays.  See above.")

(defstruct (live-audio (:constructor %make-live-audio))
  (sink nil)
  (thread nil)
  (lock (sb-thread:make-mutex :name "cl-piston audio"))
  (queue nil :type list)
  (running t)
  (dropped 0 :type fixnum))

(defun start-live-audio (&key (name "engine"))
  "Open a sink and a writer thread.  Returns NIL if nothing answered, so
callers never branch on whether audio exists — they just get no sound."
  (let ((sink (open-audio-sink :name name)))
    (unless (audio-sink-backend sink)
      (close-audio-sink sink)
      (return-from start-live-audio nil))
    (let ((la (%make-live-audio :sink sink)))
      (setf (live-audio-thread la)
            (sb-thread:make-thread
             (lambda ()
               (loop while (live-audio-running la)
                     do (let ((chunk
                                (sb-thread:with-mutex ((live-audio-lock la))
                                  (pop (live-audio-queue la)))))
                          (if chunk
                              (ignore-errors (audio-write sink chunk))
                              ;; nothing to play: yield rather than spin
                              (sleep 0.002)))))
             :name "cl-piston audio writer"))
      la)))

(defun live-audio-push (la samples)
  "Hand a chunk to the writer.  Drops rather than blocks if the queue has
run away, because a render loop that stalls on audio is worse than a
gap in the sound."
  (when (and la (plusp (length samples)))
    (sb-thread:with-mutex ((live-audio-lock la))
      (if (> (length (live-audio-queue la)) 12)
          (incf (live-audio-dropped la))
          (setf (live-audio-queue la)
                (append (live-audio-queue la) (list samples)))))))

(defun stop-live-audio (la)
  (when la
    (setf (live-audio-running la) nil)
    (ignore-errors (sb-thread:join-thread (live-audio-thread la) :timeout 1))
    (close-audio-sink (live-audio-sink la)))
  nil)

(defun audio-playable-p (speed)
  (destructuring-bind (lo hi) *audio-speed-range*
    (and (>= speed lo) (<= speed hi))))

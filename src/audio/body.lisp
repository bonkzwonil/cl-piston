;;;; audio/body.lisp — the engine as a set of resonators (§7.3).
;;;;
;;;; The impulses of §7.1 do not reach the ear directly; they shake a lump
;;;; of aluminium first.  A bank of damped modes stands in for that lump:
;;;;
;;;;     ÿ + (ω_k/Q_k)·ẏ + ω_k²·y = impulse_k(t)
;;;;
;;;; This is modal synthesis, and it is physically motivated rather than
;;;; sampled: the impulses are forces the simulation computed, and the
;;;; modes are the object they hit.  Nothing here is a recording, and
;;;; nothing here is a filter fitted to one.
;;;;
;;;; Discretised as the standard two-pole resonator, which is what the
;;;; continuous system becomes under impulse invariance:
;;;;
;;;;     y[n] = x[n] + 2·r·cos(ω/f_s)·y[n−1] − r²·y[n−2],   r = e^(−ω/(2Q·f_s))
;;;;
;;;; The frequencies below are fitted by ear to something the size of a
;;;; 50 cm³ barrel and case, and §12 lists them among the numbers that are
;;;; *not* sourced.  M4.1's note about deriving them from the geometry the
;;;; mesh builder already has still stands.

(in-package #:cl-piston)

(defstruct (mode (:constructor %make-mode))
  (freq 400.0d0 :type f64)
  (q 40.0d0 :type f64)
  (gain 1.0d0 :type f64)
  (a1 0.0d0 :type f64)                  ; recurrence coefficients
  (a2 0.0d0 :type f64)
  (y1 0.0d0 :type f64)
  (y2 0.0d0 :type f64))

(defun make-mode (freq q gain &key (rate +sample-rate+))
  ;; Coerced rather than declared: the table below is written as plain
  ;; decimals because a mode list full of `d0` suffixes is a mode list
  ;; nobody reads, and the conversion belongs at the one boundary.
  (let* ((freq (float freq 1.0d0)) (q (float q 1.0d0)) (gain (float gain 1.0d0))
         (w (/ (* 2.0d0 pi freq) rate))
         (r (exp (- (/ w (* 2.0d0 q))))))
    (%make-mode :freq freq :q q :gain gain
                :a1 (* 2.0d0 r (cos w)) :a2 (- (* r r)))))

(declaim (inline mode-step))
(defun mode-step (m x)
  (declare (type mode m) (type f64 x))
  (let ((y (+ (* (mode-gain m) x)
              (* (mode-a1 m) (mode-y1 m))
              (* (mode-a2 m) (mode-y2 m)))))
    (setf (mode-y2 m) (mode-y1 m)
          (mode-y1 m) y)
    y))

(defparameter *body-modes*
  ;;  Hz     Q    gain
  '((  186.0  22.0  1.00)     ; the case, the lowest thing that rings
    (  372.0  30.0  0.72)
    (  610.0  38.0  0.55)     ; the barrel
    (  915.0  45.0  0.40)
    ( 1480.0  55.0  0.26)     ; fins and fasteners
    ( 2340.0  60.0  0.16)
    ( 3610.0  70.0  0.09))
  "Frequency, Q and relative gain for each structural mode.

Seven is enough to sound like metal and few enough to reason about.  The
spacing is deliberately inharmonic — a harmonic series would read as a
*note*, and a crankcase is not a bell.")

(defstruct (modal-body (:constructor %make-modal-body))
  (modes nil :type list)
  (rate +sample-rate+ :type fixnum))

(defun make-modal-body (&key (rate +sample-rate+) (modes *body-modes*))
  (%make-modal-body
   :rate rate
   :modes (loop for (f q g) in modes collect (make-mode f q g :rate rate))))

(defun modal-body-step (b x)
  "Drive the bank with one sample and sum what comes out."
  (declare (type modal-body b) (type f64 x))
  (let ((sum 0.0d0))
    (dolist (m (modal-body-modes b) (/ sum (length (modal-body-modes b))))
      (incf sum (mode-step m x)))))

(defun modal-body-reset (b)
  (dolist (m (modal-body-modes b))
    (setf (mode-y1 m) 0.0d0 (mode-y2 m) 0.0d0))
  b)

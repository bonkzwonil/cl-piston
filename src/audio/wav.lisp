;;;; audio/wav.lisp — minimal WAV writer and reader, no dependencies.
;;;;
;;;; The PNG writer's twin, and it exists for the same reason (§7.7): a
;;;; headless run has to be able to prove the audio works by producing a
;;;; file, so the writer has to exist before anything it would record.
;;;; A subsystem that can only be checked by a human with a speaker is a
;;;; subsystem that will not be checked — in CI, or at three in the
;;;; morning, or by anyone who has stopped listening carefully.
;;;;
;;;; 16-bit signed PCM, little-endian, which is what every backend in
;;;; §7.5 wants and what the WAV format does with least ceremony.  There
;;;; is no compression here and there should not be: these files are
;;;; seconds long and are read by a test.
;;;;
;;;; The reader exists only so the tests can close the loop.  Writing a
;;;; file nobody parses proves the samples reached a disk, not that they
;;;; are the samples anyone meant.

(in-package #:cl-piston)

(defconstant +sample-rate+ 48000
  "Samples per second, everywhere.  48 kHz rather than 44.1 because every
Linux audio server runs at it natively, so nothing resamples on the way
out, and because §7.4's oversampling arithmetic is nicer in multiples of
it.")

(defun %write-u16le (stream n)
  (write-byte (ldb (byte 8 0) n) stream)
  (write-byte (ldb (byte 8 8) n) stream))

(defun %write-u32le (stream n)
  (write-byte (ldb (byte 8 0) n) stream)
  (write-byte (ldb (byte 8 8) n) stream)
  (write-byte (ldb (byte 8 16) n) stream)
  (write-byte (ldb (byte 8 24) n) stream))

(defun %write-tag (stream tag)
  (loop for ch across tag do (write-byte (char-code ch) stream)))

(defun write-wav (path samples &key (rate +sample-rate+) (channels 1))
  "Write SAMPLES — a vector of (signed-byte 16) — to PATH as a WAV.

With CHANNELS > 1 the samples are taken already interleaved, because that
is the layout every backend writes and holding two conventions would mean
converting somewhere nobody would look."
  (declare (type s16v samples))
  (let* ((n (length samples))
         (data-bytes (* n 2))
         (block-align (* channels 2)))
    (assert (zerop (mod n channels)) ()
            "~d samples do not divide into ~d channels" n channels)
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output
                              :element-type '(unsigned-byte 8)
                              :if-exists :supersede)
      (%write-tag out "RIFF")
      (%write-u32le out (+ 36 data-bytes))   ; everything after this field
      (%write-tag out "WAVE")
      (%write-tag out "fmt ")
      (%write-u32le out 16)                  ; PCM fmt chunk size
      (%write-u16le out 1)                   ; format: PCM
      (%write-u16le out channels)
      (%write-u32le out rate)
      (%write-u32le out (* rate block-align)) ; byte rate
      (%write-u16le out block-align)
      (%write-u16le out 16)                  ; bits per sample
      (%write-tag out "data")
      (%write-u32le out data-bytes)
      ;; Little-endian two's complement.  LDB on a negative fixnum gives
      ;; the two's-complement bytes directly, which is why there is no
      ;; sign fiddling here.
      (loop for s across samples
            do (write-byte (ldb (byte 8 0) s) out)
               (write-byte (ldb (byte 8 8) s) out))))
  path)

(defun %read-u16le (stream)
  (let ((a (read-byte stream)) (b (read-byte stream)))
    (logior a (ash b 8))))

(defun %read-u32le (stream)
  (let ((a (read-byte stream)) (b (read-byte stream))
        (c (read-byte stream)) (d (read-byte stream)))
    (logior a (ash b 8) (ash c 16) (ash d 24))))

(defun %read-tag (stream)
  (let ((s (make-string 4)))
    (dotimes (i 4 s) (setf (char s i) (code-char (read-byte stream))))))

(defun read-wav (path)
  "(values samples rate channels) — the inverse of WRITE-WAV.

Walks the chunk list rather than assuming `fmt ` then `data` at fixed
offsets.  Our own writer does emit exactly that, but a reader that only
understands files it wrote itself cannot be used to check anything else."
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (assert (string= "RIFF" (%read-tag in)) () "~a is not a RIFF file" path)
    (%read-u32le in)
    (assert (string= "WAVE" (%read-tag in)) () "~a is not a WAVE file" path)
    (let ((rate 0) (channels 0) (bits 0) samples)
      (loop
        (let ((tag (handler-case (%read-tag in) (end-of-file () nil))))
          (when (null tag) (return))
          (let ((size (%read-u32le in)))
            (cond
              ((string= tag "fmt ")
               (let ((fmt (%read-u16le in)))
                 (assert (= fmt 1) () "~a is not uncompressed PCM" path))
               (setf channels (%read-u16le in)
                     rate (%read-u32le in))
               (%read-u32le in)          ; byte rate
               (%read-u16le in)          ; block align
               (setf bits (%read-u16le in))
               (assert (= bits 16) () "~a is ~d-bit, not 16" path bits)
               (dotimes (i (- size 16)) (read-byte in)))
              ((string= tag "data")
               (let* ((n (floor size 2))
                      (out (mks16 n)))
                 (dotimes (i n)
                   (let ((v (%read-u16le in)))
                     ;; back from two's complement
                     (setf (aref out i) (if (>= v 32768) (- v 65536) v))))
                 (setf samples out))
               (when (oddp size) (read-byte in)))   ; chunks are word-aligned
              (t
               (dotimes (i size) (read-byte in))
               (when (oddp size) (read-byte in)))))))
      (assert samples () "~a has no data chunk" path)
      (values samples rate channels))))

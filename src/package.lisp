;;;; package.lisp
;;;;
;;;; One package for the whole project, exported symbol by symbol.  The
;;;; simulation is a small state vector and a handful of flat tables
;;;; (§4.4), not a class hierarchy, and splitting that across packages
;;;; buys nothing but qualified names in the integrator.

(defpackage #:cl-piston
  (:use #:cl)
  (:nicknames #:pist)
  (:export
   ;; util — types and array constructors
   #:f32 #:f64 #:f32v #:f64v #:u32v #:u16v #:u8v #:s16v #:fixv
   #:mkf32 #:mkf64 #:mku32 #:mku16 #:mku8 #:mks16 #:mkfix
   #:clampf #:lerpf #:sqf #:clampd #:lerpd #:sqd

   ;; math/vec — single-float 3-vectors (§4.2)
   #:vec3 #:v3 #:v3x #:v3y #:v3z
   #:v3+ #:v3- #:v3* #:v3-neg #:v3-dot #:v3-cross
   #:v3-length #:v3-length2 #:v3-normalize #:v3-lerp #:v3-distance
   ;; math/mat — column-major 4x4, GL's layout (§4.2)
   #:mat4 #:m4 #:m4-ref #:m4-identity #:m4-copy
   #:m4* #:m4-transpose #:m4-invert
   #:m4-translation #:m4-scaling #:m4-rotation #:m4-from-quat
   #:m4-perspective #:m4-look-at
   #:m4-transform-point #:m4-transform-direction
   #:quat #:q #:q-identity #:q-from-axis-angle #:q-mul #:q-normalize
   #:q-conjugate #:q-rotate-vector

   ;; engine/params — §3.1, the one block everything derives from
   #:engine #:make-engine #:*engine* #:engine-name
   #:engine-bore #:engine-stroke #:engine-rod #:engine-crank-radius
   #:engine-rod-ratio #:engine-piston-area #:engine-swept-volume
   #:engine-clearance-volume #:engine-crankcase-volume
   #:engine-trapped-cr #:engine-geometric-cr #:engine-crankcase-cr
   #:engine-recip-mass #:engine-flywheel-inertia #:engine-ports
   #:engine-friction-static #:engine-friction-viscous #:engine-friction-windage
   #:engine-displacement-cc #:mean-piston-speed
   #:port #:make-port #:default-ports #:port-of
   #:port-name #:port-kind #:port-threshold #:port-height #:port-width
   #:port-corner #:port-count #:port-cd #:port-full-area
   ;; engine/geom — §3.2 kinematics, §3.3 ports as areas
   #:pin-height #:piston-descent #:piston-descent-rate #:piston-descent-accel
   #:rod-angle #:piston-velocity #:piston-acceleration
   #:crank-angle-at-descent
   #:cylinder-volume #:crankcase-volume-at #:trapped-volume
   #:port-uncovered-depth #:port-area-at-depth #:port-width-at-depth
   #:port-area #:port-open-p #:port-timing #:blowdown-angle
   #:port-table #:make-port-table #:port-table-area #:make-port-tables
   #:port-table-n #:port-table-areas #:port-table-port
   ;; engine/cycle — §3.9 the equation of motion, and the step
   #:*max-crank-step* #:*max-time-step* #:+atmosphere+
   #:engine-state #:make-state #:engine-state-theta #:engine-state-omega
   #:engine-state-time #:engine-state-revolutions #:state-rpm
   #:rpm->omega #:omega->rpm
   #:effective-inertia #:inertia-gradient #:kinetic-energy
   #:gas-force #:gas-torque #:side-thrust #:rod-force
   #:friction-torque #:net-torque #:state-derivative
   #:choose-dt #:step-engine! #:run-engine!

   ;; render/png (system cl-piston/render)
   #:write-png #:crc32 #:adler32
   ;; render/egl
   #:gl-context #:make-headless-context #:destroy-gl-context
   #:with-headless-gl #:with-gl-traps-masked #:gl-info
   #:gl-context-width #:gl-context-height
   ;; render/offscreen
   #:offscreen #:make-offscreen #:destroy-offscreen #:with-offscreen
   #:offscreen-fbo #:offscreen-width #:offscreen-height
   #:offscreen-samples #:offscreen-resolve-fbo #:offscreen-empty-vao
   #:resolve-offscreen #:*msaa-samples*
   #:bind-offscreen #:read-offscreen #:capture-offscreen
   #:compile-shader #:link-program
   ;; render/smoke — the M0 acceptance frame, deleted at M2
   #:draw-smoke-frame #:render-smoke-png #:m0-smoke #:smoke-mechanism-mm

   ;; audio/wav — the PNG writer's twin (system cl-piston/audio)
   #:+sample-rate+ #:write-wav #:read-wav
   ;; audio/backend — PulseAudio, ALSA behind it (§7.5)
   #:audio-sink #:open-audio-sink #:close-audio-sink #:audio-write
   #:audio-sink-backend #:with-audio-sink #:audio-backend-available-p
   ;; audio/tone — the M0 acceptance sound, deleted at M5
   #:m0-tone #:synth-tone #:dominant-frequency))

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
   #:clampf #:lerpf #:sqf #:clampd #:powd #:lerpd #:sqd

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
   #:engine #:make-engine #:scale-ports #:example-engines #:example-engine #:*engine* #:engine-name
   #:engine-bore #:engine-stroke #:engine-rod #:engine-crank-radius
   #:engine-rod-ratio #:engine-piston-area #:engine-swept-volume
   #:engine-clearance-volume #:engine-crankcase-volume
   #:engine-trapped-cr #:engine-geometric-cr #:engine-crankcase-cr
   #:engine-recip-mass #:engine-flywheel-inertia #:engine-ports
   #:engine-friction-static #:engine-friction-viscous #:engine-friction-windage
   #:engine-displacement-cc #:mean-piston-speed
   #:port #:make-port #:default-ports #:port-of
   #:port-name #:port-kind #:port-threshold #:port-height #:port-width
   #:port-corner #:port-count #:port-cd #:port-full-area #:port-azimuth
   #:engine-exhaust-port #:engine-transfer-port #:engine-inlet-port
   #:engine-piston-compression-height #:engine-piston-length
   #:engine-barrel-radius #:engine-fin-radius #:engine-fin-count
   #:engine-deck-height #:engine-head-height
   #:engine-flywheel-radius #:engine-flywheel-width
   #:engine-web-radius #:engine-web-width
   #:engine-crankpin-radius #:engine-journal-radius
   #:engine-plug-thread #:engine-plug-reach #:engine-plug-hex
   #:engine-plug-body #:engine-plug-insulator #:engine-plug-gap
   #:engine-exhaust-stub-length #:engine-exhaust-stub-bore
   #:engine-carburettor-length #:engine-magneto-radius #:electrode-position
   #:chamber-height #:electrode-clears-the-piston-p
   #:crown-tdc-height #:port-window-top #:skirt-bottom-height
   #:engine-carburettor-bore #:engine-afr #:engine-fuel-lhv #:engine-ambient-pressure
   #:engine-ambient-temperature #:engine-exhaust-pressure
   #:engine-wall-temperature #:engine-crankcase-wall-temperature
   #:engine-ignition-advance #:engine-spark-min-omega
   #:engine-misfire-residual #:engine-ignition-delay
   #:engine-burn-duration #:engine-burn-residual-sensitivity
   #:engine-burn-load-exponent #:engine-nominal-charge
   #:engine-scavenge-displacement #:engine-short-circuit
   ;; engine/geom — §3.2 kinematics, §3.3 ports as areas
   #:pin-height #:piston-descent #:piston-descent-rate #:piston-descent-accel
   #:rod-angle #:piston-velocity #:piston-acceleration
   #:crank-angle-at-descent
   #:cylinder-volume #:crankcase-volume-at #:trapped-volume
   #:port-uncovered-depth #:port-area-at-depth #:port-width-at-depth
   #:port-area #:port-area-exact #:ensure-port-table #:*port-table-steps*
   #:port-open-p #:port-timing #:blowdown-angle
   #:port-table #:make-port-table #:port-table-area #:make-port-tables
   #:port-table-n #:port-table-areas #:port-table-port
   ;; engine/gas — §3.4 the fluid, §3.5 heat release, §3.6/§3.7
   #:+r-air+ #:+r-burned+ #:mixture-r #:gas-gamma #:gas-cv #:gas-cp
   #:gas-pressure #:burned-fraction
   #:critical-pressure-ratio #:orifice-mass-flow
   #:wiebe #:wiebe-rate #:burn-duration-for
   #:woschni-velocity #:woschni-coefficient #:chamber-area
   ;; engine/ignition — §3.5 the spark and the magneto
   #:spark-angle #:spark-strength #:spark-fires-p #:mixture-lights-p
   #:ignition-delay-for
   ;; engine/scavenge — §3.8 Benson–Brandham and the three numbers
   #:scavenge-ratio #:exhaust-fresh-fraction #:short-circuit-flow
   #:reference-mass #:delivery-ratio #:trapping-efficiency
   #:scavenging-efficiency #:charging-efficiency
   ;; engine/cycle — §3.9 the equation of motion, and the step
   #:*max-crank-step* #:*max-time-step* #:+atmosphere+
   #:engine-state #:make-state #:engine-state-theta #:engine-state-omega
   #:engine-state-time #:engine-state-revolutions #:state-rpm
   #:rpm->omega #:omega->rpm
   #:effective-inertia #:inertia-gradient #:kinetic-energy
   #:gas-force #:gas-torque #:side-thrust #:rod-force
   #:friction-torque #:net-torque #:state-derivative
   #:choose-dt #:step-engine! #:run-engine!
   #:cylinder-pressure #:crankcase-pressure #:state-burned-fraction
   #:state-cyl-fresh #:state-cyl-burned #:state-cyl-temp
   #:state-case-fresh #:state-case-burned #:state-case-temp
   #:state-delivered #:state-work
   #:engine-state-burning #:engine-state-burn-start #:engine-state-burn-duration
   #:engine-state-burn-mass #:engine-state-residual
   #:engine-state-trapped-fresh #:engine-state-trapped-total
   #:engine-state-peak-pressure #:engine-state-last-peak-pressure
   #:engine-state-last-work #:engine-state-last-delivered
   #:engine-state-last-trapped-fresh
   #:engine-state-fires #:engine-state-misfires
   #:state-imep #:state-indicated-power #:state-delivery-ratio
   #:state-trapping-efficiency #:state-scavenging-efficiency
   #:*combustion-crank-step* #:burn-elapsed #:burn-fraction
   #:*simulation-quality* #:*quality-steps* #:set-simulation-quality
   #:with-simulation-quality
   #:port-flows #:compute-port-flows #:state-port-flows
   #:port-flows-exhaust-out #:port-flows-exhaust-in
   #:port-flows-transfer-in #:port-flows-transfer-back
   #:port-flows-inlet-in #:port-flows-inlet-back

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
   ;; render/mesh — §5.2, the engine as geometry
   #:mesh #:mesh-vertices #:mesh-indices #:mesh-name
   #:mesh-vertex-count #:mesh-triangle-count #:+mesh-vertex-floats+
   #:mesh-volume #:mesh-bounds #:mesh-normals-are-unit-p
   #:make-mesh-builder #:mb-vertex #:mb-tri #:mb-quad #:mb-finish
   #:mb-lathe #:mb-box #:mb-cylinder-z #:mb-ported-tube
   #:make-barrel-mesh #:make-head-mesh #:make-piston-mesh #:make-rod-mesh
   #:make-crank-mesh #:make-flywheel-mesh #:make-banana-mesh #:make-crankcase-mesh
   #:make-plug-mesh #:make-exhaust-stub-mesh #:make-carburettor-mesh
   #:make-throttle-slide-mesh #:make-magneto-mesh
   #:exhaust-stub-centre #:carburettor-centre #:throttle-slide-matrix
   #:mb-cylinder-x
   #:rod-web-gap
   #:piston-matrix #:crank-matrix #:rod-matrix #:static-matrix
   ;; render/charge — §5.4, where the gas is
   #:charge-field #:make-charge-field #:charge-field-nx #:charge-field-ny
   #:charge-field-fresh #:charge-field-burned #:charge-field-temp
   #:charge-field-x0 #:charge-field-x1 #:charge-field-y0 #:charge-field-y1
   #:cf-index #:cf-cell-x #:cf-cell-y #:charge-region #:charge-velocity
   #:cell-region #:update-charge-regions
   #:+region-solid+ #:+region-cylinder+ #:+region-crankcase+ #:+region-exhaust+
   #:charge-step #:charge-seed #:charge-renormalise
   #:flame-radius #:plug-position #:*loop-gain*
   ;; render/camera — the orbit camera (§5.1)
   #:camera #:make-camera #:frame-engine-camera #:camera-eye
   #:camera-view-matrix #:camera-projection-matrix
   #:camera-target #:camera-distance #:camera-azimuth #:camera-elevation
   #:camera-fovy #:camera-near #:camera-far #:camera-width #:camera-height
   #:camera-orbit! #:camera-dolly! #:camera-pan!
   ;; render/shaders, render/scene — the frame (§5.1, §5.3)
   #:*solid-vertex-glsl* #:*solid-fragment-glsl*
   #:scene #:scene-part #:scene-parts #:scene-part-name
   #:make-engine-scene #:destroy-scene #:upload-mesh #:draw-engine
   #:setup-gas #:upload-charge #:draw-gas
   #:render-engine-png #:*materials* #:render-gallery #:*gallery-directory* #:headless-frame
   #:draw-poster #:render-poster
   ;; render/obstacle — §6.2, the engine as a boundary for the air
   #:engine-solid-p #:engine-solid-fraction #:fluid-voxelise-engine
   #:*obstacle-threshold* #:*obstacle-samples*
   ;; render/fluid — §6's exhaust plume
   #:fluid #:make-fluid #:destroy-fluid #:fluid-step #:fluid-project
   #:fluid-inject #:fluid-reset #:fluid-read #:fluid-cell-index
   #:fluid-max-divergence #:fluid-domain #:fluid-grid-for
   #:fluid-nx #:fluid-ny #:fluid-nz #:fluid-h #:fluid-origin
   #:draw-plume #:*plume-steps* #:*plume-opacity*
   #:throttle-slider-rect #:throttle-slider-fraction
   #:draw-throttle-slider
   #:state-combustion-activity #:engine-state-last-burn-mass
   #:*combustion-activity-charge*
   #:*show-banana* #:visible-parts #:render-animation #:render-engine-family #:*animation-frames*
   #:fluid-advance #:*fluid-step* #:*fluid-max-steps-per-frame*
   #:fluid-inject-exhaust #:exhaust-jet #:exhaust-mouth
   #:exhaust-flux #:make-exhaust-flux #:exhaust-flux-reset
   #:exhaust-flux-accumulate #:exhaust-flux-seconds
   #:exhaust-flux-impulse #:exhaust-flux-smoke #:exhaust-flux-mass
   #:fluid-inject-flux #:frame-plume-camera #:*plume-frame-reach*
   #:*plume-oil-fraction* #:*plume-smoke-gain*
   #:fluid-clear-solid #:*fluid-cells-x* #:*fluid-ambient-temperature*
   #:*fluid-jacobi-iterations* #:*fluid-buoyancy* #:*fluid-confinement*
   ;; render/ao — screen-space ambient occlusion (§5.9)
   #:*ambient-occlusion* #:*ao-radius* #:ao-target #:ao-target-width
   #:ao-target-height #:make-ao-target #:destroy-ao-target #:scene-ao
   ;; render/hud — screen-space overlay (§5.7)
   #:hud #:make-hud #:destroy-hud #:hud-reset #:hud-quad #:hud-text
   #:hud-bar #:hud-draw #:hud-panel #:hud-panel-size
   #:build-font #:*font-3x5*
   #:hud-hint #:hud-hint-rect #:*hud-hint-color* #:*hud-hint-scale*
   #:*kick-hint*
   #:draw-engine-hud #:engine-hud-rows #:port-readout #:*engine-keys*
   ;; app/main — the shipped program (system cl-piston/app)
   #:main #:*version* #:*program-name* #:usage #:parse-command-line
   #:cli #:cli-action #:cli-width #:cli-height #:cli-rpm #:cli-throttle
   #:cli-quality #:cli-muted #:cli-sound #:usage-error
   #:image-restart-init #:*reopen-libraries* #:*missing-libraries*
   #:print-check
   ;; live/window — the interactive view (§8), system cl-piston/live
   #:run-live #:live-demo #:*live-speed* #:*live-paused* #:*live-section*
   #:*live-plume* #:*live-fluid* #:*live-kicked*

   ;; audio/wav — the PNG writer's twin (system cl-piston/audio)
   #:+sample-rate+ #:write-wav #:read-wav
   ;; audio/backend — PulseAudio, ALSA behind it (§7.5)
   #:audio-sink #:open-audio-sink #:close-audio-sink #:audio-write
   #:audio-sink-backend #:with-audio-sink #:audio-backend-available-p
   ;; audio/analysis — §7.7, measuring sound without listening to it
   #:dominant-frequency #:fundamental-frequency
   ;; audio/body — §7.3 the structure that rings
   #:mode #:make-mode #:mode-step #:modal-body #:make-modal-body
   #:modal-body-step #:modal-body-reset #:*body-modes*
   ;; audio/source — §7.1 radiation, §7.4 the sample rate
   #:engine-sound #:make-engine-sound #:sound-step #:sound-samples
   #:engine-sound-peak #:engine-sound-clipped #:engine-sound-body
   #:record-engine #:listen-to-engine #:render-sound-gallery #:*sound-gallery*
   #:*listener-distance* #:*full-scale-pressure* #:*intake-gain*
   #:*slap-gain* #:*audio-lowpass-hz* #:+air-density+ #:*dyno-gain*
   #:sound-drain #:live-audio #:start-live-audio #:live-audio-push
   #:stop-live-audio #:audio-playable-p #:*audio-speed-range*))

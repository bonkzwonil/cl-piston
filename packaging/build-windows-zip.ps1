# packaging/build-windows-zip.ps1 — wrap the saved .exe as a release zip.
#
#   pwsh packaging/build-windows-zip.ps1 [-Version 0.6.0] [-Binary out/cl-piston.exe]
#
# Run from the top of the tree, after the binary has been saved.  Output:
# dist/cl-piston-<version>-windows-x86_64.zip
#
# A zip and not an installer, deliberately.  An installer for a program
# that is one executable and one DLL buys the user a Start Menu entry and
# costs them a trust prompt about an unsigned binary from an unknown
# publisher — a worse first impression than unpacking a folder.
#
# What goes in, and why it is exactly this:
#
#   cl-piston.exe   the saved SBCL image, runtime and all
#   glfw3.dll       the window toolkit.  Windows has no package manager we
#                   can lean on, so this is not optional the way it is on
#                   Linux.  It sits beside the .exe because the loader
#                   searches the executable's own directory first — which
#                   is also why there is no equivalent of AppRun here.
#   README.md       what the thing is
#
# There is no data directory: the engine is generated from
# src/engine/params.lisp and the meshes from the engine, so the package is
# the program and its one library.
#
# What is NOT in it: opengl32.dll, which is a system library belonging to
# the graphics driver.  Everything past GL 1.1 is fetched through
# wglGetProcAddress against the live context, so there is exactly one GL
# implementation in the process and nothing to bundle or to get wrong.
#
# Sound on Windows goes through winmm — waveOut, in src/audio/backend.lisp
# — which is a system DLL present on every Windows since NT.  Nothing to
# bundle there either, and nothing to install.

[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$Binary  = 'out/cl-piston.exe',
    [string]$GlfwDll = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $root

if (-not $Version) {
    # cl-piston.asd is the single source of truth for the version.  Read it
    # rather than restate it: a packaging script is a bad place to learn
    # that two files disagree.
    $asd = Get-Content cl-piston.asd -Raw
    if ($asd -match ':version\s+"([^"]+)"') { $Version = $Matches[1] }
}
if (-not $Version) { throw "cannot determine version" }

if (-not (Test-Path $Binary)) { throw "no binary at $Binary — build it first" }

$name  = "cl-piston-$Version-windows-x86_64"
$stage = Join-Path 'dist' $name
$zip   = Join-Path 'dist' "$name.zip"

Write-Host "==> building $zip from $Binary"
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force -Path $stage | Out-Null

Copy-Item $Binary (Join-Path $stage 'cl-piston.exe')
Copy-Item README.md (Join-Path $stage 'README.md')

# --- glfw3.dll ---------------------------------------------------------
if (-not $GlfwDll) {
    $candidates = @('glfw3.dll', 'lib/glfw3.dll', 'dist/glfw3.dll')
    foreach ($c in $candidates) {
        if (Test-Path $c) { $GlfwDll = $c; break }
    }
}
if (-not $GlfwDll -or -not (Test-Path $GlfwDll)) {
    throw "glfw3.dll not found. Pass -GlfwDll, or place it at the top of the tree."
}
Copy-Item $GlfwDll (Join-Path $stage 'glfw3.dll')
Write-Host "==> bundled $GlfwDll"

# A note in the package itself.  The one thing that can go wrong on a
# Windows machine is a graphics driver too old for a 4.5 core context, and
# that failure deserves a sentence the user can read rather than a window
# that never appears.
@"
cl-piston $Version — Windows build

Run cl-piston.exe.  Options and keys:  cl-piston.exe --help
What this machine offers:              cl-piston.exe --check

Keep cl-piston.exe and glfw3.dll together — Windows looks for the DLL
beside the executable.

The engine starts stopped, as an engine does.  Hold the UP key with the
throttle cracked (press 2 or 3) and it fires.

Requires a graphics driver providing OpenGL 4.5 — any GPU driver from the
last decade does, but the Microsoft Basic Display Adapter that Windows
installs before you install a real driver does not.  If the window does
not open, that is the first thing to check, and --check will say so.

Sound goes through winmm, which is part of Windows.  If it is silent,
--check will say whether a device was found.
"@ | Set-Content -Path (Join-Path $stage 'README-windows.txt') -Encoding UTF8

if (Test-Path $zip) { Remove-Item -Force $zip }
Compress-Archive -Path $stage -DestinationPath $zip
Write-Host "==> $zip"
Get-Item $zip | Format-List Name, Length

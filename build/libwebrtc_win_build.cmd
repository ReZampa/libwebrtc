@echo off

setlocal enabledelayedexpansion

set arch=
set profile=release
set commit=

:arg_loop
if "%1" == "" goto end_arg_loop
if "%1" == "--arch" (
    set "arch=%~2"
    shift & shift & goto arg_loop
)
if "%1" == "--profile" (
    set "profile=%~2"
    shift & shift & goto arg_loop
)
if "%1" == "--commit" (
    set "commit=%~2"
    shift & shift & goto arg_loop
)
echo Error: Unknown argument '%1'
exit /b 1
:end_arg_loop

if not "!arch!" == "x64" if not "!arch!" == "arm64" (
    echo Error: Invalid value for --arch. Must be 'x64' or 'arm64'.
    exit /b 1
)
if not "!profile!" == "debug" if not "!profile!" == "release" (
    echo Error: Invalid value for --profile. Must be 'debug' or 'release'.
    exit /b 1
)

echo "Building  libwebrtc dll - Windows"
echo "Arch: !arch!"
echo "Profile: !profile!"
echo "Commit: !commit!"

if not exist depot_tools (
  git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git
)

set COMMAND_DIR=%~dp0
set PATH=%cd%\depot_tools;%PATH%
set DEPOT_TOOLS_WIN_TOOLCHAIN=0
set GYP_GENERATORS=ninja,msvs-ninja
set GYP_MSVS_VERSION=2022
set OUTPUT_DIR=src\out-!arch!-!profile!
set ARTIFACTS_DIR=%cd%\libwebrtc-!arch!-!profile!
set vs2019_install=C:\Program Files\Microsoft Visual Studio\2022\Enterprise

set "default_branch="
for /f "tokens=2 delims=@" %%i in ('findstr /c:"url" "%COMMAND_DIR%.gclient"') do (
  for /f "tokens=1 delims='" %%j in ("%%i") do set "default_branch=%%j"
)
if "!default_branch!" == "" (
  echo Error: cannot extract default branch from %COMMAND_DIR%.gclient
  exit /b 1
)
if not "!commit!" == "" (
  set "checkout_ref=!commit!"
) else (
  set "checkout_ref=!default_branch!"
)
echo "Checkout ref: !checkout_ref!"

rem Resenha: with LIBWEBRTC_FAST_SYNC=1 the checkout skips the git history (a
rem shallow clone of the branch and gclient --no-history), which cuts most of
rem the ~20 minute download on a fresh CI machine. With a commit hash only
rem that commit is fetched, so a build can be pinned while the branch moves on.
if "!LIBWEBRTC_FAST_SYNC!" == "1" (
  if not exist src (
    if "!commit!" == "" (
      call git clone --depth 1 --branch "!checkout_ref!" https://github.com/webrtc-sdk/webrtc.git src
    ) else (
      call git init src
      call git -C src remote add origin https://github.com/webrtc-sdk/webrtc.git
      call git -C src fetch --depth 1 origin "!commit!"
      call git -C src checkout -f FETCH_HEAD
    )
  )
  if "!commit!" == "" (
    call gclient.bat sync --no-history --shallow --jobs=16
  ) else (
    call gclient.bat sync --no-history --shallow --jobs=16 --revision "src@!commit!"
  )
  rem Without history build/util/lastchange.py writes commit time 0, and the
  rem link timestamp computed from it is negative ("lld-link: invalid
  rem timestamp"). Use the time of the checked out WebRTC commit instead.
  for /f %%t in ('git -C src log -1 --format^=%%ct') do set "committime=%%t"
  echo !committime!> src\build\util\LASTCHANGE.committime
  echo "LASTCHANGE.committime: !committime!"
  goto synced
)

if not exist src (
  call git clone https://github.com/webrtc-sdk/webrtc.git src
)

pushd src
call git fetch
call git checkout -f "!checkout_ref!"
call git clean -df
popd

call gclient.bat sync --with_branch_heads --jobs=8
:synced


if not exist src/libwebrtc (
  md "src/libwebrtc"
  xcopy "%COMMAND_DIR%..\include" "src\libwebrtc\include" /E /I /Y
  xcopy "%COMMAND_DIR%..\src" "src\libwebrtc\src" /E /I /Y
  xcopy "%COMMAND_DIR%..\patches" "src\libwebrtc\patches" /E /I /Y
  xcopy "%COMMAND_DIR%..\test" "src\libwebrtc\test" /E /I /Y
  copy "%COMMAND_DIR%..\BUILD.gn" "src\libwebrtc\"
  copy "%COMMAND_DIR%..\LICENSE" "src\libwebrtc\"
)

cd src
copy .vpython3 ..
call git apply "libwebrtc\patches\custom_audio_source_m150.patch" -v --ignore-space-change --ignore-whitespace --whitespace=nowarn
call git apply "libwebrtc\patches\add_libwebrtc_build_target.patch" -v --ignore-space-change --ignore-whitespace --whitespace=nowarn
call git apply "libwebrtc\patches\allow_176k4_192k_shared_mode_formats.patch" -v --ignore-space-change --ignore-whitespace --whitespace=nowarn
rem Resenha: no arrow over a game that hides the cursor. Stop if it no longer applies.
call git apply --reverse --check "libwebrtc\patches\hide_hidden_cursor_win.patch" --ignore-space-change --ignore-whitespace >nul 2>&1
if errorlevel 1 (
  call git apply "libwebrtc\patches\hide_hidden_cursor_win.patch" -v --ignore-space-change --ignore-whitespace --whitespace=nowarn
  if errorlevel 1 exit /b 1
)
cd ..


rem Start from a clean artifacts directory so stale outputs are not shipped.
if exist "%ARTIFACTS_DIR%" (
  rmdir /s /q "%ARTIFACTS_DIR%"
)

mkdir "%ARTIFACTS_DIR%\lib"
mkdir "%ARTIFACTS_DIR%\include"

set "debug=false"
if "!profile!" == "debug" (
  set "debug=true"
)

rem Resenha: LIBWEBRTC_CC_WRAPPER (e.g. sccache) caches compiled objects across
rem CI runs, so a small change recompiles only what it touches.
set "wrapper_arg="
if not "!LIBWEBRTC_CC_WRAPPER!" == "" (
  set "wrapper_arg= cc_wrapper=\"!LIBWEBRTC_CC_WRAPPER!\""
)
rem Resenha: LIBWEBRTC_SKIP_TESTS=1 builds only the DLL.
set "ninja_targets=libwebrtc libwebrtc_cpp_api_unittests"
if "!LIBWEBRTC_SKIP_TESTS!" == "1" (
  set "ninja_targets=libwebrtc"
)

rem generate ninja for release
call gn.bat gen %OUTPUT_DIR% --root="src" ^
  --args="is_debug=!debug! is_clang=true target_cpu=\"!arch!\" use_custom_libcxx=false rtc_libvpx_build_vp9=true enable_libaom=true rtc_include_tests=true rtc_build_examples=false rtc_build_tools=false is_component_build=false rtc_enable_protobuf=false rtc_use_h264=true ffmpeg_branding=\"Chrome\" rtc_use_h265=true symbol_level=0 enable_iterator_debugging=false!wrapper_arg!"

rem build
ninja.exe -C %OUTPUT_DIR% !ninja_targets!

if errorlevel 1 exit /b 1

rem copy static library for release build
copy "%OUTPUT_DIR%\libwebrtc.dll.lib" "%ARTIFACTS_DIR%\lib"
copy "%OUTPUT_DIR%\libwebrtc.dll" "%ARTIFACTS_DIR%\lib"

rem copy license
copy "src\libwebrtc\LICENSE" "%ARTIFACTS_DIR%\"

rem copy header
xcopy "src\libwebrtc\include\*.h" "%ARTIFACTS_DIR%\include" /C /S /I /F /H
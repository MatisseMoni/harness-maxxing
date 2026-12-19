#!/bin/zsh
# Montage module of Harness Link: render HyperFrames projects and transcribe audio with whisper.cpp on this Mac.
#
# The module folder (the kit) holds this script, Node.js, HyperFrames, whisper-cli and the Whisper model. Claude
# drives it from the server through the Terminal function of Harness Link (`run`, `send_file`, `get_file`).
# Projects, transcriptions and uploads live OUTSIDE the module, in ~/harness-montage-cache, so a module update or
# removal never touches them.
#
# Commands:
#   montage.sh status                          one line key=value: free disk, power, load, render running, tools found
#   montage.sh selftest                        exits 0 when the kit runs (used as the module's `verify`)
#   montage.sh prepare                         downloads the headless browser HyperFrames renders with (once)
#   montage.sh manifest <name>                 "md5 path" of every file of the cached project (empty when new),
#                                              also written to ~/harness-montage-cache/manifest-<name>.txt
#   montage.sh apply <name> <upload.tgz> [deleted.txt]
#                                              unpacks the changed files into the project, removes the deleted ones
#   montage.sh render <name> <out.mp4> [hyperframes options...]
#                                              starts the render in the background (state in render.state)
#   montage.sh job <name>                      "running", "ok <seconds>" or "failed <code>" + the end of the log
#   montage.sh transcribe <audio16k.wav> <out> [language] [prompt]
#                                              whisper.cpp on the GPU, writes <out>.json (tokens with DTW times)
#   montage.sh forget <name>                   removes a project from the cache
#   montage.sh clean [days]                    removes projects and transcriptions older than N days (14 by default)
#
# One render and one transcription at a time: with a Harness Link that has `busy`, a second one exits with code 75
# and the menu bar icon shows the job; the Mac stays awake while it runs.
set -u
SCRIPT=${0:A}                         # real path of this script (zsh follows the ~/harness-montage link)
KIT=${SCRIPT:h}                       # the module folder
CACHE=~/harness-montage-cache
PROJ=$CACHE/projects
MODEL=$KIT/models/ggml-large-v3-turbo-q5_0.bin
WHISPER=$KIT/whisper/whisper-cli
HF=$KIT/hyperframes/node_modules/.bin/hyperframes
# The bundled Node first (HyperFrames needs Node >= 22.19), then Homebrew for ffmpeg. A LaunchAgent has a short PATH.
export PATH="$KIT/node/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export HYPERFRAMES_NO_UPDATE_CHECK=1 HYPERFRAMES_NO_TELEMETRY=1
cmd=${1:-}; shift 2>/dev/null

# A project name becomes a folder of the cache (and `forget` deletes it): one safe component only. Checked before
# anything is written, so `forget ../..` cannot reach the home folder.
name_ok() {
  case "$1" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*|*..*) return 1 ;; esac
  [ ${#1} -le 81 ]
}
# The output file, relative to the project (renders/x.mp4): same characters plus "/", no "..".
out_ok() {
  case "$1" in ''|/*|*[!A-Za-z0-9._/-]*|*..*) return 1 ;; esac
  [ ${#1} -le 200 ]
}
case "$cmd" in
  manifest|apply|render|_render|job|forget)
    name_ok "${1:-}" || { echo "invalid project name: ${1:-} (letters, digits, . _ -, no ..)" >&2; exit 2; } ;;
esac
case "$cmd" in
  render|_render)
    out_ok "${2:-}" || { echo "invalid output file: ${2:-} (a path relative to the project, no ..)" >&2; exit 2; } ;;
esac

# ffmpeg is not part of the kit: HYPERFRAMES_FFMPEG_PATH if set, else the PATH (Homebrew: brew install ffmpeg).
ffmpeg_path() {
  if [ -n "${HYPERFRAMES_FFMPEG_PATH:-}" ] && [ -x "$HYPERFRAMES_FFMPEG_PATH" ]; then echo "$HYPERFRAMES_FFMPEG_PATH"
  else command -v ffmpeg 2>/dev/null; fi
}

# Harness Link with `busy` (0.4.0 and later): its usage line mentions --kind. Older or missing: run jobs directly.
HL=~/.local/bin/harness-link; [ -x "$HL" ] || HL=$(command -v harness-link 2>/dev/null)
if [ -z "$HL" ] || ! "$HL" busy 2>&1 | grep -q -- '--kind'; then HL=; fi

# with_busy <kind> <label> <progress file or ""> <command...>: the command, registered with Harness Link if possible
with_busy() {
  local kind=$1 label=$2 prog=$3; shift 3
  if [ -n "$HL" ]; then
    local pa=(); [ -n "$prog" ] && pa=(--progress-file "$prog")
    "$HL" busy --exclusive --kind "$kind" --label "$label" "${pa[@]}" -- "$@"
  else
    "$@"
  fi
}

case "$cmd" in
  status)
    free=$(df -g ~ | awk 'NR==2{print $4}')                          # GB free on the home disk
    power=$(pmset -g batt | head -1 | grep -q "AC Power" && echo ac || echo battery)
    batt=$(pmset -g batt | grep -oE '[0-9]+%' | head -1 | tr -d %)
    load=$(sysctl -n vm.loadavg | awk '{print $2}')
    running=$(pgrep -f "hyperframes render" >/dev/null && echo yes || echo no)
    ff=$(ffmpeg_path); [ -n "$ff" ] && ff=yes || ff=missing
    echo "free_gb=$free power=$power battery=${batt:-100} load=$load render_running=$running cores=$(sysctl -n hw.ncpu)" \
      "ffmpeg=$ff busy=$([ -n "$HL" ] && echo yes || echo no)"
    ;;
  selftest)
    # what the module brings must run; ffmpeg is the Mac's own and only reported by `status`
    [ -s "$MODEL" ] || { echo "model missing: $MODEL" >&2; exit 3; }
    "$KIT/node/bin/node" --version > /dev/null || { echo "node does not run" >&2; exit 3; }
    "$HF" --version > /dev/null 2>&1 || { echo "hyperframes does not run" >&2; exit 3; }
    "$WHISPER" --help > /dev/null 2>&1 || { echo "whisper-cli does not run" >&2; exit 3; }
    echo "ok"
    ;;
  prepare)
    # chrome-headless-shell, downloaded by HyperFrames into its own cache; a render does it too when it is missing
    "$HF" browser ensure
    ;;
  manifest)
    d=$PROJ/$1; mkdir -p "$CACHE"
    m=$CACHE/manifest-$1.txt; : > "$m"
    [ -d "$d" ] && ( cd "$d" && find . -type f ! -path "./renders/*" ! -path "./.hyperframes/*" ! -name "render.*" \
      ! -name "*.tgz" -print0 | xargs -0 md5 -r | sed 's# \./# #' > "$m" )
    echo "$(wc -l < "$m" | tr -d ' ') files -> $m"
    ;;
  apply)
    mkdir -p "$PROJ"
    # under 15 GB free: projects not used for 7 days leave first
    if [ "$(df -g ~ | awk 'NR==2{print $4}')" -lt 15 ]; then
      find "$PROJ" -mindepth 1 -maxdepth 1 -type d -mtime +7 ! -name "$1" -exec rm -rf {} + 2>/dev/null
    fi
    d=$PROJ/$1; mkdir -p "$d"
    tar xzf "$2" -C "$d" && rm -f "$2"
    if [ -n "${3:-}" ] && [ -f "$3" ]; then
      # an absolute line or one with ".." would leave the project: skipped
      while IFS= read -r f; do
        case "$f" in ''|/*|..|../*|*/..|*/../*) continue ;; esac
        rm -f "$d/$f"
      done < "$3"; rm -f "$3"
    fi
    touch "$d"; echo "applied $(find "$d" -type f | wc -l | tr -d ' ') files"
    # the project cache is capped at 5 GB: least recently used projects leave first, never this one
    while [ "$(du -sk "$PROJ" | awk '{print $1}')" -gt 5242880 ]; do
      old=$(ls -t "$PROJ" | grep -vx "$1" | tail -1)
      [ -z "$old" ] && break
      rm -rf "$PROJ/$old" && echo "cache full: $old removed"
    done
    ;;
  render)
    name=$1; out=$2; shift 2
    d=$PROJ/$name
    [ -d "$d" ] || { echo "no project $name in the cache: send it with apply first" >&2; exit 2; }
    # the same project is already rendering: refuse without touching its state, progress or log
    if [ "$(cat "$d/render.state" 2>/dev/null)" = "running" ] \
      && { pgrep -f "montage.sh _render $name " > /dev/null || pgrep -f "hyperframes render" > /dev/null; }; then
      echo "refused: $name is already rendering on this Mac (code 75); follow it with: job $name" >&2
      exit 75
    fi
    echo running > "$d/render.state"
    prog=$CACHE/progress-$name.txt; rm -f "$prog"
    ( s=$(date +%s)
      # progress: HyperFrames logs '@hf-progress {"pct":N}'; Harness Link reads 0..1 from the progress file
      ( while sleep 2; do
          p=$(tail -c 6000 "$d/render.log" 2>/dev/null | LC_ALL=C tr '\r' '\n' | grep -o '"pct":[0-9.]*' | tail -1 | cut -d: -f2)
          [ -n "$p" ] && awk -v p="$p" 'BEGIN{printf "%.3f\n", p/100}' > "$prog"
        done ) &
      watcher=$!
      with_busy render "$name" "$prog" /bin/zsh "$SCRIPT" _render "$name" "$out" "$@" > "$d/render.busy" 2>&1
      c=$?
      kill $watcher 2>/dev/null; rm -f "$prog"
      if [ $c -eq 75 ]; then
        { echo "another render is running on this Mac (code 75):"; cat "$d/render.busy"; } > "$d/render.log"
        echo "failed 75" > "$d/render.state"
      elif [ $c -eq 0 ] && [ -s "$d/$out" ]; then echo "ok $(( $(date +%s) - s ))" > "$d/render.state"
      else echo "failed $c" > "$d/render.state"; fi
      rm -f "$d/render.busy" ) > /dev/null 2>&1 &
    # Harness Link takes its lock within milliseconds: a refusal shows here
    [ -n "$HL" ] && sleep 2
    if [ "$(cat "$d/render.state" 2>/dev/null)" = "failed 75" ]; then
      echo "refused: another render is running on this Mac (code 75)" >&2; exit 75
    fi
    echo "started ($("$HF" --version 2>/dev/null | head -1))"
    ;;
  _render)
    # internal: the render itself (run directly, or under `harness-link busy`)
    name=$1; out=$2; shift 2
    d=$PROJ/$name
    ff=$(ffmpeg_path)
    [ -n "$ff" ] && export HYPERFRAMES_FFMPEG_PATH=$ff HYPERFRAMES_FFPROBE_PATH=${ff:h}/ffprobe
    # HYPERFRAMES_RENDER_DETACHED=1: the shell of the `run` that started the render ends at once; without it
    # HyperFrames watches its parents and cancels itself. SIGINT / SIGTERM still cancel (busy forwards them).
    # Arguments go straight to hyperframes, never through a shell.
    cd "$d" && HYPERFRAMES_RENDER_DETACHED=1 "$HF" render "$@" -o "$out" . > "$d/render.log" 2>&1
    ;;
  job)
    d=$PROJ/$1
    cat "$d/render.state" 2>/dev/null || echo absent
    [ "$(cat "$d/render.state" 2>/dev/null)" = "failed 75" ] && echo "(another render was running on this Mac: start again once it is done)"
    # LC_ALL=C: tail -c can cut a UTF-8 character in two
    tail -c 300 "$d/render.log" 2>/dev/null | LC_ALL=C tr '\r' '\n' | tail -2
    ;;
  transcribe)
    [ -n "${1:-}" ] && [ -n "${2:-}" ] || { echo "usage: montage.sh transcribe <audio16k.wav> <out> [language] [prompt]" >&2; exit 2; }
    with_busy transcribe "${2:t}" "" /bin/zsh "$SCRIPT" _transcribe "$@"
    c=$?
    [ $c -eq 75 ] && echo "refused: another transcription is running on this Mac (code 75)" >&2
    exit $c
    ;;
  _transcribe)
    # whisper.cpp on the Mac's GPU (Metal): full JSON per token (-ojf) with DTW times. -nfa is required: with flash
    # attention whisper.cpp leaves t_dtw at -1.
    [ -f "$MODEL" ] || { echo "model missing: $MODEL" >&2; exit 3; }
    mkdir -p "${2:h}"
    s=$(date +%s)
    prompt=(); [ -n "${4:-}" ] && prompt=(--prompt "$4")         # an array: zsh does not split ${4:+...} into words
    rm -f "$2.json"
    "$WHISPER" -m "$MODEL" -l "${3:-auto}" -f "$1" -ojf -of "$2" -t 8 -np -nfa --dtw large.v3.turbo \
      "${prompt[@]}" > /dev/null 2>"$2.log"
    # whisper-cli exits 0 even on a refused option: a missing JSON means it failed
    [ -s "$2.json" ] || { head -3 "$2.log"; exit 4; }
    echo "ok $(( $(date +%s) - s )) s -> $2.json"
    ;;
  forget)
    [ -d "$PROJ/$1" ] && rm -rf "$PROJ/$1" "$CACHE/manifest-$1.txt" && echo "forgot $1" || echo "absent: $1"
    ;;
  clean)
    days=${1:-14}
    case "$days" in ''|*[!0-9]*) echo "clean takes a number of days" >&2; exit 2 ;; esac
    [ -d "$PROJ" ] && find "$PROJ" -mindepth 1 -maxdepth 1 -type d -mtime +"$days" -print -exec rm -rf {} +
    [ -d "$CACHE/transcriptions" ] && find "$CACHE/transcriptions" -mindepth 1 -maxdepth 1 -mtime +"$days" -print -exec rm -rf {} +
    ;;
  *)
    echo "usage: montage.sh status|selftest|prepare|manifest|apply|render|job|transcribe|forget|clean" >&2; exit 2 ;;
esac

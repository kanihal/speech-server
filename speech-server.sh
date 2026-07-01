#!/bin/zsh
set -euo pipefail

LABEL="com.nuvoread.mlx-audio-server"
HOST="127.0.0.1"
PORT="9876"
IDLE_UNLOAD_SECONDS="${NUVOREAD_IDLE_UNLOAD_SECONDS:-1800}"
SERVICE_PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
DEFAULT_TTS_MODEL="${NUVOREAD_TTS_MODEL:-mlx-community/Kokoro-82M-bf16}"
DEFAULT_TTS_VOICE="${NUVOREAD_TTS_VOICE:-af_heart}"
DEFAULT_STT_MODEL="${NUVOREAD_STT_MODEL:-mlx-community/parakeet-tdt-0.6b-v3}"
ADVERTISED_MODELS="${NUVOREAD_MODELS:-${DEFAULT_STT_MODEL},${DEFAULT_TTS_MODEL}}"
TTS_SMOKE_TIMEOUT="${NUVOREAD_TTS_SMOKE_TIMEOUT:-120}"
STT_SMOKE_TIMEOUT="${NUVOREAD_STT_SMOKE_TIMEOUT:-300}"

SCRIPT_PATH="${0:a}"
SCRIPT_NAME="${SCRIPT_PATH:t}"
SERVER_DIR="${SCRIPT_PATH:h}"
PROJECT_DIR="${SERVER_DIR}"
VENV_DIR="${PROJECT_DIR}/.venv"
UPSTREAM_DIR="${PROJECT_DIR}/upstream/mlx-audio"
PYTHON_BIN="${VENV_DIR}/bin/python"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
LOG_DIR="${HOME}/Library/Logs/Nuvoread"
PLIST_PATH="${LAUNCH_AGENTS_DIR}/${LABEL}.plist"
OUT_LOG="${LOG_DIR}/mlx-audio-server.out.log"
ERR_LOG="${LOG_DIR}/mlx-audio-server.err.log"
TTS_SMOKE_AUDIO="${LOG_DIR}/tts-smoke-test.wav"
STT_SMOKE_TRANSCRIPT="${LOG_DIR}/stt-smoke-test.json"
GUI_DOMAIN="gui/$(id -u)"
SERVER_URL="http://${HOST}:${PORT}"

PYTHON_CMD=""
BREW_CMD=""

info() {
  printf "==> %s\n" "$*"
}

die() {
  printf "Error: %s\n" "$*" >&2
  exit 1
}

require_macos() {
  [[ "$(uname -s)" == "Darwin" ]] || die "This command uses macOS LaunchAgents and must be run on macOS."
}

xml_escape() {
  local value="$1"
  value="${value//&/&amp;}"
  value="${value//</&lt;}"
  value="${value//>/&gt;}"
  value="${value//\"/&quot;}"
  printf "%s" "$value"
}

find_brew() {
  local -a candidates=(
    brew
    /opt/homebrew/bin/brew
    /usr/local/bin/brew
  )

  local candidate resolved
  for candidate in "${candidates[@]}"; do
    if [[ "${candidate}" == */* ]]; then
      [[ -x "${candidate}" ]] || continue
      resolved="${candidate}"
    else
      resolved="$(command -v "${candidate}" 2>/dev/null || true)"
      [[ -n "${resolved}" ]] || continue
    fi

    printf "%s" "${resolved}"
    return 0
  done

  return 1
}

load_brew_shellenv() {
  [[ -n "${BREW_CMD}" ]] || return 0
  eval "$("${BREW_CMD}" shellenv)"
}

install_homebrew() {
  BREW_CMD="$(find_brew)" && {
    load_brew_shellenv
    info "Using Homebrew: ${BREW_CMD}"
    return 0
  }

  command -v curl >/dev/null 2>&1 || die "curl is required to install Homebrew."
  command -v /bin/bash >/dev/null 2>&1 || die "/bin/bash is required to install Homebrew."

  info "Installing Homebrew"
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

  BREW_CMD="$(find_brew)" || die "Homebrew install finished, but brew was not found."
  load_brew_shellenv
  info "Using Homebrew: ${BREW_CMD}"
}

install_python_with_brew() {
  install_homebrew

  info "Installing Python 3.12 with Homebrew"
  "${BREW_CMD}" install python@3.12
  "${BREW_CMD}" link --overwrite python@3.12 >/dev/null 2>&1 || true
}

install_kokoro_system_deps() {
  if command -v espeak-ng >/dev/null 2>&1; then
    info "Using espeak-ng: $(command -v espeak-ng)"
    return 0
  fi

  install_homebrew
  info "Installing espeak-ng with Homebrew"
  "${BREW_CMD}" install espeak-ng
}

install_ffmpeg_system_deps() {
  if command -v ffmpeg >/dev/null 2>&1; then
    info "Using ffmpeg: $(command -v ffmpeg)"
    return 0
  fi

  install_homebrew
  info "Installing ffmpeg with Homebrew"
  "${BREW_CMD}" install ffmpeg
}

python_is_supported() {
  "$1" - <<'PY' >/dev/null 2>&1
import sys
raise SystemExit(0 if sys.version_info[:2] == (3, 12) else 1)
PY
}

find_python() {
  local -a candidates=(
    "${PYTHON:-}"
    python3.12
    /opt/homebrew/bin/python3.12
    /opt/homebrew/opt/python@3.12/bin/python3.12
    /usr/local/bin/python3.12
    /usr/local/opt/python@3.12/bin/python3.12
  )

  local candidate resolved
  for candidate in "${candidates[@]}"; do
    [[ -n "${candidate}" ]] || continue

    if [[ "${candidate}" == */* ]]; then
      [[ -x "${candidate}" ]] || continue
      resolved="${candidate}"
    else
      resolved="$(command -v "${candidate}" 2>/dev/null || true)"
      [[ -n "${resolved}" ]] || continue
    fi

    if python_is_supported "${resolved}"; then
      printf "%s" "${resolved}"
      return 0
    fi
  done

  return 1
}

require_python() {
  if ! PYTHON_CMD="$(find_python)"; then
    info "Python 3.12 was not found."
    install_python_with_brew
    PYTHON_CMD="$(find_python)" || die "Homebrew Python install finished, but Python 3.12 was not found."
  fi

  info "Using Python: $("${PYTHON_CMD}" -c 'import sys; print(f"{sys.executable} ({sys.version.split()[0]})")')"
}

server_is_installed() {
  [[ -x "${PYTHON_BIN}" ]] || return 1
  PYTHONPATH="${UPSTREAM_DIR}${PYTHONPATH:+:${PYTHONPATH}}" "${PYTHON_BIN}" - <<'PY' >/dev/null 2>&1
import importlib.util
raise SystemExit(0 if importlib.util.find_spec("mlx_audio.server") else 1)
PY
}

server_responds() {
  curl -fsS --max-time 2 "${SERVER_URL}/" >/dev/null 2>&1
}

sync_upstream_source() {
  local repo_url="$1"
  local branch="$2"
  local remote_name="speech-server"

  command -v git >/dev/null 2>&1 || die "git is required to update upstream/mlx-audio."

  if [[ -n "$(git -C "${UPSTREAM_DIR}" status --porcelain)" ]]; then
    die "${UPSTREAM_DIR} has uncommitted changes. Commit or stash them, then rerun this script."
  fi

  if git -C "${UPSTREAM_DIR}" remote get-url "${remote_name}" >/dev/null 2>&1; then
    git -C "${UPSTREAM_DIR}" remote set-url "${remote_name}" "${repo_url}"
  else
    git -C "${UPSTREAM_DIR}" remote add "${remote_name}" "${repo_url}"
  fi

  info "Updating upstream/mlx-audio from ${repo_url} (${branch})"
  git -C "${UPSTREAM_DIR}" fetch --prune "${remote_name}" "refs/heads/${branch}:refs/remotes/${remote_name}/${branch}"

  if git -C "${UPSTREAM_DIR}" show-ref --verify --quiet "refs/heads/${branch}"; then
    git -C "${UPSTREAM_DIR}" checkout "${branch}" >/dev/null
    git -C "${UPSTREAM_DIR}" merge --ff-only "${remote_name}/${branch}"
  else
    git -C "${UPSTREAM_DIR}" checkout -B "${branch}" --track "${remote_name}/${branch}"
  fi
}

ensure_upstream_source() {
  local repo_url="${SPEECH_SERVER_UPSTREAM_REPO:-https://github.com/kanihal/mlx-audio.git}"
  local branch="${SPEECH_SERVER_UPSTREAM_BRANCH:-main}"
  local existing_file

  if [[ -d "${UPSTREAM_DIR}/.git" ]]; then
    sync_upstream_source "${repo_url}" "${branch}"
    [[ -f "${UPSTREAM_DIR}/pyproject.toml" ]] || die "Updated ${UPSTREAM_DIR}, but pyproject.toml is missing."
    return 0
  fi

  [[ -f "${UPSTREAM_DIR}/pyproject.toml" ]] && return 0

  command -v git >/dev/null 2>&1 || die "Missing ${UPSTREAM_DIR}/pyproject.toml, and git is required to fetch upstream/mlx-audio."

  info "Fetching upstream/mlx-audio"
  mkdir -p "${UPSTREAM_DIR:h}"
  existing_file="$(find "${UPSTREAM_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)"
  if [[ -n "${existing_file}" ]]; then
    die "Missing ${UPSTREAM_DIR}/pyproject.toml, and ${UPSTREAM_DIR} is not empty. Remove or fix that directory, then rerun this script."
  fi

  git clone --branch "${branch}" "${repo_url}" "${UPSTREAM_DIR}"
  [[ -f "${UPSTREAM_DIR}/pyproject.toml" ]] || die "Fetched ${UPSTREAM_DIR}, but pyproject.toml is still missing."
}

install_python_deps() {
  ensure_upstream_source

  if [[ ! -x "${PYTHON_BIN}" ]]; then
    info "Creating virtual environment at ${VENV_DIR}"
    "${PYTHON_CMD}" -m venv "${VENV_DIR}"
  else
    info "Using existing virtual environment at ${VENV_DIR}"
    if ! python_is_supported "${PYTHON_BIN}"; then
      info "Existing virtual environment uses unsupported Python: $("${PYTHON_BIN}" -c 'import sys; print(sys.version.split()[0])')"
      info "Recreating virtual environment at ${VENV_DIR}"
      rm -rf "${VENV_DIR}"
      "${PYTHON_CMD}" -m venv "${VENV_DIR}"
    fi
  fi

  info "Upgrading pip"
  "${PYTHON_BIN}" -m pip install --upgrade pip

  info "Installing local mlx-audio server, TTS, and STT dependencies"
  "${PYTHON_BIN}" -m pip install --editable "${UPSTREAM_DIR}[server,tts,stt]"

  info "Installing Kokoro text processing dependencies"
  "${PYTHON_BIN}" -m pip install "misaki[en]"

  [[ -x "${VENV_DIR}/bin/mlx_audio.server" ]] || die "Install finished but ${VENV_DIR}/bin/mlx_audio.server is missing."
}

verify_kokoro_deps() {
  info "Verifying Kokoro text processing dependencies"
  command -v espeak-ng >/dev/null 2>&1 || die "espeak-ng is missing after installation."
  "${PYTHON_BIN}" - <<'PY'
import importlib

for module_name in ("num2words", "spacy", "phonemizer", "misaki.en", "misaki.espeak"):
    importlib.import_module(module_name)

from misaki import en, espeak

fallback = espeak.EspeakFallback(british=False)
g2p = en.G2P(trf=False, british=False, fallback=fallback, unk="")
phonemes, tokens = g2p("Nuvoread install test.")
if not phonemes or not tokens:
    raise SystemExit("Kokoro English G2P verification produced no phonemes.")
PY
}

verify_ffmpeg_deps() {
  info "Verifying ffmpeg"
  PATH="${SERVICE_PATH}" command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg is missing after installation."
}

download_default_model() {
  info "Downloading default TTS model: ${DEFAULT_TTS_MODEL}"
  "${PYTHON_BIN}" - "${DEFAULT_TTS_MODEL}" "${DEFAULT_TTS_VOICE}" <<'PY'
import sys
from huggingface_hub import snapshot_download

model = sys.argv[1]
voice = sys.argv[2]

allow_patterns = [
    "*.json",
    "model*.safetensors",
    "weights*.safetensors",
    "*.py",
    "*.model",
    "*.tiktoken",
    "*.txt",
    "*.jinja",
    "*.jsonl",
    "*.yaml",
    "*.npz",
    "*.pth",
]

if voice:
    allow_patterns.append(f"voices/{voice}.safetensors")

snapshot_path = snapshot_download(repo_id=model, allow_patterns=allow_patterns)
print(f"Downloaded {model} to {snapshot_path}")
if voice:
    print(f"Downloaded voice preset: {voice}")
PY
}

print_plist() {
  local escaped_script escaped_project escaped_out escaped_err
  escaped_script="$(xml_escape "${SCRIPT_PATH}")"
  escaped_project="$(xml_escape "${PROJECT_DIR}")"
  escaped_out="$(xml_escape "${OUT_LOG}")"
  escaped_err="$(xml_escape "${ERR_LOG}")"

  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>

  <key>ProgramArguments</key>
  <array>
    <string>/bin/zsh</string>
    <string>${escaped_script}</string>
    <string>serve</string>
  </array>

  <key>WorkingDirectory</key>
  <string>${escaped_project}</string>

  <key>RunAtLoad</key>
  <true/>

  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${SERVICE_PATH}</string>
  </dict>

  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>

  <key>StandardOutPath</key>
  <string>${escaped_out}</string>

  <key>StandardErrorPath</key>
  <string>${escaped_err}</string>
</dict>
</plist>
PLIST
}

serve() {
  cd "${PROJECT_DIR}"
  export PATH="${SERVICE_PATH}"
  export PYTHONPATH="${UPSTREAM_DIR}${PYTHONPATH:+:${PYTHONPATH}}"
  export MLX_AUDIO_ADVERTISED_MODELS="${MLX_AUDIO_ADVERTISED_MODELS:-${ADVERTISED_MODELS}}"

  if [[ ! -x "${PYTHON_BIN}" ]]; then
    die "Missing ${PYTHON_BIN}. Run ${SCRIPT_PATH} first to install the server."
  fi

  exec "${PYTHON_BIN}" -m mlx_audio.server \
    --host "${HOST}" \
    --port "${PORT}" \
    --idle-unload-seconds "${IDLE_UNLOAD_SECONDS}"
}

is_loaded() {
  launchctl print "${GUI_DOMAIN}/${LABEL}" >/dev/null 2>&1
}

wait_until_unloaded() {
  local attempt
  for attempt in {1..10}; do
    is_loaded || return 0
    sleep 1
  done
}

write_plist() {
  mkdir -p "${LAUNCH_AGENTS_DIR}" "${LOG_DIR}"

  info "Writing LaunchAgent to ${PLIST_PATH}"
  print_plist > "${PLIST_PATH}"
  plutil -lint "${PLIST_PATH}" >/dev/null
}

stop_launch_agent() {
  if is_loaded; then
    info "Unloading existing LaunchAgent"
    launchctl bootout "${GUI_DOMAIN}/${LABEL}" >/dev/null 2>&1 || \
      launchctl bootout "${GUI_DOMAIN}" "${PLIST_PATH}" >/dev/null 2>&1 || true
    wait_until_unloaded
    return 0
  fi

  if [[ -f "${PLIST_PATH}" ]]; then
    launchctl bootout "${GUI_DOMAIN}" "${PLIST_PATH}" >/dev/null 2>&1 || true
  fi
}

load_launch_agent() {
  info "Loading LaunchAgent"
  launchctl bootstrap "${GUI_DOMAIN}" "${PLIST_PATH}" 2>/dev/null || true
  launchctl enable "${GUI_DOMAIN}/${LABEL}"
}

start_launch_agent() {
  if ! is_loaded; then
    [[ -f "${PLIST_PATH}" ]] || write_plist
    load_launch_agent
  fi

  info "Starting LaunchAgent"
  launchctl kickstart -k "${GUI_DOMAIN}/${LABEL}"
}

install_launch_agent() {
  require_macos
  write_plist
  stop_launch_agent
  load_launch_agent
  start_launch_agent
}

status_launch_agent() {
  require_macos
  if is_loaded; then
    launchctl print "${GUI_DOMAIN}/${LABEL}"
    return 0
  fi

  printf "LaunchAgent is not loaded: %s\n" "${GUI_DOMAIN}/${LABEL}" >&2
  return 1
}

wait_for_server() {
  info "Waiting for ${SERVER_URL}"

  local attempt response
  for attempt in {1..30}; do
    response="$(curl -fsS --max-time 2 "${SERVER_URL}/" 2>/dev/null || true)"
    if [[ -n "${response}" ]]; then
      info "Server responded: ${response}"
      return 0
    fi
    sleep 1
  done

  printf "Warning: Server did not respond at %s within 30 seconds.\n" "${SERVER_URL}" >&2
  printf "Check logs:\n  %s\n  %s\n" "${OUT_LOG}" "${ERR_LOG}" >&2
  return 1
}

verify_tts_generation() {
  info "Testing TTS endpoint with a sample request"
  mkdir -p "${LOG_DIR}"

  local headers_path payload
  headers_path="$(mktemp "${TMPDIR:-/tmp}/nuvoread-tts-headers.XXXXXX")"
  payload="$("${PYTHON_BIN}" - "${DEFAULT_TTS_MODEL}" "${DEFAULT_TTS_VOICE}" <<'PY'
import json
import sys

print(
    json.dumps(
        {
            "model": sys.argv[1],
            "input": "Nuvoread speech server sample request.",
            "voice": sys.argv[2],
            "response_format": "wav",
            "speed": 1.0,
            "stream": False,
        }
    )
)
PY
)"

  if ! curl -fsS \
    --max-time "${TTS_SMOKE_TIMEOUT}" \
    -D "${headers_path}" \
    -H "Content-Type: application/json" \
    -X POST "${SERVER_URL}/v1/audio/speech" \
    -d "${payload}" \
    --output "${TTS_SMOKE_AUDIO}"; then
    rm -f "${headers_path}"
    die "TTS smoke test failed. Check logs: ${OUT_LOG} and ${ERR_LOG}"
  fi

  if ! grep -qi "^Content-Type: audio/wav" "${headers_path}"; then
    rm -f "${headers_path}"
    die "TTS smoke test returned an unexpected content type. Output: ${TTS_SMOKE_AUDIO}"
  fi

  rm -f "${headers_path}"

  "${PYTHON_BIN}" - "${TTS_SMOKE_AUDIO}" <<'PY'
import sys
import wave
from pathlib import Path

audio_path = Path(sys.argv[1])
if audio_path.stat().st_size <= 44:
    raise SystemExit(f"Generated audio is too small: {audio_path}")

with wave.open(str(audio_path), "rb") as wav:
    frames = wav.getnframes()
    sample_rate = wav.getframerate()

if frames <= 0 or sample_rate <= 0:
    raise SystemExit(f"Generated audio is invalid: {audio_path}")
PY

  info "TTS smoke-test audio generated: ${TTS_SMOKE_AUDIO}"
}

verify_stt_transcription() {
  info "Testing STT endpoint with a sample request"
  mkdir -p "${LOG_DIR}"

  [[ -s "${TTS_SMOKE_AUDIO}" ]] || die "Missing TTS smoke-test audio for STT sample request: ${TTS_SMOKE_AUDIO}"

  local headers_path
  headers_path="$(mktemp "${TMPDIR:-/tmp}/nuvoread-stt-headers.XXXXXX")"

  if ! curl -fsS \
    --max-time "${STT_SMOKE_TIMEOUT}" \
    -D "${headers_path}" \
    -X POST "${SERVER_URL}/v1/audio/transcriptions" \
    -F "file=@${TTS_SMOKE_AUDIO};type=audio/wav" \
    -F "model=${DEFAULT_STT_MODEL}" \
    -F "response_format=json" \
    --output "${STT_SMOKE_TRANSCRIPT}"; then
    rm -f "${headers_path}"
    die "STT smoke test failed. Check logs: ${OUT_LOG} and ${ERR_LOG}"
  fi

  if ! grep -qi "^Content-Type: application/json" "${headers_path}"; then
    rm -f "${headers_path}"
    die "STT smoke test returned an unexpected content type. Output: ${STT_SMOKE_TRANSCRIPT}"
  fi

  rm -f "${headers_path}"

  "${PYTHON_BIN}" - "${STT_SMOKE_TRANSCRIPT}" <<'PY'
import json
import sys
from pathlib import Path

transcript_path = Path(sys.argv[1])
if transcript_path.stat().st_size == 0:
    raise SystemExit(f"Generated transcript is empty: {transcript_path}")

with transcript_path.open("r", encoding="utf-8") as f:
    data = json.load(f)

text = data.get("text")
if not isinstance(text, str) or not text.strip():
    raise SystemExit(f"Generated transcript has no text: {transcript_path}")
PY

  info "STT smoke-test transcript generated: ${STT_SMOKE_TRANSCRIPT}"
}

verify_speech_endpoints() {
  verify_tts_generation
  verify_stt_transcription
}

print_summary() {
  cat <<SUMMARY

Nuvoread server setup complete.

Server URL:
  ${SERVER_URL}

LaunchAgent:
  ${PLIST_PATH}

Logs:
  ${OUT_LOG}
  ${ERR_LOG}

TTS smoke-test audio:
  ${TTS_SMOKE_AUDIO}

STT smoke-test transcript:
  ${STT_SMOKE_TRANSCRIPT}

Useful commands:
  ${SCRIPT_PATH} status
  ${SCRIPT_PATH} restart
  curl ${SERVER_URL}/

SUMMARY
}

run_install() {
  require_macos
  require_python
  install_kokoro_system_deps
  install_ffmpeg_system_deps
  install_python_deps
  verify_kokoro_deps
  verify_ffmpeg_deps
  download_default_model
  install_launch_agent
  wait_for_server
  verify_speech_endpoints
  print_summary
}

start_or_install() {
  require_macos

  if server_responds; then
    info "Server is already responding at ${SERVER_URL}"
    verify_speech_endpoints
    return 0
  fi

  ensure_upstream_source

  if server_is_installed; then
    info "Installed MLX Audio server found. Starting LaunchAgent."
    install_launch_agent
    if wait_for_server; then
      verify_speech_endpoints
      return 0
    fi

    info "Installed server did not respond after start. Reinstalling dependencies."
  else
    info "MLX Audio server is not installed. Installing dependencies and LaunchAgent."
  fi

  run_install
}

restart_server() {
  require_macos
  stop_launch_agent
  start_or_install
}

print_help() {
  cat <<HELP
Usage:
  ${SCRIPT_NAME}             Start the MLX Audio server; install and add the LaunchAgent if needed.
  ${SCRIPT_NAME} start       Same as the default command.
  ${SCRIPT_NAME} install     Install dependencies, add the LaunchAgent, start, and smoke-test TTS/STT.
  ${SCRIPT_NAME} stop        Stop and unload the LaunchAgent.
  ${SCRIPT_NAME} restart     Stop, then start or install as needed.
  ${SCRIPT_NAME} status      Print launchctl status for the LaunchAgent.
  ${SCRIPT_NAME} wait        Wait for the HTTP server to respond.
  ${SCRIPT_NAME} print-plist Print the LaunchAgent plist to stdout.
  ${SCRIPT_NAME} serve       Run the server process. Intended for LaunchAgent use.
HELP
}

main() {
  case "${1:-}" in
    ""|start)
      start_or_install
      ;;
    install)
      run_install
      ;;
    stop)
      require_macos
      stop_launch_agent
      ;;
    restart)
      restart_server
      ;;
    status)
      status_launch_agent
      ;;
    wait)
      wait_for_server
      ;;
    print-plist|--print-plist)
      print_plist
      ;;
    serve|--serve)
      serve
      ;;
    -h|--help)
      print_help
      ;;
    *)
      die "Unknown command: $1"
      ;;
  esac
}

main "$@"

#!/usr/bin/env bash
#
# Run the OCSF schema server directly on macOS (no Docker).
#
# REQUIRED: a local clone of https://github.com/ocsf/ocsf-schema, passed with
# --schema-repo. This script does not clone it for you; check out the branch or tag
# you want to serve before running.
#
# What it does (each step is skipped if already done):
#   1. Installs Elixir/Erlang via Homebrew (or uses what is on PATH / asdf / mise).
#   2. Installs the ocsf-schema-compiler into a Python venv.
#   3. Compiles your ocsf-schema clone in browser mode.
#   4. Fetches Elixir deps, compiles, and starts the server.
#
# Usage:
#   scripts/run-local.sh --schema-repo PATH [--recompile] [--no-install] [--help]
#
# Options:
#   --schema-repo PATH   (required) local clone of ocsf/ocsf-schema
#   --recompile          recompile the schema even if a compiled file already exists
#   --no-install         never install Elixir; fail if it is missing
#
# Environment overrides:
#   OCSF_WORKDIR   venv and compiled schemas live here  (default: ~/ocsf-compiled-schemas)
#   HTTP_PORT      port to listen on                    (default: 8080)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCHEMA_REPO=""
WORKDIR="${OCSF_WORKDIR:-$HOME/ocsf-compiled-schemas}"
HTTP_PORT="${HTTP_PORT:-8080}"
RECOMPILE=0
NO_INSTALL=0

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --schema-repo)   [ $# -ge 2 ] || die "--schema-repo needs a path"; SCHEMA_REPO="$2"; shift ;;
    --schema-repo=*) SCHEMA_REPO="${1#*=}" ;;
    --recompile)     RECOMPILE=1 ;;
    --no-install)    NO_INSTALL=1 ;;
    -h|--help)       sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

[ -n "$SCHEMA_REPO" ] || die "--schema-repo PATH is required (a local clone of ocsf/ocsf-schema). See --help."
SCHEMA_REPO="${SCHEMA_REPO/#\~/$HOME}"
[ -d "$SCHEMA_REPO" ] || die "schema repo not found: $SCHEMA_REPO"
SCHEMA_REPO="$(cd "$SCHEMA_REPO" && pwd)"
[ -f "$SCHEMA_REPO/version.json" ] && [ -f "$SCHEMA_REPO/dictionary.json" ] \
  || die "$SCHEMA_REPO does not look like an ocsf-schema clone (missing version.json/dictionary.json)"

# --- 1. Elixir / Erlang ------------------------------------------------------
# mise/asdf users: .tool-versions in the repo pins the exact versions.
ensure_elixir() {
  if command -v mix >/dev/null 2>&1 && command -v erl >/dev/null 2>&1; then
    return
  fi
  if command -v mise >/dev/null 2>&1; then
    log "Installing Elixir/Erlang with mise (from .tool-versions)"
    (cd "$REPO_ROOT" && mise install && eval "$(mise env -s bash)")
  elif command -v asdf >/dev/null 2>&1; then
    log "Installing Elixir/Erlang with asdf (from .tool-versions)"
    (cd "$REPO_ROOT" && asdf plugin add erlang || true; asdf plugin add elixir || true; asdf install)
  else
    [ "$NO_INSTALL" -eq 0 ] || die "Elixir not found and --no-install was given"
    command -v brew >/dev/null 2>&1 || die "Homebrew not found. Install it from https://brew.sh or install Elixir yourself."
    log "Installing Elixir (and Erlang) with Homebrew"
    brew install elixir
  fi
  command -v mix >/dev/null 2>&1 || die "mix still not on PATH; open a new shell and retry"
}

# --- 2/3. Compile the OCSF schema --------------------------------------------
ensure_schema() {
  command -v python3 >/dev/null 2>&1 || die "python3 (3.14+ recommended) is required"

  mkdir -p "$WORKDIR"
  local ref
  ref="$(git -C "$SCHEMA_REPO" describe --tags --always 2>/dev/null || echo unknown)"
  SCHEMA_FILE="$WORKDIR/ocsf-schema-$ref-browser.json"

  if [ -f "$SCHEMA_FILE" ] && [ "$RECOMPILE" -eq 0 ]; then
    log "Using existing compiled schema: $SCHEMA_FILE (use --recompile to rebuild)"
    return
  fi

  if [ ! -x "$WORKDIR/.venv/bin/ocsf-schema-compiler" ]; then
    log "Installing ocsf-schema-compiler into $WORKDIR/.venv"
    python3 -m venv "$WORKDIR/.venv"
    "$WORKDIR/.venv/bin/pip" install --quiet --upgrade pip ocsf-schema-compiler
  fi

  log "Compiling $SCHEMA_REPO (browser mode) -> $SCHEMA_FILE"
  "$WORKDIR/.venv/bin/ocsf-schema-compiler" "$SCHEMA_REPO" -b > "$SCHEMA_FILE.tmp"
  mv "$SCHEMA_FILE.tmp" "$SCHEMA_FILE"
}

# --- 4. Build and run ---------------------------------------------------------
main() {
  ensure_elixir
  log "Using $(elixir --version | tail -n1)"

  ensure_schema

  cd "$REPO_ROOT"
  log "Fetching Elixir dependencies"
  mix local.hex --force --if-missing >/dev/null
  mix local.rebar --force --if-missing >/dev/null
  mix deps.get

  log "Starting server on http://localhost:$HTTP_PORT  (Ctrl-C twice to stop)"
  log "Swagger UI: http://localhost:$HTTP_PORT/doc/index.html"
  SCHEMA_FILE="$SCHEMA_FILE" HTTP_PORT="$HTTP_PORT" exec mix phx.server
}

main

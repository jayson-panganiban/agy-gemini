#!/bin/bash
set -euo pipefail
shopt -s nullglob

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -z "${GEMINI_SKILLS_DIRS:-}" ]]; then
  skills_dirs=""
  for d in "$HOME"/.gemini/config/plugins/*/skills "$HOME/.agents/skills" "$HOME/.gemini/skills"; do
    if [[ -d "$d" ]]; then
      skills_dirs="${skills_dirs:+${skills_dirs}:}${d}"
    fi
  done
  if [[ -n "$skills_dirs" ]]; then
    export GEMINI_SKILLS_DIRS="$skills_dirs"
  fi
fi

exec "$REPO_DIR/build/agy-gemini" context-mcp "$@"

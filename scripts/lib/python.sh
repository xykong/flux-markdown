#!/usr/bin/env bash
# Unified Python 3.14 resolver for FluxMarkdown engineering scripts.
# Maintainer policy (2026-12-30): always use uv-managed Python 3.14; never fall back to system Python 3.9.
# Intended to be sourced by repo scripts (`source scripts/lib/python.sh`) or executed directly to print the path.

_flux_resolve_python_314() {
  if [ -n "${FLUX_PYTHON:-}" ] && [ -x "${FLUX_PYTHON}" ]; then
    local existing_ver
    existing_ver="$("${FLUX_PYTHON}" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
    if [ "$existing_ver" = "3.14" ]; then
      printf '%s\n' "${FLUX_PYTHON}"
      return 0
    fi
  fi

  if ! command -v uv >/dev/null 2>&1; then
    echo "error: uv is required to resolve unified Python 3.14 (install via 'brew install uv' or https://docs.astral.sh/uv/)" >&2
    return 1
  fi

  local py_bin
  py_bin="$(uv python find --managed-python 3.14 2>/dev/null || uv python find 3.14 2>/dev/null || true)"
  if [ -z "$py_bin" ] || [ ! -x "$py_bin" ]; then
    echo "error: Python 3.14 is not installed for uv; run 'uv python install --managed-python 3.14'" >&2
    return 1
  fi

  local py_ver
  py_ver="$("$py_bin" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  if [ "$py_ver" != "3.14" ]; then
    echo "error: expected uv-managed Python 3.14, got '${py_ver:-unknown}' at $py_bin" >&2
    return 1
  fi

  printf '%s\n' "$py_bin"
}

flux_python() {
  local py_bin
  py_bin="$(_flux_resolve_python_314)" || return 1
  PYTHONDONTWRITEBYTECODE=1 "$py_bin" -B "$@"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
  if [ "$#" -gt 0 ]; then
    flux_python "$@"
  else
    _flux_resolve_python_314
  fi
else
  FLUX_PYTHON="$(_flux_resolve_python_314)" || return 1
  export FLUX_PYTHON
fi

#!/usr/bin/env bash
set -Eeuo pipefail

source "$(dirname "${0}")/lib/common.sh"

# Mirror the Obsidian vault onto the hermes PVC so the in-cluster agents
# (hermes at /opt/data/notes, opencode via its own read-only mount) can read
# the notes as reference material. The desktop copy is the source of truth.
#
# One-way and atomic: the tree is built as <dir>.new inside the pod, then
# swapped for <dir>. A failed or interrupted run leaves the previous copy in
# place, so the agent never sees a half-written vault. Deletions propagate,
# which is why this does a full re-copy (the vault is ~0.5 MB) instead of a
# diff. Files land owned by the instance's uid 10000, not root.
#
# Usage: scripts/hermes-notes-push.sh [--dry-run]
#
# NOT synced: .obsidian/workspace.json (per-window UI state, churns constantly),
# .trash, .git, .DS_Store. Agent-side edits to the notes are overwritten by the
# next run - promote anything worth keeping into the vault on this desktop.

NAMESPACE="${HERMES_NAMESPACE:-hermes}"
POD="${HERMES_POD:-hermes}"
CONTAINER="${HERMES_CONTAINER:-hermes}"
SRC="${OBSIDIAN_VAULT:-${HOME}/Documents/obsidian/mynotes}"
REMOTE_DIR="${HERMES_NOTES_DIR:-/opt/data/notes}"
LOCK_FILE="/tmp/hermes-notes-push.lock"

DRY_RUN=0
case "${1:-}" in
    --dry-run) DRY_RUN=1 ;;
    "") ;;
    *) log error "unknown argument" "arg=${1:-}" "usage=--dry-run"; exit 1 ;;
esac

check_cli kubectl

[ -d "${SRC}" ] || { log error "vault not found" "src=${SRC}"; exit 1; }

log info "waiting for pod" "pod=${POD}" "namespace=${NAMESPACE}"
phase="$(kubectl -n "${NAMESPACE}" get pod "${POD}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
[ "${phase}" = "Running" ] || { log error "pod is not Ready; refusing to push over an unmounted PVC" "pod=${POD}" "phase=${phase:-unknown}"; exit 1; }

exec 9>"${LOCK_FILE}"
flock -n 9 || { log error "another notes push is running" "lock=${LOCK_FILE}"; exit 1; }

local_count="$(find "${SRC}" -type f \
    ! -path '*/.obsidian/workspace.json' ! -path '*/.trash/*' \
    ! -path '*/.git/*' ! -name '.DS_Store' | wc -l)"

if [ "${DRY_RUN}" = 1 ]; then
    log info "would mirror vault" "src=${SRC}" "dest=${NAMESPACE}/${POD}:${REMOTE_DIR}" "files=${local_count}"
    exit 0
fi

log info "mirroring vault" "src=${SRC}" "dest=${NAMESPACE}/${POD}:${REMOTE_DIR}" "files=${local_count}"

tar -cf - -C "${SRC}" \
    --owner=10000 --group=10000 --numeric-owner \
    --exclude='./.obsidian/workspace.json' \
    --exclude='./.trash' \
    --exclude='./.git' \
    --exclude='.DS_Store' \
    . \
    | kubectl -n "${NAMESPACE}" exec -i "${POD}" -c "${CONTAINER}" -- \
        sh -c '
            set -eu
            target="$1"
            new="${target}.new"
            old="${target}.old"
            rm -rf "${new}" "${old}"
            mkdir -p "${new}"
            tar -xf - -C "${new}"
            if [ -d "${target}" ]; then mv "${target}" "${old}"; fi
            mv "${new}" "${target}"
            rm -rf "${old}"
        ' sh "${REMOTE_DIR}"

remote_count="$(kubectl -n "${NAMESPACE}" exec -i "${POD}" -c "${CONTAINER}" -- \
    find "${REMOTE_DIR}" -type f | wc -l)"

log info "notes mirror complete" "local_files=${local_count}" "remote_files=${remote_count}" "dest=${REMOTE_DIR}"

if [ "${local_count}" -ne "${remote_count}" ]; then
    log error "file counts differ after mirror" "local=${local_count}" "remote=${remote_count}"
    exit 1
fi

#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.
#
# The keeper that keeps nothing: every agent runs where it was started, in no place sj knows of. It is
# what sj_load_keeper falls back to when SCRUBJAY_KEEPER names no keeper, so a typo costs the keeper's
# features (attach, reap) and nothing else: pushes, the duplicate guard and `sj ls` go on. Contract:
# bin/keepers/README.md.

sjk_available() { return 1; }
sjk_places() { :; }
sjk_has() { return 1; }
sjk_attached() { echo 0; }
sjk_viewer() { return 1; }
sjk_attach() { echo "scrubjay: no keeper here (SCRUBJAY_KEEPER=$(sj_keeper)): nothing to attach to" >&2; exit 1; }
sjk_attach_hint() { printf 'no keeper on this host'; }
sjk_capture() { :; }
sjk_close() { return 1; }
sjk_strays() { :; }
sjk_inside() { return 1; }
sjk_groups() { :; }
sjk_group_name() { printf '%s' "$1"; }
sjk_start() { return 1; }
sjk_detach_keys() { printf '-'; }
sjk_send() { echo "scrubjay: no keeper here: nothing to send to" >&2; return 3; }
sjk_wait() { return 3; }
sjk_interrupt() { echo "scrubjay: no keeper here: nothing to interrupt" >&2; return 3; }

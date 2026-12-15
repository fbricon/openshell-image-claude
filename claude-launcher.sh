#!/bin/sh
#
# Copyright (C) 2026 Red Hat, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# SPDX-License-Identifier: Apache-2.0
#
# Claude Code launcher.
#
# Claude Code refuses to use an ANTHROPIC_API_KEY that it has not been told to
# trust, so every fresh sandbox stops at a "Detected a custom API key in your
# environment / Do you want to use this API key?" prompt, whose default answer is
# No. Approvals live in Claude Code's global config,
# $CLAUDE_CONFIG_DIR/.claude.json when that variable is set and
# $HOME/.claude.json otherwise, and can only be written from the sandbox.
#
# This launcher pre-approves the OpenShell-managed placeholder in that file and
# leaves ANTHROPIC_API_KEY in the environment, so Claude Code reads the key from
# the variable and sends it as x-api-key only.
#
# It deliberately does not hand the key over through apiKeyHelper: Claude Code
# sends a helper value in both the x-api-key and Authorization headers, and an
# OpenShell provider profile authorizes a credential in a single request
# location. The extra Authorization header is then denied as
# credential_placement_mismatch, and the agent retries forever. See
# https://github.com/openkaiden/kaiden/issues/3415.
#
# Only OpenShell placeholders are approved. A real key supplied by the caller
# keeps Claude Code's normal approval prompt.
#
# The launcher is installed in /usr/local/sbin, which precedes /usr/local/bin in
# PATH, and execs the native binary at /usr/local/bin/claude. That path is what
# OpenShell network policies match (the kernel-resolved /proc/<pid>/exe), so the
# real CLI has to stay there under its own name.
#
# CLAUDE_REAL_EXECUTABLE overrides the wrapped binary. The image tests use it to
# point the launcher at a stub and observe what it forwards.
set -eu

# Claude Code remembers an API key approval by the last 20 characters of the key.
APPROVAL_LENGTH=20

# Replace the config with one that approves the key suffix and no longer rejects
# it, creating it when it is missing and keeping its mode. Returns non-zero when
# it cannot be rewritten.
write_approval() {
    config=$1
    suffix=$2
    [ -f "${config}" ] || printf '{}\n' > "${config}" || return 1
    mode=$(stat -c %a "${config}" 2>/dev/null || printf 600)
    tmp=$(mktemp "${config}.XXXXXX") || return 1
    # -e fails when jq produces no document at all, which is what an empty or
    # whitespace-only config yields: replacing the file then and reporting
    # success would leave the config empty and the key unapproved.
    if jq -e --arg key "${suffix}" '
        .customApiKeyResponses = (.customApiKeyResponses // {})
        | .customApiKeyResponses.approved = (((.customApiKeyResponses.approved // []) | map(select(. != $key))) + [$key])
        | .customApiKeyResponses.rejected = ((.customApiKeyResponses.rejected // []) | map(select(. != $key)))
      ' "${config}" > "${tmp}" && chmod "${mode}" "${tmp}" && mv "${tmp}" "${config}"; then
        return 0
    fi
    rm -f "${tmp}"
    return 1
}

# Record an approval for the key in the global config Claude Code reads,
# $CLAUDE_CONFIG_DIR/.claude.json or $HOME/.claude.json, and drop any earlier
# rejection of the same key. Creating and rewriting the file both happen while
# holding flock on the config directory, so concurrent launches sharing a config
# keep each other's approvals; the kernel drops the lock when a launch dies, so
# there is no lock file to create and nothing to recover. A missing jq or an
# unreadable file is not fatal: the CLI then falls back to asking for approval.
approve_placeholder() {
    key=$1
    config_dir="${CLAUDE_CONFIG_DIR:-${HOME:-}}"
    [ -n "${config_dir}" ] || return 0
    # Write through a symlink to the file it names: replacing the link would drop
    # its target, and stat would report the link's mode instead of the file's.
    config=$(readlink -f "${config_dir}/.claude.json" 2>/dev/null) || return 0
    suffix=$(printf %s "${key}" | tail -c "${APPROVAL_LENGTH}")
    # A subshell holds the lock, so the CLI this launcher execs inherits neither
    # the descriptor nor the lock. The lock is the directory the config really
    # lives in, so launches that reach it through a symlink or another path share
    # it.
    if ( flock -w 5 9 && write_approval "${config}" "${suffix}" ) 9<"$(dirname "${config}")"; then
        return 0
    fi
    printf 'claude-launcher: could not pre-approve ANTHROPIC_API_KEY in %s\n' "${config}" >&2
}

# An explicit gateway token wins over the API key inside Claude Code; drop the
# key so the CLI does not report an auth conflict.
if [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ]; then
    unset ANTHROPIC_API_KEY
elif [ -n "${ANTHROPIC_API_KEY:-}" ]; then
    case "${ANTHROPIC_API_KEY}" in
        openshell:resolve:*) approve_placeholder "${ANTHROPIC_API_KEY}" || true ;;
    esac
fi

exec "${CLAUDE_REAL_EXECUTABLE:-/usr/local/bin/claude}" "$@"

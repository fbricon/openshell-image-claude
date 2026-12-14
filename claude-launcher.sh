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
# No. Approvals live in $HOME/.claude.json and can only be written from the
# sandbox.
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

# Record an approval for the key in ~/.claude.json, dropping any earlier
# rejection of the same key. The file is replaced atomically so a concurrent
# session never reads a partial document. A missing jq or an unreadable file is
# not fatal: the CLI then falls back to asking for approval.
approve_placeholder() {
    key=$1
    [ -n "${HOME:-}" ] || return 0
    config="${HOME}/.claude.json"
    suffix=$(printf %s "${key}" | tail -c "${APPROVAL_LENGTH}")
    [ -f "${config}" ] || printf '{}\n' > "${config}" || return 0
    mode=$(stat -c %a "${config}" 2>/dev/null || printf 600)
    tmp=$(mktemp "${config}.XXXXXX") || return 0
    if jq --arg key "${suffix}" '
        .customApiKeyResponses = (.customApiKeyResponses // {})
        | .customApiKeyResponses.approved = (((.customApiKeyResponses.approved // []) | map(select(. != $key))) + [$key])
        | .customApiKeyResponses.rejected = ((.customApiKeyResponses.rejected // []) | map(select(. != $key)))
      ' "${config}" > "${tmp}" && chmod "${mode}" "${tmp}" && mv "${tmp}" "${config}"; then
        return 0
    fi
    rm -f "${tmp}"
    printf 'claude-launcher: could not pre-approve ANTHROPIC_API_KEY in %s\n' "${config}" >&2
    return 0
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

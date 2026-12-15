#!/usr/bin/env bash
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

# Smoke test of the built image, run by the shared oci-image workflow once per platform.
# IMAGE and PLATFORM are provided by the workflow.
set -euo pipefail

expected=$(sed -n 's/^ARG CLAUDE_CODE_VERSION=//p' Containerfile)
version=$(podman run --rm --platform "${PLATFORM}" "${IMAGE}" claude --version)
echo "claude --version: ${version}"
[[ "${version}" == "${expected} (Claude Code)" ]] || { echo "::error::expected ${expected}, got ${version}"; exit 1; }

# OpenShell network policies match the kernel-resolved /proc/<pid>/exe against
# `binaries`, usually /usr/local/bin/claude or a **/claude glob. So the launcher
# must shadow the native binary from an earlier PATH entry, and the binary that
# ends up connecting must still be /usr/local/bin/claude.
layout=$(podman run --rm --platform "${PLATFORM}" "${IMAGE}" /bin/sh -c '
  echo "cmd=$(command -v claude)"
  echo "native=$(readlink -f /usr/local/bin/claude)"
  if [ -e /usr/local/libexec/claude ] || [ -e /usr/local/bin/claude-real ]; then
    echo renamed=yes
  else
    echo renamed=no
  fi')
grep -qx 'cmd=/usr/local/sbin/claude' <<< "${layout}" \
  || { echo "::error::a bare claude does not reach the launcher: ${layout}"; exit 1; }
grep -qx 'native=/usr/local/bin/claude' <<< "${layout}" \
  || { echo "::error::the native CLI is not at /usr/local/bin/claude: ${layout}"; exit 1; }
grep -qx 'renamed=no' <<< "${layout}" \
  || { echo "::error::the image still carries a renamed claude binary: ${layout}"; exit 1; }

# Claude Code prompts on first use for an ANTHROPIC_API_KEY it has not been told
# to trust, and the default answer is No. The launcher pre-approves the
# OpenShell-managed placeholder in Claude Code's global config
# ($CLAUDE_CONFIG_DIR/.claude.json or ~/.claude.json), which Claude Code matches
# by the last 20 characters of the key, and leaves the key in the environment so
# the CLI sends it as x-api-key only. It must not use apiKeyHelper: Claude Code
# sends a helper value in both the x-api-key and Authorization headers, and
# OpenShell denies the Authorization copy as credential_placement_mismatch
# (kaiden#3415).
key='openshell:resolve:env:v123456789012345678_ANTHROPIC_API_KEY'
suffix="${key: -20}"

# Run the launcher with the wrapped binary replaced by a stub that prints the
# arguments it receives, the environment it inherits, and the approval it wrote,
# so a test can see what the CLI would get. Arguments before "--" are podman -e
# assignments, after it are passed to claude. The stub runs inside the image, so
# it uses the image's jq.
launcher_dump() {
  local envs=()
  while [[ "$1" != "--" ]]; do envs+=(-e "$1"); shift; done
  shift
  podman run --rm --platform "${PLATFORM}" "${envs[@]}" \
    -e CLAUDE_REAL_EXECUTABLE=/tmp/stub "${IMAGE}" /bin/sh -c '
      cat > /tmp/stub <<"STUB"
#!/bin/sh
echo "argv:$*"
env
config="${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json"
if [ -f "$config" ]; then
  echo "approved:$(jq -c ".customApiKeyResponses.approved // []" "$config")"
  echo "rejected:$(jq -c ".customApiKeyResponses.rejected // []" "$config")"
fi
STUB
      chmod +x /tmp/stub
      claude "$@"' sh "$@"
}

# The placeholder is approved in place and stays in ANTHROPIC_API_KEY: no extra
# arguments, no helper, no CLAUDE_API_KEY.
dump=$(launcher_dump ANTHROPIC_API_KEY="${key}" -- --dangerously-skip-permissions)
grep -Fqx 'argv:--dangerously-skip-permissions' <<< "${dump}" \
  || { echo "::error::launcher changed the arguments: $(grep '^argv:' <<< "${dump}")"; exit 1; }
grep -qx "ANTHROPIC_API_KEY=${key}" <<< "${dump}" \
  || { echo "::error::launcher dropped ANTHROPIC_API_KEY from the environment"; exit 1; }
grep -Fqx "approved:[\"${suffix}\"]" <<< "${dump}" \
  || { echo "::error::launcher did not pre-approve the key: $(grep -E '^(approved|rejected):' <<< "${dump}")"; exit 1; }
grep -Fqx 'rejected:[]' <<< "${dump}" \
  || { echo "::error::launcher left the key rejected: $(grep '^rejected:' <<< "${dump}")"; exit 1; }
if grep -q '^CLAUDE_API_KEY=' <<< "${dump}"; then
  echo "::error::launcher moved the key to CLAUDE_API_KEY"
  exit 1
fi

# Only .claude.json is written: the launcher leaves user settings alone.
written=$(podman run --rm --platform "${PLATFORM}" \
  -e ANTHROPIC_API_KEY="${key}" \
  -e CLAUDE_REAL_EXECUTABLE=/usr/bin/true \
  "${IMAGE}" /bin/sh -c '
    claude
    [ -f "$HOME/.claude.json" ] && echo claude.json
    if [ -e "$HOME/.claude.json.lock" ]; then echo claude.json.lock; fi
    if [ -e "$HOME/.claude/settings.json" ]; then echo settings.json; fi')
[[ "${written}" == "claude.json" ]] \
  || { echo "::error::launcher wrote '${written}', expected only claude.json"; exit 1; }

# The real CLI has to accept the key and the approved config the launcher leaves.
version=$(podman run --rm --platform "${PLATFORM}" \
  -e ANTHROPIC_API_KEY="${key}" \
  "${IMAGE}" claude --version)
[[ "${version}" == "${expected} (Claude Code)" ]] \
  || { echo "::error::claude --version through the launcher: ${version}"; exit 1; }

# Two launches keep a single approval entry, and an earlier rejection of the
# key is cleared while approvals for other keys stay.
config=$(podman run --rm --platform "${PLATFORM}" \
  -e ANTHROPIC_API_KEY="${key}" \
  -e SUFFIX="${suffix}" \
  -e CLAUDE_REAL_EXECUTABLE=/usr/bin/true \
  "${IMAGE}" /bin/sh -c '
    printf "{\"customApiKeyResponses\":{\"approved\":[\"other-key\"],\"rejected\":[\"%s\"]}}\n" "${SUFFIX}" > "$HOME/.claude.json"
    claude
    claude
    jq -c . "$HOME/.claude.json"')
expected_config="{\"customApiKeyResponses\":{\"approved\":[\"other-key\",\"${suffix}\"],\"rejected\":[]}}"
[[ "${config}" == "${expected_config}" ]] \
  || { echo "::error::unexpected .claude.json after two launches: ${config}"; exit 1; }

# A real key supplied by the caller keeps Claude Code's approval prompt: the
# launcher only approves OpenShell placeholders.
dump=$(launcher_dump ANTHROPIC_API_KEY=sk-ant-launcher-test -- --version)
grep -qx 'ANTHROPIC_API_KEY=sk-ant-launcher-test' <<< "${dump}" \
  || { echo "::error::launcher dropped a caller-supplied API key"; exit 1; }
if grep -q '^approved:' <<< "${dump}"; then
  echo "::error::launcher pre-approved a caller-supplied API key"
  exit 1
fi

# A launch without a key leaves the CLI exactly as it was called, so an OAuth,
# Vertex or Bedrock session never inherits an approval.
dump=$(launcher_dump -- hello)
grep -Fqx 'argv:hello' <<< "${dump}" \
  || { echo "::error::launcher changed a keyless launch: $(grep '^argv:' <<< "${dump}")"; exit 1; }
if grep -qE '^(ANTHROPIC_API_KEY=|CLAUDE_API_KEY=|approved:)' <<< "${dump}"; then
  echo "::error::launcher touched the environment or config without a key"
  exit 1
fi

# Claude Code reads its global config from $CLAUDE_CONFIG_DIR/.claude.json when
# that variable is set, so the approval must land there and $HOME must stay
# untouched.
custom=$(podman run --rm --platform "${PLATFORM}" \
  -e ANTHROPIC_API_KEY="${key}" \
  -e CLAUDE_REAL_EXECUTABLE=/usr/bin/true \
  "${IMAGE}" /bin/sh -c '
    mkdir -p "$HOME/custom"
    CLAUDE_CONFIG_DIR="$HOME/custom" claude
    jq -c . "$HOME/custom/.claude.json"
    if [ -e "$HOME/.claude.json" ]; then echo home-written; fi')
expected_custom="{\"customApiKeyResponses\":{\"approved\":[\"${suffix}\"],\"rejected\":[]}}"
[[ "${custom}" == "${expected_custom}" ]] \
  || { echo "::error::unexpected CLAUDE_CONFIG_DIR config: ${custom}"; exit 1; }

# A symlinked config keeps its link, and the file it names keeps its mode and
# gets the approval: the launcher must not replace the link with a new file.
symlinked=$(podman run --rm --platform "${PLATFORM}" \
  -e ANTHROPIC_API_KEY="${key}" \
  -e CLAUDE_REAL_EXECUTABLE=/usr/bin/true \
  "${IMAGE}" /bin/sh -c '
    mkdir -p "$HOME/linked"
    printf "{}\n" > "$HOME/linked/config.json"
    chmod 600 "$HOME/linked/config.json"
    ln -s config.json "$HOME/linked/.claude.json"
    CLAUDE_CONFIG_DIR="$HOME/linked" claude
    echo "link=$(readlink "$HOME/linked/.claude.json")"
    echo "mode=$(stat -c %a "$HOME/linked/config.json")"
    echo "approved:$(jq -c ".customApiKeyResponses.approved" "$HOME/linked/config.json")"')
grep -qx 'link=config.json' <<< "${symlinked}" \
  || { echo "::error::launcher replaced the config symlink: ${symlinked}"; exit 1; }
grep -qx 'mode=600' <<< "${symlinked}" \
  || { echo "::error::launcher changed the config mode: ${symlinked}"; exit 1; }
grep -Fqx "approved:[\"${suffix}\"]" <<< "${symlinked}" \
  || { echo "::error::launcher did not approve through the symlink: ${symlinked}"; exit 1; }

# Concurrent launches serialize the read-modify-write, so none of the approvals
# is dropped, including launches that reach the same config through a symlink:
# the lock is the directory the resolved config lives in.
concurrent=$(podman run --rm --platform "${PLATFORM}" \
  -e CLAUDE_REAL_EXECUTABLE=/usr/bin/true \
  "${IMAGE}" /bin/sh -c '
    mkdir -p "$HOME/real"
    ln -s real "$HOME/link"
    i=0
    while [ "${i}" -lt 6 ]; do
      dir="$HOME/real"
      [ $((i % 2)) -eq 0 ] || dir="$HOME/link"
      ( CLAUDE_CONFIG_DIR="${dir}" ANTHROPIC_API_KEY="openshell:resolve:env:sharedsecret${i}" claude ) &
      i=$((i+1))
    done
    wait
    jq -c ".customApiKeyResponses.approved | length" "$HOME/real/.claude.json"')
[[ "${concurrent}" == "6" ]] \
  || { echo "::error::concurrent launches kept ${concurrent} of 6 approvals"; exit 1; }

# An empty config yields no document from jq: the launcher must warn and leave
# the file alone rather than replace it with empty output.
empty=$(podman run --rm --platform "${PLATFORM}" \
  -e ANTHROPIC_API_KEY="${key}" \
  -e CLAUDE_REAL_EXECUTABLE=/usr/bin/true \
  "${IMAGE}" /bin/sh -c '
    : > "$HOME/.claude.json"
    claude 2>&1 >/dev/null
    echo "size=$(wc -c < "$HOME/.claude.json")"')
grep -q 'could not pre-approve' <<< "${empty}" \
  || { echo "::error::launcher did not warn about an empty config: ${empty}"; exit 1; }
grep -qx 'size=0' <<< "${empty}" \
  || { echo "::error::launcher replaced an empty config: ${empty}"; exit 1; }

# A caller that brings its own --settings keeps it: the launcher adds no flag of
# its own, and still leaves the key for the CLI to read.
check_caller_settings() {
  local expected="$1"
  shift
  dump=$(launcher_dump ANTHROPIC_API_KEY="${key}" -- "$@" hi)
  [[ "$(grep '^argv:' <<< "${dump}")" == "argv:${expected} hi" ]] \
    || { echo "::error::launcher rewrote the caller settings ${expected}: $(grep '^argv:' <<< "${dump}")"; exit 1; }
  grep -qx "ANTHROPIC_API_KEY=${key}" <<< "${dump}" \
    || { echo "::error::launcher dropped the key next to a caller ${expected}"; exit 1; }
  grep -Fqx "approved:[\"${suffix}\"]" <<< "${dump}" \
    || { echo "::error::launcher skipped the approval next to a caller ${expected}"; exit 1; }
}

check_caller_settings \
  '--settings {"model":"claude-sonnet-4-5"}' \
  --settings '{"model":"claude-sonnet-4-5"}'
check_caller_settings \
  '--settings={"model":"claude-sonnet-4-5"}' \
  '--settings={"model":"claude-sonnet-4-5"}'

# An explicit gateway token still wins over the API key, which the launcher drops
# so Claude Code does not report an auth conflict. The dropped key is not
# approved even when it is an OpenShell placeholder.
dump=$(launcher_dump \
  ANTHROPIC_API_KEY="${key}" \
  ANTHROPIC_AUTH_TOKEN=sk-ant-caller-token \
  ANTHROPIC_BASE_URL=https://gateway.example.com -- hi)
grep -Fqx 'argv:hi' <<< "${dump}" \
  || { echo "::error::launcher changed a launch with an explicit ANTHROPIC_AUTH_TOKEN: $(grep '^argv:' <<< "${dump}")"; exit 1; }
grep -qx 'ANTHROPIC_AUTH_TOKEN=sk-ant-caller-token' <<< "${dump}" \
  || { echo "::error::launcher did not keep the caller ANTHROPIC_AUTH_TOKEN"; exit 1; }
if grep -qE '^(ANTHROPIC_API_KEY=|CLAUDE_API_KEY=|approved:)' <<< "${dump}"; then
  echo "::error::launcher kept an API key next to an explicit ANTHROPIC_AUTH_TOKEN"
  exit 1
fi

# The ACP adapter must spawn the launcher, not the native binary, so ACP
# sessions go through the same key handling.
executable=$(podman run --rm --platform "${PLATFORM}" "${IMAGE}" printenv CLAUDE_CODE_EXECUTABLE)
[[ "${executable}" == "/usr/local/sbin/claude" ]] \
  || { echo "::error::CLAUDE_CODE_EXECUTABLE is ${executable}, expected /usr/local/sbin/claude"; exit 1; }

response=$(echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}' \
  | timeout 120 podman run --rm -i --platform "${PLATFORM}" "${IMAGE}" claude-agent-acp)
echo "ACP response: ${response}"
jq -se 'any(.[]; .id == 1 and .result.protocolVersion == 1)' <<< "${response}" || { echo "::error::invalid ACP initialize response"; exit 1; }

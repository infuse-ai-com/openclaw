#!/usr/bin/env bash
set -euo pipefail

operation="${1:-build}"
[[ "$operation" == build || "$operation" == activation ]]

mkdir -p /work/evidence /work/home /work/cache /work/tmp
/usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/work/home USER=fixture LOGNAME=fixture LC_ALL=C.UTF-8 \
  python3 -I /harness/probe.py > /work/evidence/isolation-probe.json
cp -a --no-preserve=ownership /input/source /work/source
cd /work/source
python3 -I /harness/identity.py /work/source /work/evidence/source-before.json

# This is the complete explicit candidate environment. No host/Actions variables survive.
export HOME=/work/home USER=fixture LOGNAME=fixture PATH=/usr/local/bin:/usr/bin:/bin
export TMPDIR=/work/tmp XDG_CACHE_HOME=/work/cache XDG_CONFIG_HOME=/work/home/.config
export CI=true PNPM_HOME=/opt/pnpm npm_execpath=/opt/pnpm/pnpm npm_node_execpath=/usr/local/bin/node
export npm_config_cache=/work/cache/npm npm_config_store_dir=/work/cache/pnpm
export npm_config_userconfig=/work/home/empty.npmrc npm_config_globalconfig=/work/home/empty-global.npmrc
export npm_config_audit=false npm_config_fund=false npm_config_update_notifier=false
export GIT_CONFIG_GLOBAL=/work/home/empty.gitconfig GIT_CONFIG_SYSTEM=/work/home/empty-system.gitconfig
export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 COREPACK_ENABLE_NETWORK=0
export GOGC=30 GOMEMLIMIT=3GiB
export NODE_OPTIONS=--max-old-space-size=8192 OPENCLAW_TSDOWN_MAX_OLD_SPACE_MB=8192
# Keep candidate-owned package builds below the 11.5-hour trusted host watchdog.
# The outer Actions job retains a further 30 minutes for evidence upload.
export OPENCLAW_DOCKER_PACKAGE_BUILD_TIMEOUT_MS=39600000
# Read only the protected harness binding; never import candidate code for identity.
release_fields="$(python3 -I - <<'PY'
import datetime
import json
import re

with open('/harness/binding.json') as stream:
    binding = json.load(stream)
assert binding['schemaVersion'] == 3
assert binding['harnessProfile'] == 'v2026.12.12'
assert binding['repository'] == 'infuse-ai-com/openclaw'
assert binding['runnerLabel'] == 'blacksmith-8vcpu-ubuntu-2404'
assert isinstance(binding['buildAttempt'], int) and binding['buildAttempt'] >= 1
assert binding['packageManager'] == 'pnpm@12.15.0+sha512.b3951d6d6ff4a9f13dc7cf56cd28d2b8eb37dbcc9c68e52e1e1191873ea9f82a017287ab50baadc5ccc494f036c67c0e47eb13608c2fa36f47711b61ea128e61'
assert binding['compilerGraphs'] == 37
assert binding['hostedCpus'] == 8
assert binding['hostedMemoryGiB'] == 23
with open('/work/source/package.json') as stream:
    package = json.load(stream)
assert package['version'] == binding['version']
assert package['packageManager'] == binding['packageManager']
for key in ('candidateCommit', 'baseCommit'):
    assert isinstance(binding[key], str) and re.fullmatch(r'[0-9a-f]{40}', binding[key])
assert isinstance(binding['version'], str) and re.fullmatch(r'[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}', binding['version'])
timestamp = binding['buildTimestamp']
assert isinstance(timestamp, str) and re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z', timestamp)
datetime.datetime.strptime(timestamp, '%Y-%m-%dT%H:%M:%S.%fZ')
for key in ('candidateCommit', 'baseCommit', 'buildTimestamp', 'version', 'hostedCpus'):
    print(binding[key])
PY
)"
mapfile -t release_values <<< "$release_fields"
(( ${#release_values[@]} == 5 ))
export GIT_COMMIT="${release_values[0]}"
stable_base="${release_values[1]}"
export OPENCLAW_BUILD_TIMESTAMP="${release_values[2]}"
candidate_version="${release_values[3]}"
export GOMAXPROCS="${release_values[4]}"
core_output_name="openclaw-${candidate_version}-${GIT_COMMIT:0:10}.tgz"
touch "$npm_config_userconfig" "$npm_config_globalconfig" "$GIT_CONFIG_GLOBAL" "$GIT_CONFIG_SYSTEM"

failed=0
printf 'step\tcommandExit\tteeExit\tbeforeSnapshot\tafterSnapshot\tresultExit\n' > /work/evidence/steps.tsv
step() {
  local label="$1"
  shift
  local -a statuses
  local command_code tee_code record_code=0 output_code=0 before_code=0 after_code=0 code deadline
  case "$label" in
    install|effective-tool-inventory|activation-install) deadline=30m ;;
    check) deadline=210m ;;
    sdk-api-diff) deadline=90m ;;
    activation-release|activation-pack) deadline=180m ;;
    activation-tests) deadline=45m ;;
    after-tool-call-e2e|full-package|plugin-*) deadline=660m ;;
    *) deadline=30m ;;
  esac
  python3 -I /harness/cgroup-snapshot.py "$label" before || before_code=$?
  printf '[canary-step] start %s deadline=%s\n' "$label" "$deadline"
  # Capture both statuses immediately: tee failures must never turn a failed command green.
  if timeout --signal=TERM --kill-after=30s "$deadline" "$@" 2>&1 | tee --output-error=exit "/work/evidence/${label}.log"; then
    statuses=("${PIPESTATUS[@]}")
  else
    statuses=("${PIPESTATUS[@]}")
  fi
  command_code="${statuses[0]}"
  tee_code="${statuses[1]}"
  python3 -I /harness/cgroup-snapshot.py "$label" after || after_code=$?
  code="$command_code"
  if ((code == 0 && tee_code != 0)); then code="$tee_code"; fi
  if ((code == 0 && before_code != 0)); then code="$before_code"; fi
  if ((code == 0 && after_code != 0)); then code="$after_code"; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$command_code" "$tee_code" "$before_code" "$after_code" "$code" >> /work/evidence/steps.tsv || record_code=$?
  if ((code == 0 && record_code != 0)); then code="$record_code"; fi
  # The host log preserves exit custody even if the evidence disk refuses the TSV write.
  printf '[canary-step] %s command=%s tee=%s before=%s after=%s record=%s result=%s\n' "$label" "$command_code" "$tee_code" "$before_code" "$after_code" "$record_code" "$code" || output_code=$?
  if ((code == 0 && output_code != 0)); then code="$output_code"; fi
  if ((code != 0 || record_code != 0 || output_code != 0)); then failed=1; fi
  return "$code"
}

finalize() {
  local code=0
  python3 -I /harness/identity.py /work/source /work/evidence/source-after.json || code=1
  cat /sys/fs/cgroup/memory.events > /work/evidence/memory.events.txt || code=1
  cat /sys/fs/cgroup/memory.peak > /work/evidence/memory.peak.txt || code=1
  cp /harness/binding.json /work/evidence/candidate-binding.json || code=1
  return "$code"
}

pack_core() {
  local label="$1" directory="$2"
  mkdir -p "$directory" || return
  step "$label" node scripts/package-openclaw-for-docker.mjs \
    --bundle-plugin mattermost --bundle-plugin codex --bundle-plugin acpx --bundle-plugin diagnostics-otel \
    --output-dir "$directory" --output-name "$core_output_name" \
    --pack-json "$directory/pack.json"
}

run_packaged_activation() {
  step activation-channel-config pnpm config:channels:check || return
  step activation-core-config pnpm config:schema:check || return
  step activation-docs-config pnpm config:docs:check || return
  step activation-tests pnpm test --maxWorkers=1 \
    src/plugins/required-conversation-routes.test.ts \
    extensions/mattermost/src/mattermost/draft-stream.test.ts \
    extensions/mattermost/src/mattermost/monitor-ingress.test.ts \
    extensions/mattermost/src/mattermost/monitor.inbound-system-event.test.ts \
    src/agents/tools/message-tool-execution.test.ts \
    src/auto-reply/reply/source-reply-expectation.test.ts \
    src/agents/cli-runner/mcp-grant-context.test.ts \
    extensions/mattermost/src/channel.test.ts || return
  # The host checked the Actions context. Keep upstream size warnings visible
  # without copying credentials, event data or runner paths into the container.
  step activation-release env GITHUB_ACTIONS=true pnpm release:check || return
  pack_core activation-pack /work/activation-package || return
  check_packed_cli "/work/activation-package/$core_output_name"
}

# The early CLI gate and the final build install their own archive. Gateway
# readiness and plugin services are exercised separately in the runtime lanes.
check_packed_cli() {
  local archive="$1"
  sha256sum "$archive" > /work/evidence/activation-archive.sha256.txt || return
  step activation-install npm install --prefix /work/activation-consumer \
    --no-audit --no-fund --omit=dev "$archive" || return
  mkdir -p /work/activation-state || return
  cat > /work/activation-state/openclaw.json <<'JSON' || return
{
  "plugins": {
    "allow": ["codex", "mattermost", "acpx", "diagnostics-otel"],
    "entries": {
      "codex": {
        "enabled": true,
        "config": {
          "discovery": {"enabled": false},
          "sessionCatalog": {"enabled": false},
          "supervision": {"enabled": false},
          "computerUse": {"enabled": false}
        }
      },
      "mattermost": {"enabled": true},
      "acpx": {"enabled": true},
      "diagnostics-otel": {"enabled": true}
    }
  },
  "diagnostics": {"enabled": true, "otel": {"enabled": false, "captureContent": false}},
  "messages": {"inbound": {"byChannel": {"mattermost": 1500}}},
  "surfaces": {"mattermost": {"replyCompletion": {"group": "message-or-reaction"}}},
  "channels": {
    "mattermost": {
      "replyToMode": "all",
      "textChunkLimit": 12000,
      "actions": {"reactions": true},
      "streaming": {
        "mode": "progress",
        "progress": {
          "label": "Thinking… please wait",
          "finalDelivery": "separate",
          "toolProgress": true,
          "commandText": "raw",
          "maxLines": 8,
          "maxLineChars": 120
        }
      },
      "chatmode": "oncall"
    }
  }
}
JSON
  local cli=/work/activation-consumer/node_modules/.bin/openclaw
  step activation-cli env OPENCLAW_NO_ONBOARD=1 OPENCLAW_SUPPRESS_NOTES=1 \
    OPENCLAW_STATE_DIR=/work/activation-state OPENCLAW_CONFIG_PATH=/work/activation-state/openclaw.json \
    /bin/bash -euo pipefail -c '
      cli="$1"
      version="$2"
      "$cli" config validate --json
      "$cli" config get channels.mattermost.streaming.mode --json > /work/activation-state/mode.json
      "$cli" config get channels.mattermost.streaming.progress.finalDelivery --json > /work/activation-state/progress.json
      "$cli" config get surfaces.mattermost.replyCompletion.group --json > /work/activation-state/reaction.json
      for plugin in mattermost codex acpx diagnostics-otel; do
        "$cli" plugins inspect "$plugin" --runtime --json > "/work/activation-state/$plugin.json"
      done
      python3 -I - "$version" <<PY
import json
import pathlib
import sys

root = pathlib.Path("/work/activation-state")
assert json.loads((root / "mode.json").read_text()) == "progress"
assert json.loads((root / "progress.json").read_text()) == "separate"
assert json.loads((root / "reaction.json").read_text()) == "message-or-reaction"
for name in ("mattermost", "codex", "acpx", "diagnostics-otel"):
    receipt = json.loads((root / f"{name}.json").read_text())
    plugin = receipt["plugin"]
    assert plugin["status"] == "loaded" and plugin["origin"] == "bundled", name
    assert plugin["version"] == sys.argv[1] and receipt.get("install") is None, name
    assert plugin["source"].startswith(
        f"/work/activation-consumer/node_modules/openclaw/dist/extensions/{name}/"
    ), name
    print(f"{name}: loaded from the exact bundled archive")
PY
    ' bash "$cli" "$candidate_version"
}

# Frozen pnpm policy owns approved lifecycle execution; do not skip scripts or DTS.
if ! step install pnpm install --frozen-lockfile; then
  finalize || true
  exit 1
fi
python3 -I /harness/identity.py /work/source /work/evidence/source-after-install.json
if [[ "$operation" == activation ]]; then
  run_packaged_activation || failed=1
  finalize || failed=1
  exit "$failed"
fi
if ! step effective-tool-inventory node scripts/run-vitest.mjs run --maxWorkers 1 \
    src/agents/tools-effective-inventory.policy.test.ts \
    src/agents/tools-effective-inventory.runtime-model.test.ts \
    src/agents/tools-effective-inventory.gateway-plugin-tools.test.ts \
    src/agents/tools-effective-inventory.gateway-borrow.test.ts \
    src/agents/tools-effective-inventory.cold-provider.test.ts \
    src/agents/tools-effective-inventory.test.ts; then
  finalize || true
  exit 1
fi
# Measure the same compiler invocations; do not run an extra profiling compiler pass.
# Use tsgo for the full check, as upstream full-release validation does. Scope
# telemetry to this check so SDK baseline worktrees stay outside the inventory.
# December routes --base to the UI guards. Select the Oxlint files through
# its native shard selector and keep the remaining check stages and format.
changed_paths="$(git diff --name-only --no-renames --diff-filter=AM -z "$stable_base" "$GIT_COMMIT" |
  node --import ./scripts/tsx.mjs --input-type=module -e '
    import { readFileSync } from "node:fs";
    import { isOxlintSourcePath } from "./scripts/run-oxlint-shards.mts";
    const files = readFileSync(0, "utf8").split("\0").filter(file => isOxlintSourcePath(file, process.cwd()));
    if (!files.length) throw new Error("Missing canary lint targets");
    process.stdout.write(JSON.stringify(files));
  ')"
if ! step check env OPENCLAW_TYPECHECKER=tsgo OPENCLAW_LOCAL_CHECK_MODE=throttled OPENCLAW_TSGO_METRICS_DIR=/work/evidence/tsgo-metrics \
    bash -ec '
      pnpm check --base "$1" --stage preflight --stage typecheck --stage policy --include-test-types --include-architecture --timed
      pnpm lint --base "$1" --files-json "$2"
      pnpm format:check
    ' canary-check "$stable_base" "$changed_paths"; then
  finalize || true
  exit 1
fi
step sdk-export-map pnpm plugin-sdk:check-exports || true
step sdk-subpath-guard node --import ./scripts/tsx.mjs scripts/check-plugin-sdk-subpath-exports.mts || true
step sdk-api-diff pnpm plugin-sdk:api:diff \
  --base "$stable_base" \
  --head "$GIT_COMMIT" \
  --evidence /work/evidence/sdk-api-evidence.json \
  --json /work/evidence/sdk-api-diff.json \
  --summary /work/evidence/sdk-api-summary.md || true

# Canonical focused E2E setup owns private QA artifacts; production packaging follows.
step after-tool-call-e2e env OPENCLAW_E2E_WORKERS=1 \
  node scripts/run-vitest.mjs run --config test/vitest/vitest.e2e.config.ts \
  src/plugins/wired-hooks-after-tool-call.e2e.test.ts || true

if pack_core full-package /work/evidence/packages/core; then
  step sdk-built-exports node --import ./scripts/tsx.mjs scripts/check-plugin-sdk-exports.mts || true
  for plugin in mattermost codex acpx diagnostics-otel; do
    export OPENCLAW_PLUGIN_NPM_PACK_OUTPUT_DIR="/work/evidence/packages/plugins/${plugin}"
    mkdir -p "$OPENCLAW_PLUGIN_NPM_PACK_OUTPUT_DIR"
    step "plugin-${plugin}" bash scripts/plugin-npm-publish.sh --pack "extensions/${plugin}" || true
  done
  unset OPENCLAW_PLUGIN_NPM_PACK_OUTPUT_DIR
  check_packed_cli "/work/evidence/packages/core/$core_output_name" || failed=1
else
  failed=1
fi

finalize || failed=1
exit "$failed"

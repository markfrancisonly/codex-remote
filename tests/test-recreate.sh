#!/usr/bin/env bash
# Mock Docker completely; test both call sites without container operations.
set -euo pipefail
stack_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
hub=codex
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/stack with spaces"
: > "${work}/stack with spaces/compose.yaml"

# Alter only self/container detection so both branches run on any test host.
python3 - "${stack_dir}/recreate.sh" "${work}/stack with spaces" <<'PYTEST'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
probes = [line for line in source.splitlines() if line.startswith('in_self()')]
assert len(probes) == 1
for mode, status in [('container', 0), ('host', 1)]:
    Path(sys.argv[2], mode + '.sh').write_text(source.replace(
        probes[0], 'in_self() { return ' + str(status) + '; }'))
PYTEST

export TEST_RECREATE_HUB="${hub}"
export TEST_RECREATE_CAPTURE="${work}/docker-calls"
export TEST_RECREATE_STATUS=''
export TEST_RECREATE_INVALID=0
export TEST_RECREATE_RM_FAIL=0
export TEST_RECREATE_ID=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export TEST_RECREATE_STARTED=2026-12-06T01:02:03.000000000Z
export TEST_RECREATE_IMAGE=sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
export TEST_RECREATE_GUARD_EXIT=0
export TEST_RECREATE_PROOF=codex-idle-v1
export TEST_RECREATE_DRIFT=''
export HOST_STACK_DIR=/srv/other-stack
expected_stack="${work}/stack with spaces"
docker() {
  python3 - "${TEST_RECREATE_CAPTURE}" "$PWD" "$@" <<'PYTEST'
import json, sys
with open(sys.argv[1], 'a') as log:
    log.write(json.dumps({'cwd': sys.argv[2], 'args': sys.argv[3:]}) + '\n')
PYTEST
  case "$1" in
    inspect)
      if [[ "$2" == "${TEST_RECREATE_HUB}-recreate" ]]; then
        [[ -n "${TEST_RECREATE_STATUS}" ]] || return 1
        printf '%s' "${TEST_RECREATE_STATUS}"
      elif [[ "$2" == "${TEST_RECREATE_HUB}" ]]; then
        case "$4" in
          '{{.Id}} {{.State.StartedAt}}')
            local id="$TEST_RECREATE_ID" started="$TEST_RECREATE_STARTED"
            if [[ -e "$TEST_RECREATE_CAPTURE.probed" ]]; then
              case "$TEST_RECREATE_DRIFT" in
                id) id=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ;;
                time) started=2026-12-06T02:00:00Z ;;
              esac
            fi
            printf '%s %s' "$id" "$started" ;;
          *) return 90 ;;
        esac
      elif [[ "$2" == "${TEST_RECREATE_ID}" && "$4" == '{{.Image}}' ]]; then
        printf '%s' "${TEST_RECREATE_IMAGE}"
      else
        return 91
      fi
      ;;
    compose)
      if [[ "$2" == config ]]; then
        [[ "$*" == 'compose config -q' ]] || return 92
        [[ "${TEST_RECREATE_INVALID}" == 0 ]] || return 42
      fi
      ;;
    exec)
      [[ "$*" == "exec ${TEST_RECREATE_ID} /usr/local/bin/codex-rc-status --require-idle" ]] || return 95
      printf '%s\n' "$TEST_RECREATE_PROOF"
      touch "$TEST_RECREATE_CAPTURE.probed"
      return "${TEST_RECREATE_GUARD_EXIT}"
      ;;
    rm) [[ "${TEST_RECREATE_RM_FAIL}" == 0 ]] || return 43 ;;
    run) ;;
    *) return 94 ;;
  esac
}
sleep() { :; }
export -f docker sleep

run_case() {
  : > "${TEST_RECREATE_CAPTURE}"
  rm -f "$TEST_RECREATE_CAPTURE.probed"
  bash "${work}/stack with spaces/$1.sh" "${@:2}" > "${work}/output" 2>&1
}
check_calls() {
  python3 - "${TEST_RECREATE_CAPTURE}" "${hub}" "$1" "${2:-${expected_stack}}" <<'PYTEST'
from pathlib import Path
import json, os, shlex, sys
path, hub, mode, stack = sys.argv[1:]
calls = [json.loads(line) for line in Path(path).read_text().splitlines()]
mutations = [c for c in calls if c['args'][0] in ('run', 'rm') or c['args'][:2] == ['compose', 'up']]
if mode == 'blocked':
    assert not mutations, mutations
    sys.exit(0)
validation = next(i for i, c in enumerate(calls) if c['args'] == ['compose', 'config', '-q'])
assert calls[validation]['cwd'] == stack, calls
assert all(i > validation for i, c in enumerate(calls) if c in mutations), calls
if mode == 'host':
    assert [c['args'] for c in mutations] == [['compose', 'up', '-d', '--remove-orphans']], mutations
    assert mutations[0]['cwd'] == stack, mutations
else:
    args = mutations[-1]['args']
    assert args[0] == 'run', args
    assert args[args.index('-w') + 1] == stack, args
    assert stack + ':' + stack in args, args
    assert '/srv/other-stack' not in repr(args), args
    assert os.environ['TEST_RECREATE_IMAGE'] in args, args
    assert '--rm' not in args and args[:2] == ['run', '-d'], args
    assert '/var/run/docker.sock:/var/run/docker.sock' in args, args
    assert args[args.index('--name') + 1] == hub + '-recreate', args
    if mode == 'stale':
        assert [c['args'] for c in mutations[:-1]] == [['rm', hub + '-recreate']], mutations
    else:
        assert len(mutations) == 1, mutations
    Path(path + '.sibling').write_text(
        shlex.join(['bash', *args[args.index('-c'):]]) + '\n')
PYTEST
}

run_case container
check_calls container
printf 'PASS: handoff validates first and ignores caller HOST_STACK_DIR\n'
run_case host
check_calls host
printf 'PASS: direct host execution validates the authoritative stack first\n'

TEST_RECREATE_STATUS=exited TEST_RECREATE_INVALID=1
if run_case container; then echo 'Expected invalid Compose to fail' >&2; exit 1; fi
check_calls blocked
TEST_RECREATE_INVALID=0
printf 'PASS: invalid Compose cannot remove a sibling or deploy\n'

for TEST_RECREATE_STATUS in created running paused restarting removing; do
  for mode in host container; do
    if run_case "${mode}"; then echo 'Expected active sibling to block recreation' >&2; exit 1; fi
    check_calls blocked
    grep -q "${hub}-recreate is ${TEST_RECREATE_STATUS}" "${work}/output"
  done
done
printf 'PASS: active siblings are never interrupted from either call site\n'

for TEST_RECREATE_STATUS in exited dead; do
  run_case container
  check_calls stale
done
printf 'PASS: only stopped siblings are removed, without force\n'

TEST_RECREATE_RM_FAIL=1
if run_case container; then echo 'Expected failed removal to stop handoff' >&2; exit 1; fi
python3 - "${TEST_RECREATE_CAPTURE}" <<'PYTEST'
import json, sys
calls = [json.loads(line)['args'] for line in open(sys.argv[1])]
assert not any(c[0] == 'run' or c[:2] == ['compose', 'up'] for c in calls), calls
PYTEST
TEST_RECREATE_RM_FAIL=0
TEST_RECREATE_STATUS=''
printf 'PASS: a removal race cannot launch a replacement sibling\n'

TEST_RECREATE_INVALID=1
: > "${TEST_RECREATE_CAPTURE}"
if bash "${TEST_RECREATE_CAPTURE}.sibling"; then
  echo 'Expected sibling validation to fail' >&2; exit 1
fi
check_calls blocked
TEST_RECREATE_INVALID=0
printf 'PASS: sibling revalidates changed configuration before deployment\n'

# Execute the actual delayed sibling command as well as the direct path.
check_idle_guard() {
  local mode scenario result suffix=''
  if [[ $# == 1 ]]; then suffix=', "--force-recreate"'; fi
  run_case container "$@"
  check_calls container
  for mode in host sibling; do
    for scenario in idle legacy missing active changed_id restarted; do
      TEST_RECREATE_GUARD_EXIT=0 TEST_RECREATE_PROOF=codex-idle-v1 TEST_RECREATE_DRIFT=''
      case "$scenario" in
        legacy) TEST_RECREATE_PROOF='connected (server=old installation=id environment=none)' ;;
        missing) TEST_RECREATE_PROOF='' ;;
        active) TEST_RECREATE_GUARD_EXIT=1 ;;
        changed_id) TEST_RECREATE_DRIFT=id ;;
        restarted) TEST_RECREATE_DRIFT=time ;;
      esac
      : > "$TEST_RECREATE_CAPTURE"
      rm -f "$TEST_RECREATE_CAPTURE.probed"
      result=0
      if [[ "$mode" == host ]]; then
        run_case host "$@" || result=$?
      else
        bash "$TEST_RECREATE_CAPTURE.sibling" > "$work/output" 2>&1 || result=$?
      fi
      [[ -e "$TEST_RECREATE_CAPTURE.probed" ]]
      if [[ "$scenario" == idle ]]; then
        [[ "$result" == 0 ]]
        grep -Fq '"compose", "up", "-d", "--remove-orphans"'"$suffix"']' "$TEST_RECREATE_CAPTURE"
      else
        [[ "$result" != 0 ]]
        if grep -q '"compose", "up"' "$TEST_RECREATE_CAPTURE"; then exit 1; fi
      fi
    done
  done
}
check_idle_guard
check_idle_guard --force-recreate
printf 'PASS: direct and delayed paths require explicit idle proof and stable container identity even with force\n'

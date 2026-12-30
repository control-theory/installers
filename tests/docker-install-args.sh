#!/bin/bash
# The Docker install hands each value to `docker run` as one argument, as it
# is: a cluster name, environment or source ID holding a space, a quote or a
# shell character reaches the container unchanged and never runs.
#
# Runs scripts/install.sh -p docker, with and without -d, from a directory
# whose name holds a space, against a stub docker that records the arguments
# of `docker run`, NUL-separated, and checks the whole list, in order.
#
# The values below are single-quoted on purpose: a literal '$' or '\' is what
# is tested.
# shellcheck disable=SC2016,SC1003
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# install.sh mounts its directory's data/ into the container: the space tests that.
run_dir="$work/run dir"
mkdir "$work/bin" "$run_dir"
cat > "$work/bin/docker" <<'STUB'
#!/bin/sh
case "$1 $2" in
  "container inspect") exit 1 ;;
esac
case "$1" in
  run) for a in "$@"; do printf '%s\000' "$a"; done > args.out ;;
  stub-check) echo stub ;;
esac
exit 0
STUB
chmod +x "$work/bin/docker"
# Every check below needs this stub, never a real docker, to run.
if [ "$(cd "$run_dir" && PATH="$work/bin:$PATH" docker stub-check 2> /dev/null)" != stub ]; then
  echo "the docker stub in $work/bin can't run here (is $work on a noexec mount?)" >&2
  exit 1
fi
# What a glob in each value would match, were it expanded: each argument is
# NAME=<value>. (bash 3.2 globs an unquoted NAME=$v in an array, but doesn't split it.)
: > "$run_dir/CLUSTER_NAME=aaa"
: > "$run_dir/DEPLOYMENT_ENV=pxx"
: > "$run_dir/SOURCE_ID=sxx"
: > "$run_dir/AGENT_BASE_ID=docker-org1-sxx"

failures=0

# run LABEL [INSTALL_ARGS...]: runs install.sh in $run_dir; returns 1, after
# saying so, if it fails or never calls docker run.
run() {
  local label=$1
  shift
  rm -f "$run_dir/args.out" "$run_dir"/PWNED*
  if ! (cd "$run_dir" && PATH="$work/bin:$PATH" HOME="$run_dir" bash "$root/scripts/install.sh" \
      -i org1 -p docker --docker-token tok --org-api-endpoint https://api.example.com \
      --docker-tag test-tag "$@" > "$work/install.log" 2>&1); then
    echo "FAIL $label: install.sh failed:"
    sed 's/^/    /' "$work/install.log"
    failures=$((failures + 1))
    return 1
  fi
  if [ ! -f "$run_dir/args.out" ]; then
    echo "FAIL $label: docker run never ran"
    failures=$((failures + 1))
    return 1
  fi
}

# want_args CLUSTER ENV SOURCE_ID: sets want to the whole `docker run` argument list.
want_args() {
  local data_dir host
  data_dir="$(cd "$run_dir" && pwd)/data"
  host=$(hostname)
  want=(run -d --name aigent --hostname aigent-docker --restart unless-stopped --privileged
    -v "$data_dir:/data"
    -v /var/run/docker.sock:/var/run/docker.sock
    -v /var/lib/docker/containers:/var/lib/docker/containers:ro
    -v /var/log:/var/log
    -e ADMISSION_TOKEN=tok -e CT_ORG_API_ENDPOINT=https://api.example.com -e CT_ORG_DNS_ID=org1
    -e "DEPLOYMENT_ENV=$2" -e "K8S_NODE_NAME=$host" -e "HOST_NAME=$host" -e SOURCE_TYPE=docker
    -e "CLUSTER_NAME=$1" -e "SOURCE_ID=$3" -e "AGENT_BASE_ID=docker-org1-$3"
    -p 4317:1757 -p 4318:1758 controltheory/aigent:test-tag --role aigent:docker)
}

# check LABEL CLUSTER ENV SOURCE_ID [-d]
check() {
  local label=$1 cluster=$2 env=$3 src=$4
  shift 4
  if [ $# -gt 0 ]; then
    label="$label ($*)"
  fi
  run "$label" --cluster-name "$cluster" -e "$env" --source-id "$src" "$@" || return 0
  local ran
  ran=$(cd "$run_dir" && ls PWNED* 2> /dev/null || true)
  if [ -n "$ran" ]; then
    echo "FAIL $label: a value ran as shell ($ran)"
    failures=$((failures + 1))
  fi
  local args=() a
  while IFS= read -r -d '' a; do args+=("$a"); done < "$run_dir/args.out"
  want_args "$cluster" "$env" "$src"
  # The first argument that differs, if any; '(none)' where a list ends first.
  local i got_i want_i
  for ((i = 0; i < ${#args[@]} || i < ${#want[@]}; i++)); do
    got_i=${args[i]-'(none)'}
    want_i=${want[i]-'(none)'}
    if [ "$got_i" != "$want_i" ]; then
      echo "FAIL $label: argument $((i + 1)) is $(printf '%q' "$got_i"), not $(printf '%q' "$want_i")"
      failures=$((failures + 1))
      break
    fi
  done
}

for debug in '' -d; do
  # An empty $debug adds no argument.
  check 'plain values' 'host-1' 'prod' 'src-1' ${debug:+"$debug"}
  check 'a command after ;' 'host 1; touch PWNED_semicolon #' 'prod' 'src-1' ${debug:+"$debug"}
  check 'a command substitution' 'host-1' 'prod$(touch PWNED_subst)' 'src-1' ${debug:+"$debug"}
  check 'a backtick and a quote' 'host-1' 'prod' "s'1\`touch PWNED_backtick\`" ${debug:+"$debug"}
  check 'a quote, then a command' "\\'; touch PWNED_quote; '" 'prod' 'src-1' ${debug:+"$debug"}
  check 'a glob in the cluster name' 'a*' 'prod' 'src-1' ${debug:+"$debug"}
  check 'a glob in the environment' 'host-1' 'p*' 'src-1' ${debug:+"$debug"}
  check 'a glob in the source ID' 'host-1' 'prod' 's*' ${debug:+"$debug"}
  check 'a trailing backslash' 'host-1' 'prod\' 'src-1' ${debug:+"$debug"}
  check 'a tilde after a colon' 'a:~root' 'prod' 'src-1' ${debug:+"$debug"}
  check 'a variable' 'host-1' '$HOME' 'src-1' ${debug:+"$debug"}
  check 'spaces kept' ' a  b ' 'prod' 'src-1' ${debug:+"$debug"}
  check 'a newline' 'host-1' $'pr\nod' 'src-1' ${debug:+"$debug"}
done

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
echo "ok: every value reached docker run as one argument, unchanged"

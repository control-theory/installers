#!/bin/bash
set -e

# ControlTheory Agent Installation Script
# Version
VERSION="v1.4.8"
# Supports both Docker and Kubernetes (Helm) installations
#
# Usage:
#   ./install.sh -i <org-id> --ds-token <t1> --cluster-token <t2> --org-api-endpoint <url> --cluster-name <name> -e <env>
#   ./install.sh -i <org-id> -t ds --ds-token <t> --org-api-endpoint <url> --cluster-name <name> -e <env>
#   ./install.sh -i <org-id> -p docker --docker-token <t> --org-api-endpoint <url> --cluster-name <name> -e <env>
#   ./install.sh -o uninstall
#   ./install.sh -o uninstall -p docker
#   ./install.sh -o status
#   ./install.sh -o preflight

# Embedded configuration
DS_ADMISSION_TOKEN=""
CLUSTER_ADMISSION_TOKEN=""
DOCKER_ADMISSION_TOKEN=""
ORG_API_ENDPOINT=""
DATA_ENDPOINT=""
DATA_TLS=""
DOCKER_IMAGE="controltheory/aigent"
DOCKER_IMAGE_TAG="v1.4.20"

# Defaults
OPERATION="install"
PLATFORM="k8s"
TYPE="both"
HOST_PORT="true"
KUBECONFIG_FILE="$HOME/.kube/config"
NAMESPACE="${NAMESPACE:-controltheory}"
ORG_ID=""
CLUSTER_NAME=""
DEPLOYMENT_ENV=""
SOURCE_ID=""
RELEASE_SUFFIX=""
HELM_VERSION=""
HELM_DEVEL="false"
PROM_METRICS="false"
PROM_METRICS_PORT=""
DEBUG="false"

# Print only in debug mode
debug() {
  if [ "$DEBUG" = "true" ]; then
    echo "$@"
  fi
}

# Run a command, suppressing stdout unless debug mode (stderr always shown)
run_cmd() {
  if [ "$DEBUG" = "true" ]; then
    "$@"
  else
    "$@" > /dev/null
  fi
}

# Output formatting
HR_HEAVY="════════════════════════════════════════════════════════"
HR_LIGHT="────────────────────────────────────────────────────────"

# Run an install step: capture all output to a log and print a single
# "✓ name detail" status line on success. On failure print "✗ name failed:"
# and dump the captured log indented, then exit. Debug mode streams the
# underlying command output instead of capturing it.
run_step() {
  local name="$1" detail="$2"
  shift 2
  if [ "$DEBUG" = "true" ]; then
    "$@"
    printf '  ✓ %-17s%s\n' "$name" "$detail"
    return
  fi
  local log
  log=$(mktemp)
  if "$@" > "$log" 2>&1; then
    printf '  ✓ %-17s%s\n' "$name" "$detail"
    rm -f "$log"
  else
    printf '  ✗ %s failed:\n' "$name"
    sed 's/^/      /' "$log"
    rm -f "$log"
    exit 1
  fi
}

# Chart references (can be overridden via CT_CHARTS_PATH env var for local dev)
AIGENT_DS_CHART=""
AIGENT_CLUSTER_CHART=""

usage() {
  cat <<EOF
ControlTheory Agent Installer $VERSION

Usage: $0 [options]

General options:
  -o, --operation <op>   Operation: install, uninstall, status, preflight (default: install)
  -p, --platform <p>     Target platform: docker, k8s (default: k8s)
  -d, --debug            Verbose output (default: minimal start/done messages)
  -h, --help             Show this help message
  -v, --version          Show version

Options:
  -i, --org-id <id>                    Organization identifier (required for install)
      --org-api-endpoint <url>         Org API endpoint URL (required for install)
      --cluster-name <name>            Cluster/host name (required for k8s, optional for docker - defaults to 'docker')
  -e, --env <environment>              Deployment environment (required for install)
      --source-id <id>                 Source ID to bind the agent to (required for install)

Options for docker platform:
      --docker-token <token>           Docker admission token (required for install)
      --docker-tag <tag>               Docker image tag (default: ${DOCKER_IMAGE_TAG})

Options for k8s platform:
      --ds-token <token>               DaemonSet admission token (required for ds/both)
      --cluster-token <token>          Cluster admission token (required for cluster/both)
  -t, --type <ds|cluster|both>         Type to install (default: both)
      --no-host-port                   DO NOT Expose OTLP ports (1757/1758) on node for DaemonSet
      --kubeconfig <file>              Path to kubeconfig file (default: ~/.kube/config)
  -n, --namespace <namespace>          Kubernetes namespace (default: controltheory)
      --release-suffix <suffix>        Suffix the Helm release names (aigent-ds-<suffix>).
                                       Required to install a SECOND agent set into the
                                       same cluster — ClusterRoles are named after the
                                       release and are not namespaced, so a plain second
                                       install fails on ownership metadata. Pair with
                                       --no-host-port on the second install.
      --helm-version <version>         Helm chart version (default: latest stable)
      --devel                          Allow pre-release Helm chart versions (stage installs)
      --prom-metrics                   Allow Prometheus metrics: grants the RBAC to scrape kubelet and
                                       discover targets, and opens the remote_write port on the
                                       DaemonSet (what is collected is set on the source)
      --prom-metrics-port <port>       Prometheus remote_write port on the DaemonSet, 1024-65535
                                       (default: 9090). Needs --prom-metrics; must match the source
      --data-endpoint <endpoint>       Data endpoint for local dev (e.g., butler.org.local:7761)
      --data-tls <true|false>          TLS to the data endpoint (local dev; default: the chart's)

Examples:
  $0 -i okz30akqj --ds-token <t1> --cluster-token <t2> --org-api-endpoint <url> --cluster-name mycluster -e prod
  $0 -i okz30akqj -t ds --ds-token <t> --org-api-endpoint <url> --cluster-name mycluster -e dev
  $0 -i okz30akqj -p docker --docker-token <t> --org-api-endpoint <url> --cluster-name myhost -e prod
  $0 -o uninstall
  $0 -o uninstall -p docker
  $0 -o status
  $0 -o status -p docker
  $0 -o preflight
  $0 -o preflight --kubeconfig ~/.kube/ctstage

  # Second agent set in the same cluster, reporting to a different org:
  $0 -i <org2> --ds-token <t1> --cluster-token <t2> --org-api-endpoint <url2> \\
     --cluster-name mycluster -e stage --source-id <src2> \\
     -n <ns2> --release-suffix <ns2> --no-host-port
EOF
  exit "${1:-1}"
}

# Parse arguments
while [ $# -gt 0 ]; do
  # A value flag at the end of the line, or followed by another flag, would
  # otherwise exit silently (set -e on shift 2) or take the flag as its value.
  case "$1" in
    -o|--operation|-p|--platform|-t|--type|--docker-token|--docker-tag|--ds-token|\
    --cluster-token|--org-api-endpoint|-i|--org-id|-e|--env|--cluster-name|--source-id|\
    --data-endpoint|--data-tls|--kubeconfig|-n|--namespace|--release-suffix|--helm-version|\
    --prom-metrics-port)
      if [ $# -lt 2 ] || [ "${2#-}" != "$2" ]; then
        echo "Error: $1 needs a value" >&2
        echo "Run with --help to see the options." >&2
        exit 1
      fi
      ;;
  esac
  case "$1" in
    -o|--operation)
      OPERATION="$2"
      shift 2
      ;;
    -p|--platform)
      PLATFORM="$2"
      shift 2
      ;;
    -t|--type)
      TYPE="$2"
      shift 2
      ;;
    --docker-token)
      DOCKER_ADMISSION_TOKEN="$2"
      shift 2
      ;;
    --docker-tag)
      DOCKER_IMAGE_TAG="$2"
      shift 2
      ;;
    --ds-token)
      DS_ADMISSION_TOKEN="$2"
      shift 2
      ;;
    --cluster-token)
      CLUSTER_ADMISSION_TOKEN="$2"
      shift 2
      ;;
    --org-api-endpoint)
      ORG_API_ENDPOINT="$2"
      shift 2
      ;;
    -i|--org-id)
      ORG_ID="$2"
      shift 2
      ;;
    -e|--env)
      DEPLOYMENT_ENV="$2"
      shift 2
      ;;
    --cluster-name)
      CLUSTER_NAME="$2"
      shift 2
      ;;
    --source-id)
      SOURCE_ID="$2"
      shift 2
      ;;
    --data-endpoint)
      DATA_ENDPOINT="$2"
      shift 2
      ;;
    --data-tls)
      DATA_TLS="$2"
      shift 2
      ;;
    --kubeconfig)
      KUBECONFIG_FILE="$2"
      shift 2
      ;;
    -n|--namespace)
      NAMESPACE="$2"
      shift 2
      ;;
    --release-suffix)
      RELEASE_SUFFIX="$2"
      shift 2
      ;;
    --no-host-port)
      HOST_PORT="false"
      shift 1
      ;;
    --helm-version)
      HELM_VERSION="$2"
      shift 2
      ;;
    --devel)
      HELM_DEVEL="true"
      shift 1
      ;;
    --prom-metrics)
      PROM_METRICS="true"
      shift 1
      ;;
    --prom-metrics-port)
      PROM_METRICS_PORT="$2"
      shift 2
      ;;
    -d|--debug)
      DEBUG="true"
      shift 1
      ;;
    -h|--help)
      usage 0
      ;;
    -v|--version)
      echo "$VERSION"
      exit 0
      ;;
    *)
      # An ignored flag can look like a successful install that quietly lacks
      # what the flag asked for (e.g. --prom-metrics on an older installer).
      echo "Error: unknown option: $1" >&2
      echo "Run with --help to see the options." >&2
      exit 1
      ;;
  esac
done

# Validate arguments

if [ "$OPERATION" != "install" ] && [ "$OPERATION" != "uninstall" ] && [ "$OPERATION" != "status" ] && [ "$OPERATION" != "preflight" ]; then
  echo "Error: Operation must be 'install', 'uninstall', 'status', or 'preflight'"
  usage
fi

if [ "$PLATFORM" != "docker" ] && [ "$PLATFORM" != "k8s" ]; then
  echo "Error: Platform must be 'docker' or 'k8s'"
  usage
fi

if [ "$PLATFORM" = "k8s" ]; then
  if [ "$TYPE" != "ds" ] && [ "$TYPE" != "cluster" ] && [ "$TYPE" != "both" ]; then
    echo "Error: Type must be 'ds', 'cluster', or 'both'"
    usage
  fi
fi

# Validate required configuration for install
validate_config() {
  # Validate common required options
  if [ -z "$ORG_ID" ]; then
    echo "Error: -i/--org-id is required for install"
    usage
  fi
  if [ -z "$ORG_API_ENDPOINT" ]; then
    echo "Error: --org-api-endpoint is required for install"
    usage
  fi
  # cluster_name is required for k8s, optional for docker
  if [ -z "$CLUSTER_NAME" ] && [ "$PLATFORM" = "k8s" ]; then
    echo "Error: --cluster-name is required for k8s install"
    usage
  fi
  if [ -z "$DEPLOYMENT_ENV" ]; then
    echo "Error: -e/--env is required for install"
    usage
  fi

  if [ -n "$PROM_METRICS_PORT" ]; then
    if ! [[ "$PROM_METRICS_PORT" =~ ^[0-9]{1,5}$ ]] || [ "$PROM_METRICS_PORT" -lt 1024 ] || [ "$PROM_METRICS_PORT" -gt 65535 ]; then
      echo "Error: --prom-metrics-port must be a number from 1024 to 65535: $PROM_METRICS_PORT"
      usage
    fi
    if [ "$PROM_METRICS" != "true" ]; then
      echo "Note: --prom-metrics-port has no effect without --prom-metrics"
    fi
  fi
  if [ "$PROM_METRICS" = "true" ] && [ "$PLATFORM" = "docker" ]; then
    echo "Note: --prom-metrics applies to the k8s platform only; ignored for docker"
  fi

  # Validate tokens
  if [ "$PLATFORM" = "docker" ]; then
    if [ -z "$DOCKER_ADMISSION_TOKEN" ]; then
      echo "Error: --docker-token is required for docker install"
      usage
    fi
  elif [ "$PLATFORM" = "k8s" ]; then
    if [ "$TYPE" = "ds" ] || [ "$TYPE" = "both" ]; then
      if [ -z "$DS_ADMISSION_TOKEN" ]; then
        echo "Error: --ds-token is required for k8s ds/both install"
        usage
      fi
    fi
    if [ "$TYPE" = "cluster" ] || [ "$TYPE" = "both" ]; then
      if [ -z "$CLUSTER_ADMISSION_TOKEN" ]; then
        echo "Error: --cluster-token is required for k8s cluster/both install"
        usage
      fi
    fi
  fi
}

# Set kubectl/helm commands with kubeconfig (only for k8s platform)
KUBECTL="kubectl"
HELM="helm"
if [ "$PLATFORM" = "k8s" ] && [ -n "$KUBECONFIG_FILE" ]; then
  if [ ! -f "$KUBECONFIG_FILE" ]; then
    echo "Error: Kubeconfig file not found: $KUBECONFIG_FILE"
    usage
  fi
  KUBECTL="kubectl --kubeconfig $KUBECONFIG_FILE"
  HELM="helm --kubeconfig $KUBECONFIG_FILE"
fi

# Release names.
#
# --release-suffix exists because BOTH charts name their cluster-scoped objects
# after the release: ClusterRole "<release>-role" and ClusterRoleBinding
# "<release>-rolebinding". ClusterRoles are not namespaced, so a second install
# in a different namespace collides with the first no matter what -n says:
#   Error: ClusterRole "aigent-ds-role" in namespace "" exists and cannot be
#   imported into the current release: invalid ownership metadata; annotation
#   "meta.helm.sh/release-namespace" must equal "<new>": current value is "<old>"
# A distinct release name gives the second install its own cluster-scoped
# names, so no chart change is needed.
#
# Use it to report one cluster into TWO orgs at once (a migration dual-report,
# or prod + a staging tenant). Also pass --no-host-port on the second install:
# the DaemonSet reads node logs from the /var/log hostPath, so it collects
# everything independently, but only ONE DaemonSet per node can bind the
# OTLP hostPorts 1757/1758 — the second would sit Pending forever.
#
# Empty by default, so single-install behavior is unchanged.
if [ -n "$RELEASE_SUFFIX" ]; then
  case "$RELEASE_SUFFIX" in
    -*|*[!a-z0-9-]*)
      echo "Error: --release-suffix must be lowercase alphanumeric or '-', and cannot start with '-': $RELEASE_SUFFIX"
      exit 1
      ;;
  esac
fi
RELEASE_NAME_DS="aigent-ds${RELEASE_SUFFIX:+-$RELEASE_SUFFIX}"
RELEASE_NAME_CLUSTER="aigent-cluster${RELEASE_SUFFIX:+-$RELEASE_SUFFIX}"
CONTAINER_NAME="aigent"


#
# Docker functions
#
docker_install() {
  echo "ControlTheory Agent install started (docker)"
  debug "Container Name: $CONTAINER_NAME"
  debug ""

  # A container with this name stops `docker run`. A running one is an
  # agent already installed here; a stopped one is what a failed install
  # leaves behind (for example a host port was taken), so clear it.
  if docker container inspect "$CONTAINER_NAME" > /dev/null 2>&1; then
    if [ "$(docker container inspect -f '{{.State.Running}}' "$CONTAINER_NAME")" = "true" ]; then
      echo "Error: the agent container '$CONTAINER_NAME' is already running on this host." >&2
      echo "Run the uninstall command first, then install again." >&2
      exit 1
    fi
    debug "Removing stopped container $CONTAINER_NAME left by an earlier install"
    run_cmd docker rm "$CONTAINER_NAME"
  fi

  # The agent's state directory, as an absolute path: Docker before 23.0
  # rejects a relative host path in -v. The daemon creates it if missing,
  # as before (the caller may not be able to write here).
  DATA_DIR="$(pwd)/data"
  debug "Data directory: $DATA_DIR"

  # Capture hostname for container
  HOST_NAME=$(hostname)

  # Build the docker run arguments, with optional CLUSTER_NAME.
  # setting K8S_NODE_NAME temp fix.
  # An array, run without eval: each value is one argument, as it is, so a
  # cluster name or environment that holds a space or a shell character
  # reaches the container unchanged and never runs.
  local docker_args=(run -d
    --name "$CONTAINER_NAME"
    --hostname aigent-docker
    --restart unless-stopped
    --privileged
    -v "$DATA_DIR:/data"
    -v /var/run/docker.sock:/var/run/docker.sock
    -v /var/lib/docker/containers:/var/lib/docker/containers:ro
    -v /var/log:/var/log
    -e "ADMISSION_TOKEN=$DOCKER_ADMISSION_TOKEN"
    -e "CT_ORG_API_ENDPOINT=$ORG_API_ENDPOINT"
    -e "CT_ORG_DNS_ID=$ORG_ID"
    -e "DEPLOYMENT_ENV=$DEPLOYMENT_ENV"
    -e "K8S_NODE_NAME=$HOST_NAME"
    -e "HOST_NAME=$HOST_NAME"
    -e SOURCE_TYPE=docker
  )

  # Default cluster name to "docker" for docker platform
  if [ -z "$CLUSTER_NAME" ]; then
    CLUSTER_NAME="docker"
  fi
  docker_args+=(-e "CLUSTER_NAME=$CLUSTER_NAME")

  # Pass source ID when provided (source-backed install)
  if [ -n "$SOURCE_ID" ]; then
    docker_args+=(-e "SOURCE_ID=$SOURCE_ID")
  fi

  AGENT_BASE_ID="docker-${ORG_ID}"
  if [ -n "$SOURCE_ID" ]; then
    AGENT_BASE_ID="docker-${ORG_ID}-${SOURCE_ID}"
  fi
  docker_args+=(-e "AGENT_BASE_ID=$AGENT_BASE_ID")

  docker_args+=(
    -p 4317:1757
    -p 4318:1758
    "${DOCKER_IMAGE}:${DOCKER_IMAGE_TAG}"
    --role aigent:docker
  )

  # If the container is created but can't start (a host port is taken, for
  # one), remove it so the install can simply be run again.
  local run_ok=true
  if [ "$DEBUG" = "true" ]; then
    docker "${docker_args[@]}" || run_ok=false
  else
    docker "${docker_args[@]}" > /dev/null || run_ok=false
  fi
  if [ "$run_ok" != "true" ]; then
    docker rm -f "$CONTAINER_NAME" > /dev/null 2>&1 || true
    echo "Error: the agent container could not start (see the Docker error above). If it says port 4317 or 4318 is already allocated, free that port and run the install again." >&2
    exit 1
  fi

  debug ""
  debug "Container: $CONTAINER_NAME"
  debug ""
  debug "To check status:"
  debug "  docker ps | grep $CONTAINER_NAME"
  debug "  docker logs $CONTAINER_NAME"
  echo "ControlTheory Agent install done"
}

docker_uninstall() {
  echo "ControlTheory Agent uninstall started (docker)"
  debug "Container Name: $CONTAINER_NAME"

  run_cmd docker stop "$CONTAINER_NAME" 2>/dev/null || true
  run_cmd docker rm "$CONTAINER_NAME" 2>/dev/null || true

  echo "ControlTheory Agent uninstall done"
}

#
# Kubernetes functions
#

# Quick preflight check - warns if nodes have insufficient resources
quick_preflight_check() {
  local total_nodes=0
  local problem_nodes=0
  local ds_cpu_mc=$(cpu_to_millicores "$PREFLIGHT_CPU_REQUEST")
  local ds_mem_mi=$(memory_to_mi "$PREFLIGHT_MEMORY_REQUEST")

  local nodes=$($KUBECTL get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
  [[ -z "$nodes" ]] && return

  for node in $nodes; do
    total_nodes=$((total_nodes + 1))

    local alloc_cpu=$($KUBECTL get node "$node" -o jsonpath='{.status.allocatable.cpu}' 2>/dev/null)
    local alloc_mem=$($KUBECTL get node "$node" -o jsonpath='{.status.allocatable.memory}' 2>/dev/null)
    local alloc_cpu_mc=$(cpu_to_millicores "$alloc_cpu")
    local alloc_mem_mi=$(memory_to_mi "$alloc_mem")

    local cpu_reqs=$($KUBECTL get pods --all-namespaces --field-selector spec.nodeName="$node" \
        -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.cpu}{" "}{end}{end}' 2>/dev/null)
    local mem_reqs=$($KUBECTL get pods --all-namespaces --field-selector spec.nodeName="$node" \
        -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.memory}{" "}{end}{end}' 2>/dev/null)

    local used_cpu_mc=$(sum_cpu_requests "$cpu_reqs")
    local used_mem_mi=$(sum_memory_requests "$mem_reqs")

    local avail_cpu_mc=$((alloc_cpu_mc - used_cpu_mc))
    local avail_mem_mi=$((alloc_mem_mi - used_mem_mi))

    if [[ $avail_cpu_mc -lt $ds_cpu_mc ]] || [[ $avail_mem_mi -lt $ds_mem_mi ]]; then
      problem_nodes=$((problem_nodes + 1))
    fi
  done

  if [[ $problem_nodes -gt 0 ]]; then
    echo "  WARNING: $problem_nodes of $total_nodes nodes have insufficient resources (use -o preflight for details)"
  fi
}

ensure_namespace() {
  # Helm 4's --create-namespace is a no-op on `upgrade --install` (it does not
  # create the release namespace), so create it explicitly with kubectl.
  # Idempotent: ignore if it already exists.
  if $KUBECTL get namespace "$NAMESPACE" >/dev/null 2>&1; then
    return 0
  fi
  $KUBECTL create namespace "$NAMESPACE"
}

k8s_install_ds() {
  quick_preflight_check

  local HELM_ARGS=(
    --namespace="$NAMESPACE"
    --set daemonset.controlplane.admission_token="$DS_ADMISSION_TOKEN"
    --set daemonset.org_api_endpoint="$ORG_API_ENDPOINT"
    --set daemonset.cluster_name="$CLUSTER_NAME"
    --set daemonset.deployment_env="$DEPLOYMENT_ENV"
    --set daemonset.org_dns_id="$ORG_ID"
  )

  if [ -n "$DATA_ENDPOINT" ]; then
    HELM_ARGS+=(--set "daemonset.data_endpoint=$DATA_ENDPOINT")
  fi
  if [ -n "$DATA_TLS" ]; then
    HELM_ARGS+=(--set "daemonset.data_tls=$DATA_TLS")
  fi

  # Pass source ID when provided (source-backed install)
  if [ -n "$SOURCE_ID" ]; then
    HELM_ARGS+=(--set daemonset.source_id="$SOURCE_ID")
  fi

  if [ "$HOST_PORT" = "true" ]; then
    HELM_ARGS+=(--set hostPort.enabled=true)
  fi

  if [ "$PROM_METRICS" = "true" ]; then
    HELM_ARGS+=(--set promMetrics.enabled=true)
    if [ -n "$PROM_METRICS_PORT" ]; then
      HELM_ARGS+=(--set "promMetrics.remoteWritePort=$PROM_METRICS_PORT")
    fi
  fi

  if [ -n "$HELM_VERSION" ]; then
    HELM_ARGS+=(--version "$HELM_VERSION")
  fi
  if [ "$HELM_DEVEL" = "true" ]; then
    HELM_ARGS+=(--devel)
  fi

  run_step "AIgent DaemonSet" "$(printf '%-16s— node log collection' "$RELEASE_NAME_DS")" \
    $HELM upgrade --install "$RELEASE_NAME_DS" "$AIGENT_DS_CHART" "${HELM_ARGS[@]}"
}

k8s_install_cluster() {
  local HELM_ARGS=(
    --namespace="$NAMESPACE"
    --set deployment.controlplane.admission_token="$CLUSTER_ADMISSION_TOKEN"
    --set deployment.org_api_endpoint="$ORG_API_ENDPOINT"
    --set deployment.cluster_name="$CLUSTER_NAME"
    --set deployment.deployment_env="$DEPLOYMENT_ENV"
    --set deployment.org_dns_id="$ORG_ID"
  )

  if [ -n "$DATA_ENDPOINT" ]; then
    HELM_ARGS+=(--set "deployment.data_endpoint=$DATA_ENDPOINT")
  fi
  if [ -n "$DATA_TLS" ]; then
    HELM_ARGS+=(--set "deployment.data_tls=$DATA_TLS")
  fi

  # Pass source ID when provided (source-backed install)
  if [ -n "$SOURCE_ID" ]; then
    HELM_ARGS+=(--set deployment.source_id="$SOURCE_ID")
  fi

  # The cluster agent needs the RBAC but has no remote_write port.
  if [ "$PROM_METRICS" = "true" ]; then
    HELM_ARGS+=(--set promMetrics.enabled=true)
  fi

  if [ -n "$HELM_VERSION" ]; then
    HELM_ARGS+=(--version "$HELM_VERSION")
  fi
  if [ "$HELM_DEVEL" = "true" ]; then
    HELM_ARGS+=(--devel)
  fi

  run_step "Cluster Agent" "$(printf '%-16s— k8s events' "$RELEASE_NAME_CLUSTER")" \
    $HELM upgrade --install "$RELEASE_NAME_CLUSTER" "$AIGENT_CLUSTER_CHART" "${HELM_ARGS[@]}"
}

k8s_uninstall_ds() {
  debug "Uninstalling AIgent DaemonSet..."
  run_cmd $HELM uninstall "$RELEASE_NAME_DS" --namespace="$NAMESPACE" 2>/dev/null || echo "DaemonSet release not found"
}

k8s_uninstall_cluster() {
  debug "Uninstalling AIgent Cluster Agent..."
  run_cmd $HELM uninstall "$RELEASE_NAME_CLUSTER" --namespace="$NAMESPACE" 2>/dev/null || echo "Cluster Agent release not found"
}

# Helm repo setup as a single step so run_step can capture its output
helm_repo_setup() {
  $HELM repo add ct-helm https://control-theory.github.io/helm-charts 2>/dev/null || true
  $HELM repo update ct-helm
}

k8s_install() {
  local type_desc="$TYPE"
  case "$TYPE" in
    ds) type_desc="ds (daemonset)" ;;
    cluster) type_desc="cluster (cluster agent)" ;;
    both) type_desc="both (daemonset + cluster agent)" ;;
  esac

  echo "$HR_HEAVY"
  echo "  ControlTheory Agent · Kubernetes Install"
  echo "$HR_HEAVY"
  echo ""
  printf '  %-13s: %s\n' "Cluster" "$CLUSTER_NAME"
  printf '  %-13s: %s\n' "Environment" "$DEPLOYMENT_ENV"
  printf '  %-13s: %s\n' "Namespace" "$NAMESPACE"
  printf '  %-13s: %s\n' "Type" "$type_desc"
  if [ -n "$RELEASE_SUFFIX" ]; then
    printf '  %-13s: %s\n' "Releases" "$RELEASE_NAME_DS / $RELEASE_NAME_CLUSTER"
  fi
  if [ "$HOST_PORT" = "true" ]; then
    printf '  %-13s: %s\n' "Host Port" "1757/1758"
  else
    printf '  %-13s: %s\n' "Host Port" "disabled"
  fi
  printf '  %-13s: %s\n' "Kubeconfig" "$KUBECONFIG_FILE"
  if [ -n "$HELM_VERSION" ]; then
    printf '  %-13s: %s\n' "Chart Version" "$HELM_VERSION"
  fi
  echo ""
  echo "$HR_LIGHT"
  echo "  Installing"
  echo "$HR_LIGHT"

  # Set up chart references
  if [ -n "$CT_CHARTS_PATH" ]; then
    # -- use local charts if you have them handy
    AIGENT_DS_CHART="$CT_CHARTS_PATH/aigent-ds"
    AIGENT_CLUSTER_CHART="$CT_CHARTS_PATH/aigent-cluster"
    if [ ! -d "$AIGENT_DS_CHART" ] || [ ! -d "$AIGENT_CLUSTER_CHART" ]; then
      printf '  ✗ Helm charts not found at %s\n' "$CT_CHARTS_PATH"
      exit 1
    fi
    printf '  ✓ %-17s%s\n' "Helm charts" "local ($CT_CHARTS_PATH)"
  else
    # Published repo
    AIGENT_DS_CHART="ct-helm/aigent-ds"
    AIGENT_CLUSTER_CHART="ct-helm/aigent-cluster"
    run_step "Helm repo" "ct-helm (updated)" helm_repo_setup
  fi

  run_step "Namespace" "$(printf '%-16s— created if absent' "$NAMESPACE")" ensure_namespace

  case "$TYPE" in
    ds)
      k8s_install_ds
      ;;
    cluster)
      k8s_install_cluster
      ;;
    both)
      k8s_install_ds
      k8s_install_cluster
      ;;
  esac

  echo ""
  echo "$HR_LIGHT"
  echo "  Install complete"
  echo "$HR_LIGHT"
  echo ""

  # Only include --kubeconfig in the hint when a non-default path was given
  local kubectl_hint="kubectl"
  if [ -n "$KUBECONFIG_FILE" ] && [ "$KUBECONFIG_FILE" != "$HOME/.kube/config" ]; then
    kubectl_hint="kubectl --kubeconfig $KUBECONFIG_FILE"
  fi
  echo "  Check pod status:"
  echo "    $kubectl_hint get pods -n $NAMESPACE"
  echo ""
}

k8s_uninstall() {
  echo "ControlTheory Agent uninstall started (k8s)"
  debug "Namespace: $NAMESPACE"
  debug "Type: $TYPE"
  if [ -n "$KUBECONFIG_FILE" ]; then
    debug "Kubeconfig: $KUBECONFIG_FILE"
  fi

  case "$TYPE" in
    ds)
      k8s_uninstall_ds
      ;;
    cluster)
      k8s_uninstall_cluster
      ;;
    both)
      k8s_uninstall_ds
      k8s_uninstall_cluster
      ;;
  esac

  echo "ControlTheory Agent uninstall done"
}

#
# Status functions
#
k8s_status() {
  echo ""
  echo "=============================================================================="
  echo "CONTROLTHEORY AGENT STATUS (Kubernetes)"
  echo "=============================================================================="
  echo "Date:        $(date '+%Y-%m-%d %H:%M:%S')"
  echo "Kubeconfig:  $KUBECONFIG_FILE"
  echo "Namespace:   $NAMESPACE"
  echo "=============================================================================="
  echo ""

  # Check helm releases
  echo "HELM RELEASES"
  echo "-------------"
  local ds_release=$($HELM list -n "$NAMESPACE" -f "^${RELEASE_NAME_DS}$" -q 2>/dev/null)
  local cluster_release=$($HELM list -n "$NAMESPACE" -f "^${RELEASE_NAME_CLUSTER}$" -q 2>/dev/null)

  if [[ -n "$ds_release" ]]; then
    local ds_info=$($HELM list -n "$NAMESPACE" -f "^${RELEASE_NAME_DS}$" --output json 2>/dev/null | grep -o '"status":"[^"]*"' | cut -d'"' -f4)
    local ds_version=$($HELM list -n "$NAMESPACE" -f "^${RELEASE_NAME_DS}$" --output json 2>/dev/null | grep -o '"chart":"[^"]*"' | cut -d'"' -f4)
    printf "  %-20s %-12s %s\n" "$RELEASE_NAME_DS" "$ds_info" "$ds_version"
  else
    printf "  %-20s %-12s\n" "$RELEASE_NAME_DS" "NOT INSTALLED"
  fi

  if [[ -n "$cluster_release" ]]; then
    local cluster_info=$($HELM list -n "$NAMESPACE" -f "^${RELEASE_NAME_CLUSTER}$" --output json 2>/dev/null | grep -o '"status":"[^"]*"' | cut -d'"' -f4)
    local cluster_version=$($HELM list -n "$NAMESPACE" -f "^${RELEASE_NAME_CLUSTER}$" --output json 2>/dev/null | grep -o '"chart":"[^"]*"' | cut -d'"' -f4)
    printf "  %-20s %-12s %s\n" "$RELEASE_NAME_CLUSTER" "$cluster_info" "$cluster_version"
  else
    printf "  %-20s %-12s\n" "$RELEASE_NAME_CLUSTER" "NOT INSTALLED"
  fi

  echo ""

  # Check pods
  echo "PODS"
  echo "----"
  local pods=$($KUBECTL get pods -n "$NAMESPACE" -l 'app.kubernetes.io/name in (aigent-ds, aigent-cluster)' --no-headers 2>/dev/null)
  if [[ -n "$pods" ]]; then
    printf "  %-50s %-12s %-10s %s\n" "NAME" "STATUS" "RESTARTS" "AGE"
    printf "  %-50s %-12s %-10s %s\n" "----" "------" "--------" "---"
    $KUBECTL get pods -n "$NAMESPACE" -l 'app.kubernetes.io/name in (aigent-ds, aigent-cluster)' --no-headers 2>/dev/null | while read -r line; do
      local name=$(echo "$line" | awk '{print $1}')
      local ready=$(echo "$line" | awk '{print $2}')
      local status=$(echo "$line" | awk '{print $3}')
      local restarts=$(echo "$line" | awk '{print $4}')
      local age=$(echo "$line" | awk '{print $5}')
      printf "  %-50s %-12s %-10s %s\n" "$name" "$status" "$restarts" "$age"
    done
  else
    echo "  No ControlTheory pods found in namespace $NAMESPACE"
  fi

  echo ""

  # Summary
  echo "SUMMARY"
  echo "-------"
  if [[ -n "$ds_release" ]] || [[ -n "$cluster_release" ]]; then
    [[ -n "$ds_release" ]] && echo "  DaemonSet:     INSTALLED"
    [[ -z "$ds_release" ]] && echo "  DaemonSet:     not installed"
    [[ -n "$cluster_release" ]] && echo "  Cluster Agent: INSTALLED"
    [[ -z "$cluster_release" ]] && echo "  Cluster Agent: not installed"
  else
    echo "  ControlTheory Agent is NOT installed"
  fi
}

docker_status() {
  echo ""
  echo "=============================================================================="
  echo "CONTROLTHEORY AGENT STATUS (Docker)"
  echo "=============================================================================="
  echo "Date:        $(date '+%Y-%m-%d %H:%M:%S')"
  echo "Container:   $CONTAINER_NAME"
  echo "=============================================================================="
  echo ""

  # Check container
  echo "CONTAINER"
  echo "---------"
  local container_info=$(docker ps -a --filter "name=^${CONTAINER_NAME}$" --format "{{.Status}}\t{{.Image}}\t{{.Ports}}" 2>/dev/null)

  if [[ -n "$container_info" ]]; then
    local status=$(echo "$container_info" | cut -f1)
    local image=$(echo "$container_info" | cut -f2)
    local ports=$(echo "$container_info" | cut -f3)
    echo "  Name:    $CONTAINER_NAME"
    echo "  Status:  $status"
    echo "  Image:   $image"
    echo "  Ports:   ${ports:-<none>}"
  else
    echo "  Container '$CONTAINER_NAME' not found"
  fi

  echo ""

  # Summary
  echo "SUMMARY"
  echo "-------"
  if [[ -n "$container_info" ]]; then
    if echo "$container_info" | grep -qi "^up"; then
      echo "  ControlTheory Agent is RUNNING"
    else
      echo "  ControlTheory Agent is STOPPED"
    fi
  else
    echo "  ControlTheory Agent is NOT installed"
  fi
}

#
# Preflight Check - Analyze cluster nodes for DaemonSet placement
#
PREFLIGHT_VERSION="v1.2.1"
PREFLIGHT_CPU_REQUEST="200m"
PREFLIGHT_MEMORY_REQUEST="500Mi"

# Convert CPU to millicores
cpu_to_millicores() {
    local cpu="$1"
    if [[ "$cpu" =~ ^([0-9]+)m$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "$cpu" =~ ^([0-9]+)$ ]]; then
        echo "$((${BASH_REMATCH[1]} * 1000))"
    elif [[ "$cpu" =~ ^([0-9]+)\.([0-9]+)$ ]]; then
        local whole="${BASH_REMATCH[1]}"
        local frac="${BASH_REMATCH[2]}"
        frac=$(printf "%-3s" "$frac" | tr ' ' '0' | cut -c1-3)
        echo "$((whole * 1000 + 10#$frac))"
    else
        echo "0"
    fi
}

# Convert memory to Mi (mebibytes)
memory_to_mi() {
    local mem="$1"
    if [[ -z "$mem" ]]; then
        echo "0"
        return
    fi

    if [[ "$mem" =~ ^([0-9]+)Ki$ ]]; then
        echo "$((${BASH_REMATCH[1]} / 1024))"
    elif [[ "$mem" =~ ^([0-9]+)Mi$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "$mem" =~ ^([0-9]+)Gi$ ]]; then
        echo "$((${BASH_REMATCH[1]} * 1024))"
    elif [[ "$mem" =~ ^([0-9]+)$ ]]; then
        echo "$((${BASH_REMATCH[1]} / 1024 / 1024))"
    else
        echo "0"
    fi
}

# Sum CPU requests
sum_cpu_requests() {
    local total=0
    for req in $1; do
        local mc=$(cpu_to_millicores "$req")
        total=$((total + mc))
    done
    echo "$total"
}

# Sum memory requests
sum_memory_requests() {
    local total=0
    for req in $1; do
        local mi=$(memory_to_mi "$req")
        total=$((total + mi))
    done
    echo "$total"
}

# Show over-provisioned pods on a node
show_overprovisioned_pods() {
    local node="$1"
    local sort_by="$2"

    $KUBECTL top pods --all-namespaces --no-headers 2>/dev/null > /tmp/node_metrics_$$ || true

    if [[ ! -s /tmp/node_metrics_$$ ]]; then
        echo "  (metrics-server unavailable - cannot show over-provisioned pods)"
        rm -f /tmp/node_metrics_$$ 2>/dev/null
        return
    fi

    echo ""
    if [[ "$sort_by" == "cpu" ]]; then
        echo "  Over-provisioned pods (using <50% of requested CPU), sorted by REQ CPU:"
    else
        echo "  Over-provisioned pods (using <50% of requested MEM), sorted by REQ MEM:"
    fi
    echo "  -----------------------------------------------------------------------"
    printf "  %-45s %8s %8s %8s %8s\n" "POD" "REQ CPU" "USE CPU" "REQ MEM" "USE MEM"
    printf "  %-45s %8s %8s %8s %8s\n" "---" "-------" "-------" "-------" "-------"

    $KUBECTL get pods --all-namespaces --field-selector spec.nodeName="$node" \
        -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{range .spec.containers[*]}{.resources.requests.cpu}{" "}{end}{"\t"}{range .spec.containers[*]}{.resources.requests.memory}{" "}{end}{"\n"}{end}' 2>/dev/null | \
    while IFS=$'\t' read -r ns name cpu_reqs mem_reqs; do
        [[ -z "$name" ]] && continue

        local pod_cpu_mc=0
        for req in $cpu_reqs; do
            local mc
            if [[ "$req" =~ ^([0-9]+)m$ ]]; then
                mc="${BASH_REMATCH[1]}"
            elif [[ "$req" =~ ^([0-9]+)$ ]]; then
                mc=$((${BASH_REMATCH[1]} * 1000))
            elif [[ "$req" =~ ^([0-9]+)\.([0-9]+)$ ]]; then
                local whole="${BASH_REMATCH[1]}"
                local frac="${BASH_REMATCH[2]}"
                frac=$(printf "%-3s" "$frac" | tr ' ' '0' | cut -c1-3)
                mc=$((whole * 1000 + 10#$frac))
            else
                mc=0
            fi
            pod_cpu_mc=$((pod_cpu_mc + mc))
        done

        local pod_mem_mi=0
        for req in $mem_reqs; do
            local mi
            if [[ "$req" =~ ^([0-9]+)Ki$ ]]; then
                mi=$((${BASH_REMATCH[1]} / 1024))
            elif [[ "$req" =~ ^([0-9]+)Mi$ ]]; then
                mi="${BASH_REMATCH[1]}"
            elif [[ "$req" =~ ^([0-9]+)Gi$ ]]; then
                mi=$((${BASH_REMATCH[1]} * 1024))
            elif [[ "$req" =~ ^([0-9]+)$ ]]; then
                mi=$((${BASH_REMATCH[1]} / 1024 / 1024))
            else
                mi=0
            fi
            pod_mem_mi=$((pod_mem_mi + mi))
        done

        local metrics_line=$(grep "^${ns}[[:space:]]" /tmp/node_metrics_$$ | grep "[[:space:]]${name}[[:space:]]" 2>/dev/null | head -1)
        [[ -z "$metrics_line" ]] && continue

        local actual_cpu_raw=$(echo "$metrics_line" | awk '{print $3}')
        local actual_mem_raw=$(echo "$metrics_line" | awk '{print $4}')

        local actual_cpu_mc=0
        if [[ "$actual_cpu_raw" =~ ^([0-9]+)m$ ]]; then
            actual_cpu_mc="${BASH_REMATCH[1]}"
        elif [[ "$actual_cpu_raw" =~ ^([0-9]+)$ ]]; then
            actual_cpu_mc=$((${BASH_REMATCH[1]} * 1000))
        fi

        local actual_mem_mi=0
        if [[ "$actual_mem_raw" =~ ^([0-9]+)Mi$ ]]; then
            actual_mem_mi="${BASH_REMATCH[1]}"
        elif [[ "$actual_mem_raw" =~ ^([0-9]+)Gi$ ]]; then
            actual_mem_mi=$((${BASH_REMATCH[1]} * 1024))
        elif [[ "$actual_mem_raw" =~ ^([0-9]+)Ki$ ]]; then
            actual_mem_mi=$((${BASH_REMATCH[1]} / 1024))
        fi

        local is_overprovisioned=false
        if [[ "$sort_by" == "cpu" ]]; then
            if [[ $pod_cpu_mc -gt 0 ]] && [[ $((actual_cpu_mc * 100 / pod_cpu_mc)) -lt 50 ]]; then
                is_overprovisioned=true
            fi
        else
            if [[ $pod_mem_mi -gt 0 ]] && [[ $((actual_mem_mi * 100 / pod_mem_mi)) -lt 50 ]]; then
                is_overprovisioned=true
            fi
        fi

        if $is_overprovisioned; then
            if [[ "$sort_by" == "cpu" ]]; then
                printf "%08d\t%s\t%sm\t%s\t%sMi\t%s\n" "$pod_cpu_mc" "$name" "$pod_cpu_mc" "$actual_cpu_raw" "$pod_mem_mi" "$actual_mem_raw"
            else
                printf "%08d\t%s\t%sm\t%s\t%sMi\t%s\n" "$pod_mem_mi" "$name" "$pod_cpu_mc" "$actual_cpu_raw" "$pod_mem_mi" "$actual_mem_raw"
            fi
        fi
    done | sort -t$'\t' -k1 -rn | head -10 | while IFS=$'\t' read -r _ podname req_cpu use_cpu req_mem use_mem; do
        printf "  %-45s %8s %8s %8s %8s\n" "$podname" "$req_cpu" "$use_cpu" "$req_mem" "$use_mem"
    done

    rm -f /tmp/node_metrics_$$ 2>/dev/null
    echo ""
}

preflight_check() {
    echo ""
    echo "=============================================================================="
    echo "DAEMONSET PLACEMENT ANALYSIS                                   $PREFLIGHT_VERSION"
    echo "=============================================================================="
    echo "Date:              $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Kubeconfig:        $KUBECONFIG_FILE"
    echo "DaemonSet CPU:     $PREFLIGHT_CPU_REQUEST"
    echo "DaemonSet Memory:  $PREFLIGHT_MEMORY_REQUEST"
    echo "=============================================================================="
    echo ""

    local DS_CPU_MC=$(cpu_to_millicores "$PREFLIGHT_CPU_REQUEST")
    local DS_MEM_MI=$(memory_to_mi "$PREFLIGHT_MEMORY_REQUEST")

    # Get PriorityClasses
    echo "PRIORITY CLASSES"
    echo "----------------"
    local PRIORITY_CLASSES=$($KUBECTL get priorityclasses -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.value}{"\n"}{end}' 2>/dev/null | sort -t$'\t' -k2 -rn)
    if [[ -n "$PRIORITY_CLASSES" ]]; then
        printf "%-30s %s\n" "NAME" "VALUE"
        printf "%-30s %s\n" "----" "-----"
        echo "$PRIORITY_CLASSES" | while read -r line; do
            local NAME=$(echo "$line" | cut -f1)
            local VALUE=$(echo "$line" | cut -f2)
            printf "%-30s %s\n" "$NAME" "$VALUE"
        done
    else
        echo "  No PriorityClasses found (using default scheduling priority)"
    fi
    echo ""

    # Get all nodes
    local NODES=$($KUBECTL get nodes -o jsonpath='{.items[*].metadata.name}')

    if [[ -z "$NODES" ]]; then
        echo "Error: No nodes found or unable to connect to cluster"
        exit 1
    fi

    local ALL_TAINTS_LIST=""
    local SUMMARY_FILE=$(mktemp)
    trap "rm -f $SUMMARY_FILE /tmp/node_metrics_$$ 2>/dev/null" EXIT

    echo "NODE DETAILS"
    echo "------------"

    for NODE in $NODES; do
        local STATUS=$($KUBECTL get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')

        local TAINTS_JSON=$($KUBECTL get node "$NODE" -o jsonpath='{.spec.taints}')
        local TAINT_LIST=""
        if [[ -n "$TAINTS_JSON" && "$TAINTS_JSON" != "null" ]]; then
            TAINT_LIST=$($KUBECTL get node "$NODE" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{","}{end}' | sed 's/,$//')

            IFS=',' read -ra TAINT_ARR <<< "$TAINT_LIST"
            for t in "${TAINT_ARR[@]}"; do
                if [[ -n "$t" ]]; then
                    local KEY=$(echo "$t" | cut -d'=' -f1)
                    local EFFECT=$(echo "$t" | grep -oE ':(NoSchedule|NoExecute|PreferNoSchedule)$' | tr -d ':')
                    local TAINT_ENTRY="$KEY:$EFFECT"
                    if [[ ! "$ALL_TAINTS_LIST" =~ "$TAINT_ENTRY" ]]; then
                        ALL_TAINTS_LIST="${ALL_TAINTS_LIST:+$ALL_TAINTS_LIST }$TAINT_ENTRY"
                    fi
                fi
            done
        fi

        local ALLOC_CPU=$($KUBECTL get node "$NODE" -o jsonpath='{.status.allocatable.cpu}')
        local ALLOC_MEM=$($KUBECTL get node "$NODE" -o jsonpath='{.status.allocatable.memory}')
        local ALLOC_PODS=$($KUBECTL get node "$NODE" -o jsonpath='{.status.allocatable.pods}')

        local ALLOC_CPU_MC=$(cpu_to_millicores "$ALLOC_CPU")
        local ALLOC_MEM_MI=$(memory_to_mi "$ALLOC_MEM")

        local CPU_REQS=$($KUBECTL get pods --all-namespaces --field-selector spec.nodeName="$NODE" \
            -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.cpu}{" "}{end}{end}' 2>/dev/null)
        local MEM_REQS=$($KUBECTL get pods --all-namespaces --field-selector spec.nodeName="$NODE" \
            -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.memory}{" "}{end}{end}' 2>/dev/null)

        local USED_CPU_MC=$(sum_cpu_requests "$CPU_REQS")
        local USED_MEM_MI=$(sum_memory_requests "$MEM_REQS")

        local AVAIL_CPU_MC=$((ALLOC_CPU_MC - USED_CPU_MC))
        local AVAIL_MEM_MI=$((ALLOC_MEM_MI - USED_MEM_MI))

        local RUNNING_PODS=$($KUBECTL get pods --all-namespaces --field-selector spec.nodeName="$NODE",status.phase!=Succeeded,status.phase!=Failed --no-headers 2>/dev/null | wc -l | tr -d ' ')
        local AVAIL_PODS=$((ALLOC_PODS - RUNNING_PODS))

        local CAN_SCHEDULE="YES"
        local REASONS=""

        if [[ "$STATUS" != "True" ]]; then
            CAN_SCHEDULE="NO"
            REASONS="NotReady"
        fi

        if [[ $AVAIL_CPU_MC -lt $DS_CPU_MC ]]; then
            CAN_SCHEDULE="NO"
            REASONS="${REASONS:+$REASONS, }InsufficientCPU"
        fi

        if [[ $AVAIL_MEM_MI -lt $DS_MEM_MI ]]; then
            CAN_SCHEDULE="NO"
            REASONS="${REASONS:+$REASONS, }InsufficientMemory"
        fi

        if [[ $AVAIL_PODS -lt 1 ]]; then
            CAN_SCHEDULE="NO"
            REASONS="${REASONS:+$REASONS, }MaxPodsReached"
        fi

        if [[ -n "$TAINT_LIST" ]]; then
            CAN_SCHEDULE="${CAN_SCHEDULE}*"
            REASONS="${REASONS:+$REASONS, }HasTaints"
        fi

        local SCHEDULE_STATUS="$CAN_SCHEDULE${REASONS:+ ($REASONS)}"

        echo ""
        echo "Node: $NODE"
        echo "  Ready:           $STATUS"
        echo "  Taints:          ${TAINT_LIST:-<none>}"
        echo "  Allocatable:     CPU=${ALLOC_CPU_MC}m  Mem=${ALLOC_MEM_MI}Mi  Pods=${ALLOC_PODS}"
        echo "  Requested:       CPU=${USED_CPU_MC}m  Mem=${USED_MEM_MI}Mi  Pods=${RUNNING_PODS}  (pod specs, not actual usage)"
        echo "  Available:       CPU=${AVAIL_CPU_MC}m  Mem=${AVAIL_MEM_MI}Mi  Pods=${AVAIL_PODS}  (scheduling headroom)"
        echo "  Can Schedule:    $SCHEDULE_STATUS"

        if [[ "$REASONS" == *"InsufficientCPU"* ]]; then
            show_overprovisioned_pods "$NODE" "cpu"
        elif [[ "$REASONS" == *"InsufficientMemory"* ]]; then
            show_overprovisioned_pods "$NODE" "memory"
        fi

        local SHORT_NAME=$(echo "$NODE" | cut -c1-44)
        printf "%-45s %8s %10s %8s %s\n" "$SHORT_NAME" "$AVAIL_CPU_MC" "$AVAIL_MEM_MI" "$AVAIL_PODS" "$SCHEDULE_STATUS" >> "$SUMMARY_FILE"
    done

    echo ""
    echo "=============================================================================="
    echo "SUMMARY TABLE"
    echo "=============================================================================="
    printf "%-45s %8s %10s %8s %s\n" "NODE" "CPU(m)" "MEM(Mi)" "PODS" "SCHEDULABLE"
    printf "%-45s %8s %10s %8s %s\n" "----" "------" "-------" "----" "-----------"
    grep " YES" "$SUMMARY_FILE" 2>/dev/null || true
    grep " NO" "$SUMMARY_FILE" 2>/dev/null || true

    echo ""
    echo "* = Requires tolerations (see below)"
    echo ""
    echo "NOTE: CPU/MEM values are from pod resource REQUESTS, not actual usage."
    echo "      Use 'kubectl top nodes' to see real-time usage metrics."
    echo ""
    echo "DaemonSet Requirements: CPU=${PREFLIGHT_CPU_REQUEST} (${DS_CPU_MC}m), Memory=${PREFLIGHT_MEMORY_REQUEST} (${DS_MEM_MI}Mi)"

    if [[ -n "$ALL_TAINTS_LIST" ]]; then
        echo ""
        echo "=============================================================================="
        echo "TAINTS FOUND"
        echo "=============================================================================="
        echo ""
        echo "The following taints were found in the cluster:"
        echo ""

        for taint in $ALL_TAINTS_LIST; do
            local KEY=$(echo "$taint" | cut -d: -f1)
            local EFFECT=$(echo "$taint" | cut -d: -f2)
            echo "  - $KEY ($EFFECT)"
        done
    fi
}

#
# Main
#

# Only validate config for install operations
if [ "$OPERATION" = "install" ]; then
  validate_config
fi

# Handle status operation
if [ "$OPERATION" = "status" ]; then
  if [ "$PLATFORM" = "k8s" ]; then
    k8s_status
  else
    docker_status
  fi
# Handle preflight operation (k8s only)
elif [ "$OPERATION" = "preflight" ]; then
  if [ "$PLATFORM" != "k8s" ]; then
    echo "Error: preflight operation is only available for k8s platform"
    exit 1
  fi
  preflight_check
else
  case "$PLATFORM" in
    docker)
      case "$OPERATION" in
        install)
          docker_install
          ;;
        uninstall)
          docker_uninstall
          ;;
      esac
      ;;
    k8s)
      case "$OPERATION" in
        install)
          k8s_install
          ;;
        uninstall)
          k8s_uninstall
          ;;
      esac
      ;;
  esac
fi

debug ""
echo "  Completed: $(date -u '+%Y-%m-%d %H:%M:%S UTC')   $VERSION"

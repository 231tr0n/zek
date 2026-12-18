#!/usr/bin/env bash
#
# e2e - end-to-end tests for the zek image.
#
# Builds nothing: point it at an image that already exists (make build).
# Most tests create their own main cluster (e2e-<test>), assert, then
# destroy it; a few tests also create short-lived helper clusters/networks.
#
# Usage:
#   ./e2e.sh [flags] [test ...]   run the given tests, or all of them
#
# Tests:
#   single-node    1 master, 0 workers: the smallest cluster still works,
#                  kubeadm's null kube-proxy conntrack limits were
#                  rewritten to numbers (patch_kube_proxy, both maxPerCore
#                  and min), node internals (containerd native/unpack,
#                  CNI dirs, bpffs, cgroupns/cgroup-driver, resolv,
#                  credentials), the preloaded kubeadm images are
#                  actually in the containerd store shipped in the image,
#                  the kubelet config handles the pod-level in-place
#                  vertical scaling gate per release (off before v1.38 so
#                  the effective gate is off and no pod carries actuated
#                  resources; omitted on v1.38+ where the gate is locked
#                  on), admission accounting stays within the node's own
#                  requests, and the image HEALTHCHECK reads the local
#                  daemons: healthy at rest (while NotReady without a
#                  CNI), unhealthy when containerd dies (docker keeps
#                  the container running) and healthy again after the
#                  restart, while a kubelet kill is healed by the
#                  supervisor inside the probe window so the verdict
#                  stays healthy
#   multi-master   3 masters: a create aborted after its first
#                  node leaves the LB reusable by the next up, then HA
#                  init/join behind the LB, all control-plane static pods
#                  (apiserver, etcd, scheduler, controller-manager)
#                  Running on every master, apiserver logs and a
#                  port-forward streaming through the LB, the LB
#                  container's HEALTHCHECK (haproxy stats page) turns
#                  healthy, 3 etcd members, quorum survives one stopped
#                  master and breaks on two, and an interrupted
#                  control-plane join on master-2 recovers without
#                  republishing credentials
#   multi-master-recovery
#                  2 masters + 1 worker: `zek down`/`up` restarts in
#                  dependency order incl. the LB and its live haproxy
#                  config, and workers scale with the LB present
#   topology       one master + LB created with --lb (the LB is the kubeadm
#                  endpoint): growing to two masters adds an etcd member and
#                  a backend line; scaling down to one keeps the LB and its
#                  endpoint (admin.conf and the cluster records untouched)
#                  and shrinks the
#                  backends; a removed or misplaced LB container is
#                  recreated by a bare up, and the cluster grows back after
#                  the scale-down
#   multi-worker   1 master + 2 workers: every node's kubelet/containerd
#                  work (hostNetwork DaemonSet lands on all 3 nodes), the
#                  inotify instance quota was raised for big clusters, each
#                  node's InternalIP is its docker IP on the cluster
#                  network, the node addresses are pinned at creation (the
#                  workers follow the master, .2/.3/.4, and the requested
#                  address is what docker hands back), and no pressure
#                  conditions are raised
#   flannel        install flannel, nodes go Ready, coredns rolls out,
#                  cross-node pod-to-pod ping, ClusterIP service routing,
#                  cluster DNS and external DNS forwarding
#   cilium         same with cilium (cilium CLI downloaded on demand,
#                  version matched to the cluster's k8s release)
#   smoke-1        the basic zek.sh surface: --version/--help, status,
#                  logs, kubectl exec
#                  (the `--` delimiter and stdin with -i), and the value
#                  flags in both spellings plus flag > env precedence
#   smoke-2        the functional --subnet/--master-ip/--pod-cidr probe
#                  plus address allocation: a throwaway one-master cluster
#                  is created with explicit values and the network, master
#                  address and node spec inspected; then narrow/offset
#                  subnets are exercised (worker walk, address exhaustion,
#                  an HA create whose LB address is outside the subnet) and
#                  a no-LB cluster is allowed to hand out <subnet>.10 to a
#                  worker
#   smoke-3        loud error paths (host/network/gateway/broadcast/
#                  outside IPs for masters and workers, workers landing on
#                  the LB address with multiple masters or --lb, subnet
#                  reuse, size
#                  bounds, trailing args, e2e selection incl. ZEK_TIMEOUT),
#                  entrypoint flags incl. node `--` and the kubectl wait
#                  timeout, the creds-less/bad-token join paths, every up
#                  spelling (including scaling workers up and back down),
#                  the refusal to scale masters without an LB or to
#                  retrofit --lb onto an existing cluster, leftover-LB
#                  cleanup on a no-LB create, the live-cluster --subnet
#                  mismatch, and entrypoint env-twin validation
#   smoke-4        the --timeout bound (a dead API and a node that never
#                  registers), start_node retry and give-up bounds,
#                  status/down on a stopped cluster (`-` health
#                  column), and recovery after each failure
#   smoke-5        clean on a stopped cluster and recreating a worker
#                  (new Node UID, same pinned address, the `starting`
#                  health verdict) with --image/--latest/--dns,
#                  --pod-cidr and --mounts, status with the API down,
#                  down/destroy removing a node detached from the network,
#                  and teardown with a user container on the network
#                  (including a failed node removal leaving it intact)
#   persistence-1  flannel + a workload pinned to the single worker, then
#                  recovery from docker stop/start of every node at once,
#                  a stopped worker, and a restarted master (same node
#                  UIDs, workload Ready, coredns rolled out again)
#   persistence-2  flannel + the same workload, then recovery from `zek
#                  down`/`up` and a kubelet crash, plus a missing or wrong
#                  failSwapOn or pod-level gate key (same nodes, workload
#                  Ready after each cycle; on v1.38+ a forced-off gate key
#                  is dropped instead)
#   recovery-1     crash-recovery paths: a NO_HOST_MODULES node, an
#                  interrupted worker join, lost master credentials (the
#                  republish), and a kubectl wait for the config
#   recovery-2     a late interrupted init that completes without a wipe,
#                  an early interrupted init/join that wipes and re-inits,
#                  and an interrupted control-plane setup (same wipe); an
#                  interrupted control-plane join on a second master is
#                  covered in multi-master instead
#
# Tests run in parallel: ZEK_E2E_JOBS tests at a time (each requested test
# owns a pre-allocated subnet, and most create their own main cluster;
# helper clusters/networks are short-lived). They share one scratch dir -
# only result/diag/kubeconfig files are per-test - and one docker daemon.
# Failures never abort the pool - all requested tests run, then diagnostics
# and the verdict are printed.
# ZEK_E2E_JOBS/ZEK_E2E_TIMEOUT/ZEK_TIMEOUT are validated before the
# stale-cluster sweep runs, so a bad value dies without destroying
# anything. ZEK_SUBNET is not an e2e flag: the runner pre-allocates one
# subnet per requested test (when ZEK_E2E_JOBS > 1) and passes it through to
# zek.sh (parallel `up` calls
# would otherwise race pick_subnet). ZEK_WORKERS/ZEK_MASTERS likewise
# pass straight through to `zek up` when set.
#
# Flags (anywhere among the test names; each has an env twin and the flag
# wins when both are set; value flags take --flag value or --flag=value):
#   --image IMAGE            image under test (ZEK_IMAGE, default zek:latest)
#   --timeout SECONDS        per-wait budget inside zek.sh (ZEK_TIMEOUT,
#                            1-86400, default 360)
#   --e2e-timeout SECONDS    budget for kubectl waits (ZEK_E2E_TIMEOUT,
#                            1-86400, default 360: leaves time for bring-up
#                            and cleanup inside the 10-minute CI job)
#   --e2e-tests LIST         comma separated test list (ZEK_E2E_TESTS; same
#                            as the args; cannot be combined with positional
#                            test names)
#   --e2e-jobs N             tests to run in parallel (ZEK_E2E_JOBS,
#                            1-64, default 2; 1 = serial)
#   --e2e-keep-on-fail       leave the failed cluster running for debugging
#                            (ZEK_E2E_KEEP_ON_FAIL=1; bare or =1)
#   --cilium-version VER     cilium version to install (ZEK_CILIUM_VERSION;
#                            default: match the cluster's k8s version
#                            against cilium's tested list, else newest
#                            stable release)
#
# Env: the env twin of every flag above - ZEK_IMAGE, ZEK_TIMEOUT,
#      ZEK_E2E_TIMEOUT, ZEK_E2E_TESTS, ZEK_E2E_JOBS, ZEK_E2E_KEEP_ON_FAIL,
#      ZEK_CILIUM_VERSION.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

ALL_TESTS=(single-node multi-master multi-master-recovery topology multi-worker flannel cilium smoke-1 smoke-2 smoke-3 smoke-4 smoke-5 persistence-1 persistence-2 recovery-1 recovery-2)

export ZEK_IMAGE="${ZEK_IMAGE:-zek:latest}"
export ZEK_TIMEOUT="${ZEK_TIMEOUT:-360}"
# Tests choose LB-backedness per command; an inherited ZEK_LB would silently
# turn the no-LB assertions (smoke-2/3) into LB clusters.
unset ZEK_LB
ZEK_E2E_TIMEOUT="${ZEK_E2E_TIMEOUT:-360}"
ZEK_E2E_JOBS="${ZEK_E2E_JOBS:-2}"
# Optional override; when empty the cilium test resolves a release that
# matches the cluster's k8s version (resolve_cilium_version below).
ZEK_CILIUM_VERSION="${ZEK_CILIUM_VERSION:-}"
# Bound for the node-Ready polls (nodes_ready_quick): the kubectl wait
# --timeout, long enough to ride out a readiness flip, short enough that
# wait_for's 2s retries re-check.
READY_POLL=10

log() { printf '\n[e2e] %s\n' "$*"; }
die() {
	printf '[e2e] ERROR: %s\n' "$*" >&2
	exit 1
}
fail() {
	printf '\n[e2e] FAIL: %s\n' "$*" >&2
	exit 1
}

usage() {
	die "usage: $0 [--image img] [--timeout s] [--e2e-timeout s] [--e2e-tests list] [--e2e-jobs n] [--e2e-keep-on-fail] [--cilium-version v] [single-node|multi-master|multi-master-recovery|topology|multi-worker|flannel|cilium|smoke-1|smoke-2|smoke-3|smoke-4|smoke-5|persistence-1|persistence-2|recovery-1|recovery-2]..."
}

# --- flag parsing and test selection ----------------------------------------
# Everything that is not a flag is a test name (validated below against
# ALL_TESTS).
requested=()
e2e_tests_set=0
while [[ $# -gt 0 ]]; do
	case "$1" in
		--image)
			[[ $# -ge 2 ]] || die "--image needs a value"
			ZEK_IMAGE="$2"
			shift 2
			;;
		--image=*) ZEK_IMAGE="${1#*=}" && shift ;;
		--timeout)
			[[ $# -ge 2 ]] || die "--timeout needs a value"
			ZEK_TIMEOUT="$2"
			shift 2
			;;
		--timeout=*) ZEK_TIMEOUT="${1#*=}" && shift ;;
		--e2e-timeout)
			[[ $# -ge 2 ]] || die "--e2e-timeout needs a value"
			ZEK_E2E_TIMEOUT="$2"
			shift 2
			;;
		--e2e-timeout=*) ZEK_E2E_TIMEOUT="${1#*=}" && shift ;;
		--e2e-tests)
			[[ $# -ge 2 ]] || die "--e2e-tests needs a value"
			ZEK_E2E_TESTS="$2"
			e2e_tests_set=1
			shift 2
			;;
		--e2e-tests=*)
			ZEK_E2E_TESTS="${1#*=}"
			e2e_tests_set=1
			shift
			;;
		--e2e-jobs)
			[[ $# -ge 2 ]] || die "--e2e-jobs needs a value"
			ZEK_E2E_JOBS="$2"
			shift 2
			;;
		--e2e-jobs=*) ZEK_E2E_JOBS="${1#*=}" && shift ;;
		--cilium-version)
			[[ $# -ge 2 ]] || die "--cilium-version needs a value (check --cilium-version/ZEK_CILIUM_VERSION)"
			[[ -n ${2:-} ]] || die "--cilium-version needs a value (check --cilium-version/ZEK_CILIUM_VERSION)"
			ZEK_CILIUM_VERSION="$2"
			shift 2
			;;
		--cilium-version=*)
			ZEK_CILIUM_VERSION="${1#*=}"
			[[ -n ${ZEK_CILIUM_VERSION} ]] \
				|| die "--cilium-version needs a value (check --cilium-version/ZEK_CILIUM_VERSION)"
			shift
			;;
		--e2e-keep-on-fail | --e2e-keep-on-fail=1)
			ZEK_E2E_KEEP_ON_FAIL=1
			shift
			;;
		--e2e-keep-on-fail=*) die "--e2e-keep-on-fail is a boolean; use --e2e-keep-on-fail (or --e2e-keep-on-fail=1)" ;;
		*)
			requested+=("$1")
			shift
			;;
	esac
done
# An explicit --e2e-tests (flag or env) with positional tests is
# ambiguous (which one wins?); an empty one would silently run the whole
# suite instead of the requested list. Die before anything runs.
if [[ ${e2e_tests_set} -eq 1 ]]; then
	[[ -n ${ZEK_E2E_TESTS} ]] || die "--e2e-tests needs a non-empty value"
	[[ ${#requested[@]} -eq 0 ]] \
		|| die "--e2e-tests and positional test names are mutually exclusive"
elif [[ -n ${ZEK_E2E_TESTS+x} ]]; then
	# Set-but-empty would silently run the whole suite below; die like the
	# flag form. Unset runs all tests.
	[[ -n ${ZEK_E2E_TESTS} ]] || die "ZEK_E2E_TESTS needs a non-empty value"
	[[ ${#requested[@]} -eq 0 ]] \
		|| die "ZEK_E2E_TESTS and positional test names are mutually exclusive"
fi
# Numeric bounds before anything with side effects: the stale-cluster
# sweep destroys clusters, and the scratch dir (below) needs the EXIT
# trap armed first, so a bad value must die here - not after the sweep.
{ [[ ${ZEK_E2E_JOBS} =~ ^[1-9][0-9]*$ ]] && [[ ${#ZEK_E2E_JOBS} -le 2 ]] \
	&& ((10#${ZEK_E2E_JOBS} <= 64)); } \
	|| die "ZEK_E2E_JOBS must be an integer 1-64 (got '${ZEK_E2E_JOBS}')"
{ [[ ${ZEK_E2E_TIMEOUT} =~ ^[1-9][0-9]*$ ]] && [[ ${#ZEK_E2E_TIMEOUT} -le 5 ]] \
	&& ((10#${ZEK_E2E_TIMEOUT} <= 86400)); } \
	|| die "ZEK_E2E_TIMEOUT must be an integer 1-86400 (got '${ZEK_E2E_TIMEOUT}')"
{ [[ ${ZEK_TIMEOUT} =~ ^[1-9][0-9]*$ ]] && [[ ${#ZEK_TIMEOUT} -le 5 ]] \
	&& ((10#${ZEK_TIMEOUT} <= 86400)); } \
	|| die "ZEK_TIMEOUT must be an integer 1-86400 (got '${ZEK_TIMEOUT}')"
# Off means unset/0 (the runner only checks -eq 1); anything else is a
# typo that would silently disable keeping (the flag form already dies on
# any value but bare/=1).
[[ ${ZEK_E2E_KEEP_ON_FAIL:-0} == 0 || ${ZEK_E2E_KEEP_ON_FAIL} == 1 ]] \
	|| die "ZEK_E2E_KEEP_ON_FAIL must be 0 or 1 (got '${ZEK_E2E_KEEP_ON_FAIL}')"
[[ -n ${ZEK_IMAGE} ]] || die "--image needs a value (check --image/ZEK_IMAGE)"
if [[ ${#requested[@]} -eq 0 ]]; then
	if [[ -n ${ZEK_E2E_TESTS:-} ]]; then
		IFS=',' read -ra requested <<< "${ZEK_E2E_TESTS}"
	else
		requested=("${ALL_TESTS[@]}")
	fi
fi
# Validate names and reject duplicates: two jobs with the same test would
# fight over one cluster name, subnet and containers.
declare -A seen_tests=()
for test_name in "${requested[@]}"; do
	case " ${ALL_TESTS[*]} " in
		*" ${test_name} "*) ;;
		*) usage ;;
	esac
	[[ -z ${seen_tests[${test_name}]:-} ]] || die "test '${test_name}' requested twice"
	seen_tests[${test_name}]=1
done

docker image inspect "${ZEK_IMAGE}" > /dev/null 2>&1 \
	|| die "image ${ZEK_IMAGE} not found (run: make build)"

# --- scratch space for downloaded CLIs and kubeconfigs ----------------------
WORK_DIR=$(mktemp -d)
BIN_DIR="${WORK_DIR}/bin"
mkdir -p "${BIN_DIR}"
PATH="${BIN_DIR}:${PATH}"
export PATH

# Arm the scratch-dir trap before anything else can die: cluster
# lifecycle and failure diagnostics live in each job's own EXIT trap
# (job_exit below); the top-level trap only owns the scratch dir.
# Leaked clusters from a hard crash are swept by the stale-cluster pass
# at the start of the next run.
cleanup() {
	local st=$?
	trap - EXIT
	rm -rf "${WORK_DIR}"
	exit "${st}"
}
trap cleanup EXIT

# --- helpers ----------------------------------------------------------------
# The image under test is normally a :latest tag (CI builds <repo>:latest and
# the local default is zek:latest), so exercise zek.sh's --latest path. A
# custom non-latest tag keeps going through ZEK_IMAGE unchanged.
ZEK_LATEST_ARGS=()
[[ ${ZEK_IMAGE} == *:latest ]] && ZEK_LATEST_ARGS=(--latest)
# zk <cluster> <args...> - ./zek.sh pinned to a cluster.
zk() { ./zek.sh --cluster "$1" "${ZEK_LATEST_ARGS[@]}" "${@:2}"; }

up_cluster() { # cluster workers masters
	local cluster=$1 workers=$2 masters=$3
	zk "${cluster}" up --workers "${workers}" --masters "${masters}"
}

# || true: the sweep and the per-job cleanup call this for clusters that
# may not exist; a genuinely failed destroy leaves containers for the next
# sweep to report. smoke-5 asserts a real destroy separately.
destroy() { ./zek.sh --cluster "$1" destroy > /dev/null 2>&1 || true; }

# A static-IP start can race the previous endpoint's cleanup and fail
# with "Address already in use"; retry before giving up - same race and
# retry as start_node in zek.sh.
start_containers() { # name...
	local out
	for _ in {1..10}; do
		if out=$(docker start "$@" 2>&1); then
			return 0
		fi
		sleep 2
	done
	printf '%s\n' "${out}" >&2
	return 1
}

# docker network connect --ip races the same asynchronous endpoint cleanup
# as start_node; retry briefly before failing a test.
connect_static_ip() { # network container ip
	local out
	for _ in {1..10}; do
		if out=$(docker network connect --ip "$3" "$1" "$2" 2>&1); then
			return 0
		fi
		sleep 1
	done
	printf '%s\n' "${out}" >&2
	return 1
}

# Running node/LB containers on a cluster network. User containers attached
# to the network are not part of the cluster and must not be counted.
running_node_count() {
	docker ps --format '{{.Names}}' -f "network=$1-net" 2> /dev/null \
		| grep -cE "^$1-(master-[0-9]+|worker-[0-9]+|lb)$" || true
}

# All containers attached to a cluster network, user containers included;
# `running_node_count` is the zek-owned subset.
network_containers() { docker ps -a --format '{{.Names}}' -f "network=$1-net"; }

# A container's address on its cluster network, and the address it was
# created with: a container docker allocated from its dynamic pool carries
# no IPAMConfig (this reads back empty), a static one holds the requested
# address (the `--ip` zek.sh passes for every node) - the one that survives
# a docker daemon restart or a host reboot.
container_ip() { # container
	docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"
}
container_ip_requested() { # container
	docker inspect -f '{{range .NetworkSettings.Networks}}{{with .IPAMConfig}}{{.IPv4Address}}{{end}}{{end}}' "$1"
}

assert_eq() { # desc want got
	local desc=$1 want=$2 got=$3
	[[ ${want} == "${got}" ]] || fail "${desc}: want '${want}', got '${got}'"
}

assert_cmd() { # desc want cmd args... (runs cmd, fails hard if it errors)
	local desc=${1} want=${2} got
	shift 2
	got=$("$@") || fail "${desc}: '$*' failed"
	assert_eq "${desc}" "${want}" "${got}"
}

# Every loud-error promise in the scripts: the command must fail AND its
# merged output must name the problem, so a silent failure or a wrong
# message both get caught.
assert_die() { # desc want-substring cmd args...
	local desc=${1} want=${2} got
	shift 2
	if got=$("$@" 2>&1); then
		fail "${desc}: expected an error, got success: ${got}"
	fi
	[[ ${got} == *"${want}"* ]] \
		|| fail "${desc}: want an error mentioning '${want}', got: ${got}"
}

# Assert start_existing_nodes' dependency-safe start order from an `up` run's
# log: load balancer first, then masters in index order, then workers.
assert_restart_order() { # cluster want-order up-output
	local cluster=$1 want=$2 up_out=$3 got
	got=$(printf '%s\n' "${up_out}" | grep -oE "starting ${cluster}-[a-z0-9-]+" | paste -sd' ' - || true)
	assert_eq "${cluster}: restart order" "${want}" "${got}"
}

wait_for() { # desc timeout-secs func args...
	local desc=$1 timeout=$2 deadline
	shift 2
	deadline=$((SECONDS + timeout))
	until "$@" > /dev/null 2>&1; do
		[[ ${SECONDS} -lt ${deadline} ]] || fail "timed out after ${timeout}s waiting for: ${desc}"
		# Readiness flips land within seconds, so 2s is enough (a 5s gap
		# used to add dead time to every wait in the suite).
		sleep 2
	done
	log "ok: ${desc}"
}

readyz_ok() {
	zk "$1" kubectl get --raw='/readyz' --request-timeout=5s 2> /dev/null | grep -qx ok
}

# Consecutive failures, not one: a single blip while the LB reshuffles its
# backends must not pass for the stable quorum loss this proves.
readyz_down() { # cluster
	local _
	for _ in 1 2 3; do
		# shellcheck disable=SC2310
		if readyz_ok "$1"; then
			return 1
		fi
		sleep 2
	done
	return 0
}

nodes_ready_quick() {
	zk "$1" kubectl wait --for=condition=Ready node --all \
		--timeout="${READY_POLL}s" > /dev/null 2>&1
}

wait_nodes_ready() {
	wait_for "all nodes Ready on $1" "${ZEK_E2E_TIMEOUT}" nodes_ready_quick "$1"
}

node_status_is() { # cluster node want(True|False)
	local cluster=$1 node=$2 want=$3 got
	# First of the many disabled warnings in this file: these predicates
	# call zk/kubectl inside $( ), where errexit does not propagate, and
	# the tool flags every such call as a possibly-hidden failure.
	# Each site is handled explicitly (|| return 1, or the caller's
	# wait_for/assert_eq decides), so the directive is intentional here
	# and repeated per site the same way.
	# shellcheck disable=SC2310
	got=$(zk "${cluster}" kubectl --request-timeout=10s get node "${node}" \
		-o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2> /dev/null) || return 1
	# A dead kubelet's node flips Ready=Unknown after the grace period and
	# stays there, so wanting False means "anything but Ready".
	if [[ ${want} == False ]]; then
		[[ ${got} != True ]]
	else
		[[ ${got} == "${want}" ]]
	fi
}

node_count() { zk "$1" kubectl --request-timeout=10s get nodes --no-headers | wc -l; }

node_count_is() { # cluster want
	local cluster=$1 want=$2 got
	got=$(node_count "${cluster}")
	[[ ${got} -eq ${want} ]]
}

ready_false_count() {
	# shellcheck disable=SC2310
	zk "$1" kubectl --request-timeout=10s get nodes \
		-o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' \
		| grep -c False || true
}
ready_false_count_is() { # cluster want
	local got
	got=$(ready_false_count "$1")
	[[ ${got} -eq $2 ]]
}

# Kubelet's pressure alarms (Memory/Disk/PID) are False on every node.
# An empty or partially-reported condition set - kubelet still starting
# up, API still settling - does not count, so wait_for polls this.
pressure_clear() {
	local got line
	# shellcheck disable=SC2310
	got=$(zk "$1" kubectl --request-timeout=10s get nodes \
		-o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="MemoryPressure")].status} {.status.conditions[?(@.type=="DiskPressure")].status} {.status.conditions[?(@.type=="PIDPressure")].status}{"\n"}{end}' \
		2> /dev/null) || return 1
	# One line per node, each exactly "False False False"; an empty
	# capture reads as a single empty line and fails the match.
	while IFS= read -r line; do
		[[ ${line} == "False False False" ]] || return 1
	done <<< "${got}"
}

# A DaemonSet is fully rolled out: every scheduled pod reports Ready.
# desiredNumberScheduled is 0 only while the DS object is still settling,
# so a zero never counts as ready.
ds_ready() { # cluster ds-name
	local want ready
	# shellcheck disable=SC2310
	want=$(zk "$1" kubectl --request-timeout=10s -n kube-system get ds "$2" \
		-o jsonpath='{.status.desiredNumberScheduled}' 2> /dev/null) || return 1
	# shellcheck disable=SC2310
	ready=$(zk "$1" kubectl --request-timeout=10s -n kube-system get ds "$2" \
		-o jsonpath='{.status.numberReady}' 2> /dev/null) || return 1
	[[ -n ${want} && ${want} != 0 && ${ready} == "${want}" ]]
}

# The detached kubectl port-forward started by test_multi_master is
# answering: wget through it must return the pod's page (the forward
# runs inside the given container, so the fetch happens there too).
pf_serves() { # container
	docker exec "$1" wget -qO- --timeout=20 http://127.0.0.1:8090/ \
		2> /dev/null | grep -q pf-ok
}

# (Re)start the detached port-forward for the e2e-pf pod inside the given
# cluster's master-1; its log lands in /tmp/e2e-pf.log there for the retry
# path below to dump. -d keeps it alive detached (it is polled, so startup
# latency does not matter).
start_port_forward() { # cluster
	docker exec -d "$1-master-1" env KUBECONFIG=/etc/kubernetes/admin.conf \
		sh -c 'kubectl port-forward --address 0.0.0.0 pod/e2e-pf 8090:80 > /tmp/e2e-pf.log 2>&1'
}

# True once the forward serves (60s of 2s polls, like wait_for but
# non-fatal so the caller can retry the establishment first).
poll_port_forward() { # cluster
	local deadline=$((SECONDS + 60))
	# shellcheck disable=SC2310
	until pf_serves "$1-master-1"; do
		[[ ${SECONDS} -lt ${deadline} ]] || return 1
		sleep 2
	done
}

# podCIDR of smoke-2's throwaway probe cluster: the controller-manager
# stamps spec.podCIDR onto the node seconds after it registers, so this is
# polled (wait_for) instead of read once. The argument is the full
# "<cluster>--flags" probe cluster name.
probe_pod_cidr() { # probe-cluster
	docker exec "$1-master-1" env KUBECONFIG=/etc/kubernetes/admin.conf \
		kubectl get node "$1-master-1" -o jsonpath='{.spec.podCIDR}' \
		2> /dev/null
}
# probe_pod_cidr_is assumes a /16 cluster CIDR (the allocator hands out
# /24 node slices; the probe cluster always uses a /16).
probe_pod_cidr_is() { # cluster want-cluster-cidr
	local got
	got=$(probe_pod_cidr "$1")
	# spec.podCIDR is the node's own slice carved out of the cluster
	# CIDR, never the flag value verbatim: the allocator hands out the
	# lowest free block (/24 for the default IPv4 node mask), and the
	# probe's single node is the first, so it gets "$2"'s first /24.
	[[ ${got} == "${2%.*}.0/24" ]]
}

node_uids() {
	zk "$1" kubectl --request-timeout=10s get nodes \
		-o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}{"\n"}{end}' | sort
}

# Live stacked-etcd membership, not just the static-pod count: a failed
# member removal can leave the pod gone but the member record behind.
etcd_member_count() { # cluster
	# shellcheck disable=SC2310
	zk "$1" kubectl -n kube-system exec "etcd-$1-master-1" -- etcdctl \
		--endpoints=https://127.0.0.1:2379 \
		--cacert=/etc/kubernetes/pki/etcd/ca.crt \
		--cert=/etc/kubernetes/pki/etcd/server.crt \
		--key=/etc/kubernetes/pki/etcd/server.key \
		member list 2> /dev/null | grep -c . || true
}
etcd_member_count_is() { # cluster want
	local got
	got=$(etcd_member_count "$1")
	[[ ${got} -eq $2 ]]
}

# Backends currently configured in the LB.
lb_backend_ips() { # cluster
	docker exec "$1-lb" sh -c \
		"sed -n 's/^[[:space:]]*server cp[0-9]* \\([^:]*\\):6443.*/\\1/p' /etc/haproxy/haproxy.cfg" \
		| sort
}
lb_backend_count() { # cluster
	lb_backend_ips "$1" | wc -l
}
lb_backend_count_is() { # cluster want
	local got
	got=$(lb_backend_count "$1")
	[[ ${got} -eq $2 ]]
}
lb_has_backend() { # cluster ip
	docker exec "$1-lb" grep -qF " $2:6443 " /etc/haproxy/haproxy.cfg
}

pod_phase() { # cluster pod-name
	# No stderr suppression: a missing/broken pod must surface
	# kubectl's error next to the assertion failure that follows.
	zk "$1" kubectl --request-timeout=10s -n kube-system get pod "$2" -o jsonpath='{.status.phase}'
}
pod_phase_is() { # cluster pod-name want
	local got
	# shellcheck disable=SC2310
	got=$(pod_phase "$1" "$2" 2> /dev/null) || return 1
	[[ ${got} == "$3" ]]
}

# Terminal phase of the default-namespace service test pod: either
# outcome ends the wait - the log assertions that follow decide.
svc_test_done() { # cluster
	local phase
	# shellcheck disable=SC2310
	phase=$(zk "$1" kubectl --request-timeout=10s get pod svc-test -o jsonpath='{.status.phase}' 2> /dev/null) \
		|| return 1
	[[ ${phase} == Succeeded || ${phase} == Failed ]]
}

container_running() {
	local state
	state=$(docker inspect -f '{{.State.Running}}' "$1" 2> /dev/null) || state=false
	[[ ${state} == true ]]
}

# The image's HEALTHCHECK verdict (docker ps cannot format .State.Health).
# A failed inspect leaves the output empty; health_is then compares false and
# wait_for retries.
docker_health() { # container -> healthy|unhealthy|starting|empty
	docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2> /dev/null
}

health_is() { # container want(healthy|unhealthy)
	local container=$1 want=$2 got
	got=$(docker_health "${container}")
	[[ ${got} == "${want}" ]]
}

# containerd is no longer running inside the container (pkill sends the
# signal; this waits for the process to actually be gone before a restart
# would race the dying one for the socket).
containerd_gone() { # container
	! docker exec "$1" pgrep -x containerd > /dev/null 2>&1
}

# The container stopped (any exit code); polling avoids racing its setup.
# A permanently missing container never satisfies this (inspect fails),
# so it only fits containers known to exist.
container_exited() { # container
	local state
	state=$(docker inspect -f '{{.State.Running}}' "$1" 2> /dev/null) || return 1
	[[ ${state} == false ]]
}

# A node container's resolv.conf carries the given nameserver line.
resolv_has_nameserver() { # container ip
	docker exec "$1" grep -q "^nameserver $2$" /etc/resolv.conf 2> /dev/null
}

# A node container's resolv.conf was rewritten by node_setup and has at
# least one nameserver, none empty and none Docker's loopback stub. The
# rewrite truncates the file to "search ." plus nameserver lines, so the
# absence of Docker's comment header proves node_setup ran. That matters
# when the node was started with --dns: Docker pre-populates a non-loopback
# nameserver (and even "search .") before node_setup ever runs.
resolv_dns_ok() { # container
	docker exec "$1" awk '
		/^#/ { docker = 1 }
		$0 == "search ." { rewritten = 1 }
		$1 == "nameserver" {
			if (NF < 2 || $2 ~ /^127\./) bad = 1
			found = 1
		}
		END { exit !(rewritten && found && !bad && !docker) }
	' /etc/resolv.conf 2> /dev/null
}

# Is the apiserver inside a master container serving? (no CNI needed)
master_readyz() { # cluster master-index
	docker exec "${1}-master-${2}" curl -skf -m 5 https://127.0.0.1:6443/readyz 2> /dev/null \
		| grep -qx ok
}

# Is the kubelet process alive inside the node container? Match the flags
# it was started with, not comm or argv[0]: older glibc kubelets run through
# gcompat's musl loader (comm ld-musl-x86_64, argv[0] a full path), while
# v1.38 ships a static binary (comm/argv[0] "kubelet").
kubelet_running() { # container
	docker exec "$1" pgrep -f "kubelet --config" > /dev/null 2>&1
}

# The kubelet config carries failSwapOn: false - the supervisor rewrites
# a wrong value and appends the key when kubeadm's file lacks it, right
# before every kubelet start (ensure_kubelet_config).
kubelet_failswapon() { # container
	docker exec "$1" grep -q '^failSwapOn:[[:space:]]*false' /var/lib/kubelet/config.yaml
}

# Whether this node's kubelet still allows turning the pod-level in-place
# vertical scaling gate off: pre-v1.38 it does, while v1.38 graduates the
# feature to GA and locks the gate on (setting false in the config panics the
# kubelet at startup). Fail loudly on an unreadable/unexpected version rather
# than silently testing the wrong release branch.
kubelet_allows_podlevel_gate_off() { # container
	local version major minor
	version=$(docker exec "$1" kubelet --version 2> /dev/null) \
		|| fail "$1: cannot determine kubelet version"
	[[ ${version} =~ Kubernetes[[:space:]]+v([0-9]+)\.([0-9]+) ]] \
		|| fail "$1: unexpected kubelet version '${version}'"
	major=${BASH_REMATCH[1]}
	minor=${BASH_REMATCH[2]}
	((10#${major} == 1 && 10#${minor} < 38))
}

# Same, for the pod-level in-place vertical scaling gate (pre-v1.38 only):
# with the gate on the kubelet publishes a cgroup read it cannot isolate (the
# node shares the host cgroup hierarchy) as every pod's pod-level actuated
# cpu, and counts it into the node's admission accounting until new pods are
# rejected OutOfcpu.
kubelet_podlevel_gate_off() { # container
	docker exec "$1" grep -q '^  InPlacePodLevelResourcesVerticalScaling:[[:space:]]*false' \
		/var/lib/kubelet/config.yaml
}

# Force the pod-level gate into the existing featureGates block (creating the
# block only when absent), mirroring how a stale kubeadm/entrypoint config
# would carry it without adding a duplicate top-level key.
kubelet_set_podlevel_gate() { # container true|false
	local value=$2
	[[ ${value} == true || ${value} == false ]] \
		|| die "internal error: invalid pod-level gate value '${value}'"
	docker exec "$1" sh -c '
		f=/var/lib/kubelet/config.yaml
		sed -i "s/^featureGates:[[:space:]]*\\({}\\|null\\)[[:space:]]*$/featureGates:/" "$f"
		if ! grep -q "^featureGates:" "$f"; then
			printf "\nfeatureGates:\n  InPlacePodLevelResourcesVerticalScaling: %s\n" "$1" >> "$f"
		elif ! grep -q "^  InPlacePodLevelResourcesVerticalScaling:" "$f"; then
			sed -i "/^featureGates:/s/$/\n  InPlacePodLevelResourcesVerticalScaling: $1/" "$f"
		else
			sed -i "s/^  InPlacePodLevelResourcesVerticalScaling:.*/  InPlacePodLevelResourcesVerticalScaling: $1/" "$f"
		fi
	' _ "${value}"
}

# On v1.38+ the gate cannot be disabled, and a config that still asks for
# false must be cleaned up by the supervisor instead. Distinguish grep's
# no-match status (1) from an unreadable/missing file (2): only 1 passes.
kubelet_podlevel_gate_absent() { # container
	docker exec "$1" sh -c '
		grep -q "InPlacePodLevelResourcesVerticalScaling" /var/lib/kubelet/config.yaml
		[ $? -eq 1 ]
	'
}

kubelet_healthz_ok() { # container
	docker exec "$1" curl -sf -m 2 http://127.0.0.1:10248/healthz 2> /dev/null \
		| grep -qx ok
}

# The gate the *running* kubelet reports through its own /configz (over the
# API proxy): the config file is only what the kubelet was handed, and this
# is what it actually applied. Prints nothing when the gate is unset (the
# feature gate's default), which is a failure on releases where we keep the
# gate off.
kubelet_gate() { # cluster node gate
	# shellcheck disable=SC2310
	zk "$1" kubectl get --raw "/api/v1/nodes/$2/proxy/configz" \
		| grep -o "\"$3\":[a-z]*" | cut -d: -f2 || true
}
kubelet_gate_is() { # cluster node gate want
	local cluster=$1 node=$2 gate=$3 want=$4 got
	got=$(kubelet_gate "${cluster}" "${node}" "${gate}")
	[[ ${got} == "${want}" ]]
}

# How many pods carry a pod-level actuated cpu (status.resources) - the value
# the kubelet writes and then counts into admission only while the gate above
# is on, so it must stay 0. A pod with no value writes an empty line, which
# the grep drops (and `|| true` keeps grep's "no match" exit status out of
# assert_cmd's way).
pods_with_podlevel_status() { # cluster
	# shellcheck disable=SC2310
	zk "$1" kubectl get pods -A \
		-o jsonpath='{range .items[*]}{.status.resources.requests.cpu}{"\n"}{end}' \
		| grep -c '[0-9]' || true
}

# The reason the kubelet rejected a pod (OutOfcpu, OutOfmemory, ...): a phase
# of Failed cannot tell a rejection from a container that merely failed to
# start, and a *pending* pod does not carry a reason at all.
pod_reason() { # cluster pod-name
	zk "$1" kubectl -n kube-system get pod "$2" -o jsonpath='{.status.reason}'
}
pod_reason_is() { # cluster pod-name want
	local cluster=$1 pod=$2 want=$3 got
	got=$(pod_reason "${cluster}" "${pod}")
	[[ ${got} == "${want}" ]]
}

# Cpu requests (millicores) of every pod placed on a node that the kubelet
# still accounts for. Terminal (Failed) pods are excluded because the kubelet
# drops them from accounting, not because they were never admitted. This is
# the sum the kubelet's own admission accounting must stay within: it counts
# the same requests, tracked separately.
node_cpu_requests_m() { # cluster node
	zk "$1" kubectl get pods -A \
		--field-selector "spec.nodeName=$2,status.phase!=Failed" \
		-o jsonpath='{range .items[*].spec.containers[*]}{.resources.requests.cpu}{"\n"}{end}' \
		| awk '/[0-9]/ {
			if ($0 ~ /m$/) { sub(/m$/, ""); total += $0 }
			else { total += $0 * 1000 }
		} END { print total + 0 }'
}

# The `used` (millicores) from the kubelet's last cpu admission rejection on
# a node: it logs "Node didn't have enough resource: cpu, requested: N,
# used: N, capacity: N", and `used` there is the kubelet's own view of what
# the node already carries.
node_admission_used_m() { # container
	docker exec "$1" sh -c 'grep "resource: cpu" /var/log/kubelet.log | tail -1' \
		| sed -n 's/.*used: \([0-9]*\).*/\1/p'
}

# ...which must not exceed what the node's pods ask for, plus slack for the
# actuated bookkeeping being a coarser number than the sum of the specs.
# The gate turned that accounting into an inflation that blew past the
# node's capacity instead, and every pod created afterwards was rejected,
# so this bound is what a regression breaks first.
assert_admission_within_requests() { # cluster node
	local cluster=$1 node=$2 used requests
	used=$(node_admission_used_m "${node}")
	requests=$(node_cpu_requests_m "${cluster}" "${node}")
	[[ -n ${used} ]] \
		|| fail "${cluster}: no cpu admission rejection in ${node}'s kubelet log"
	[[ ${used} -le $((requests + 1000)) ]] \
		|| fail "${cluster}: kubelet admission used ${used}m, over ${node}'s ${requests}m of pod requests + 1000m slack"
}

# Container log contains a fixed string (our [zek] markers). grep -c
# reads the whole log: `grep -q` exits at the match, and under pipefail a
# still-streaming docker logs then dies with a spurious SIGPIPE 141 that
# fails the check even though the marker was there.
log_has() { # container text
	docker logs "$1" 2>&1 | grep -cF "$2" > /dev/null
}

# More occurrences of fixed TEXT in the container log than MIN-COUNT:
# docker logs is cumulative across restarts, so log_has would also match
# a line from the initial start. Use this when the restart itself must
# have logged again.
log_count_grew() { # container text min-count
	local count
	count=$(docker logs "$1" 2>&1 | grep -cF "$2" || true)
	[[ ${count} -gt $3 ]]
}

# The master published a complete credential set (admin.conf is last).
creds_published() { # cluster
	docker exec "${1}-master-1" test -s /etc/cluster/admin.conf
}

# Fill CLONE_ARGS with docker run args reproducing container $1's host
# config, for cloning a node with small overrides. Derived from the live
# container via docker inspect, so it tracks zek.sh's NODE_ARGS
# automatically instead of duplicating them in the test. Splits inspect
# output on whitespace like the MOUNTS parsing in zek.sh does - values
# containing spaces are not supported on either side.
node_clone_args() { # container
	CLONE_ARGS=()
	local container=$1 is_privileged cgroupns_mode network_mode bind_mount tmpfs_entry dns_server
	is_privileged=$(docker inspect -f '{{.HostConfig.Privileged}}' "${container}")
	[[ ${is_privileged} == true ]] && CLONE_ARGS+=(--privileged)
	cgroupns_mode=$(docker inspect -f '{{.HostConfig.CgroupnsMode}}' "${container}")
	[[ -n ${cgroupns_mode} ]] && CLONE_ARGS+=(--cgroupns "${cgroupns_mode}")
	network_mode=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "${container}")
	CLONE_ARGS+=(--network "${network_mode}")
	for bind_mount in $(docker inspect -f '{{range .HostConfig.Binds}}{{.}} {{end}}' "${container}"); do
		CLONE_ARGS+=(-v "${bind_mount}")
	done
	for tmpfs_entry in $(docker inspect -f '{{range $k, $v := .HostConfig.Tmpfs}}{{$k}} {{end}}' "${container}"); do
		CLONE_ARGS+=(--tmpfs "${tmpfs_entry}")
	done
	for dns_server in $(docker inspect -f '{{range .HostConfig.DNS}}{{.}} {{end}}' "${container}"); do
		CLONE_ARGS+=(--dns "${dns_server}")
	done
}

web_info() {
	zk "$1" kubectl -n default get pod -l app=web \
		-o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}@{.spec.nodeName}{"\n"}{end}'
}

kubeconfig() { # cluster -> prints path to its admin.conf
	local out="${WORK_DIR}/kubeconfig-$1.conf"
	docker exec "$1-master-1" cat /etc/kubernetes/admin.conf > "${out}" \
		|| die "cannot read admin.conf from $1-master-1"
	printf '%s\n' "${out}"
}

wait_coredns() {
	zk "$1" kubectl -n kube-system rollout status deploy/coredns \
		--timeout="${ZEK_E2E_TIMEOUT}s"
}

# Two busybox pods pinned to different nodes, pinged across the overlay.
# The second pod rides the master (with a toleration for the
# control-plane taint, like the hostcheck DaemonSet below) so a cluster
# with a single worker still proves cross-node routing - the overlay
# tunnel is between node netns and does not care about node roles.
netcheck() {
	local cluster=$1 ip_a ip_b
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "v1",
  kind: "Pod",
  metadata: {
    name: "net-a",
  },
  spec: {
    nodeSelector: {
      kubernetes.io/hostname: "${cluster}-worker-1",
    },
    restartPolicy: "Never",
    containers: [{
      name: "app",
      image: "busybox:latest",
      command: [
        "sleep",
        "600",
      ],
    }],
  },
}
EOF
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "v1",
  kind: "Pod",
  metadata: {
    name: "net-b",
  },
  spec: {
    nodeSelector: {
      kubernetes.io/hostname: "${cluster}-master-1",
    },
    tolerations: [{
      operator: "Exists",
    }],
    restartPolicy: "Never",
    containers: [{
      name: "app",
      image: "busybox:latest",
      command: [
        "sleep",
        "600",
      ],
    }],
  },
}
EOF
	zk "${cluster}" kubectl wait --for=condition=Ready pod/net-a pod/net-b \
		--timeout="${ZEK_E2E_TIMEOUT}s"
	ip_a=$(zk "${cluster}" kubectl get pod net-a -o jsonpath='{.status.podIP}')
	ip_b=$(zk "${cluster}" kubectl get pod net-b -o jsonpath='{.status.podIP}')
	log "ping ${ip_a} -> ${ip_b}"
	# shellcheck disable=SC2310
	zk "${cluster}" kubectl exec net-a -- ping -c 3 "${ip_b}" > /dev/null \
		|| fail "${cluster}: cross-node ping net-a -> net-b failed"
	log "ping ${ip_b} -> ${ip_a}"
	# shellcheck disable=SC2310
	zk "${cluster}" kubectl exec net-b -- ping -c 3 "${ip_a}" > /dev/null \
		|| fail "${cluster}: cross-node ping net-b -> net-a failed"
	zk "${cluster}" kubectl delete pod net-a net-b --wait=false > /dev/null
}

# Service + cluster DNS: kube-proxy's ClusterIP path in front of a pod,
# and coredns (rolled out before this runs) answering for both the
# service name and kubernetes.default.svc.cluster.local - 10.96.0.1,
# the first IP of kubeadm's default service subnet (the entrypoint only
# overrides podSubnet). The test pod resolves e2e-svc through coredns
# and reaches svc-a through the ClusterIP, so a pass needs DNS +
# kube-proxy + the overlay datapath together. The final lookup of a
# public name proves coredns's upstream forwarding: it fails if the
# node's resolv.conf points at the docker stub 127.0.0.11 (the bug
# ensure_resolv_conf removes) or the forwarders are broken in any other
# way.
svccheck() {
	local cluster=$1 out
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "v1",
  kind: "Pod",
  metadata: {
    name: "svc-a",
    labels: {
      app: "e2e-svc-a",
    },
  },
  spec: {
    restartPolicy: "Never",
    containers: [{
      name: "app",
      image: "busybox:latest",
      command: [
        "sh",
        "-c",
        "mkdir -p /www && echo pong > /www/index.html && httpd -f -p 8080 -h /www",
      ],
    }],
  },
}
EOF
	zk "${cluster}" kubectl wait --for=condition=Ready pod/svc-a \
		--timeout="${ZEK_E2E_TIMEOUT}s"
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "v1",
  kind: "Service",
  metadata: {
    name: "e2e-svc",
  },
  spec: {
    selector: {
      app: "e2e-svc-a",
    },
    ports: [{
      port: 80,
      targetPort: 8080,
    }],
  },
}
EOF
	# The retry loops ride out endpoint-sync lag and slow upstream DNS.
	# timeout bounds each attempt; 10 attempts + 2s sleeps cap each loop
	# at ~70s, and the 180s wait covers both loops plus pod startup. wget
	# writes to a file so only a successful attempt reaches the log; a
	# timed-out attempt must not satisfy the pong assertion. The
	# in-cluster lookup uses the FQDN: busybox
	# nslookup does not expand the pod's search list for a 1-dot name
	# (it behaves as if ndots were 1, so kubernetes.default is sent
	# literally and always NXDOMAINs). Short names with the search list
	# are covered by the wget above, which resolves through getaddrinfo
	# like real clients do. A marker line names a failed external lookup:
	# the retry loop makes the pod exit 0 either way, the assertions on
	# the log decide.
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "v1",
  kind: "Pod",
  metadata: {
    name: "svc-test",
  },
  spec: {
    restartPolicy: "Never",
    containers: [{
      name: "app",
      image: "busybox:latest",
      command: [
        "sh",
        "-c",
        "i=0; until timeout 5 wget -qO /tmp/pong http://e2e-svc/; do i=\$((i+1)); [ \$i -ge 10 ] && exit 1; sleep 2; done; cat /tmp/pong; timeout 5 nslookup kubernetes.default.svc.cluster.local; i=0; until timeout 5 nslookup kubernetes.io; do i=\$((i+1)); [ \$i -ge 10 ] && echo external-dns-failed && break; sleep 2; done",
      ],
    }],
  },
}
EOF
	wait_for "${cluster}: service test pod finished" 180 svc_test_done "${cluster}"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" kubectl logs svc-test 2> /dev/null) || out=""
	[[ ${out} == *pong* ]] \
		|| fail "${cluster}: ClusterIP service did not serve pong: ${out}"
	# Only a successful answer prints an Address line for 10.96.0.1;
	# the resolver's own header "Address: 10.96.0.10:53" shares the
	# prefix, hence the [^0-9] guard.
	[[ ${out} =~ Address:[[:space:]]+10\.96\.0\.1[^0-9] ]] \
		|| fail "${cluster}: kubernetes.default did not resolve through CoreDNS: ${out}"
	[[ ${out} != *external-dns-failed* ]] \
		|| fail "${cluster}: external DNS (kubernetes.io) failed through CoreDNS: ${out}"
	zk "${cluster}" kubectl delete pod svc-a svc-test --wait=false > /dev/null
	zk "${cluster}" kubectl delete service e2e-svc --wait=false > /dev/null
}

apply_flannel() {
	# GitHub's release-asset CDN intermittently returns 504 for the
	# `latest/download` alias; the tagged raw manifest is the same file and
	# is stable. Fall back to master only if the pinned tag ever moves, and
	# say so: an unpinned manifest is not what this suite normally tests.
	local manifest flannel_version=v0.28.10
	if ! manifest=$(curl -fsSL --connect-timeout 5 --max-time 20 \
		--retry 2 --retry-all-errors \
		"https://raw.githubusercontent.com/flannel-io/flannel/${flannel_version}/Documentation/kube-flannel.yml"); then
		log "WARNING: pinned flannel ${flannel_version} manifest unavailable; falling back to master"
		manifest=$(curl -fsSL --connect-timeout 5 --max-time 20 \
			--retry 2 --retry-all-errors \
			https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml) \
			|| die "flannel manifest download failed"
	fi
	# "configured/created" on stdout repeats what we log ourselves; only
	# kubectl's errors (stderr) are worth keeping in the output.
	zk "$1" kubectl apply -f - > /dev/null <<< "${manifest}"
}

machine_arch=$(uname -m)
case "${machine_arch}" in
	x86_64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) die "unsupported architecture: ${machine_arch}" ;;
esac

ensure_cilium() {
	command -v cilium > /dev/null 2>&1 && return 0
	local url tag fallback=v0.19.0 cid
	log "downloading cilium CLI"
	# GitHub's release-asset CDN intermittently 504s assets. Try the
	# current release and a pinned tag; if both fail, extract the same
	# binary from the published CLI container image (quay.io), which is
	# pulled from a different CDN. Explicit returns keep a failure from
	# aborting the suite: this runs as the left side of ||.
	url=$(curl -fsSLI --connect-timeout 5 --max-time 10 -o /dev/null \
		-w '%{url_effective}' https://github.com/cilium/cilium-cli/releases/latest) || url=""
	tag=${url##*/}
	[[ -n ${tag} ]] || tag=${fallback}
	if ! curl -fsSL --connect-timeout 5 --max-time 60 \
		-o "${WORK_DIR}/cilium.tar.gz" \
		"https://github.com/cilium/cilium-cli/releases/download/${tag}/cilium-linux-${ARCH}.tar.gz"; then
		if [[ ${tag} != "${fallback}" ]] && curl -fsSL --connect-timeout 5 --max-time 60 \
			-o "${WORK_DIR}/cilium.tar.gz" \
			"https://github.com/cilium/cilium-cli/releases/download/${fallback}/cilium-linux-${ARCH}.tar.gz"; then
			tag=${fallback}
		else
			rm -f "${WORK_DIR}/cilium.tar.gz"
			local -a tags=("${tag}")
			[[ ${tag} == "${fallback}" ]] || tags+=("${fallback}")
			log "WARNING: cilium GitHub assets unavailable; extracting the CLI from quay.io"
			for tag in "${tags[@]}"; do
				timeout 90 docker pull "quay.io/cilium/cilium-cli:${tag}" \
					> /dev/null 2>&1 || continue
				cid=$(docker create --entrypoint /usr/local/bin/cilium \
					"quay.io/cilium/cilium-cli:${tag}" version) || continue
				if docker cp "${cid}:/usr/local/bin/cilium" "${BIN_DIR}/cilium"; then
					docker rm "${cid}" > /dev/null 2>&1 || true
					chmod +x "${BIN_DIR}/cilium"
					docker rmi "quay.io/cilium/cilium-cli:${tag}" > /dev/null 2>&1 || true
					return 0
				fi
				docker rm "${cid}" > /dev/null 2>&1 || true
			done
			return 1
		fi
	fi
	tar -xzf "${WORK_DIR}/cilium.tar.gz" -C "${BIN_DIR}" || return 1
	rm -f "${WORK_DIR}/cilium.tar.gz"
}

# --- cilium <-> kubernetes version matching ---------------------------------
# cilium-cli carries no compatibility metadata: `cilium install
# --list-versions` is just chart versions, its default is simply the
# newest chart, and the chart's kubeVersion constraint is a floor
# (">= 1.21.0-0"), not a tested range. The only place cilium records
# which k8s versions it e2e-tests is the tag's
# Documentation/network/kubernetes/requirements.rst - a bullet list of
# "* 1.33" minors. So ask the cluster which k8s it runs, walk stable
# cilium releases newest-first and take the first that lists that minor.
# Stop early once the cluster's k8s is newer than a release's newest
# tested version (older releases only tested older k8s) and fall back to
# the newest release - the docs say k8s newer than the list "depends on
# the backward compatibility offered by Kubernetes". Any network failure
# falls back to empty = plain `cilium install` (the CLI's own default).

k8s_minor() { # cluster -> e.g. 37, empty when unknown
	local version_json
	# shellcheck disable=SC2310
	version_json=$(zk "$1" kubectl get --raw=/version 2> /dev/null) || version_json=""
	printf '%s\n' "${version_json}" | jq -r 'if .gitVersion then (.gitVersion | split(".")[1]) else empty end' 2> /dev/null
}

resolve_cilium_version() { # k8s-minor (maybe empty) -> vX.Y.Z or empty
	local minor="${1:-}" releases tag tag_minor tested_minors fallback newest_tested prev_minor=""
	local deadline=$((SECONDS + 120))
	local -a tested_list=()
	# One page of 100 reaches back for years (patch releases outnumber
	# minors by far); strict x.y.z keeps rc tags out; API order is
	# newest-first.
	releases=$(curl -fsSL --connect-timeout 5 --max-time 20 \
		'https://api.github.com/repos/cilium/cilium/releases?per_page=100' 2> /dev/null \
		| jq -r '.[] | .tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' 2> /dev/null) || releases=""
	[[ -n ${releases} ]] || return 0
	fallback=$(printf '%s\n' "${releases}" | head -1)
	[[ -n ${minor} ]] || {
		printf '%s\n' "${fallback}"
		return 0
	}
	while IFS= read -r tag; do
		if ((SECONDS >= deadline)); then
			log "WARNING: cilium version resolution timed out; using the CLI default"
			break
		fi
		[[ -n ${tag} ]] || continue
		tag_minor=${tag#v}
		tag_minor=${tag_minor%.*}
		# Every patch of a minor ships the same requirements doc -
		# fetch it once per minor, not once per patch tag.
		if [[ ${tag_minor} == "${prev_minor}" ]]; then
			continue
		fi
		prev_minor=${tag_minor}
		# The tested-minor bullets of that release's requirements.rst
		# (tags with a different doc layout parse empty and are skipped).
		tested_minors=$(curl -fsSL --connect-timeout 5 --max-time 10 \
			"https://raw.githubusercontent.com/cilium/cilium/${tag}/Documentation/network/kubernetes/requirements.rst" 2> /dev/null \
			| sed -nE 's/^\* (1\.[0-9]+)$/\1/p') || tested_minors=""
		[[ -n ${tested_minors} ]] || continue
		mapfile -t tested_list <<< "${tested_minors}"
		case " ${tested_list[*]} " in
			*" 1.${minor} "*)
				printf '%s\n' "${tag}"
				return 0
				;;
			*) ;;
		esac
		# Cluster k8s newer than this release's newest tested version ->
		# no older release lists it either (the lists only move forward).
		newest_tested=$(printf '%s\n' "${tested_list[@]}" | sort -V | tail -1)
		if [[ -n ${newest_tested} ]] && ((10#${minor} > 10#${newest_tested#*.})); then
			break
		fi
	done <<< "${releases}"
	printf '%s\n' "${fallback}"
}

diag() {
	local cluster=$1 container container_list
	log "================ diagnostics for ${cluster} ================"
	./zek.sh --cluster "${cluster}" status || true
	./zek.sh --cluster "${cluster}" kubectl get pods -A -o wide || true
	# Scheduler inputs: together with a FailedScheduling event these settle
	# "Insufficient cpu" questions offline (allocatable vs requests).
	./zek.sh --cluster "${cluster}" kubectl get nodes -o \
		custom-columns='NODE:.metadata.name,CAP-CPU:.status.capacity.cpu,ALLOC-CPU:.status.allocatable.cpu' || true
	./zek.sh --cluster "${cluster}" kubectl get pods -A -o \
		custom-columns='NS:.metadata.namespace,POD:.metadata.name,CPU-REQ:.spec.containers[*].resources.requests.cpu,CPU-LIM:.spec.containers[*].resources.limits.cpu' || true
	./zek.sh --cluster "${cluster}" kubectl get events -A --sort-by=.lastTimestamp 2> /dev/null \
		| tail -50 || true
	# The service test's client logs are the only way to tell a hung
	# wget from a slow DNS retry; the pod is absent for tests that never
	# create it.
	if ./zek.sh --cluster "${cluster}" kubectl get pod svc-test > /dev/null 2>&1; then
		./zek.sh --cluster "${cluster}" kubectl logs svc-test --tail=50 2>&1 || true
		./zek.sh --cluster "${cluster}" kubectl get endpoints e2e-svc -o wide 2>&1 || true
	fi
	# shellcheck disable=SC2310
	container_list=$(network_containers "${cluster}") || container_list=""
	while IFS= read -r container; do
		[[ -n ${container} ]] || continue
		log "----- last 30 log lines of ${container} -----"
		docker logs --tail 30 "${container}" 2>&1 | tail -30 || true
		# Post-mortem for a node that never initialized: how many times it
		# restarted (crash-loop vs one slow attempt), what kubeadm did, and
		# what state /etc/kubernetes was left in (kubeadm reset gaps show
		# up as leftover files here).
		docker inspect -f 'restart count: {{.RestartCount}}' "${container}" 2> /dev/null || true
		docker exec "${container}" sh -c 'tail -40 /var/log/kubeadm-init.log /var/log/kubeadm-join.log /var/log/kubeadm-tail.log 2>/dev/null' || true
		docker exec "${container}" ls -la /etc/kubernetes/ /etc/kubernetes/pki/ /etc/cluster/ 2> /dev/null || true
	done <<< "${container_list}"
	log "=============== end diagnostics for ${cluster} ================"
}

# --- tests ------------------------------------------------------------------

# The remaining HA checks stay in one test on purpose: every CI matrix entry
# pays its own 3-master bring-up (the dominant cost), so splitting them would
# repeat that setup per entry instead of shortening the run. (The
# down/up restart checks use a cheaper 2-master setup in
# multi-master-recovery.) The aborted-create check runs first, so its final
# up is the only full bring-up; it stays under the same ten-minute CI job
# timeout as every other entry.

test_multi_master() {
	local cluster=$1 master_idx out lb_ip up_pid
	# LB reuse after a failed create runs first: abort a 3-master create as
	# soon as its first node container exists, remove the nodes it got to,
	# and let the next up reuse the leftover network and LB. That final up
	# is the single full bring-up every check below uses.
	log "${cluster}: LB reused after a failed create"
	# Called directly rather than through zk: $! must be the zek.sh
	# process this test kills, not a wrapper subshell. The redirect keeps
	# the aborted run's output out of the parallel test log.
	./zek.sh --cluster "${cluster}" up --workers 0 --masters 3 \
		> "${WORK_DIR}/lb-reuse-create.${JOB_TEST}.log" 2>&1 &
	up_pid=$!
	# Wait for master-1, not just the LB (up to 60s): the LB appears a
	# moment before the node, and killing before the first node exists
	# would let its in-flight docker run land after the cleanup below.
	for _ in {1..300}; do
		if docker inspect "${cluster}-master-1" > /dev/null 2>&1; then
			break
		fi
		sleep 0.2
	done
	kill "${up_pid}" 2> /dev/null || true
	# Bound the reap: TERM can be deferred while the aborted up is inside a
	# foreground docker/kubectl call, and an unbounded wait would hang the
	# test. SIGKILL the shell after a short grace period; the docker rm
	# below removes whatever container the abandoned run left behind.
	for _ in {1..50}; do
		kill -0 "${up_pid}" 2> /dev/null || break
		sleep 0.2
	done
	kill -9 "${up_pid}" 2> /dev/null || true
	wait "${up_pid}" 2> /dev/null || true
	docker inspect "${cluster}-master-1" > /dev/null 2>&1 \
		|| fail "${cluster}: failed create started no master"
	# The abandoned run created the network and LB from scratch; the next
	# up must take the reuse branches, not create them again.
	grep -q "creating ${cluster}-lb" "${WORK_DIR}/lb-reuse-create.${JOB_TEST}.log" \
		|| fail "${cluster}: aborted create did not create the load balancer"
	lb_ip=$(container_ip "${cluster}-lb")
	# Only the LB and the network stay behind, like a create that died
	# after its first node. The three master names are removed defensively.
	docker rm -f "${cluster}-master-1" "${cluster}-master-2" "${cluster}-master-3" \
		> /dev/null 2>&1 || true
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up --workers 0 --masters 3 2>&1) || fail "${cluster}: up after failed create failed: ${out}"
	[[ ${out} == *"reusing ${cluster}-lb"* ]] \
		|| fail "${cluster}: up did not reuse the load balancer: ${out}"
	assert_cmd "${cluster}: LB kept its IP after reuse" "${lb_ip}" \
		container_ip "${cluster}-lb"
	assert_cmd "${cluster}: node count" 3 node_count "${cluster}"
	wait_for "${cluster}: live etcd membership" 120 etcd_member_count_is "${cluster}" 3
	for master_idx in 1 2 3; do
		assert_cmd "${cluster}: apiserver on master-${master_idx}" Running pod_phase "${cluster}" "kube-apiserver-${cluster}-master-${master_idx}"
		assert_cmd "${cluster}: etcd on master-${master_idx}" Running pod_phase "${cluster}" "etcd-${cluster}-master-${master_idx}"
	done
	# shellcheck disable=SC2310
	container_running "${cluster}-lb" || fail "${cluster}: load balancer is not running"
	# The lb branch of the image HEALTHCHECK: haproxy's stats page.
	wait_for "${cluster}: load balancer healthy" 120 health_is "${cluster}-lb" healthy
	wait_for "${cluster}: control plane readyz" 120 readyz_ok "${cluster}"
	# The other control-plane static pods, once the API serves: kubeadm
	# starts them (leader-elected) on every control-plane node.
	for master_idx in 1 2 3; do
		wait_for "${cluster}: scheduler on master-${master_idx}" 120 pod_phase_is \
			"${cluster}" "kube-scheduler-${cluster}-master-${master_idx}" Running
		wait_for "${cluster}: controller-manager on master-${master_idx}" 120 pod_phase_is \
			"${cluster}" "kube-controller-manager-${cluster}-master-${master_idx}" Running
	done
	# kubectl's server is the LB (control-plane-endpoint), so this streams
	# through it: kubectl -> LB -> apiserver -> master kubelet -> log file.
	log "${cluster}: apiserver logs stream through the load balancer"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" kubectl logs --tail=5 -n kube-system \
		"kube-apiserver-${cluster}-master-1" 2>&1) \
		|| fail "${cluster}: kubectl logs through the LB failed: ${out}"
	[[ -n ${out} ]] || fail "${cluster}: apiserver logs through the LB were empty"

	# A long-lived stream through the same LB path: port-forward's SPDY
	# upgrade rides haproxy, and a gap with no traffic at all must not
	# kill the connection (the config's 7-day client/server idle window
	# exists exactly for these streams - an idle cut below the gap here
	# is a regression). The pod is hostNetwork (this test installs no
	# CNI) with an Exists toleration so it can land on any node,
	# NotReady included.
	log "${cluster}: port-forward streams through the load balancer"
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "v1",
  kind: "Pod",
  metadata: {
    name: "e2e-pf",
  },
  spec: {
    hostNetwork: true,
    tolerations: [{
      operator: "Exists",
    }],
    restartPolicy: "Never",
    containers: [{
      name: "web",
      image: "busybox:latest",
      command: [
        "sh",
        "-c",
        "mkdir -p /www && echo pf-ok > /www/index.html && exec httpd -f -p 80 -h /www",
      ],
    }],
  },
}
EOF
	zk "${cluster}" kubectl wait --for=condition=Ready pod/e2e-pf \
		--timeout="${ZEK_E2E_TIMEOUT}s"
	# kubectl runs inside the master container: bind the forward to all
	# interfaces there and fetch it with a docker exec wget from the same
	# container.
	start_port_forward "${cluster}"
	# kubectl port-forward does not retry its initial API connection, so a
	# stillborn forward under load looks identical to a slow one for the
	# whole budget: on timeout dump its log and establish once more (a real
	# breakage fails the second attempt too).
	# shellcheck disable=SC2310
	if ! poll_port_forward "${cluster}"; then
		docker exec "${cluster}-master-1" cat /tmp/e2e-pf.log 2> /dev/null || true
		docker exec "${cluster}-master-1" pkill -f "port-forward" 2> /dev/null || true
		start_port_forward "${cluster}"
		wait_for "${cluster}: port-forward serves through the LB (retry)" 60 \
			pf_serves "${cluster}-master-1"
	fi
	# Idle through the LB: the forward and its haproxy connection sit
	# open with zero traffic, then must answer on the same connection.
	sleep 8
	wait_for "${cluster}: port-forward survives an 8s idle gap" 60 \
		pf_serves "${cluster}-master-1"
	docker exec "${cluster}-master-1" pkill -f "port-forward" 2> /dev/null || true
	zk "${cluster}" kubectl delete pod e2e-pf --wait=false > /dev/null

	# 3 etcd members: stopping one leaves 2 of 3 - a quorum, so the API
	# keeps serving; a second stop would not.
	log "${cluster}: HA - stop master-3, the cluster must keep serving"
	docker stop "${cluster}-master-3" > /dev/null
	wait_for "${cluster}: API serves with master-3 stopped (etcd quorum)" 120 readyz_ok "${cluster}"

	# Losing 2 of 3 breaks quorum: keep master-3 down and stop master-2.
	# readyz must stop answering (proving the single-stop survival above
	# was quorum, not luck), then both masters rejoin and it serves again.
	log "${cluster}: HA - stop master-2 with master-3 down, quorum must break"
	docker stop "${cluster}-master-2" > /dev/null
	wait_for "${cluster}: API stops answering without etcd quorum" 120 readyz_down "${cluster}"
	start_containers "${cluster}-master-2" "${cluster}-master-3"
	wait_for "${cluster}: apiserver on master-2 serving again" 300 master_readyz "${cluster}" 2
	wait_for "${cluster}: apiserver on master-3 serving again" 300 master_readyz "${cluster}" 3
	wait_for "${cluster}: control plane readyz after quorum restore" 120 readyz_ok "${cluster}"

	# Interrupted control-plane join on a second master: kubelet.conf
	# gone, certs left behind. Three members keep quorum while the reset
	# temporarily removes master-2 from etcd. The same reset as an
	# interrupted init must wipe and re-join (the container keeps its
	# JOIN_* env across restarts).
	log "${cluster}: interrupted control-plane join on master-2 recovers"
	docker exec "${cluster}-master-2" rm -f /etc/kubernetes/kubelet.conf
	docker restart "${cluster}-master-2" > /dev/null
	wait_for "${cluster}: interrupted join detected on master-2" 60 log_has "${cluster}-master-2" \
		"interrupted control-plane setup detected; resetting partial state"
	wait_for "${cluster}: apiserver on master-2 serving again" 300 master_readyz "${cluster}" 2
	wait_for "${cluster}: control plane readyz after join recovery" 120 readyz_ok "${cluster}"
	assert_cmd "${cluster}: node count after join recovery" 3 node_count "${cluster}"
	wait_for "${cluster}: live etcd membership after join recovery" 180 \
		etcd_member_count_is "${cluster}" 3
	# A joining master must never rotate the published credentials on
	# resume: the token must not exist on its layer, and its logs must not
	# show a republish.
	docker exec "${cluster}-master-2" test ! -f /etc/cluster/token \
		|| fail "${cluster}: join-master published credentials it must not rotate"
	# shellcheck disable=SC2310
	if log_has "${cluster}-master-2" "republishing"; then
		fail "${cluster}: join-master republished credentials on resume"
	fi
}

# HA restart recovery, split out of multi-master so both entries stay below
# the suite's ten-minute budget. Two masters are enough for the LB endpoint,
# restart ordering, kubeconfig persistence, live haproxy config and worker
# scaling with an LB; the interrupted control-plane join needs a third etcd
# member and stays in multi-master.
test_multi_master_recovery() {
	local cluster=$1 out lb_ip worker_ip
	up_cluster "${cluster}" 1 2
	wait_for "${cluster}: initial node count" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 3
	lb_ip=$(container_ip "${cluster}-lb")

	log "${cluster}: zek down + up restarts the HA cluster incl. the load balancer"
	zk "${cluster}" down
	assert_cmd "${cluster}: down stops the cluster nodes" 0 running_node_count "${cluster}"
	# Dependency-safe restart order: the LB first (every kubeconfig points
	# at it), then masters in index order, then workers.
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up 2>&1) \
		|| fail "${cluster}: up after down failed: ${out}"
	assert_restart_order "${cluster}" \
		"starting ${cluster}-lb starting ${cluster}-master-1 starting ${cluster}-master-2 starting ${cluster}-worker-1" \
		"${out}"
	wait_for "${cluster}: control plane readyz after down/up" 120 readyz_ok "${cluster}"
	# Readyz answers before the API has converged after a restart cycle:
	# one-shot kubectl can race the apiserver's authorization load (a
	# Forbidden turns the count into 0) and the kubelets re-register later
	# than readyz. Poll instead of asserting a snapshot.
	wait_for "${cluster}: node count after down/up" 300 node_count_is "${cluster}" 3
	# shellcheck disable=SC2310
	container_running "${cluster}-lb" || fail "${cluster}: load balancer not running after down/up"
	assert_cmd "${cluster}: endpoint after down/up" "${lb_ip}:6443" \
		docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint
	docker exec "${cluster}-master-1" grep -qF "https://${lb_ip}:6443" \
		/etc/kubernetes/admin.conf \
		|| fail "${cluster}: admin.conf lost the LB after down/up"
	docker exec "${cluster}-worker-1" grep -qF "https://${lb_ip}:6443" \
		/etc/kubernetes/kubelet.conf \
		|| fail "${cluster}: worker kubelet.conf lost the LB after down/up"
	# The LB config carries the long-lived stream timeouts port-forward
	# needs; assert them on the live file, not just via the stream in
	# multi-master.
	docker exec "${cluster}-lb" grep -q "timeout client 604800s" /etc/haproxy/haproxy.cfg \
		|| fail "${cluster}: haproxy.cfg misses the 7-day client timeout"
	docker exec "${cluster}-lb" grep -q "option tcp-check" /etc/haproxy/haproxy.cfg \
		|| fail "${cluster}: haproxy.cfg misses option tcp-check"
	# One backend server line per master, on 6443 with health checks.
	assert_cmd "${cluster}: haproxy backend servers" 2 \
		docker exec "${cluster}-lb" sh -c 'grep -cE "^[[:space:]]*server cp[0-9]+ " /etc/haproxy/haproxy.cfg || true'
	# The stats page the image HEALTHCHECK probes must serve, and the live
	# file must pass the same `haproxy -c` lint.sh runs on the heredoc.
	docker exec "${cluster}-lb" wget -qO- --timeout=10 http://127.0.0.1:8404/ 2> /dev/null \
		| grep -q Statistics \
		|| fail "${cluster}: haproxy stats page does not serve"
	docker exec "${cluster}-lb" haproxy -c -f /etc/haproxy/haproxy.cfg \
		|| fail "${cluster}: live haproxy.cfg fails haproxy -c"

	# Workers scale with the LB present, without changing its backends or
	# moving the surviving worker.
	log "${cluster}: workers scale with the LB present"
	worker_ip=$(container_ip "${cluster}-worker-1")
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up --workers 2 2>&1) \
		|| fail "${cluster}: adding a worker with an LB failed: ${out}"
	wait_for "${cluster}: node count after adding a worker" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 4
	assert_cmd "${cluster}: LB backends after adding a worker" 2 \
		lb_backend_count "${cluster}"
	assert_cmd "${cluster}: worker-1 kept its address while scaling" "${worker_ip}" \
		container_ip "${cluster}-worker-1"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up --workers 1 2>&1) \
		|| fail "${cluster}: removing a worker with an LB failed: ${out}"
	wait_for "${cluster}: node count after removing a worker" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 3
	assert_cmd "${cluster}: LB backends after removing a worker" 2 \
		lb_backend_count "${cluster}"
	assert_cmd "${cluster}: worker-1 kept its address after removal" "${worker_ip}" \
		container_ip "${cluster}-worker-1"
	wait_for "${cluster}: control plane readyz after worker scaling" 120 readyz_ok "${cluster}"
}

# Topology and LB recovery on a cluster created with one master plus an LB
# (--lb): the LB is the kubeadm endpoint from init, so the control plane can
# be scaled both ways. Creating it with one master avoids a join; one grow,
# one shrink, the removed/misplaced-LB rebuilds and the final re-grow keep
# this within the CI budget. Worker scaling with an LB lives in
# multi-master-recovery; smoke-3 covers the no-LB case.
test_topology() {
	local cluster=$1 out lb_ip master1_ip master2_ip subnet_prefix marker_env
	./zek.sh --cluster "${cluster}" --lb up --workers 0 --masters 1 \
		|| fail "${cluster}: creating one master with --lb failed"
	wait_for "${cluster}: initial node count" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 1
	lb_ip=$(container_ip "${cluster}-lb")
	master1_ip=$(container_ip "${cluster}-master-1")
	subnet_prefix="${master1_ip%.*}"
	assert_cmd "${cluster}: initial endpoint" "${lb_ip}:6443" \
		docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint
	# The creation-time marker is what lets a later up recognise the cluster
	# as LB-backed even when the LB container is gone.
	marker_env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${cluster}-master-1")
	[[ ${marker_env} == *"ZEK_LB_ENDPOINT=${lb_ip}:6443"* ]] \
		|| fail "${cluster}: master-1 misses the creation-time LB marker"
	# --lb on a cluster that already has an LB is a no-op.
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" --lb up 2>&1) \
		|| fail "${cluster}: --lb on an LB-backed cluster failed: ${out}"
	assert_cmd "${cluster}: endpoint after the --lb no-op" "${lb_ip}:6443" \
		docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint

	# Grow into HA: the second master joins behind the LB and its etcd
	# member and backend line appear.
	log "${cluster}: topology - grow the --lb cluster to two masters"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up --workers 0 --masters 2 2>&1) \
		|| fail "${cluster}: growing to two masters failed: ${out}"
	wait_for "${cluster}: node count after growing" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 2
	assert_cmd "${cluster}: containers after growing" 3 running_node_count "${cluster}"
	master2_ip=$(container_ip "${cluster}-master-2")
	assert_eq "${cluster}: master-2 took the next address" "${subnet_prefix}.3" "${master2_ip}"
	wait_for "${cluster}: stacked etcd grew to 2 members" 180 \
		etcd_member_count_is "${cluster}" 2
	assert_cmd "${cluster}: LB backends after growing" 2 lb_backend_count "${cluster}"

	# Back to one master: the LB stays, the endpoint remains the LB, and
	# only the backend list shrinks to master-1. Nothing is rewritten.
	log "${cluster}: topology - scale the cluster down to one master"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up --workers 0 --masters 1 2>&1) \
		|| fail "${cluster}: scaling to one master failed: ${out}"
	wait_for "${cluster}: node count after scaling to one master" \
		"${ZEK_E2E_TIMEOUT}" node_count_is "${cluster}" 1
	assert_cmd "${cluster}: containers after scaling to one master" 2 \
		running_node_count "${cluster}"
	assert_cmd "${cluster}: master-1 kept its address across the scale-down" \
		"${master1_ip}" container_ip "${cluster}-master-1"
	# shellcheck disable=SC2310
	container_running "${cluster}-lb" \
		|| fail "${cluster}: scaling down removed the LB"
	assert_cmd "${cluster}: endpoint after scaling to one master" \
		"${lb_ip}:6443" docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint
	assert_cmd "${cluster}: LB backends after scaling to one master" 1 \
		lb_backend_count "${cluster}"
	# shellcheck disable=SC2310
	lb_has_backend "${cluster}" "${master1_ip}" \
		|| fail "${cluster}: LB is missing the surviving master"
	wait_for "${cluster}: control plane readyz after scaling to one master" \
		180 readyz_ok "${cluster}"
	assert_cmd "${cluster}: etcd members after scaling to one master" 1 \
		etcd_member_count "${cluster}"
	# Nothing rewrote the endpoint: admin.conf and the cluster records
	# still name the LB. A regression to the old master-1 migration (which
	# turned the LB off on scale-down) would fail one of these.
	docker exec "${cluster}-master-1" grep -qF "https://${lb_ip}:6443" \
		/etc/kubernetes/admin.conf \
		|| fail "${cluster}: admin.conf stopped pointing at the LB"
	# shellcheck disable=SC2310
	zk "${cluster}" kubectl -n kube-system get configmap kubeadm-config \
		-o jsonpath='{.data.ClusterConfiguration}' \
		| grep -qF "controlPlaneEndpoint: ${lb_ip}:6443" \
		|| fail "${cluster}: kubeadm-config stopped pointing at the LB"
	# shellcheck disable=SC2310
	zk "${cluster}" kubectl -n kube-public get configmap cluster-info -o yaml \
		| grep -qF "${lb_ip}:6443" \
		|| fail "${cluster}: cluster-info stopped pointing at the LB"
	# shellcheck disable=SC2310
	zk "${cluster}" kubectl -n kube-system get configmap kube-proxy -o yaml \
		| grep -qF "${lb_ip}:6443" \
		|| fail "${cluster}: kube-proxy stopped pointing at the LB"

	# Recovery: removing the LB container must not lock the master count.
	# The marker keeps the cluster LB-backed, so a bare up recreates it.
	log "${cluster}: topology - a bare up recreates a removed LB"
	docker rm -f "${cluster}-lb" > /dev/null
	if docker inspect "${cluster}-lb" > /dev/null 2>&1; then
		fail "${cluster}: could not remove the LB for the recovery probe"
	fi
	# Stop the cluster too: the marker is what keeps cluster_has_lb correct
	# while the master is not running.
	zk "${cluster}" down
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up 2>&1) \
		|| fail "${cluster}: up did not recover the removed LB: ${out}"
	# shellcheck disable=SC2310
	container_running "${cluster}-lb" \
		|| fail "${cluster}: up did not recreate the LB"
	wait_for "${cluster}: LB backends after recovery" 30 lb_backend_count_is "${cluster}" 1
	assert_cmd "${cluster}: endpoint after LB recovery" "${lb_ip}:6443" \
		docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint
	wait_for "${cluster}: control plane readyz after LB recovery" 120 readyz_ok "${cluster}"

	# A manually moved LB is rebuilt on its reserved address instead of
	# started where the endpoint cannot reach it.
	log "${cluster}: topology - an LB on the wrong address is rebuilt"
	docker network disconnect "${cluster}-net" "${cluster}-lb" > /dev/null
	connect_static_ip "${cluster}-net" "${cluster}-lb" "${subnet_prefix}.11"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up 2>&1) \
		|| fail "${cluster}: up did not rebuild the misplaced LB: ${out}"
	assert_cmd "${cluster}: LB back on its reserved address" "${lb_ip}" \
		container_ip "${cluster}-lb"
	assert_cmd "${cluster}: endpoint after the LB rebuild" "${lb_ip}:6443" \
		docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint
	wait_for "${cluster}: control plane readyz after the LB rebuild" 120 readyz_ok "${cluster}"

	# The scale-down is not one-way: with the LB still there, the cluster
	# grows back into HA and the freed master address is reused.
	log "${cluster}: topology - grow back after the scale-down"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up --masters 2 2>&1) \
		|| fail "${cluster}: growing back after the scale-down failed: ${out}"
	wait_for "${cluster}: node count after growing back" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 2
	assert_cmd "${cluster}: containers after growing back" 3 running_node_count "${cluster}"
	# shellcheck disable=SC2310
	container_running "${cluster}-lb" \
		|| fail "${cluster}: growing back removed the LB"
	assert_cmd "${cluster}: re-added master kept its address" "${master2_ip}" \
		container_ip "${cluster}-master-2"
	wait_for "${cluster}: stacked etcd grew back to 2 members" 180 \
		etcd_member_count_is "${cluster}" 2
	assert_cmd "${cluster}: LB backends after growing back" 2 \
		lb_backend_count "${cluster}"
	wait_for "${cluster}: control plane readyz after growing back" 120 readyz_ok "${cluster}"
}

test_multi_worker() {
	local cluster=$1 inotify_limit
	up_cluster "${cluster}" 2 1
	assert_cmd "${cluster}: node count" 3 node_count "${cluster}"
	wait_for "${cluster}: nodes NotReady but kubelets reporting" 120 \
		ready_false_count_is "${cluster}" 3

	# entrypoint.sh raises the host-wide per-uid inotify instance quota
	# (default 128) to >=1024 before starting the kubelet; without it big
	# clusters run out of watch instances. The quota is a host kernel
	# setting, so any node container can read it.
	inotify_limit=$(docker exec "${cluster}-master-1" \
		cat /proc/sys/fs/inotify/max_user_instances)
	[[ ${inotify_limit} =~ ^[0-9]+$ && ${inotify_limit} -ge 1024 ]] \
		|| fail "${cluster}: inotify max_user_instances is '${inotify_limit}', want >= 1024"

	# hostNetwork pods need no CNI, so this DaemonSet proves kubelet +
	# containerd work on every node even before a CNI is installed.
	log "${cluster}: hostNetwork DaemonSet on all 3 nodes"
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "apps/v1",
  kind: "DaemonSet",
  metadata: {
    name: "e2e-hostcheck",
    namespace: "kube-system",
  },
  spec: {
    selector: {
      matchLabels: {
        app: "e2e-hostcheck",
      },
    },
    template: {
      metadata: {
        labels: {
          app: "e2e-hostcheck",
        },
      },
      spec: {
        hostNetwork: true,
        tolerations: [{
          operator: "Exists",
        }],
        containers: [{
          name: "check",
          image: "busybox:latest",
          command: [
            "sleep",
            "3600",
          ],
        }],
      },
    },
  },
}
EOF
	zk "${cluster}" kubectl -n kube-system rollout status ds/e2e-hostcheck \
		--timeout="${ZEK_E2E_TIMEOUT}s"

	# Kubelet raises Memory/Disk/PID Pressure when a node runs out of
	# memory, disk or PIDs; every condition must be False (kubelet starts
	# reporting them within its first status updates, so poll).
	wait_for "${cluster}: no pressure conditions on any node" 120 pressure_clear "${cluster}"

	# Node InternalIP = the container's address on the cluster network
	# (node_ip picks the node netns's first global IPv4): kube-proxy,
	# NodePort routing and every CNI key off it.
	local node want_ip nodes
	nodes=$(zk "${cluster}" kubectl get nodes -o name)
	while read -r node; do
		[[ -n ${node} ]] || continue
		node=${node#node/}
		want_ip=$(container_ip "${node}")
		assert_cmd "${cluster}: InternalIP of ${node}" "${want_ip}" \
			zk "${cluster}" kubectl get node "${node}" \
			-o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'
	done <<< "${nodes}"

	# Those addresses are pinned at creation instead of coming from docker's
	# dynamic pool, which reallocates in its own order after a host reboot
	# and would move a node out from under its kubelet certificate and Node
	# object: the masters walk up from --master-ip and the workers follow
	# them (worker_node_ip), so this default one-master cluster sits at
	# .2/.3/.4. The requested address (IPAMConfig) is what makes docker
	# hand the same one back on every restart.
	local master_ip subnet_base
	master_ip=$(container_ip "${cluster}-master-1")
	subnet_base=${master_ip%.*}
	assert_eq "${cluster}: master-1 at the bottom of the subnet" "${subnet_base}.2" "${master_ip}"
	assert_cmd "${cluster}: worker-1 address follows the master" "${subnet_base}.3" \
		container_ip "${cluster}-worker-1"
	assert_cmd "${cluster}: worker-2 address follows worker-1" "${subnet_base}.4" \
		container_ip "${cluster}-worker-2"
	assert_cmd "${cluster}: worker-1 address is pinned (not docker's pool)" "${subnet_base}.3" \
		container_ip_requested "${cluster}-worker-1"
	assert_cmd "${cluster}: worker-2 address is pinned (not docker's pool)" "${subnet_base}.4" \
		container_ip_requested "${cluster}-worker-2"

	wait_for "${cluster}: control plane readyz" 120 readyz_ok "${cluster}"
}

test_flannel() {
	local cluster=$1
	up_cluster "${cluster}" 1 1
	assert_cmd "${cluster}: node count" 2 node_count "${cluster}"
	log "${cluster}: installing flannel"
	apply_flannel "${cluster}"
	wait_nodes_ready "${cluster}"
	wait_coredns "${cluster}"
	netcheck "${cluster}"
	svccheck "${cluster}"
	wait_for "${cluster}: control plane readyz" 120 readyz_ok "${cluster}"
}

test_cilium() {
	local cluster=$1 kubeconfig_path cilium_version k8s_minor out
	up_cluster "${cluster}" 1 1
	assert_cmd "${cluster}: node count" 2 node_count "${cluster}"
	kubeconfig_path=$(kubeconfig "${cluster}")
	# Resolve after `up`: the pick depends on the k8s the cluster
	# actually runs. An explicit ZEK_CILIUM_VERSION wins over matching.
	command -v jq > /dev/null 2>&1 \
		|| fail "${cluster}: jq is required for the cilium version match (install jq)"
	cilium_version=${ZEK_CILIUM_VERSION}
	if [[ -z ${cilium_version} ]]; then
		k8s_minor=$(k8s_minor "${cluster}")
		cilium_version=$(resolve_cilium_version "${k8s_minor}")
	fi
	log "${cluster}: installing cilium ${cilium_version:-<cli default>}"
	# Capture the CLI output: install prints progress and `status --wait`
	# redraws an ASCII logo via ANSI escapes - only failures are worth
	# putting in the log.
	local -a install_args=()
	[[ -n ${cilium_version} ]] && install_args=(--version "${cilium_version}")
	if ! out=$(KUBECONFIG="${kubeconfig_path}" cilium install "${install_args[@]}" 2>&1); then
		printf '%s\n' "${out}" >&2
		fail "${cluster}: cilium install failed"
	fi
	# Image pulls of the ~260MB cilium images can eat most of the CLI's
	# default 5m wait; use the same budget as every other kubectl wait.
	# --interactive=false keeps the captured failure output readable.
	if ! out=$(KUBECONFIG="${kubeconfig_path}" cilium status --wait --interactive=false \
		--wait-duration="${ZEK_E2E_TIMEOUT}s" 2>&1); then
		printf '%s\n' "${out}" >&2
		fail "${cluster}: cilium not ready"
	fi
	wait_nodes_ready "${cluster}"
	wait_coredns "${cluster}"
	netcheck "${cluster}"
	svccheck "${cluster}"
	wait_for "${cluster}: control plane readyz" 120 readyz_ok "${cluster}"
}

# Host reboot/shutdown is covered by design + proxy: all state lives on
# the containers' writable layer (no volumes), RestartPolicy is
# unless-stopped (asserted in single-node), so a reboot is equivalent to
# `docker stop all` + daemon restart - exactly what the full stop/start
# and `zek down`/`up` cycles below exercise. No test reboots the host
# (it would kill the parallel jobs).
#
# The persistence checks are split into two matrix entries around the
# shared setup below, so each run fits the ten-minute CI budget.

# Shared setup for the two persistence halves: a 1+1 cluster with flannel
# and a workload pinned to the worker. Fills the caller's uids/web locals.
persistence_setup() { # cluster uids-var web-var
	local cluster=$1 uids_var=$2 web_var=$3 setup_uids setup_web
	up_cluster "${cluster}" 1 1
	log "${cluster}: installing flannel + workload"
	apply_flannel "${cluster}"
	wait_nodes_ready "${cluster}"
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "apps/v1",
  kind: "Deployment",
  metadata: {
    name: "web",
  },
  spec: {
    replicas: 1,
    selector: {
      matchLabels: {
        app: "web",
      },
    },
    template: {
      metadata: {
        labels: {
          app: "web",
        },
      },
      spec: {
        containers: [{
          name: "web",
          image: "busybox:latest",
          command: [
            "sleep",
            "3600",
          ],
        }],
      },
    },
  },
}
EOF
	zk "${cluster}" kubectl rollout status deploy/web --timeout="${ZEK_E2E_TIMEOUT}s"
	setup_uids=$(node_uids "${cluster}")
	setup_web=$(web_info "${cluster}")
	[[ -n ${setup_web} ]] || fail "${cluster}: web pod not found"
	# The deployment has no toleration, so with a control-plane taint in
	# place the only eligible node is the worker; landing elsewhere means
	# the taint is gone (a regression every later step would hide).
	[[ ${setup_web} == *"@${cluster}-worker-1" ]] \
		|| fail "${cluster}: web pod must sit on the worker, got '${setup_web}'"
	# printf -v resolves the name in the caller's dynamic scope; a plain
	# assignment here would set a global instead of the caller's local.
	printf -v "${uids_var}" '%s' "${setup_uids}"
	printf -v "${web_var}" '%s' "${setup_web}"
}

assert_persistent_state() { # cluster uids web what
	local cluster=$1 start_uids=$2 start_web=$3 what=$4
	# recovery first (the API may be down right after a restart), then the
	# identity checks that must not change
	wait_for "${cluster}: readyz after ${what}" 300 readyz_ok "${cluster}"
	wait_nodes_ready "${cluster}"
	# coredns must be rolled out again too: the workload only needs the
	# overlay, but a restart that breaks cluster DNS would pass every
	# check below.
	wait_coredns "${cluster}"
	zk "${cluster}" kubectl rollout status deploy/web --timeout="${ZEK_E2E_TIMEOUT}s"
	assert_cmd "${cluster}: node UIDs after ${what}" "${start_uids}" node_uids "${cluster}"
	assert_cmd "${cluster}: web pod after ${what}" "${start_web}" web_info "${cluster}"
}

test_persistence_1() {
	local cluster=$1 start_uids start_web purges_before repubs_before repubs_after
	local container_list role candidate
	local -a names=()
	local -a wave=()
	persistence_setup "${cluster}" start_uids start_web

	log "${cluster}: docker stop + start every node at once"
	# shellcheck disable=SC2310
	container_list=$(network_containers "${cluster}") || fail "${cluster}: cannot list containers"
	if [[ -n ${container_list} ]]; then
		mapfile -t names <<< "${container_list}"
	fi
	# Sanity check before the mass stop: `up 1 1` must really have
	# created the master + worker pair this test is about.
	[[ ${#names[@]} -ge 2 ]] || fail "${cluster}: expected >=2 containers, got ${#names[@]}"
	docker stop "${names[@]}" > /dev/null
	assert_cmd "${cluster}: all containers stopped" 0 running_node_count "${cluster}"
	# Start in dependency-safe order (lb, masters, workers) like zek's
	# own restart: the control plane and LB must serve before the kubelets
	# that point at them reconnect.
	for role in lb master worker; do
		wave=()
		for candidate in "${names[@]}"; do
			# The LB name has no numeric suffix; master/worker do.
			if [[ ${candidate} == *-"${role}" || ${candidate} == *-"${role}"-[0-9]* ]]; then
				wave+=("${candidate}")
			fi
		done
		if [[ ${#wave[@]} -gt 0 ]]; then
			start_containers "${wave[@]}"
		fi
	done
	assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "full stop/start"

	log "${cluster}: docker stop + start a single worker"
	docker stop "${cluster}-worker-1" > /dev/null
	wait_for "${cluster}: worker-1 reports NotReady" 300 node_status_is "${cluster}" \
		"${cluster}-worker-1" False
	start_containers "${cluster}-worker-1"
	wait_for "${cluster}: worker-1 back to Ready" "${ZEK_E2E_TIMEOUT}" node_status_is "${cluster}" \
		"${cluster}-worker-1" True
	assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "worker restart"

	log "${cluster}: docker restart the master"
	# Count both lines first: the purge line is also logged on the initial
	# start, and a complete-heal during bring-up may already have logged a
	# republish - matching mere existence would pass a missing restart
	# purge, or fail a clean restart on the old republish line.
	purges_before=$(docker logs "${cluster}-master-1" 2>&1 | grep -cF "purging stale containers" || true)
	repubs_before=$(docker logs "${cluster}-master-1" 2>&1 | grep -cF "published credentials incomplete; republishing" || true)
	docker restart "${cluster}-master-1" > /dev/null
	# node_setup purges dead CRI sandboxes on every start so the new
	# kubelet never reattaches to them (cleanup_stale_cri).
	wait_for "${cluster}: stale CRI purged on restart" 60 log_count_grew "${cluster}-master-1" \
		"purging stale containers from previous node instance" "${purges_before}"
	assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "master restart"
	# The credentials were complete, so the resume must not have rotated
	# them - the master-1 twin of the join-master guard in multi-master,
	# compared by count (assert_persistent_state above already waited out the resume,
	# so no new line by now means none is coming).
	repubs_after=$(docker logs "${cluster}-master-1" 2>&1 | grep -cF "published credentials incomplete; republishing" || true)
	assert_eq "${cluster}: no republish on resume" "${repubs_before}" "${repubs_after}"
}

test_persistence_2() {
	local cluster=$1 start_uids start_web out master_ip_before worker_ip_before
	persistence_setup "${cluster}" start_uids start_web

	log "${cluster}: zek down + zek up"
	# Both nodes keep the static address they were created with: the restart
	# path only starts containers again (start_existing_nodes), so nothing may be
	# renumbered - a node whose address moved after a host reboot would no
	# longer match its kubelet certificate or its Node object.
	master_ip_before=$(container_ip "${cluster}-master-1")
	worker_ip_before=$(container_ip "${cluster}-worker-1")
	zk "${cluster}" down
	assert_cmd "${cluster}: down stops the cluster nodes" 0 running_node_count "${cluster}"
	# The stop ran each container's cleanup trap; the log line is the only
	# host-visible proof (sysctl/module restore is best-effort and shared
	# with parallel jobs). Polled rather than checked once: docker logs
	# can lag the stop by a beat.
	wait_for "${cluster}: master-1 logged its cleanup" 30 log_has "${cluster}-master-1" \
		"shutting down"
	# Same dependency-safe order start_existing_nodes uses: masters before
	# workers so the control plane serves before kubelets reconnect.
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up 2>&1) \
		|| fail "${cluster}: up after down failed: ${out}"
	assert_restart_order "${cluster}" \
		"starting ${cluster}-master-1 starting ${cluster}-worker-1" \
		"${out}"
	assert_cmd "${cluster}: master-1 address across down/up" "${master_ip_before}" \
		container_ip "${cluster}-master-1"
	assert_cmd "${cluster}: worker-1 address across down/up" "${worker_ip_before}" \
		container_ip "${cluster}-worker-1"
	assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "zek down/up"

	log "${cluster}: kubelet crash on worker-1 - the supervisor restarts it"
	# shellcheck disable=SC2310
	kubelet_running "${cluster}-worker-1" \
		|| fail "${cluster}: kubelet not running before the crash"
	docker exec "${cluster}-worker-1" pkill -f "kubelet --config"
	wait_for "${cluster}: kubelet running again" 60 kubelet_running "${cluster}-worker-1"
	# The supervisor's own restart marker proves the crash-recovery loop
	# ran - not just that a kubelet happens to be up again (entrypoint's
	# log line; polled because docker logs can lag the restart).
	wait_for "${cluster}: supervisor logged the restart" 60 log_has "${cluster}-worker-1" \
		"kubelet exited, restarting"
	wait_nodes_ready "${cluster}"
	wait_for "${cluster}: control plane readyz after kubelet crash" 120 readyz_ok "${cluster}"
	assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "kubelet crash"

	log "${cluster}: kubelet config without failSwapOn - the supervisor re-adds it"
	# Delete only the key: the supervisor's ensure_kubelet_config rewrites
	# a wrong value and appends the key when it is missing, right before
	# every kubelet start.
	docker exec "${cluster}-worker-1" sed -i '/^failSwapOn:/d' /var/lib/kubelet/config.yaml
	docker exec "${cluster}-worker-1" pkill -f "kubelet --config"
	wait_for "${cluster}: kubelet running again after config edit" 60 kubelet_running "${cluster}-worker-1"
	wait_for "${cluster}: failSwapOn restored" 60 kubelet_failswapon "${cluster}-worker-1"
	wait_nodes_ready "${cluster}"
	assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "failSwapOn re-add"

	log "${cluster}: kubelet config with a wrong failSwapOn - the supervisor rewrites it"
	docker exec "${cluster}-worker-1" sed -i 's/^failSwapOn:.*/failSwapOn: true/' /var/lib/kubelet/config.yaml
	docker exec "${cluster}-worker-1" pkill -f "kubelet --config"
	wait_for "${cluster}: kubelet running again after wrong value" 60 kubelet_running "${cluster}-worker-1"
	wait_for "${cluster}: failSwapOn rewritten" 60 kubelet_failswapon "${cluster}-worker-1"
	wait_nodes_ready "${cluster}"
	assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "failSwapOn rewrite"

	# shellcheck disable=SC2310  # the if handles the version check result
	if kubelet_allows_podlevel_gate_off "${cluster}-worker-1"; then
		# The same two paths for the pod-level vertical scaling gate, which
		# ensure_kubelet_config writes into kubeadm's featureGates block
		# instead of appending a second top-level key.
		log "${cluster}: kubelet config without the pod-level gate - the supervisor re-adds it"
		docker exec "${cluster}-worker-1" sed -i '/^  InPlacePodLevelResourcesVerticalScaling:/d' /var/lib/kubelet/config.yaml
		docker exec "${cluster}-worker-1" pkill -f "kubelet --config"
		wait_for "${cluster}: kubelet running again after gate edit" 60 kubelet_running "${cluster}-worker-1"
		wait_for "${cluster}: pod-level gate re-added" 60 kubelet_podlevel_gate_off "${cluster}-worker-1"
		# The gate also has to be the one the running kubelet applied: a key
		# the kubelet ignores (a duplicate block, a wrong indent) would
		# satisfy the file check and leave the inflated accounting in place.
		wait_for "${cluster}: re-added gate is the effective one" 60 \
			kubelet_gate_is "${cluster}" "${cluster}-worker-1" InPlacePodLevelResourcesVerticalScaling false
		wait_nodes_ready "${cluster}"
		assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "pod-level gate re-add"

		log "${cluster}: kubelet config with the pod-level gate on - the supervisor rewrites it"
		docker exec "${cluster}-worker-1" sed -i 's/^  InPlacePodLevelResourcesVerticalScaling:.*/  InPlacePodLevelResourcesVerticalScaling: true/' \
			/var/lib/kubelet/config.yaml
		docker exec "${cluster}-worker-1" pkill -f "kubelet --config"
		wait_for "${cluster}: kubelet running again after gate flip" 60 kubelet_running "${cluster}-worker-1"
		wait_for "${cluster}: pod-level gate rewritten" 60 kubelet_podlevel_gate_off "${cluster}-worker-1"
		wait_for "${cluster}: rewritten gate is the effective one" 60 \
			kubelet_gate_is "${cluster}" "${cluster}-worker-1" InPlacePodLevelResourcesVerticalScaling false
		wait_nodes_ready "${cluster}"
		assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "pod-level gate rewrite"
	else
		# v1.38+ locks the gate on; a config that still asks for false
		# would panic the kubelet, so the supervisor must drop the key.
		log "${cluster}: kubelet config with a forced pod-level gate - the supervisor removes it"
		kubelet_set_podlevel_gate "${cluster}-worker-1" false
		docker exec "${cluster}-worker-1" pkill -f "kubelet --config"
		wait_for "${cluster}: kubelet running again after gate edit" 60 kubelet_running "${cluster}-worker-1"
		wait_for "${cluster}: locked pod-level gate removed" 60 kubelet_podlevel_gate_absent "${cluster}-worker-1"
		wait_for "${cluster}: kubelet healthy after locked pod-level gate removal" 60 \
			kubelet_healthz_ok "${cluster}-worker-1"
		wait_nodes_ready "${cluster}"
		assert_persistent_state "${cluster}" "${start_uids}" "${start_web}" "pod-level gate removal"
	fi
}

test_single_node() {
	local cluster=$1 images out shared_mnt apiserver_cmd master_ip apiserver_image kubeadm_version
	# The smallest cluster: one master, zero workers.
	up_cluster "${cluster}" 0 1
	assert_cmd "${cluster}: node count" 1 node_count "${cluster}"
	wait_for "${cluster}: control plane readyz" 120 readyz_ok "${cluster}"
	# patch_kube_proxy rewrites kubeadm's null conntrack limits
	# (maxPerCore and min) to numbers on every init; a null would leave
	# kube-proxy at whatever the runtime default is.
	zk "${cluster}" kubectl -n kube-system get cm kube-proxy \
		-o jsonpath='{.data.config\.conf}' > "${WORK_DIR}/kube-proxy.conf"
	grep -qE '^  maxPerCore: [0-9]+$' "${WORK_DIR}/kube-proxy.conf" \
		|| fail "${cluster}: kube-proxy maxPerCore is still null (patch_kube_proxy did not run)"
	grep -qE '^  min: 0$' "${WORK_DIR}/kube-proxy.conf" \
		|| fail "${cluster}: kube-proxy min is still null (patch_kube_proxy did not run)"
	# The patched ConfigMap must reach running pods: after the rollout
	# restart every scheduled kube-proxy pod reports Ready.
	wait_for "${cluster}: kube-proxy DaemonSet rolled out" "${ZEK_E2E_TIMEOUT}" \
		ds_ready "${cluster}" kube-proxy
	# Node internals entrypoint.sh sets up on every start: assert the
	# wiring directly instead of inferring it from a running pod.
	log "${cluster}: node internals (containerd, CNI dirs, mounts, cgroup, DNS)"
	docker exec "${cluster}-master-1" grep -q "snapshotter = 'native'" /etc/containerd/config.toml \
		|| fail "${cluster}: containerd snapshotter is not native"
	docker exec "${cluster}-master-1" grep -q "unpack_config" /etc/containerd/config.toml \
		|| fail "${cluster}: containerd unpack_config missing (native unpack)"
	# The unpack entry must name this host's arch (start_containerd writes
	# it from uname -m); a wrong arch fails every CRI pull with
	# "no unpack platforms defined".
	docker exec "${cluster}-master-1" grep -qF "platform = \"linux/${ARCH}\"" /etc/containerd/config.toml \
		|| fail "${cluster}: containerd unpack_config misses linux/${ARCH}"
	# Both CNI install dirs must be searched: Alpine packages land in
	# /usr/libexec/cni, provider installers drop into /opt/cni/bin.
	docker exec "${cluster}-master-1" grep -q "'/opt/cni/bin', '/usr/libexec/cni'" /etc/containerd/config.toml \
		|| fail "${cluster}: containerd bin_dirs misses a CNI path"
	docker exec "${cluster}-master-1" test -L /etc/kubernetes \
		|| fail "${cluster}: /etc/kubernetes is not a symlink to the writable layer"
	assert_cmd "${cluster}: CNI net.d mode" "777" \
		docker exec "${cluster}-master-1" stat -c %a /etc/cni/net.d
	assert_cmd "${cluster}: CNI bin mode" "777" \
		docker exec "${cluster}-master-1" stat -c %a /opt/cni/bin
	docker exec "${cluster}-master-1" grep -q " /sys/fs/bpf " /proc/mounts \
		|| fail "${cluster}: bpffs not mounted at /sys/fs/bpf"
	# Mount propagation for eBPF CNIs: /, /sys and /run must be shared
	# (make-rshared), or pod mount requests are rejected. Propagation
	# lives in mountinfo only (/proc/mounts has no such column), matched
	# on the exact mountpoint field plus a shared peer group.
	for shared_mnt in / /sys /run; do
		docker exec "${cluster}-master-1" awk -v mnt="${shared_mnt}" '$5 == mnt && / shared:[0-9]+/ { found=1 } END { exit !found }' /proc/self/mountinfo \
			|| fail "${cluster}: ${shared_mnt} is not a shared mount"
	done
	assert_cmd "${cluster}: cgroupns mode" "host" \
		docker inspect -f '{{.HostConfig.CgroupnsMode}}' "${cluster}-master-1"
	# [x] brackets hide the check from itself: a bare pattern also matches
	# the grep process's own command line and would pass vacuously.
	docker exec "${cluster}-master-1" sh -c 'ps -o args= | grep -q "[c]group-driver=cgroupfs"' \
		|| fail "${cluster}: kubelet is not running with --cgroup-driver=cgroupfs"
	# failSwapOn lives in the kubelet config file now
	# (ensure_kubelet_config); a deprecated CLI copy would warn on every
	# kubelet start.
	docker exec "${cluster}-master-1" sh -c '! ps -o args= | grep -q "[f]ail-swap-on"' \
		|| fail "${cluster}: kubelet still carries a --fail-swap-on CLI flag"
	# On releases before v1.38 ensure_kubelet_config keeps the pod-level
	# in-place vertical scaling gate off: the node container shares the host
	# cgroup hierarchy, so the kubelet's cgroup reads are not isolated to the
	# pod it inspects - with the gate on it publishes the shared cgroup's cpu
	# as every pod's pod-level actuated resource and counts it into the
	# node's own admission accounting. Assert the gate the *running* kubelet
	# applied (its /configz: the config file is only what it was handed) and
	# that no pod carries a pod-level actuated cpu. On v1.38+ the gate is
	# graduated to GA and locked on, so the config must instead not request
	# false (which panics the kubelet at startup).
	# shellcheck disable=SC2310  # the if handles the version check result
	if kubelet_allows_podlevel_gate_off "${cluster}-master-1"; then
		assert_cmd "${cluster}: pod-level vertical scaling gate off in the running kubelet" "false" \
			kubelet_gate "${cluster}" "${cluster}-master-1" InPlacePodLevelResourcesVerticalScaling
		assert_cmd "${cluster}: no pod carries a pod-level actuated resource" "0" \
			pods_with_podlevel_status "${cluster}"
	else
		kubelet_podlevel_gate_absent "${cluster}-master-1" \
			|| fail "${cluster}: kubelet config carries the locked pod-level gate"
		wait_for "${cluster}: kubelet healthy under locked pod-level gate" 60 \
			kubelet_healthz_ok "${cluster}-master-1"
	fi
	# A pod asking for more cpu than any node has is always rejected, and
	# the kubelet's denial message carries the `used` it computed for the
	# node. On a control plane running a handful of pods that value is tiny
	# - the gate inflated it past the node's capacity and then rejected
	# every pod that followed, so the bound below is what a regression
	# breaks first. kubectl already surfaces the rejection as the pod's
	# reason (OutOfcpu), which is what the wait polls for.
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "v1",
  kind: "Pod",
  metadata: {
    name: "cpucheck",
    namespace: "kube-system",
  },
  spec: {
    nodeName: "${cluster}-master-1",
    restartPolicy: "Never",
    containers: [{
      name: "c",
      image: "busybox:latest",
      command: [
        "sleep",
        "3600",
      ],
      resources: {
        requests: {
          cpu: "100",
          memory: "16Mi",
        },
      },
    }],
  },
}
EOF
	wait_for "${cluster}: over-capacity pod rejected with OutOfcpu" 60 \
		pod_reason_is "${cluster}" cpucheck OutOfcpu
	assert_admission_within_requests "${cluster}" "${cluster}-master-1"
	assert_cmd "${cluster}: restart policy" "unless-stopped" \
		docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "${cluster}-master-1"
	# resolv.conf must not point at docker's stub loopback (coredns uses
	# dnsPolicy Default and would forward to itself and loop).
	docker exec "${cluster}-master-1" sh -c '! grep -qE "^nameserver[[:space:]]+127\\." /etc/resolv.conf' \
		|| fail "${cluster}: resolv.conf still points at a loopback stub"
	# Published credentials: complete set, 64-hex token material, endpoint.
	docker exec "${cluster}-master-1" test -s /etc/cluster/token \
		|| fail "${cluster}: published token missing"
	docker exec "${cluster}-master-1" grep -qE '^[0-9a-f]{64}$' /etc/cluster/ca-hash \
		|| fail "${cluster}: published ca-hash is not 64 hex chars"
	docker exec "${cluster}-master-1" grep -qE '^[0-9a-f]{64}$' /etc/cluster/cert-key \
		|| fail "${cluster}: published cert-key is not 64 hex chars"
	docker exec "${cluster}-master-1" grep -q ':6443$' /etc/cluster/api-endpoint \
		|| fail "${cluster}: published api-endpoint does not end in :6443"
	docker exec "${cluster}-master-1" test -s /etc/cluster/admin.conf \
		|| fail "${cluster}: published admin.conf missing"
	# The kubeadm init CLI flags landed observably: our advertise address
	# in the apiserver static pod spec, and our control-plane endpoint
	# (which kubeadm consumes into kubeconfigs and certificate SANs
	# rather than the pod command line) as the admin.conf server.
	# shellcheck disable=SC2310
	apiserver_cmd=$(zk "${cluster}" kubectl -n kube-system get pod "kube-apiserver-${cluster}-master-1" \
		-o jsonpath='{.spec.containers[0].command}' 2> /dev/null) || apiserver_cmd=""
	master_ip=$(container_ip "${cluster}-master-1")
	[[ ${apiserver_cmd} == *"--advertise-address=${master_ip}"* ]] \
		|| fail "${cluster}: static pod misses our advertise address: ${apiserver_cmd}"
	assert_cmd "${cluster}: admin.conf points at the endpoint" "https://${master_ip}:6443" \
		docker exec "${cluster}-master-1" grep -Eo 'https://[^[:space:]]+' /etc/kubernetes/admin.conf
	# The static pods must run the preloaded images (the kubeadm binary's
	# own version, pinned via --kubernetes-version at init): a skewed
	# compiled default would live-pull different tags instead of using
	# the store shipped in the image.
	# shellcheck disable=SC2310
	apiserver_image=$(zk "${cluster}" kubectl -n kube-system get pod "kube-apiserver-${cluster}-master-1" \
		-o jsonpath='{.spec.containers[0].image}' 2> /dev/null) || apiserver_image=""
	kubeadm_version=$(docker exec "${cluster}-master-1" kubeadm version -o short 2> /dev/null) || kubeadm_version=""
	[[ -n ${kubeadm_version} && ${apiserver_image} == *":${kubeadm_version}" ]] \
		|| fail "${cluster}: apiserver runs '${apiserver_image}', want tag '${kubeadm_version}' (init must use the preloaded images)"
	# The image build fetches the kubeadm images into the containerd store
	# that ships in the image layer. A missing image would turn every init
	# into a live pull, which only shows on an offline host.
	images=$(docker exec "${cluster}-master-1" ctr -n k8s.io images ls 2> /dev/null) || images=""
	for img in kube-apiserver etcd coredns kube-proxy pause; do
		[[ ${images} == *"${img}"* ]] \
			|| fail "${cluster}: preloaded image '${img}' missing from the containerd store"
	done
	# The image HEALTHCHECK reads the local daemons (containerd's process
	# plus kubelet's healthz - the cluster state it must NOT use: this
	# node is NotReady without a CNI). Flip it off and back: unhealthy
	# is advisory metadata, so docker keeps the container running, and
	# the verdict recovers with the daemon.
	wait_for "${cluster}: master container healthy" 120 health_is "${cluster}-master-1" healthy
	log "${cluster}: killing containerd must turn the HEALTHCHECK unhealthy"
	docker exec "${cluster}-master-1" pkill -x containerd \
		|| fail "${cluster}: pkill -x containerd failed"
	wait_for "${cluster}: containerd gone" 30 containerd_gone "${cluster}-master-1"
	wait_for "${cluster}: master unhealthy after containerd died" 120 \
		health_is "${cluster}-master-1" unhealthy
	# shellcheck disable=SC2310
	container_running "${cluster}-master-1" \
		|| fail "${cluster}: docker stopped the unhealthy container"
	# ...and status renders the same verdict docker inspect reports.
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" status 2>&1) || fail "${cluster}: status failed: ${out}"
	grep -E "^${cluster}-master-1[[:space:]]+running[[:space:]]+unhealthy$" \
		<<< "${out}" > /dev/null \
		|| fail "${cluster}: status misses the unhealthy verdict for ${cluster}-master-1: ${out}"
	log "${cluster}: restarting containerd must turn the HEALTHCHECK healthy"
	# The same command entrypoint.sh runs in start_containerd (its config
	# edits already live in the file), detached so the exec does not hold
	# the probe loop's hand.
	docker exec -d "${cluster}-master-1" sh -c \
		'containerd > /var/log/containerd.log 2>&1 &'
	wait_for "${cluster}: master healthy after the containerd restart" 120 \
		health_is "${cluster}-master-1" healthy
	# Health tracks daemons, not the cluster: without a CNI the node is
	# NotReady yet the container is healthy. Killing kubelet alone must
	# NOT flip the verdict: the supervisor restarts it in seconds, well
	# inside the HEALTHCHECK's 3-strike (~30s) window, so a transient
	# blip stays healthy by design. A persistent outage is what turns
	# it unhealthy (proven above with containerd, which nothing restarts).
	wait_for "${cluster}: node NotReady without a CNI" 60 node_status_is "${cluster}" \
		"${cluster}-master-1" False
	wait_for "${cluster}: still healthy while NotReady" 120 health_is "${cluster}-master-1" healthy
	log "${cluster}: killing kubelet must leave the HEALTHCHECK healthy"
	docker exec "${cluster}-master-1" pkill -f "kubelet --config" \
		|| fail "${cluster}: pkill kubelet failed"
	wait_for "${cluster}: supervisor logged the restart" 60 log_has "${cluster}-master-1" \
		"kubelet exited, restarting"
	wait_for "${cluster}: kubelet supervised back" 60 kubelet_running "${cluster}-master-1"
	wait_for "${cluster}: still healthy after the kubelet restart" 120 \
		health_is "${cluster}-master-1" healthy
	# ...but a kubelet that stays down must flip the verdict: STOP freezes
	# it in place (a kill would just be supervised back, as proven above),
	# the 3-strike probe window turns unhealthy, and CONT resumes it. This
	# is the persistent branch of "health tracks daemons, not the cluster".
	log "${cluster}: a stopped kubelet turns the HEALTHCHECK unhealthy"
	docker exec "${cluster}-master-1" sh -c 'kill -STOP $(pgrep -f "[k]ubelet --config")'
	wait_for "${cluster}: master unhealthy with kubelet stopped" 180 \
		health_is "${cluster}-master-1" unhealthy
	log "${cluster}: resuming the kubelet turns the HEALTHCHECK healthy"
	docker exec "${cluster}-master-1" sh -c 'kill -CONT $(pgrep -f "[k]ubelet --config")'
	wait_for "${cluster}: kubelet resumed" 60 kubelet_running "${cluster}-master-1"
	wait_for "${cluster}: master healthy after the resume" 120 \
		health_is "${cluster}-master-1" healthy
}

# The zek.sh surface no other test reaches. It is split into five
# independently scheduled tests so no one run can grow past the
# ten-minute CI budget: the basic commands, the functional flag probe,
# the loud error paths, the timeout/IP failure paths, and clean + destroy.

test_smoke_1() {
	local cluster=$1 out
	# --version and --help are the actions that must work without a
	# cluster or Docker: both print during flag parsing and exit.
	out=$(./zek.sh --version) || fail "${cluster}: --version failed: ${out}"
	[[ ${out} =~ ^zek[[:space:]][0-9]+\.[0-9]+\.[0-9]+$ ]] \
		|| fail "${cluster}: --version output: want 'zek <x.y.z>', got '${out}'"
	out=$(./zek.sh --help) || fail "${cluster}: --help failed: ${out}"
	[[ ${out} == *"Usage:"* && ${out} == *"destroy"* && ${out} == *"--workers"* ]] \
		|| fail "${cluster}: --help output misses the usage summary: ${out}"
	out=$(./zek.sh -h) || fail "${cluster}: -h failed: ${out}"
	[[ ${out} == *"Usage:"* ]] || fail "${cluster}: -h output misses the usage summary: ${out}"
	up_cluster "${cluster}" 1 1
	# status prints the HEALTHCHECK verdict as its own column, so the
	# master's first successful probe has to land before the read.
	wait_for "${cluster}: master container healthy" 120 health_is "${cluster}-master-1" healthy
	# status: lists the node containers and the cluster nodes; merge
	# stderr so a failing status lands in the FAIL line instead of
	# being lost in the shared output (the entrypoint logs to stderr).
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" status 2>&1) || fail "${cluster}: status failed: ${out}"
	[[ ${out} == *"${cluster}-master-1"* ]] || fail "${cluster}: status misses ${cluster}-master-1"
	# Pin the health column itself: name, state and verdict in order,
	# so a status that drops or reorders it stops passing silently.
	grep -E "^${cluster}-master-1[[:space:]]+running[[:space:]]+healthy$" \
		<<< "${out}" > /dev/null \
		|| fail "${cluster}: status misses the health verdict for ${cluster}-master-1"
	# logs follows the container (-f), so bound it; the entrypoint's own
	# [zek] lines must come through. timeout execs a binary (zk is a
	# shell function) and its group kill is what actually stops
	# docker logs -f. The entrypoint logs to stderr, so merge both
	# streams into the capture.
	out=$(timeout 5 ./zek.sh --cluster "${cluster}" logs "${cluster}-master-1" 2>&1 || true)
	[[ ${out} == *"[zek]"* ]] || fail "${cluster}: logs gave no [zek] output"

	# kubectl exec needs the `--` delimiter to survive zek and the
	# entrypoint; netcheck only proves that inside the CNI tests, so
	# guard it here too. A hostNetwork pod needs no CNI in this test.
	log "${cluster}: kubectl exec -- on a hostNetwork pod"
	zk "${cluster}" kubectl apply -f - > /dev/null << EOF
---
{
  apiVersion: "v1",
  kind: "Pod",
  metadata: {
    name: "e2e-exec",
  },
  spec: {
    nodeSelector: {
      kubernetes.io/hostname: "${cluster}-master-1",
    },
    hostNetwork: true,
    tolerations: [{
      operator: "Exists",
    }],
    restartPolicy: "Never",
    containers: [{
      name: "app",
      image: "busybox:latest",
      command: [
        "sleep",
        "600",
      ],
    }],
  },
}
EOF
	zk "${cluster}" kubectl wait --for=condition=Ready pod/e2e-exec \
		--timeout="${ZEK_E2E_TIMEOUT}s"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" kubectl exec e2e-exec -- echo exec-ok 2>&1) \
		|| fail "${cluster}: kubectl exec -- failed: ${out}"
	[[ ${out} == exec-ok ]] \
		|| fail "${cluster}: exec output: want 'exec-ok', got '${out}'"
	# stdin exec: -i must carry the pipe through zek and the entrypoint
	# (no -t, so no CR translation on the round trip).
	# shellcheck disable=SC2310
	out=$(printf 'stdin-ok\n' | zk "${cluster}" kubectl exec -i e2e-exec -- cat 2>&1) \
		|| fail "${cluster}: kubectl exec -i failed: ${out}"
	[[ ${out} == stdin-ok ]] \
		|| fail "${cluster}: stdin exec: want 'stdin-ok', got '${out}'"
	zk "${cluster}" kubectl delete pod/e2e-exec --wait=false > /dev/null

	# Every value flag parses on a command that touches nothing (status
	# only reads docker/kubectl); all eight reappear in --flag=value form
	# in the next call.
	out=$(./zek.sh --cluster "${cluster}" --timeout=600 --image "${ZEK_IMAGE}" \
		--subnet 172.20.254.0/24 --master-ip 172.20.254.2 --dns 1.1.1.1 \
		--pod-cidr 10.245.0.0/16 --mounts "${WORK_DIR}:/e2e-mount" \
		status 2>&1) || fail "${cluster}: flag parse failed: ${out}"
	[[ ${out} == *"${cluster}-master-1"* ]] \
		|| fail "${cluster}: status misses ${cluster}-master-1 after flag parse"
	# The same eight in the --flag=value spelling, all on one command.
	out=$(./zek.sh --cluster="${cluster}" --timeout=600 --image="${ZEK_IMAGE}" \
		--subnet=172.20.254.0/24 --master-ip=172.20.254.2 --dns=1.1.1.1 \
		--pod-cidr=10.245.0.0/16 --mounts="${WORK_DIR}:/e2e-mount" \
		status 2>&1) || fail "${cluster}: --flag=value parse failed: ${out}"
	[[ ${out} == *"${cluster}-master-1"* ]] \
		|| fail "${cluster}: status misses ${cluster}-master-1 after --flag=value parse"
	# Flag beats env - the precedence every flag shares - and the env
	# twin alone is honored when no flag is given.
	if ! out=$(env ZEK_CLUSTER=e2e-nope ./zek.sh --cluster "${cluster}" status 2>&1); then
		fail "${cluster}: --cluster must beat ZEK_CLUSTER: ${out}"
	fi
	[[ ${out} == *"${cluster}-master-1"* ]] \
		|| fail "${cluster}: --cluster won over ZEK_CLUSTER but ran: ${out}"
}

test_smoke_2() {
	local cluster=$1
	local flags_probe="${cluster}--flags"
	# --subnet/--master-ip/--pod-cidr must really shape the network, then
	# master and the node spec kube-proxy and the CNI read, not just
	# parse: a throwaway cluster is created with explicit values and
	# inspected before it is destroyed again.
	log "${cluster}: --subnet/--master-ip/--pod-cidr reach docker and the node"
	local probe_subnet=172.20.250.0/24 probe_master_ip=172.20.250.2 probe_pod_cidr=10.246.0.0/16
	local actual_subnet actual_ip octet
	./zek.sh --cluster "${flags_probe}" --subnet "${probe_subnet}" \
		--master-ip "${probe_master_ip}" --pod-cidr "${probe_pod_cidr}" \
		up --workers 0 --masters 1
	actual_subnet=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "${flags_probe}-net")
	actual_ip=$(container_ip "${flags_probe}-master-1")
	# The controller-manager stamps spec.podCIDR onto the node object
	# seconds after registration; probe_pod_cidr_is polls for the value.
	wait_for "${cluster}: --pod-cidr reached the node spec" 120 \
		probe_pod_cidr_is "${flags_probe}" "${probe_pod_cidr}"
	# A single-master cluster has no LB, so .10 is a normal host address.
	# Occupy .3-.9 on the probe network, then the next worker must take
	# .10: the allocator must not reserve the address for an LB that does
	# not exist. The holders use the node image itself (no extra pull).
	log "${cluster}: single-master scaling may use the LB address"
	for octet in 3 4 5 6 7 8 9; do
		docker run -d --name "${flags_probe}-hold-${octet}" \
			--network "${flags_probe}-net" --ip "172.20.250.${octet}" \
			--entrypoint sleep "${ZEK_IMAGE}" 300 > /dev/null \
			|| fail "${cluster}: cannot reserve 172.20.250.${octet}"
	done
	env -u ZEK_SUBNET ./zek.sh --cluster "${flags_probe}" up --workers 1 \
		|| fail "${cluster}: single-master growth to .10 failed"
	assert_cmd "${cluster}: single-master worker used .10" "172.20.250.10" \
		container_ip "${flags_probe}-worker-1"
	./zek.sh --cluster "${flags_probe}" destroy > /dev/null 2>&1 || true
	assert_eq "${cluster}: --subnet reached the network" "${probe_subnet}" "${actual_subnet}"
	assert_eq "${cluster}: --master-ip reached the master" "${probe_master_ip}" "${actual_ip}"

	# A successful scale inside an offset /28 proves the allocator walks past
	# addresses outside the subnet instead of dying on the first candidate:
	# master .18, worker-1 .19, so the new worker-2 must get .20. Then the
	# same /28 refuses an impossible growth before touching the topology:
	# it has thirteen hosts (.18-.30); with .18/.19/.20 taken only ten are
	# left, fewer than the twelve new workers a scale to 14 needs. The probe
	# commands unset this job's pre-allocated ZEK_SUBNET (env -u): the
	# creation passes --subnet explicitly, and the later scalings would
	# otherwise inherit this job's pre-allocated /24 instead of the tiny
	# subnet.
	log "${cluster}: scaling in a narrow, offset subnet"
	env -u ZEK_SUBNET ./zek.sh --cluster "${cluster}--tiny" --subnet 172.20.248.16/28 \
		--master-ip 172.20.248.18 up --workers 1 --masters 1 \
		> /dev/null 2>&1 || fail "${cluster}: cannot create the tiny-subnet probe cluster"
	env -u ZEK_SUBNET ./zek.sh --cluster "${cluster}--tiny" up --workers 2 \
		|| fail "${cluster}: growing inside the tiny subnet failed"
	assert_cmd "${cluster}: tiny-subnet worker followed the master" "172.20.248.20" \
		container_ip "${cluster}--tiny-worker-2"
	# A single-master cluster without an LB has its master count locked,
	# whatever the subnet: the refusal is immediate. An HA *create* in this
	# /28 still dies on the derived LB address (.10), which its usable
	# range does not cover.
	assert_die "${cluster}: master scaling refused without an LB" \
		"cannot scale masters without a load balancer" \
		env -u ZEK_SUBNET ./zek.sh --cluster "${cluster}--tiny" up --masters 2
	assert_die "${cluster}: HA create with an unusable LB address" \
		"is outside the cluster subnet" \
		env -u ZEK_SUBNET ./zek.sh --cluster "${cluster}--tiny-lb" \
		--subnet 172.20.248.16/28 --master-ip 172.20.248.18 up --masters 2
	assert_die "${cluster}: scale beyond the free address range" \
		"not enough free addresses" \
		env -u ZEK_SUBNET ./zek.sh --cluster "${cluster}--tiny" up --workers 14
	./zek.sh --cluster "${cluster}--tiny" destroy > /dev/null 2>&1 || true
}

test_smoke_3() {
	local cluster=$1 out role join_ca_hash join_api_endpoint master1_ip other_subnet marker_env
	# The entrypoint and join probes below need a real node; every loud
	# error path between them must leave this cluster untouched.
	up_cluster "${cluster}" 1 1
	# Loud error paths; none of these may touch the cluster.
	assert_die "${cluster}: --cluster without a value" "--cluster needs a cluster name" \
		./zek.sh --cluster
	assert_die "${cluster}: short flags are gone" "usage:" ./zek.sh -c "${cluster}" status
	assert_die "${cluster}: invalid mount" "invalid mount" \
		./zek.sh --mounts bad status
	assert_die "${cluster}: relative mount host path" "invalid mount" \
		./zek.sh --mounts data:/mnt/data status
	assert_die "${cluster}: invalid --subnet" "invalid subnet" \
		./zek.sh --subnet garbage status
	assert_die "${cluster}: invalid --master-ip" "invalid master IP" \
		./zek.sh --master-ip 999.1.1.1 status
	assert_die "${cluster}: invalid --dns" "invalid DNS IP" \
		./zek.sh --dns 1.2.3.4/24 status
	assert_die "${cluster}: invalid --pod-cidr" "invalid pod CIDR" \
		./zek.sh --pod-cidr garbage status
	assert_die "${cluster}: prefix above 32" "invalid subnet" \
		./zek.sh --subnet 172.20.0.0/33 status
	assert_die "${cluster}: leading-zero octet" "invalid subnet" \
		./zek.sh --subnet 172.020.0.0/24 status
	assert_die "${cluster}: leading-zero prefix" "invalid subnet" \
		./zek.sh --subnet 172.20.0.0/08 status
	assert_die "${cluster}: /0 subnet" "invalid subnet" \
		./zek.sh --subnet 0.0.0.0/0 status
	assert_die "${cluster}: non-canonical subnet" "expected the network address" \
		./zek.sh --subnet 10.99.0.5/24 status
	assert_die "${cluster}: non-canonical pod CIDR" "expected the network address" \
		./zek.sh --pod-cidr 10.244.0.5/16 status
	assert_die "${cluster}: master colliding with the LB IP" "load balancer's IP" \
		env ZEK_MASTERS=9 ./zek.sh --cluster "${cluster}-lbcol" up
	# These recursive invocations must die during argument validation, before
	# the stale-cluster sweep: a passing one would inherit this job's
	# ZEK_SUBNET and could sweep/destroy parallel jobs' clusters.
	assert_die "${cluster}: duplicate test names" "requested twice" \
		./e2e.sh smoke-1 smoke-1
	assert_die "${cluster}: --e2e-tests plus positional tests" "mutually exclusive" \
		./e2e.sh --e2e-tests smoke-1 smoke-1
	assert_die "${cluster}: ZEK_E2E_TESTS plus positional tests" "mutually exclusive" \
		env ZEK_E2E_TESTS=smoke-1 ./e2e.sh smoke-1
	assert_die "${cluster}: empty --e2e-tests" "--e2e-tests needs a non-empty value" \
		./e2e.sh --e2e-tests=
	# The numeric bounds are checked before the stale sweep destroys
	# anything, so these die with zero side effects.
	assert_die "${cluster}: ZEK_E2E_JOBS below 1" "ZEK_E2E_JOBS must be an integer" \
		env ZEK_E2E_JOBS=0 ./e2e.sh
	assert_die "${cluster}: non-numeric ZEK_E2E_JOBS" "ZEK_E2E_JOBS must be an integer" \
		env ZEK_E2E_JOBS=two ./e2e.sh
	assert_die "${cluster}: ZEK_E2E_TIMEOUT below 1" "ZEK_E2E_TIMEOUT must be an integer" \
		env ZEK_E2E_TIMEOUT=0 ./e2e.sh
	assert_die "${cluster}: oversized ZEK_E2E_JOBS" "ZEK_E2E_JOBS must be an integer 1-64" \
		env ZEK_E2E_JOBS=99 ./e2e.sh
	assert_die "${cluster}: oversized ZEK_E2E_TIMEOUT" "ZEK_E2E_TIMEOUT must be an integer 1-86400" \
		env ZEK_E2E_TIMEOUT=999999 ./e2e.sh
	assert_die "${cluster}: oversized ZEK_TIMEOUT" "ZEK_TIMEOUT must be an integer 1-86400" \
		env ZEK_TIMEOUT=99999 ./e2e.sh
	assert_die "${cluster}: overflowing ZEK_E2E_JOBS" "ZEK_E2E_JOBS must be an integer 1-64" \
		env ZEK_E2E_JOBS=9223372036854775808 ./e2e.sh
	assert_die "${cluster}: empty --image" "--image needs a value" \
		./zek.sh --image= status
	assert_die "${cluster}: empty --cluster" "--cluster needs a cluster name" \
		./zek.sh --cluster= status
	assert_die "${cluster}: empty --timeout" "--timeout needs a number of seconds" \
		./zek.sh --timeout= status
	assert_die "${cluster}: invalid --timeout" "invalid timeout" \
		./zek.sh --timeout abc status
	assert_die "${cluster}: oversized --timeout" "invalid timeout" \
		./zek.sh --timeout 99999 status
	assert_die "${cluster}: invalid cluster name" "invalid cluster name" \
		./zek.sh --cluster "bad name" status
	# The up-only numbers are validated in cmd_up after the flag > env
	# merge, so a bad env twin must die there (with no cluster touched)
	# and name both spellings in the message.
	assert_die "${cluster}: invalid ZEK_WORKERS" "invalid workers 'abc'" \
		env ZEK_WORKERS=abc ./zek.sh --cluster "${cluster}-nope" up
	assert_die "${cluster}: invalid ZEK_MASTERS" "invalid masters '0'" \
		env ZEK_MASTERS=0 ./zek.sh --cluster "${cluster}-nope" up
	assert_die "${cluster}: invalid ZEK_POD_CIDR env" "invalid pod CIDR" \
		env ZEK_POD_CIDR=garbage ./zek.sh status
	assert_die "${cluster}: invalid ZEK_LATEST" "invalid ZEK_LATEST" \
		env ZEK_LATEST=bogus ./zek.sh status
	assert_die "${cluster}: invalid ZEK_LB" "invalid ZEK_LB" \
		env ZEK_LB=2 ./zek.sh status
	assert_die "${cluster}: ZEK_CLUSTER selects the cluster" \
		"no cluster named e2e-nope" env ZEK_CLUSTER=e2e-nope ./zek.sh status
	assert_die "${cluster}: clean refuses a control-plane node" "cannot clean" \
		./zek.sh --cluster "${cluster}" clean "${cluster}-master-1"

	# The remaining loud promises: missing flag values, non-numeric
	# sizes, clean's name checks and the usage paths. None of these may
	# touch the cluster.
	assert_die "${cluster}: --timeout without a value" "needs a number of seconds" \
		./zek.sh --timeout
	for flag in --subnet --master-ip --dns --pod-cidr --mounts; do
		assert_die "${cluster}: ${flag} without a value" "needs a value" ./zek.sh "${flag}"
		assert_die "${cluster}: ${flag}= with an empty value" "needs a value" \
			./zek.sh "${flag}="
	done
	assert_die "${cluster}: --workers non-numeric" "invalid workers 'abc'" \
		zk "${cluster}" up --workers abc
	assert_die "${cluster}: --masters non-numeric" "invalid masters 'abc'" \
		zk "${cluster}" up --masters abc
	assert_die "${cluster}: clean rejects an unknown name" "is not a worker of cluster" \
		./zek.sh --cluster "${cluster}" clean not-a-node
	assert_die "${cluster}: clean rejects a missing container" "no container named" \
		./zek.sh --cluster "${cluster}" clean "${cluster}-worker-99"
	assert_die "${cluster}: clean without a name" "usage:" \
		./zek.sh --cluster "${cluster}" clean
	assert_die "${cluster}: logs without a name" "usage:" \
		./zek.sh --cluster "${cluster}" logs
	assert_die "${cluster}: up with an unknown argument" "usage:" \
		zk "${cluster}" up foo
	# Host-address validation (require_host_ip): every address docker would
	# allocate is checked before the network exists, so none of these may
	# create anything (throwaway -nope cluster).
	assert_die "${cluster}: master on the network address" "is the network address" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 --master-ip 172.20.250.0 up
	assert_die "${cluster}: master on the gateway" "is the gateway" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 --master-ip 172.20.250.1 up
	assert_die "${cluster}: master on the broadcast" "is the broadcast address" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 --master-ip 172.20.250.255 up
	assert_die "${cluster}: master outside the subnet" "is outside the cluster subnet" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 --master-ip 172.20.251.2 up
	# Workers follow the masters, and their addresses go through the same
	# validation before anything is created: one that would land on the
	# broadcast address (the walk hits it after the last host) and one that
	# would land on the load balancer's own IP (<subnet>.10).
	assert_die "${cluster}: worker on the broadcast" "is the broadcast address" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 \
		--master-ip 172.20.250.253 up --workers 3 --masters 1
	assert_die "${cluster}: worker on the load balancer" "load balancer's IP" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 \
		--master-ip 172.20.250.8 up --workers 1 --masters 2
	# --lb reserves .10 for its own LB even with one master, for both the
	# master walk and the workers following it.
	assert_die "${cluster}: --lb worker on the load balancer" "load balancer's IP" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 \
		--master-ip 172.20.250.8 --lb up --workers 2 --masters 1
	assert_die "${cluster}: --lb master on the load balancer" "load balancer's IP" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 \
		--master-ip 172.20.250.10 --lb up --workers 0 --masters 1
	assert_die "${cluster}: ZEK_LB reserves the load balancer IP" "load balancer's IP" \
		env ZEK_LB=1 ./zek.sh --cluster "${cluster}-nope" --subnet 172.20.250.0/24 \
		--master-ip 172.20.250.10 up --workers 0 --masters 1
	# The derived address must be a real dotted quad: on a /16 the walk can
	# overflow the last octet, which must die before a network is created.
	assert_die "${cluster}: worker octet overflow" "invalid worker 2" \
		./zek.sh --cluster "${cluster}-nope" --subnet 172.20.0.0/16 \
		--master-ip 172.20.0.254 up --workers 2 --masters 1
	# Reusing an existing network with a disagreeing --subnet must die
	# instead of deriving container IPs from the wrong subnet: simulate a
	# retry after a failed create (network exists, master does not).
	docker network create --driver bridge --subnet 172.20.253.0/24 "${cluster}--mismatch-net" > /dev/null \
		|| fail "${cluster}: cannot create mismatch network (subnet taken?)"
	assert_die "${cluster}: --subnet mismatch on reuse" "uses subnet" \
		./zek.sh --cluster "${cluster}--mismatch" --subnet 172.20.254.0/24 up --workers 0 --masters 1
	docker network rm "${cluster}--mismatch-net" > /dev/null 2>&1 || true
	# The same refusal must protect a live cluster, not only a create retry.
	other_subnet=172.31.252.0/24
	assert_die "${cluster}: --subnet mismatch on a live cluster" "uses subnet" \
		./zek.sh --cluster "${cluster}" --subnet "${other_subnet}" up
	# A --subnet overlapping a *different* live network dies at create
	# time instead of overlapping it (nothing of ours is created first).
	docker network create --driver bridge --subnet 172.21.0.0/16 "${cluster}--overlap-helper" > /dev/null \
		|| fail "${cluster}: cannot create overlap helper network (subnet taken?)"
	assert_die "${cluster}: overlapping --subnet" "cannot create network" \
		./zek.sh --cluster "${cluster}--overlap" --subnet 172.21.5.0/24 up --workers 0 --masters 1
	docker network rm "${cluster}--overlap-helper" > /dev/null 2>&1 || true
	# A failed create can leave an LB behind; a no-LB create for the same
	# cluster must remove it. The master start fails afterwards (its .2 is
	# held by a helper), so this costs no bring-up.
	log "${cluster}: a no-LB create removes a leftover LB"
	docker network create --driver bridge --subnet 172.31.251.0/24 "${cluster}--stale-net" > /dev/null \
		|| fail "${cluster}: cannot create stale-LB network (subnet taken?)"
	docker run -d --name "${cluster}--stale-lb" --network "${cluster}--stale-net" \
		--ip 172.31.251.3 --entrypoint sleep "${ZEK_IMAGE}" 300 > /dev/null \
		|| fail "${cluster}: cannot create the stale LB container"
	docker run -d --name "${cluster}--stale-hold" --network "${cluster}--stale-net" \
		--ip 172.31.251.2 --entrypoint sleep "${ZEK_IMAGE}" 300 > /dev/null \
		|| fail "${cluster}: cannot hold the master address"
	# The held IP triggers the retryable error; timeout 15 bounds that
	# budget and the removal log proves remove_lb ran first.
	assert_die "${cluster}: no-LB create removes the leftover LB" \
		"removing ${cluster}--stale-lb" \
		timeout 15 ./zek.sh --cluster "${cluster}--stale" --subnet 172.31.251.0/24 up --workers 0 --masters 1
	if docker inspect "${cluster}--stale-lb" > /dev/null 2>&1; then
		fail "${cluster}: no-LB create kept the leftover LB"
	fi
	docker rm -f "${cluster}--stale-master-1" "${cluster}--stale-hold" > /dev/null 2>&1 || true
	docker network rm "${cluster}--stale-net" > /dev/null 2>&1 || true
	# A leftover node container without master-1 must die before any
	# reconcile path can treat it as an existing cluster.
	log "${cluster}: node containers without master-1 are refused"
	docker run -d --name "${cluster}--orphan-worker-1" --entrypoint sleep "${ZEK_IMAGE}" 300 \
		> /dev/null || fail "${cluster}: cannot create the orphan worker container"
	assert_die "${cluster}: orphan node without master-1" "found node containers without" \
		./zek.sh --cluster "${cluster}--orphan" up --workers 0 --masters 1
	docker rm -f "${cluster}--orphan-worker-1" > /dev/null
	# Up-only size bounds: range, leading zeros (octal trap) and empty.
	assert_die "${cluster}: --workers out of range" "out of range" \
		zk "${cluster}" up --workers 65
	assert_die "${cluster}: --masters out of range" "out of range" \
		zk "${cluster}" up --masters 65
	assert_die "${cluster}: --workers negative" "invalid workers '-1'" \
		zk "${cluster}" up --workers -1
	assert_die "${cluster}: --masters zero" "invalid masters '0'" \
		zk "${cluster}" up --masters 0
	assert_die "${cluster}: --workers leading zero" "invalid workers '08'" \
		zk "${cluster}" up --workers 08
	assert_die "${cluster}: --workers empty" "--workers needs a value" \
		zk "${cluster}" up --workers=
	assert_die "${cluster}: --masters empty" "--masters needs a value" \
		zk "${cluster}" up --masters=
	assert_die "${cluster}: --workers without a value" "--workers needs a value" \
		zk "${cluster}" up --workers
	assert_die "${cluster}: --masters without a value" "--masters needs a value" \
		zk "${cluster}" up --masters
	assert_die "${cluster}: duplicate bare number" "may appear once" \
		zk "${cluster}" up 1 2
	assert_die "${cluster}: --image without a value" "--image needs a value" \
		./zek.sh --image
	# Trailing arguments on commands that take none must die instead of
	# silently operating on the default cluster.
	assert_die "${cluster}: destroy with a trailing arg" "usage:" \
		./zek.sh --cluster "${cluster}" destroy extra
	assert_die "${cluster}: status with a trailing arg" "usage:" \
		zk "${cluster}" status extra
	assert_die "${cluster}: down with a trailing arg" "usage:" \
		zk "${cluster}" down extra
	assert_die "${cluster}: up flag after the command" "usage:" \
		zk "${cluster}" up --cluster foo
	assert_die "${cluster}: unknown command" "usage:" ./zek.sh bogus-command
	assert_die "${cluster}: logs on a missing container" "No such container" \
		./zek.sh --cluster "${cluster}" logs "${cluster}-worker-99"
	assert_die "${cluster}: kubectl with no cluster" "No such container" \
		./zek.sh --cluster "${cluster}-nope" kubectl get nodes
	# e2e.sh's own bounds: bad ZEK_TIMEOUT dies before the stale sweep,
	# empty ZEK_E2E_TESTS dies like the flag form, and the boolean only
	# accepts bare/=1.
	assert_die "${cluster}: bad ZEK_TIMEOUT" "ZEK_TIMEOUT must be an integer" \
		env ZEK_TIMEOUT=abc ./e2e.sh smoke-1
	assert_die "${cluster}: empty ZEK_E2E_TESTS" "needs a non-empty value" \
		env ZEK_E2E_TESTS= ./e2e.sh
	assert_die "${cluster}: --e2e-keep-on-fail=2" "is a boolean" \
		./e2e.sh --e2e-keep-on-fail=2 smoke-1
	assert_die "${cluster}: ZEK_E2E_KEEP_ON_FAIL=2" "must be 0 or 1" \
		env ZEK_E2E_KEEP_ON_FAIL=2 ./e2e.sh smoke-1
	assert_die "${cluster}: --cilium-version without a value" "needs a value" \
		./e2e.sh --cilium-version
	# e2e.sh's own --flag=value spellings die the same loud deaths (all
	# before the stale sweep, so none of these touch any cluster) - plus
	# an unknown test name, which is a usage error, not a test.
	assert_die "${cluster}: --timeout= form" "must be an integer" ./e2e.sh --timeout=abc smoke-1
	assert_die "${cluster}: --e2e-timeout= form" "must be an integer" ./e2e.sh --e2e-timeout=0 smoke-1
	assert_die "${cluster}: --e2e-jobs= form" "must be an integer" \
		env ZEK_E2E_JOBS=2 ./e2e.sh --e2e-jobs=two smoke-1
	assert_die "${cluster}: --image= form" "not found" ./e2e.sh --image=x-nope smoke-1
	assert_die "${cluster}: --e2e-tests= plus positional" "mutually exclusive" \
		./e2e.sh --e2e-tests=smoke-1 smoke-1
	assert_die "${cluster}: unknown test name" "usage:" ./e2e.sh bogus-test

	# The entrypoint's own flag surface: every value flag must
	# die without a value, every flag must parse on the kubectl role,
	# --kubeconfig must work, `--` must forward and no args must drop
	# into an interactive shell.
	log "${cluster}: entrypoint flag surface"
	# WAIT_TIMEOUT=1 keeps a regression here from waiting out the default
	# kubectl budget and blowing the job's ten-minute ceiling.
	for flag in --cluster-dir --node-name --pod-cidr --node-dns --api-endpoint \
		--join-token --join-ca-hash --join-api-endpoint --join-cert-key \
		--lb-backends --kubeconfig; do
		assert_die "${cluster}: entrypoint ${flag} without a value" "needs a value" \
			docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh kubectl "${flag}"
		assert_die "${cluster}: entrypoint ${flag}= empty" "needs a value" \
			docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh kubectl "${flag}="
		assert_die "${cluster}: entrypoint ${flag} '' empty" "needs a value" \
			docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh kubectl "${flag}" ""
	done
	assert_die "${cluster}: entrypoint rejects an unknown role" "usage:" \
		docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh bogus
	# Booleans accept bare and =1, reject any other value, and the node
	# roles reject stray arguments (only kubectl passes things through).
	assert_die "${cluster}: entrypoint --master-join=2" "is a boolean" \
		docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh master --master-join=2
	assert_die "${cluster}: entrypoint --no-host-modules=0" "is a boolean" \
		docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh worker --no-host-modules=0
	# An empty value is still a value: booleans must give the boolean error,
	# not the value-flag "needs a value" error.
	for flag in --master-join --no-host-modules; do
		assert_die "${cluster}: entrypoint ${flag}= empty" "is a boolean" \
			docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh kubectl "${flag}="
	done
	# The env twins are validated after the flags, so a bad value dies but
	# a valid flag can override it (flag > env).
	assert_die "${cluster}: MASTER_JOIN env is validated" "invalid MASTER_JOIN" \
		docker exec -e MASTER_JOIN=2 "${cluster}-master-1" /entrypoint.sh kubectl get nodes
	assert_die "${cluster}: NO_HOST_MODULES env is validated" "invalid NO_HOST_MODULES" \
		docker exec -e NO_HOST_MODULES=2 "${cluster}-master-1" /entrypoint.sh kubectl get nodes
	assert_die "${cluster}: WAIT_TIMEOUT env is validated" "invalid WAIT_TIMEOUT" \
		docker exec -e WAIT_TIMEOUT=0 "${cluster}-master-1" /entrypoint.sh kubectl get nodes
	assert_die "${cluster}: non-numeric WAIT_TIMEOUT env" "invalid WAIT_TIMEOUT" \
		docker exec -e WAIT_TIMEOUT=abc "${cluster}-master-1" /entrypoint.sh kubectl get nodes
	assert_die "${cluster}: oversized WAIT_TIMEOUT env" "invalid WAIT_TIMEOUT" \
		docker exec -e WAIT_TIMEOUT=99999 "${cluster}-master-1" /entrypoint.sh kubectl get nodes
	out=$(docker exec -e MASTER_JOIN=2 -e NO_HOST_MODULES=2 "${cluster}-master-1" \
		/entrypoint.sh kubectl --master-join --no-host-modules \
		--kubeconfig /etc/cluster/admin.conf get nodes 2>&1) \
		|| fail "${cluster}: entrypoint flags did not override bad env values: ${out}"
	assert_die "${cluster}: entrypoint unknown argument on master" "unknown argument" \
		docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh master --bogus-flag
	out=$(docker exec "${cluster}-master-1" /entrypoint.sh kubectl \
		--pod-cidr 10.246.0.0/16 --node-name recovery-ignore \
		--node-dns 1.1.1.1 --api-endpoint 127.0.0.1:6443 \
		--master-join --join-token t --join-ca-hash h \
		--join-api-endpoint 127.0.0.1:6443 --join-cert-key k \
		--lb-backends "1.2.3.4 5.6.7.8" --no-host-modules \
		get nodes 2>&1) \
		|| fail "${cluster}: entrypoint flag twins did not parse: ${out}"
	# The same eleven value flags in --flag=value spelling, plus the two
	# booleans as =1 (kubectl needs --kubeconfig here so it does not wait
	# for a cluster-dir admin.conf).
	out=$(docker exec "${cluster}-master-1" /entrypoint.sh kubectl \
		--cluster-dir=/tmp/e2e-eq --node-name=e2e-eq \
		--pod-cidr=10.246.0.0/16 --node-dns=1.1.1.1 \
		--api-endpoint=127.0.0.1:6443 --join-token=t --join-ca-hash=h \
		--join-api-endpoint=127.0.0.1:6443 --join-cert-key=k \
		--lb-backends="1.2.3.4 5.6.7.8" \
		--master-join=1 --no-host-modules=1 \
		--kubeconfig=/etc/cluster/admin.conf get nodes 2>&1) \
		|| fail "${cluster}: entrypoint --flag=value parse failed: ${out}"
	out=$(docker exec "${cluster}-master-1" /entrypoint.sh kubectl \
		--kubeconfig /etc/cluster/admin.conf get nodes 2>&1) \
		|| fail "${cluster}: entrypoint --kubeconfig failed: ${out}"
	out=$(docker exec "${cluster}-master-1" /entrypoint.sh kubectl -- get nodes 2>&1) \
		|| fail "${cluster}: entrypoint -- forwarding failed: ${out}"
	out=$(docker exec "${cluster}-master-1" /entrypoint.sh kubectl < /dev/null 2>&1) \
		|| fail "${cluster}: entrypoint kubectl with no args failed: ${out}"
	# The KUBECONFIG env twin works like --kubeconfig above.
	out=$(docker exec -e KUBECONFIG=/etc/cluster/admin.conf "${cluster}-master-1" /entrypoint.sh kubectl get nodes 2>&1) \
		|| fail "${cluster}: entrypoint KUBECONFIG env twin failed: ${out}"
	# Flag beats env: the env points at an empty dir (a 1s wait, then a
	# death), while the flag points at the real config - success proves
	# the flag won, the same merge shape every flag shares.
	out=$(docker exec -e CLUSTER_DIR=/tmp/e2e-empty -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh kubectl --cluster-dir /etc/cluster get nodes 2>&1) \
		|| fail "${cluster}: entrypoint flag must beat CLUSTER_DIR env: ${out}"
	# `--` on a node role must not silently swallow trailing args. One
	# shared guard covers every non-kubectl role, so loop them instead
	# of repeating the same assertion three times.
	for role in master worker lb; do
		assert_die "${cluster}: entrypoint ${role} -- args" "unknown argument" \
			docker exec "${cluster}-master-1" /entrypoint.sh "${role}" -- --foo
	done
	# The lb role dies without backends before touching haproxy.
	assert_die "${cluster}: entrypoint lb without backends" "LB_BACKENDS must list" \
		docker exec "${cluster}-master-1" /entrypoint.sh lb
	# run_kubectl waits for a missing admin.conf but dies on timeout: an
	# empty cluster dir with a 1s budget fails fast instead of hanging.
	assert_die "${cluster}: entrypoint kubectl wait timeout" "no admin.conf found" \
		docker exec -e WAIT_TIMEOUT=1 "${cluster}-master-1" /entrypoint.sh kubectl --cluster-dir /tmp/e2e-empty get nodes
	# A worker without join credentials dies loudly after node_setup (not
	# inside kubeadm): clone the live worker's host config so the probe
	# tracks zek.sh's NODE_ARGS instead of duplicating them.
	log "${cluster}: worker without join credentials dies"
	node_clone_args "${cluster}-worker-1"
	docker run -d --name "${cluster}--worker-nocreds" --hostname "${cluster}--worker-nocreds" \
		--restart=no "${CLONE_ARGS[@]}" \
		"${ZEK_IMAGE}" worker > /dev/null
	wait_for "${cluster}: creds-less worker exits" 180 container_exited "${cluster}--worker-nocreds"
	assert_cmd "${cluster}: creds-less worker exit code" 1 \
		docker inspect -f '{{.State.ExitCode}}' "${cluster}--worker-nocreds"
	docker logs "${cluster}--worker-nocreds" 2>&1 | grep -qF "worker join needs" \
		|| fail "${cluster}: creds-less worker logged the wrong error"
	docker rm -f "${cluster}--worker-nocreds" > /dev/null
	# A worker with a bad token fails inside kubeadm join instead: the
	# run_logged wrapper surfaces the kubeadm log, then dies.
	log "${cluster}: worker with a bad token fails the join"
	join_ca_hash=$(docker exec "${cluster}-master-1" cat /etc/cluster/ca-hash)
	join_api_endpoint=$(docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint)
	docker run -d --name "${cluster}--worker-badjoin" --hostname "${cluster}--worker-badjoin" \
		--restart=no "${CLONE_ARGS[@]}" \
		-e JOIN_TOKEN=fake-token -e "JOIN_CA_HASH=${join_ca_hash}" \
		-e "JOIN_API_ENDPOINT=${join_api_endpoint}" \
		"${ZEK_IMAGE}" worker > /dev/null
	wait_for "${cluster}: bad-token worker exits" 180 container_exited "${cluster}--worker-badjoin"
	assert_cmd "${cluster}: bad-token worker exit code" 1 \
		docker inspect -f '{{.State.ExitCode}}' "${cluster}--worker-badjoin"
	docker logs "${cluster}--worker-badjoin" 2>&1 | grep -qF "kubeadm join failed" \
		|| fail "${cluster}: bad-token worker did not surface the kubeadm log"
	docker rm -f "${cluster}--worker-badjoin" > /dev/null
	# A control-plane join without credentials dies in join_control_plane
	# (not inside kubeadm): clone the live master's host config and join
	# with MASTER_JOIN=1 but no JOIN_* env.
	log "${cluster}: control-plane join without credentials dies"
	node_clone_args "${cluster}-master-1"
	docker run -d --name "${cluster}--master-nocreds" --hostname "${cluster}--master-nocreds" \
		--restart=no "${CLONE_ARGS[@]}" \
		-e MASTER_JOIN=1 \
		"${ZEK_IMAGE}" master > /dev/null
	wait_for "${cluster}: creds-less control-plane join exits" 180 container_exited "${cluster}--master-nocreds"
	assert_cmd "${cluster}: creds-less control-plane exit code" 1 \
		docker inspect -f '{{.State.ExitCode}}' "${cluster}--master-nocreds"
	docker logs "${cluster}--master-nocreds" 2>&1 | grep -qF "control-plane join needs" \
		|| fail "${cluster}: creds-less control-plane join logged the wrong error"
	docker rm -f "${cluster}--master-nocreds" > /dev/null
	# NODE_DNS overrides the resolv.conf parsing: the same creds-less
	# worker rewrote resolv.conf during node_setup before it died.
	log "${cluster}: NODE_DNS reaches resolv.conf"
	docker run -d --name "${cluster}--worker-nodns" --hostname "${cluster}--worker-nodns" \
		--restart=no "${CLONE_ARGS[@]}" \
		-e NODE_DNS=9.9.9.9 \
		"${ZEK_IMAGE}" worker > /dev/null
	wait_for "${cluster}: NODE_DNS reached resolv.conf" 30 resolv_has_nameserver "${cluster}--worker-nodns" 9.9.9.9
	docker rm -f "${cluster}--worker-nodns" > /dev/null
	# A whitespace-only NODE_DNS is not an upstream list: node_setup must
	# fall back to the resolv.conf scan instead of writing an empty
	# "nameserver " line.
	log "${cluster}: whitespace-only NODE_DNS falls back"
	# --dns pre-populates Docker's resolv.conf with a non-loopback
	# nameserver; resolv_dns_ok also requires node_setup's "search ." marker,
	# so this only passes once the whitespace override was dropped.
	docker run -d --name "${cluster}--worker-nodns-blank" \
		--hostname "${cluster}--worker-nodns-blank" \
		--restart=no "${CLONE_ARGS[@]}" \
		--dns 1.1.1.1 -e "NODE_DNS=   " \
		"${ZEK_IMAGE}" worker > /dev/null
	wait_for "${cluster}: whitespace-only NODE_DNS used the fallback" 30 \
		resolv_dns_ok "${cluster}--worker-nodns-blank"
	docker rm -f "${cluster}--worker-nodns-blank" > /dev/null

	# Every up spelling: --flag=value, the ZEK_WORKERS/ZEK_MASTERS env
	# twins, and the bare-number shorthand. On an existing cluster these
	# are desired counts, not creation-time only: a shorthand grows the
	# worker count and 0 shrinks it. This cluster was created with one
	# master, so master scaling must be refused (below); master scaling on
	# an LB-backed cluster is covered by topology.
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up --workers=1 --masters=1 2>&1) \
		|| fail "${cluster}: up --flag=value failed: ${out}"
	out=$(env ZEK_WORKERS=1 ZEK_MASTERS=1 ./zek.sh --cluster "${cluster}" up 2>&1) \
		|| fail "${cluster}: up with ZEK_WORKERS/ZEK_MASTERS failed: ${out}"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up 2 2>&1) \
		|| fail "${cluster}: up <n> shorthand failed: ${out}"
	assert_cmd "${cluster}: node count after up 2" 3 node_count "${cluster}"
	assert_cmd "${cluster}: containers after up 2" 3 running_node_count "${cluster}"
	# The bare-number shorthand with 0 shrinks the workers; masters stay.
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" up 0 2>&1) \
		|| fail "${cluster}: up 0 shorthand failed: ${out}"
	assert_cmd "${cluster}: node count after up 0" 1 node_count "${cluster}"
	assert_cmd "${cluster}: containers after up 0" 1 running_node_count "${cluster}"
	# The env twins request real topology changes too, not just the first
	# creation: grow to one worker and shrink back to none.
	out=$(env ZEK_WORKERS=1 ./zek.sh --cluster "${cluster}" up 2>&1) \
		|| fail "${cluster}: env ZEK_WORKERS=1 scale failed: ${out}"
	assert_cmd "${cluster}: node count after env worker growth" 2 node_count "${cluster}"
	assert_cmd "${cluster}: containers after env worker growth" 2 running_node_count "${cluster}"
	out=$(env ZEK_WORKERS=0 ./zek.sh --cluster "${cluster}" up 2>&1) \
		|| fail "${cluster}: env ZEK_WORKERS=0 scale failed: ${out}"
	assert_cmd "${cluster}: node count after env worker shrink" 1 node_count "${cluster}"
	assert_cmd "${cluster}: containers after env worker shrink" 1 running_node_count "${cluster}"
	# A single-master cluster without an LB has its master count locked:
	# the refusal must leave the cluster exactly as it was, while workers
	# stay scalable (exercised above). A flag must be able to override a
	# bad env twin (boolean or value), so these succeed.
	out=$(env ZEK_LATEST=2 ./zek.sh --latest --cluster "${cluster}" status 2>&1) \
		|| fail "${cluster}: --latest did not override a bad ZEK_LATEST: ${out}"
	out=$(env ZEK_LB=2 ./zek.sh --lb --cluster "${cluster}" status 2>&1) \
		|| fail "${cluster}: --lb did not override a bad ZEK_LB: ${out}"
	out=$(env ZEK_TIMEOUT=abc ./zek.sh --timeout 60 --cluster "${cluster}" status 2>&1) \
		|| fail "${cluster}: --timeout did not override a bad ZEK_TIMEOUT: ${out}"
	master1_ip=$(container_ip "${cluster}-master-1")
	marker_env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${cluster}-master-1")
	if [[ ${marker_env} == *$'\nZEK_LB_ENDPOINT='* || ${marker_env} == ZEK_LB_ENDPOINT=* ]]; then
		fail "${cluster}: no-LB master carries the LB marker"
	fi
	assert_die "${cluster}: single-master cluster refuses master scaling" \
		"cannot scale masters without a load balancer" \
		zk "${cluster}" up --masters 2
	assert_die "${cluster}: ZEK_MASTERS cannot scale without an LB" \
		"cannot scale masters without a load balancer" \
		env ZEK_MASTERS=2 ./zek.sh --cluster "${cluster}" up
	assert_cmd "${cluster}: node count after refused master scaling" 1 node_count "${cluster}"
	assert_cmd "${cluster}: containers after refused master scaling" 1 running_node_count "${cluster}"
	assert_cmd "${cluster}: endpoint after refused master scaling" "${master1_ip}:6443" \
		docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint
	if docker inspect "${cluster}-lb" > /dev/null 2>&1; then
		fail "${cluster}: refused master scaling created the LB"
	fi
	# --lb is creation-time only: retrofitting one would have to move the
	# kubeadm endpoint, so an existing single-master cluster refuses it,
	# through the flag and through its env twin.
	assert_die "${cluster}: --lb cannot be added to an existing cluster" \
		"only applies at creation" \
		zk "${cluster}" --lb up
	assert_die "${cluster}: ZEK_LB cannot be added to an existing cluster" \
		"only applies at creation" \
		env ZEK_LB=1 ./zek.sh --cluster "${cluster}" up
	# The refusals must be side-effect free like the lock above.
	assert_cmd "${cluster}: node count after refused --lb" 1 node_count "${cluster}"
	assert_cmd "${cluster}: containers after refused --lb" 1 running_node_count "${cluster}"
	if docker inspect "${cluster}-lb" > /dev/null 2>&1; then
		fail "${cluster}: refused --lb created the LB"
	fi
}

test_smoke_4() {
	local cluster=$1 out start_wait fake_bin real_docker fail_count
	up_cluster "${cluster}" 1 1
	# --timeout must kill a doomed up fast instead of hanging (the
	# README's fail-fast claim), and a plain up must recover after.
	log "${cluster}: --timeout 1 dies on a downed cluster instead of hanging"
	zk "${cluster}" down
	assert_cmd "${cluster}: down stops the cluster nodes" 0 running_node_count "${cluster}"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" status 2>&1) || fail "${cluster}: status on a stopped cluster failed: ${out}"
	[[ ${out} == *"is stopped"* ]] \
		|| fail "${cluster}: status on a stopped cluster: ${out}"
	# docker runs no probes on a stopped container, so the health column
	# must read `-` instead of the last verdict it had while running.
	grep -E "^${cluster}-master-1[[:space:]]+exited[[:space:]]+-$" \
		<<< "${out}" > /dev/null \
		|| fail "${cluster}: status on a stopped cluster misses the '-' health column: ${out}"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" down 2>&1) || fail "${cluster}: second down failed: ${out}"
	[[ ${out} == *"is not running"* ]] \
		|| fail "${cluster}: second down: ${out}"
	if out=$(./zek.sh --cluster "${cluster}" --timeout 1 up 2>&1); then
		fail "${cluster}: 'up --timeout 1' should have died: ${out}"
	fi
	[[ ${out} == *"API not reachable after 1s"* ]] \
		|| fail "${cluster}: wrong error from the doomed up: ${out}"
	# The doomed attempt started the containers before dying; a plain up
	# (default budget) finishes what --timeout 1 interrupted.
	zk "${cluster}" up
	wait_for "${cluster}: control plane readyz after timeout" 120 readyz_ok "${cluster}"
	# Same one-shot race as multi-master-recovery's down/up: after the restacked
	# containers the apiserver and kubelets may still be converging, so
	# poll the count.
	wait_for "${cluster}: node count after timeout recovery" 120 node_count_is "${cluster}" 2

	# start_node retries a failed docker start ten times before giving up
	# (the static-IP cleanup race). A real conflicting address cannot be
	# arranged after `down` (docker keeps the stopped container's IPAM
	# reservation), so inject the failure with a docker wrapper: two
	# failures then success proves the retry-success path, and a second
	# wrapper proves the give-up path.
	log "${cluster}: start_node retries a failed start"
	zk "${cluster}" down > /dev/null
	fake_bin="${WORK_DIR}/fake-bin-${cluster}-start"
	real_docker=$(command -v docker)
	fail_count="${WORK_DIR}/start-fail-count-${cluster}"
	mkdir -p "${fake_bin}"
	# shellcheck disable=SC2016  # literal shell source for the wrapper
	printf '%s\n' \
		'#!/usr/bin/env bash' \
		"if [[ \$1 == start && \$2 == ${cluster}-master-1 ]]; then" \
		"  n=\$(cat ${fail_count} 2>/dev/null || echo 0)" \
		'  n=$((n + 1))' \
		"  echo \"\$n\" > ${fail_count}" \
		'  if ((n <= 2)); then' \
		'    echo "Error response from daemon: Address already in use" >&2' \
		'    exit 1' \
		'  fi' \
		'fi' \
		"exec ${real_docker} \"\$@\"" > "${fake_bin}/docker"
	chmod +x "${fake_bin}/docker"
	# shellcheck disable=SC2310  # failure is handled by the || fail
	out=$(PATH="${fake_bin}:${PATH}" zk "${cluster}" --timeout 120 up 2>&1) \
		|| fail "${cluster}: up did not recover after two failed starts: ${out}"
	assert_cmd "${cluster}: master running after start retries" true \
		docker inspect -f '{{.State.Running}}' "${cluster}-master-1"
	wait_for "${cluster}: readyz after start retries" 120 readyz_ok "${cluster}"

	log "${cluster}: start_node gives up after ten failed starts"
	zk "${cluster}" down > /dev/null
	printf '%s\n' \
		'#!/usr/bin/env bash' \
		"if [[ \$1 == start && \$2 == ${cluster}-master-1 ]]; then" \
		'  echo "Error response from daemon: Address already in use" >&2' \
		'  exit 1' \
		'fi' \
		"exec ${real_docker} \"\$@\"" > "${fake_bin}/docker"
	start_wait=${SECONDS}
	# shellcheck disable=SC2310  # failure is the expected branch
	if out=$(PATH="${fake_bin}:${PATH}" zk "${cluster}" --timeout 60 up 2>&1); then
		fail "${cluster}: up should have failed while every start failed: ${out}"
	fi
	[[ $((SECONDS - start_wait)) -ge 15 ]] \
		|| fail "${cluster}: start_node gave up too fast (must retry 10x2s)"
	[[ ${out} == *"failed to start ${cluster}-master-1 after 10 tries"* ]] \
		|| fail "${cluster}: wrong error after ten failed starts: ${out}"
	rm -rf "${fake_bin}" "${fail_count}"
	zk "${cluster}" up
	wait_for "${cluster}: control plane readyz after start retries" 120 readyz_ok "${cluster}"
	assert_cmd "${cluster}: node count after start retries" 2 node_count "${cluster}"

	# wait_for_nodes must die bounded when a node never registers instead
	# of hanging: freeze the worker kubelet and delete its Node object, so
	# the count stays short and a doomed `up` fails fast. The bracket hides
	# pgrep from itself: a bare pattern also matches the querying shell and
	# would stop it too.
	log "${cluster}: up dies when a node never registers"
	docker exec "${cluster}-worker-1" sh -c 'kill -STOP $(pgrep -f "[k]ubelet --config")'
	zk "${cluster}" kubectl delete node "${cluster}-worker-1" > /dev/null
	wait_for "${cluster}: worker-1 unregistered" 60 node_count_is "${cluster}" 1
	# shellcheck disable=SC2310
	if out=$(zk "${cluster}" --timeout 5 up 2>&1); then
		fail "${cluster}: up should have failed with a node missing: ${out}"
	fi
	[[ ${out} == *"expected 2 nodes after 5s, saw 1"* ]] \
		|| fail "${cluster}: wrong error for the missing node: ${out}"
	# CONT alone cannot heal it: a kubelet only registers at startup, so a
	# resumed one would fail status updates forever instead of
	# re-registering. Restart it instead (-9: a STOPped process cannot run
	# TERM handlers, so TERM would stay pending and the supervisor would
	# never restart it); the supervisor starts a fresh kubelet that
	# registers anew.
	docker exec "${cluster}-worker-1" sh -c 'pkill -9 -f "[k]ubelet --config"'
	wait_for "${cluster}: supervisor logged the kubelet restart" 60 log_has "${cluster}-worker-1" \
		"kubelet exited, restarting"
	wait_for "${cluster}: worker-1 re-registered" "${ZEK_E2E_TIMEOUT}" node_count_is "${cluster}" 2
	wait_for "${cluster}: control plane readyz after re-register" 120 readyz_ok "${cluster}"
}

test_smoke_5() {
	local cluster=$1 uids_before uids_after out worker_ip_before
	local user_container first_node_line user_line fake_bin real_docker
	local clean_probe="${cluster}--clean-probe"
	up_cluster "${cluster}" 1 1
	# clean on a stopped cluster: the credential read - which needs a live
	# master - dies on its bound instead of hanging, and must happen before
	# the worker is drained/deleted so a failed clean leaves it intact.
	# env -u drops this job's pre-allocated ZEK_SUBNET (it names *this*
	# cluster's subnet, which would overlap); the throwaway scans for its
	# own free one instead.
	log "${cluster}: clean on a stopped cluster dies bounded"
	env -u ZEK_SUBNET ./zek.sh --cluster "${clean_probe}" up --workers 1 --masters 1
	env -u ZEK_SUBNET ./zek.sh --cluster "${clean_probe}" down > /dev/null
	assert_die "${cluster}: clean needs live credentials" "join credentials not published" \
		env -u ZEK_SUBNET ./zek.sh --cluster "${clean_probe}" --timeout 1 clean "${clean_probe}-worker-1"
	docker inspect --type container "${clean_probe}-worker-1" > /dev/null 2>&1 \
		|| fail "${cluster}: failed clean deleted the worker"
	./zek.sh --cluster "${clean_probe}" destroy > /dev/null 2>&1 || true

	# clean: evict + recreate the worker with a pristine netns; it rejoins
	# with a fresh kubelet identity (new Node UID). No CNI is installed,
	# so the new node comes back NotReady like every node before a CNI -
	# "rejoined" means registered again, not Ready. The flags ride along
	# because they are the ones that reach docker run for the new
	# container - assert the wiring, not just the exit status.
	uids_before=$(node_uids "${cluster}")
	# clean removes and recreates the container: the recreated worker must
	# come back on the address it already had (worker_node_ip), not on a
	# fresh dynamic one - that address is what its kubelet certificate and
	# every reference to the node are built on.
	worker_ip_before=$(container_ip "${cluster}-worker-1")
	log "${cluster}: clean ${cluster}-worker-1 with --image/--latest/--dns/--pod-cidr/--mounts"
	# --latest must replace the --image tag with :latest. When the image
	# under test is a :latest tag, point --image at a tag that does not
	# exist so a broken rewrite fails at docker run; the assertion below
	# then requires the worker to come back on ZEK_IMAGE.
	local -a clean_image_args=(--image "${ZEK_IMAGE}")
	if [[ ${ZEK_IMAGE} == *:latest ]]; then
		clean_image_args=(--image "${ZEK_IMAGE%:latest}:e2e-missing" --latest)
	fi
	out=$(./zek.sh --cluster "${cluster}" "${clean_image_args[@]}" --dns 1.1.1.1 \
		--pod-cidr 10.245.0.0/16 --mounts "${WORK_DIR}:/e2e-mount ${WORK_DIR}:/e2e-ro:ro" \
		clean "${cluster}-worker-1" 2>&1) || fail "${cluster}: clean failed: ${out}"
	assert_cmd "${cluster}: address of the recreated worker" "${worker_ip_before}" \
		container_ip "${cluster}-worker-1"
	assert_cmd "${cluster}: address of the recreated worker is pinned" "${worker_ip_before}" \
		container_ip_requested "${cluster}-worker-1"
	# The recreated worker cannot be healthy this early - the fresh
	# container runs no kubelet until kubeadm join has written its
	# config - so its probes fail inside the health start period and
	# status must render the running/starting verdict.
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" status 2>&1) || fail "${cluster}: status after clean failed: ${out}"
	grep -E "^${cluster}-worker-1[[:space:]]+running[[:space:]]+starting$" \
		<<< "${out}" > /dev/null \
		|| fail "${cluster}: status misses the starting verdict for ${cluster}-worker-1: ${out}"
	wait_for "${cluster}: worker-1 re-registered after clean" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 2
	assert_cmd "${cluster}: --image on the recreated worker" "${ZEK_IMAGE}" \
		docker inspect -f '{{.Config.Image}}' "${cluster}-worker-1"
	assert_cmd "${cluster}: --dns on the recreated worker" '["1.1.1.1"]' \
		docker inspect -f '{{json .HostConfig.DNS}}' "${cluster}-worker-1"
	assert_cmd "${cluster}: POD_CIDR env on the recreated worker" "10.245.0.0/16" \
		docker exec "${cluster}-worker-1" printenv POD_CIDR
	assert_cmd "${cluster}: --mounts on the recreated worker" "ok" \
		docker inspect \
		-f '{{range .Mounts}}{{if eq .Destination "/e2e-mount"}}ok{{end}}{{end}}' \
		"${cluster}-worker-1"
	assert_cmd "${cluster}: multiple --mounts with ro option on the recreated worker" "ro" \
		docker inspect \
		-f '{{range .Mounts}}{{if eq .Destination "/e2e-ro"}}{{if not .RW}}ro{{end}}{{end}}{{end}}' \
		"${cluster}-worker-1"
	uids_after=$(node_uids "${cluster}")
	[[ ${uids_before} != "${uids_after}" ]] || fail "${cluster}: node UIDs unchanged after clean"
	wait_for "${cluster}: control plane readyz after clean" 120 readyz_ok "${cluster}"

	# status with the API down: containers running but the control plane
	# unreachable must report `control plane not reachable`, not fail.
	log "${cluster}: status reports an unreachable control plane"
	docker stop "${cluster}-master-1" > /dev/null
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" status 2>&1) || fail "${cluster}: status with the API down failed: ${out}"
	[[ ${out} == *"control plane not reachable"* ]] \
		|| fail "${cluster}: status misses the unreachable verdict: ${out}"
	start_containers "${cluster}-master-1"
	wait_for "${cluster}: control plane readyz after master restart" 120 readyz_ok "${cluster}"
	assert_cmd "${cluster}: node count after master restart" 2 node_count "${cluster}"

	# A container a user attached to the cluster network (storage server,
	# registry, ...) is not a zek node: status must not list it and down
	# must leave it running. Keeping it up is what lets destroy remove the
	# nodes first - a node whose NFS server vanished already cannot be
	# killed at all.
	log "${cluster}: user containers on the network are not cluster nodes"
	user_container="${cluster}--user-container"
	docker run -d --name "${user_container}" --network "${cluster}-net" \
		--entrypoint sleep "${ZEK_IMAGE}" 300 > /dev/null \
		|| fail "${cluster}: cannot create the user container"
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" status 2>&1) || fail "${cluster}: status with a user container failed: ${out}"
	if grep -qE "^${user_container}[[:space:]]" <<< "${out}"; then
		fail "${cluster}: status listed a user container as a node: ${out}"
	fi

	# A node detached from the cluster network must still be stopped by
	# down and removed by destroy (both enumerate the cluster's names, not
	# just the network's containers).
	log "${cluster}: down and destroy handle a detached node"
	docker network disconnect "${cluster}-net" "${cluster}-worker-1"
	# status enumerates the cluster's names too, so the detached worker is
	# still reported while it runs.
	# shellcheck disable=SC2310
	out=$(zk "${cluster}" status 2>&1) || fail "${cluster}: status with a detached worker failed: ${out}"
	grep -E "^${cluster}-worker-1[[:space:]]+running[[:space:]]+" <<< "${out}" > /dev/null \
		|| fail "${cluster}: status missed the detached worker: ${out}"
	zk "${cluster}" down
	assert_cmd "${cluster}: detached worker stopped by down" false \
		docker inspect -f '{{.State.Running}}' "${cluster}-worker-1"
	assert_cmd "${cluster}: user container survived down" true \
		docker inspect -f '{{.State.Running}}' "${user_container}"

	# A failed node removal must abort destroy before the network and the
	# user container are touched, so an external storage server stays
	# available for the retry. Inject the failure with a docker wrapper
	# rather than trying to make a real container unkillable. The wrapper
	# depends on cmd_destroy removing one node at a time with
	# `docker rm -f <name>`; that contract is what makes the failure land
	# before the later nodes and the network.
	log "${cluster}: a failed node removal leaves the user container intact"
	fake_bin="${WORK_DIR}/fake-bin-${cluster}"
	real_docker=$(command -v docker)
	mkdir -p "${fake_bin}"
	printf '%s\n' \
		'#!/usr/bin/env bash' \
		"if [[ \$1 == rm && \$2 == -f && \$3 == ${cluster}-master-1 ]]; then" \
		'  echo "injected removal failure" >&2' \
		'  exit 1' \
		'fi' \
		"exec ${real_docker} \"\$@\"" > "${fake_bin}/docker"
	chmod +x "${fake_bin}/docker"
	if PATH="${fake_bin}:${PATH}" ./zek.sh --cluster "${cluster}" destroy > /dev/null 2>&1; then
		fail "${cluster}: destroy succeeded despite the injected node removal failure"
	fi
	assert_cmd "${cluster}: user container after a failed destroy" true \
		docker inspect -f '{{.State.Running}}' "${user_container}"
	docker inspect "${cluster}-master-1" > /dev/null 2>&1 \
		|| fail "${cluster}: failed destroy removed the node it could not remove"
	docker inspect "${cluster}-worker-1" > /dev/null 2>&1 \
		|| fail "${cluster}: failed destroy removed a node after the failed one"
	docker network inspect "${cluster}-net" > /dev/null 2>&1 \
		|| fail "${cluster}: failed destroy removed the network"
	rm -rf "${fake_bin}"

	# destroy: containers and network must really be gone - the pass-path
	# destroy in job_exit hides its exit status, so assert it here. The
	# user container is removed too, but only after every zek node, so an
	# external storage server is still up while the nodes shut down.
	log "${cluster}: destroy removes the containers and the network"
	out=$(./zek.sh --cluster "${cluster}" destroy 2>&1) \
		|| fail "${cluster}: destroy failed: ${out}"
	first_node_line=$(grep -nE "^\[zek\] removing ${cluster}-master-1$" <<< "${out}" | cut -d: -f1)
	user_line=$(grep -nF "[zek] removing ${user_container} (attached to ${cluster}-net)" <<< "${out}" | cut -d: -f1)
	[[ -n ${first_node_line} && -n ${user_line} ]] \
		|| fail "${cluster}: destroy did not log the node and user container removals: ${out}"
	((first_node_line < user_line)) \
		|| fail "${cluster}: destroy removed the user container before the nodes: ${out}"
	if docker inspect "${user_container}" > /dev/null 2>&1; then
		fail "${cluster}: user container survived destroy"
	fi
	if docker inspect "${cluster}-worker-1" > /dev/null 2>&1; then
		fail "${cluster}: detached worker survived destroy"
	fi
	if docker network inspect "${cluster}-net" > /dev/null 2>&1; then
		fail "${cluster}: network ${cluster}-net survived destroy"
	fi
	out=$(./zek.sh --cluster "${cluster}" destroy 2>&1) \
		|| fail "${cluster}: second destroy failed: ${out}"
	[[ ${out} == *"no cluster named"* ]] \
		|| fail "${cluster}: second destroy: ${out}"
}

# The crash-recovery paths, split into two independently scheduled tests
# so a re-init (which waits out a full control-plane bring-up) cannot push
# the whole run past the ten-minute CI budget.

test_recovery_1() {
	local cluster=$1 join_token join_ca_hash join_api_endpoint restore_pid out
	up_cluster "${cluster}" 1 1

	# A node started with NO_HOST_MODULES=1 must still join: the host
	# already has the modules (every other node loaded them), so the
	# preflight skip changes nothing observable - what matters is that
	# the flag path runs cleanly end to end.
	log "${cluster}: NO_HOST_MODULES=1 node joins and leaves cleanly"
	join_token=$(docker exec "${cluster}-master-1" cat /etc/cluster/token)
	join_ca_hash=$(docker exec "${cluster}-master-1" cat /etc/cluster/ca-hash)
	join_api_endpoint=$(docker exec "${cluster}-master-1" cat /etc/cluster/api-endpoint)
	# Clone the existing worker's host config (network, volumes, tmpfs,
	# privileged, cgroupns, ...) so the test tracks zek.sh's NODE_ARGS
	# instead of duplicating them; only env and restart are overridden.
	node_clone_args "${cluster}-worker-1"
	docker run -d --name "${cluster}--worker-nhm" --hostname "${cluster}--worker-nhm" \
		--restart=no "${CLONE_ARGS[@]}" \
		-e NO_HOST_MODULES=1 \
		-e "JOIN_TOKEN=${join_token}" -e "JOIN_CA_HASH=${join_ca_hash}" \
		-e "JOIN_API_ENDPOINT=${join_api_endpoint}" \
		"${ZEK_IMAGE}" worker > /dev/null
	wait_for "${cluster}: NO_HOST_MODULES node registered" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 3
	# Polled, not a single check: the node object lands while the kubelet
	# may still be mid-startup or between supervisor restarts.
	wait_for "${cluster}: NO_HOST_MODULES node kubelet running" 60 kubelet_running \
		"${cluster}--worker-nhm"
	docker rm -f "${cluster}--worker-nhm" > /dev/null
	zk "${cluster}" kubectl delete node "${cluster}--worker-nhm" --wait=false > /dev/null
	wait_for "${cluster}: NO_HOST_MODULES node removed" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 2

	# Interrupted worker join: kubelet.conf gone, certs left behind.
	# The entrypoint must reset and rejoin.
	log "${cluster}: interrupted worker join recovers"
	docker exec "${cluster}-worker-1" rm -f /etc/kubernetes/kubelet.conf
	docker restart "${cluster}-worker-1" > /dev/null
	wait_for "${cluster}: interrupted join detected" 60 log_has "${cluster}-worker-1" \
		"interrupted join detected; resetting partial state"
	wait_for "${cluster}: worker-1 kubelet running again" 60 kubelet_running "${cluster}-worker-1"
	wait_for "${cluster}: control plane readyz after worker rejoin" 120 readyz_ok "${cluster}"
	assert_cmd "${cluster}: both nodes still registered" 2 node_count "${cluster}"

	# Lost credentials: admin.conf deleted, master restarted. The resume
	# path must republish the whole set.
	log "${cluster}: credential republish after losing admin.conf"
	docker exec "${cluster}-master-1" rm -f /etc/cluster/admin.conf
	docker restart "${cluster}-master-1" > /dev/null
	wait_for "${cluster}: republishing detected" 60 log_has "${cluster}-master-1" \
		"published credentials incomplete; republishing"
	wait_for "${cluster}: credentials republished" 120 creds_published "${cluster}"
	wait_for "${cluster}: control plane readyz after republish" 120 readyz_ok "${cluster}"

	# run_kubectl waits for a missing admin.conf instead of dying. The
	# timeout bounds the worst case: the restore lands after 3s, so a
	# successful wait finishes in seconds and a failed restore fails
	# here instead of hanging for run_kubectl's full wait budget.
	log "${cluster}: kubectl waits for the cluster config to appear"
	docker exec "${cluster}-master-1" rm -f /etc/cluster/admin.conf
	(
		sleep 3
		docker exec "${cluster}-master-1" cp /etc/kubernetes/admin.conf /etc/cluster/admin.conf
	) &
	restore_pid=$!
	out=$(timeout 30 docker exec "${cluster}-master-1" /entrypoint.sh kubectl get nodes 2>&1) \
		|| fail "${cluster}: kubectl did not wait for the config: ${out}"
	wait "${restore_pid}" 2> /dev/null || true
	assert_cmd "${cluster}: nodes listed after the wait" 2 node_count "${cluster}"
}

test_recovery_2() {
	local cluster=$1 uids_before
	up_cluster "${cluster}" 1 1

	# Interrupted late init: kubelet.conf present, completion markers gone,
	# but the manifests (and the serving control plane behind them) remain -
	# the mark-control-plane death under load. The entrypoint must complete
	# the tail and republish WITHOUT wiping etcd: the worker stays
	# registered with the same identity (node UIDs unchanged proves no
	# wipe happened).
	log "${cluster}: interrupted late init completes without a wipe"
	uids_before=$(node_uids "${cluster}")
	docker exec "${cluster}-master-1" rm -f /etc/cluster/init-complete \
		/etc/cluster/admin.conf /etc/cluster/token
	docker restart "${cluster}-master-1" > /dev/null
	wait_for "${cluster}: completing the interrupted init" 60 log_has "${cluster}-master-1" \
		"resuming to complete the init"
	wait_for "${cluster}: credentials republished after complete" 180 creds_published "${cluster}"
	wait_for "${cluster}: control plane readyz after complete" 300 readyz_ok "${cluster}"
	assert_cmd "${cluster}: node UIDs unchanged (no wipe)" "${uids_before}" node_uids "${cluster}"
	assert_cmd "${cluster}: both nodes still registered" 2 node_count "${cluster}"

	# Interrupted early init: kubelet.conf present, completion markers gone
	# AND manifests removed (nothing servable left). The entrypoint must
	# wipe and re-init.
	log "${cluster}: interrupted control-plane init recovers"
	docker exec "${cluster}-master-1" rm -f /etc/cluster/init-complete \
		/etc/cluster/admin.conf /etc/cluster/token
	docker exec "${cluster}-master-1" rm -rf /etc/kubernetes/manifests
	docker restart "${cluster}-master-1" > /dev/null
	wait_for "${cluster}: interrupted init detected" 60 log_has "${cluster}-master-1" \
		"interrupted control-plane init/join detected; resetting partial state"
	wait_for "${cluster}: credentials republished after re-init" 180 creds_published "${cluster}"
	wait_for "${cluster}: control plane readyz after re-init" 300 readyz_ok "${cluster}"
	# The re-init wiped etcd: the worker's Node object is gone and its
	# certs are stale - clean it so it rejoins the new cluster.
	wait_for "${cluster}: only the master registered" 60 node_count_is "${cluster}" 1
	zk "${cluster}" clean "${cluster}-worker-1"
	wait_for "${cluster}: worker rejoined after re-init" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 2
	wait_for "${cluster}: control plane readyz after worker rejoin" 120 readyz_ok "${cluster}"

	# Interrupted control-plane setup: certs written, kubelet.conf not.
	# Same wipe-and-reinit, different branch.
	log "${cluster}: interrupted control-plane setup recovers"
	docker exec "${cluster}-master-1" rm -f /etc/kubernetes/kubelet.conf
	docker restart "${cluster}-master-1" > /dev/null
	wait_for "${cluster}: interrupted setup detected" 60 log_has "${cluster}-master-1" \
		"interrupted control-plane setup detected; resetting partial state"
	wait_for "${cluster}: credentials republished after second re-init" 180 creds_published "${cluster}"
	wait_for "${cluster}: control plane readyz after second re-init" 300 readyz_ok "${cluster}"
	wait_for "${cluster}: only the master registered" 60 node_count_is "${cluster}" 1
	zk "${cluster}" clean "${cluster}-worker-1"
	wait_for "${cluster}: worker rejoined after second re-init" "${ZEK_E2E_TIMEOUT}" \
		node_count_is "${cluster}" 2
	wait_for "${cluster}: control plane readyz after final rejoin" 120 readyz_ok "${cluster}"
}

# --- parallel runner --------------------------------------------------------
# Every test runs in a background subshell with its own EXIT trap, so
# ZEK_E2E_JOBS tests can run at once: cluster lifecycle, failure
# diagnostics and the result file are private to the job. JOB_* are
# deliberately not `local` - the EXIT trap reads them after run_test's
# body has finished.

# Remove helper clusters/networks a test created under its own prefix even
# when it failed before its explicit cleanup. The main cluster is already
# destroyed by the caller; keep-on-fail skips this entirely.
cleanup_job_leftovers() {
	local name net
	# Main cluster names plus the double-hyphen namespace used by helper
	# clusters/networks. The double hyphen keeps a test from matching a
	# longer test name (multi-master vs multi-master-recovery).
	local pattern="^${JOB_CLUSTER}-(master-[0-9]+|worker-[0-9]+|lb|net)$|^${JOB_CLUSTER}--"
	while read -r name; do
		[[ -n ${name} ]] || continue
		docker rm -f "${name}" > /dev/null 2>&1 || true
	done <<< "$(docker ps -a --format '{{.Names}}' 2> /dev/null | grep -E "${pattern}" || true)"
	while read -r net; do
		[[ -n ${net} ]] || continue
		docker network rm "${net}" > /dev/null 2>&1 || true
	done <<< "$(docker network ls --format '{{.Name}}' 2> /dev/null | grep -E "${pattern}" || true)"
}

job_exit() {
	local exit_status=$?
	trap - EXIT
	if ((exit_status == 0)); then
		printf 'passed\n' > "${WORK_DIR}/result.${JOB_TEST}"
		destroy "${JOB_CLUSTER}"
		cleanup_job_leftovers
		log "======== test ${JOB_TEST}: PASSED ========"
	else
		printf 'failed\n' > "${WORK_DIR}/result.${JOB_TEST}"
		log "======== test ${JOB_TEST}: FAILED ========"
		# Buffer diagnostics per test: parallel failures would interleave
		# into an unreadable mix; the parent prints them serially. A
		# broken cluster can make parts of diag fail - never block the
		# cleanup below on it.
		# shellcheck disable=SC2310
		diag "${JOB_CLUSTER}" > "${WORK_DIR}/diag.${JOB_TEST}" 2>&1 || true
		if [[ ${ZEK_E2E_KEEP_ON_FAIL:-0} -eq 1 ]]; then
			log "keeping ${JOB_CLUSTER} running (ZEK_E2E_KEEP_ON_FAIL=1)"
		else
			destroy "${JOB_CLUSTER}"
			cleanup_job_leftovers
		fi
	fi
	exit "${exit_status}"
}

run_test() { # test [subnet]
	JOB_TEST=$1
	JOB_CLUSTER="e2e-${JOB_TEST}"
	if [[ -n ${2:-} ]]; then
		# Pre-assigned by the parent: pick_subnet inside zek.sh scans
		# live networks and would race between parallel `up` calls.
		ZEK_SUBNET=$2
		export ZEK_SUBNET
	fi
	trap job_exit EXIT
	log "======== test ${JOB_TEST} (cluster ${JOB_CLUSTER}) ========"
	"test_${JOB_TEST//-/_}" "${JOB_CLUSTER}"
}

# One free 172.20.X.0/24 per test, allocated before any cluster exists.
# pick_subnet (zek.sh) sees the same free candidates from every parallel
# `up`, so without this the second docker network create fails with an
# address-space overlap error.
alloc_subnets() { # want -> fills subnets
	local want_count=$1 used_subnets="" network_id subnet octet_idx candidate_subnet
	# Unquoted splits are intentional word-splitting over machine-generated
	# ids/subnets (no spaces), same as pick_subnet in zek.sh.
	for network_id in $(docker network ls -q); do
		for subnet in $(docker network inspect \
			-f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "${network_id}"); do
			used_subnets="${used_subnets} ${subnet}"
		done
	done
	# The tiny /28 is invisible to this exact-match /24 scan; the .250
	# probe and .253 mismatch helper /24s are excluded up front so a helper
	# created later cannot overlap an already-running main cluster. Keep
	# these literals in sync with test_smoke_2 (172.20.248.16/28,
	# 172.20.250.0/24) and its mismatch network (172.20.253.0/24).
	used_subnets+=" 172.20.248.0/24 172.20.250.0/24 172.20.253.0/24"
	subnets=()
	for octet_idx in $(seq 0 254); do
		candidate_subnet="172.20.${octet_idx}.0/24"
		case " ${used_subnets} " in
			*" ${candidate_subnet} "*) ;;
			*)
				subnets+=("${candidate_subnet}")
				if [[ ${#subnets[@]} -ge ${want_count} ]]; then
					return 0
				fi
				;;
		esac
	done
	die "not enough free 172.20.X.0/24 subnets for ${want_count} parallel tests"
}

# --- runner -----------------------------------------------------------------
# Drop leftovers of earlier runs first: `up` would otherwise reconcile a
# stale cluster instead of creating a fresh one.
stale_clusters=$(docker ps -a --format '{{.Names}}' \
	| sed -E 's/-(master|worker)-[0-9]+$//; s/-lb$//' \
	| grep -E '^e2e-' | sort -u || true)
if [[ -n ${stale_clusters} ]]; then
	while IFS= read -r stale_cluster; do
		[[ -n ${stale_cluster} ]] || continue
		log "removing leftover cluster ${stale_cluster}"
		destroy "${stale_cluster}"
	done <<< "${stale_clusters}"
fi
# Helper containers/networks use "<cluster>--suffix" names that do not
# derive a cluster name, so a hard-killed run could leave them behind and
# the next run would collide on the name. They are only created inside a
# test, after this sweep, so this cannot hit a live run.
while IFS= read -r stale_helper; do
	[[ -n ${stale_helper} ]] || continue
	docker rm -f "${stale_helper}" > /dev/null 2>&1 || true
done <<< "$(docker ps -a --format '{{.Names}}' 2> /dev/null | grep -E '^e2e-.*--' || true)"
while IFS= read -r stale_net; do
	[[ -n ${stale_net} ]] || continue
	docker network rm "${stale_net}" > /dev/null 2>&1 || true
done <<< "$(docker network ls --format '{{.Name}}' 2> /dev/null | grep -E '^e2e-.*--' || true)"

# Resolve tool downloads once up front: parallel jobs must not race the
# extraction into the shared BIN_DIR. A failed download must not abort the
# suite before it starts - the affected test fails on the missing binary
# and every other test still runs.
case " ${requested[*]} " in
	*" cilium "*)
		# errexit is off as the left side of ||; ensure_cilium returns 1
		# explicitly on every download step instead.
		# shellcheck disable=SC2310
		ensure_cilium \
			|| printf '\n[e2e] WARNING: cilium CLI download failed; the cilium test will fail\n' >&2
		;;
	*) ;;
esac

subnets=()
if [[ ${ZEK_E2E_JOBS} -gt 1 ]]; then
	alloc_subnets "${#requested[@]}"
fi

# Job pool: launch, then reap one job whenever the pool is full.
# A failure never aborts the pool - results are collected at the end.
running=0 idx=0
for test_name in "${requested[@]}"; do
	while ((running >= ZEK_E2E_JOBS)); do
		wait -n 2> /dev/null || true
		running=$((running - 1))
	done
	if [[ -n ${subnets[idx]:-} ]]; then
		run_test "${test_name}" "${subnets[idx]}" &
	else
		run_test "${test_name}" &
	fi
	idx=$((idx + 1))
	running=$((running + 1))
done
while ((running > 0)); do
	wait -n 2> /dev/null || true
	running=$((running - 1))
done

# Diagnostics first (in test order), then the verdict: every requested
# test ran, so report all failures, not just the first one.
failed_tests=()
for test_name in "${requested[@]}"; do
	if [[ -f ${WORK_DIR}/diag.${test_name} ]]; then
		log "----- diagnostics for failed test ${test_name} -----"
		cat "${WORK_DIR}/diag.${test_name}"
		log "----- end diagnostics for ${test_name} -----"
	fi
	test_result=""
	if [[ -f ${WORK_DIR}/result.${test_name} ]]; then
		test_result=$(cat "${WORK_DIR}/result.${test_name}")
	fi
	[[ ${test_result} == passed ]] || failed_tests+=("${test_name}")
done
if [[ ${#failed_tests[@]} -gt 0 ]]; then
	die "failed tests: ${failed_tests[*]}"
fi

log "all tests passed: ${requested[*]}"

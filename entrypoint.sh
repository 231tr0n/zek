#!/usr/bin/env bash
#
# zek - Kubernetes node container.
#
# Roles:
#   master   control-plane node: kubeadm init (first node) or kubeadm join
#            --control-plane (additional nodes, MASTER_JOIN=1) + kubelet
#            supervisor
#   worker   kubeadm join + kubelet supervisor
#   kubectl  kubectl client against the published cluster config
#   lb       haproxy in front of the control-plane nodes (started by the
#            manager when the cluster has an LB: multiple masters, or --lb)
#
# Flags: every input env var except WAIT_TIMEOUT can also be passed as a
# flag after the role (the name in lower case with '_' as '-', e.g.
# POD_CIDR -> --pod-cidr); the
# flag wins when both are set (value flags take --flag value or
# --flag=value; --master-join and --no-host-modules are bare booleans, also
# accepted as --flag=1). Unknown arguments die on the node roles - only the
# kubectl role forwards them. `--` ends flag parsing; it and everything
# after it is left for the role - kubectl arguments pass through (kubectl
# needs the `--` itself, e.g. for `exec POD -- CMD`):
#   --cluster-dir PATH        (CLUSTER_DIR, default /etc/cluster)
#   --node-name NAME          (NODE_NAME, default the container hostname)
#   --pod-cidr CIDR           (POD_CIDR, default 10.244.0.0/16)
#   --node-dns IP             (NODE_DNS; normally docker --dns owns this)
#   --api-endpoint ADDR       (API_ENDPOINT, default <master-ip>:6443)
#   --master-join             (MASTER_JOIN=1: join as a control plane)
#   --join-token TOKEN        (JOIN_TOKEN)
#   --join-ca-hash HASH       (JOIN_CA_HASH)
#   --join-api-endpoint ADDR  (JOIN_API_ENDPOINT)
#   --join-cert-key KEY       (JOIN_CERT_KEY)
#   --lb-backends "IP ..."    (LB_BACKENDS, space separated)
#   --kubeconfig PATH         (KUBECONFIG; kubectl defaults to the published
#                              admin.conf)
#   --no-host-modules         (NO_HOST_MODULES=1: skip host module setup)
#   WAIT_TIMEOUT (env only, no flag: zek.sh passes --timeout through) bounds
#   the kubectl role's wait for the published config and interrupted-init
#   recovery; default 600s.
#
# Persistence and host isolation:
#   - Everything lives on the container's own writable layer: node state
#     (kubelet, containerd, etcd) under /var/lib, /etc/kubernetes symlinked
#     onto it, and the published cluster credentials (admin.conf, join
#     token, CA hash, API endpoint, certificate key) under /etc/cluster.
#     That survives docker stop/start, docker restart and host reboots,
#     and dies with the container on docker rm.
#   - The manager reads the credentials from the first master's
#     /etc/cluster and passes them to joining nodes as the JOIN_* env
#     vars; there is no shared volume between nodes.
#   - Host effects are limited to in-memory kernel setup (loading modules the
#     host lacks, enabling a few sysctls, and raising the host-wide inotify
#     quota); sysctls are restored best-effort and loaded modules unloaded on
#     shutdown (modules and sysctls are host-wide, so another container may
#     still need them), and the inotify quota stays raised on purpose. Nothing
#     touches disk. Set NO_HOST_MODULES=1 to skip all host setup.
set -euo pipefail

# Reassigned by the flags after parsing, so not readonly (the full flag/env
# list is in the header).
CLUSTER_DIR="${CLUSTER_DIR:-/etc/cluster}"
NODE_NAME="${NODE_NAME:-$(hostname)}"
POD_CIDR="${POD_CIDR:-10.244.0.0/16}"
readonly KUBELET_CONFIG=/var/lib/kubelet/config.yaml
readonly KUBEADM_FLAGS=/var/lib/kubelet/kubeadm-flags.env
# Passthrough kubectl args (plus `--` itself) collected by parse_role_flags;
# node roles must leave this empty (they die on stray args instead).
ROLE_ARGS=()

CONTAINERD_PID=""
SUPERVISOR_PID=""
# Boolean env inputs (their flags set them to 1 too). Validated below,
# before any role runs, so a non-0/1 value cannot reach shell arithmetic.
MASTER_JOIN="${MASTER_JOIN:-0}"
NO_HOST_MODULES="${NO_HOST_MODULES:-0}"
declare -A SYSCTL_BEFORE=()
# Modules the host already had before preflight_host ran (space separated).
# cleanup unloads only the modules NOT listed here; an empty list with
# HOST_PREFLIGHT_DONE=1 means we loaded all of them.
HOST_MODULES=(br_netfilter vxlan)
HOST_MODULES_PREEXISTING=""
# Set once preflight_host runs to completion (0 when NO_HOST_MODULES=1 or a
# flag-validation die happened first), so cleanup can tell "we ran host
# setup" from "we never touched the host".
HOST_PREFLIGHT_DONE=0

log() { echo "[zek] $*" >&2; }
warn() { echo "[zek] WARNING: $*" >&2; }
die() {
	log "ERROR: $*"
	exit 1
}
WAIT_TIMEOUT="${WAIT_TIMEOUT:-600}"
{ [[ ${WAIT_TIMEOUT} =~ ^[1-9][0-9]*$ ]] && [[ ${#WAIT_TIMEOUT} -le 5 ]] \
	&& ((10#${WAIT_TIMEOUT} <= 86400)); } \
	|| die "invalid WAIT_TIMEOUT '${WAIT_TIMEOUT}' (expected seconds 1-86400)"

# Run a command with its output captured to a log file; on failure surface
# the log on stderr and die. kubeadm's preflight/cert chatter is one-shot
# and verbose, so it stays out of docker logs unless it fails.
run_logged() { # logfile desc cmd...
	local logfile=$1 desc=$2
	shift 2
	if ! "$@" > "${logfile}" 2>&1; then
		cat "${logfile}" >&2
		die "${desc}"
	fi
}

cleanup() {
	# Clear the traps first: a TERM arriving mid-cleanup must not re-enter
	# this function, and the shell keeps the status that triggered the EXIT
	# trap (die's non-zero, or 0 from `exit 0` in the TERM handler), so a
	# failed kubeadm run still exits non-zero.
	trap - EXIT TERM INT
	# Undo the host-level kernel setup: restore sysctls and unload any modules
	# we loaded (only ones the host did not already have; with
	# NO_HOST_MODULES=1 nothing was loaded, so the unload is skipped too -
	# otherwise an idle host module could be pulled out from under the host).
	# Unloading may fail while other processes still use them, which is fine.
	log "shutting down"
	local sysctl_key kernel_module
	[[ -n ${CONTAINERD_PID} ]] && kill "${CONTAINERD_PID}" 2> /dev/null || true
	[[ -n ${SUPERVISOR_PID} ]] && kill "${SUPERVISOR_PID}" 2> /dev/null || true
	for sysctl_key in "${!SYSCTL_BEFORE[@]}"; do
		[[ -n ${SYSCTL_BEFORE[${sysctl_key}]} ]] && sysctl -w "${sysctl_key}=${SYSCTL_BEFORE[${sysctl_key}]}" > /dev/null 2>&1 || true
	done
	# Only touch host modules when preflight_host actually ran: die() can
	# fire before that, and without the guard we could rmmod modules the
	# host itself was using. HOST_MODULES_PREEXISTING names the ones we
	# must leave loaded (cleanup unloads only what this container added).
	if [[ ${HOST_PREFLIGHT_DONE} -eq 1 ]]; then
		for kernel_module in "${HOST_MODULES[@]}"; do
			case " ${HOST_MODULES_PREEXISTING} " in
				*" ${kernel_module} "*) ;;
				*) rmmod "${kernel_module}" 2> /dev/null || true ;;
			esac
		done
	fi
}
# Run cleanup on normal exits and graceful stops: docker stop sends TERM
# (converted to exit 0 so the stop is not reported as a failure), and
# die()/kubeadm failures reach it through the EXIT trap with their status
# intact. The exec paths (lb, kubectl, interactive bash) and SIGKILL
# (docker rm -f, `zek destroy`) deliberately bypass it.
trap 'exit 0' TERM INT
trap cleanup EXIT

preflight_host() {
	# In-memory kernel setup only: it does not survive a reboot and touches no
	# disk. Skip entirely with NO_HOST_MODULES=1 if the host manages its own
	# modules (e.g. they were already loaded at boot).
	local module sysctl_key
	[[ ${NO_HOST_MODULES} -eq 1 ]] && return 0
	for module in "${HOST_MODULES[@]}"; do
		if [[ -d "/sys/module/${module}" ]]; then
			HOST_MODULES_PREEXISTING="${HOST_MODULES_PREEXISTING} ${module}"
		else
			modprobe "${module}" 2> /dev/null || true
		fi
	done
	for sysctl_key in net.ipv4.ip_forward net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables; do
		SYSCTL_BEFORE[${sysctl_key}]="$(sysctl -n "${sysctl_key}" 2> /dev/null || true)"
		sysctl -w "${sysctl_key}=1" > /dev/null 2>&1 || true
	done
	# Every node container runs as uid 0 in the init namespace, so they all
	# share the host's per-uid inotify instance quota (default 128). A
	# 4-node cluster already exhausts it and kubelet then dies with
	# "inotify_init: too many open files" in cAdvisor, so raise the quota
	# for the whole host (best effort, kept on purpose after exit: the
	# other zek containers still need it).
	if [[ -w /proc/sys/fs/inotify/max_user_instances ]]; then
		local inotify_limit
		inotify_limit="$(cat /proc/sys/fs/inotify/max_user_instances 2> /dev/null || echo 0)"
		{ [[ ${inotify_limit} -ge 1024 ]] || sysctl -w fs.inotify.max_user_instances=1024 > /dev/null; } 2> /dev/null || true
	fi
	# Marked only on the fall-through path: with NO_HOST_MODULES=1 the
	# early return above leaves it 0 (the default), and cleanup then keeps
	# its hands off the host's modules.
	HOST_PREFLIGHT_DONE=1
}

ensure_resolv_conf() {
	# kubelet copies the node resolv.conf into pod sandboxes where 127.0.0.11
	# (Docker's embedded DNS) would be a per-sandbox loopback and fail. Extract
	# the real upstream IPs, skipping loopback/link-local stubs (e.g. a host
	# systemd-resolved 127.0.0.53 is not routable from our netns), and fall
	# back to public resolvers when nothing usable remains.
	local upstream_ips upstream_ip
	# NODE_DNS is an optional override for manual `docker run -e
	# NODE_DNS="..."` usage; normally the docker --dns resolv.conf parsed
	# below provides the upstreams. awk reads the nameserver field only:
	# a flat grep would also pick up IPs from comments and options.
	# The loop splits on whitespace on purpose: upstreams is a
	# space-separated IP list (single env value), never paths.
	upstream_ips="${NODE_DNS:-}"
	# A whitespace-only override is not an upstream list; fall through to
	# the resolv.conf scan instead of writing an empty nameserver line.
	[[ -n ${upstream_ips//[[:space:]]/} ]] || upstream_ips=""
	if [[ -z ${upstream_ips} ]]; then
		upstream_ips="$(awk '$1 == "nameserver" && $2 !~ /^127\.|^169\.254\./ { print $2 }' /etc/resolv.conf \
			| sort -u | tr '\n' ' ')" || true
	fi
	[[ -n ${upstream_ips} ]] || upstream_ips="1.1.1.1 8.8.8.8"
	{
		# kubelet copies this file into every pod sandbox. Drop any
		# container-specific search domain/options rather than leaking
		# them into pods; pods get their own search path from DNS policy.
		echo "search ."
		for upstream_ip in ${upstream_ips}; do echo "nameserver ${upstream_ip}"; done
	} > /etc/resolv.conf
}

ensure_etc_kubernetes() {
	# kubeadm insists on /etc/kubernetes; keep its state under
	# /var/lib/kubernetes on the container's writable layer so it survives
	# stop/start and restarts (and dies with the container on docker rm,
	# like the rest of the node state).
	mkdir -p /var/lib/kubernetes
	ln -sfn /var/lib/kubernetes /etc/kubernetes
}

start_containerd() {
	[[ -f /etc/containerd/config.toml ]] || containerd config default > /etc/containerd/config.toml
	# Search both the Alpine-provided and user-installed CNI binaries.
	# Anchored to the key so a reordered config cannot mis-substitute.
	sed -i "s|^\([[:space:]]*bin_dirs = \)\[.*\]|\1['/opt/cni/bin', '/usr/libexec/cni']|" /etc/containerd/config.toml
	# /var/lib lives on the container's overlay rootfs (no volume), and overlay
	# cannot be nested on overlay, so use the native snapshotter instead.
	sed -i "s|^\([[:space:]]*snapshotter = \).*|\1'native'|" /etc/containerd/config.toml
	# In containerd >=2.3 the transfer service only accepts unpack requests
	# whose snapshotter is listed in its unpack_config; the generated config
	# only knows the default (overlayfs) one. Without this, every CRI pull -
	# kubeadm, crictl, kubelet - fails with "no unpack platforms defined".
	if ! grep -q "unpack_config" /etc/containerd/config.toml; then
		local host_arch
		case "$(uname -m)" in
			x86_64) host_arch="amd64" ;;
			aarch64) host_arch="arm64" ;;
			armv7l) host_arch="arm" ;;
			*) host_arch="amd64" ;;
		esac
		sed -i "/\[plugins.'io.containerd.transfer.v1.local'\]/a\\
  unpack_config = [{ platform = \"linux/${host_arch}\", snapshotter = \"native\" }]" /etc/containerd/config.toml
	fi
	containerd > /var/log/containerd.log 2>&1 &
	CONTAINERD_PID=$!
	# 60s is plenty for containerd to create its socket; a longer budget
	# would only hide a broken install, and the log has the reason.
	for _ in $(seq 1 60); do
		[[ -S /run/containerd/containerd.sock ]] && return 0
		sleep 1
	done
	die "containerd did not start (see /var/log/containerd.log)"
}

cleanup_stale_cri() {
	# Purge dead pods/sandboxes left by a previous node instance so kubelet
	# recreates them fresh; images are kept.
	log "purging stale containers from previous node instance"
	crictl rmp -f -a > /dev/null 2>&1 || true
	crictl rm -f -a > /dev/null 2>&1 || true
}

# First global IPv4: the node's own address on the cluster network. awk
# reads the whole input (no early exit) so `ip` never dies of SIGPIPE -
# under pipefail that would kill the caller with no message.
node_ip() {
	ip -4 -o addr show scope global | awk 'NR == 1 { sub(/\/.*/, "", $4); print $4 }'
}

# sha256 of the CA public key - the exact format kubeadm expects for the
# caCertHashes join-discovery field ("sha256:<hash>"). awk takes the last
# field instead of stripping on "=" with sed: openssl prints
# "SHA2-256(stdin)= <hash>".
get_ca_hash() {
	openssl x509 -pubkey -noout -in /etc/kubernetes/pki/ca.crt \
		| openssl pkey -pubin -outform der 2> /dev/null \
		| openssl dgst -sha256 -hex | awk '{ print $NF }'
}

patch_kube_proxy() {
	# In a container netns kube-proxy cannot grow the global conntrack table
	# (EACCES); disable its auto-tuning via the ConfigMap.
	log "disabling kube-proxy conntrack tuning"
	local proxy_dir=/etc/zek/kube-proxy
	mkdir -p "${proxy_dir}"
	[[ -n ${KUBECONFIG:-} ]] || export KUBECONFIG=/etc/kubernetes/admin.conf
	kubectl -n kube-system get configmap kube-proxy -o jsonpath='{.data.config\.conf}' > "${proxy_dir}/config.conf"
	kubectl -n kube-system get configmap kube-proxy -o jsonpath='{.data.kubeconfig\.conf}' > "${proxy_dir}/kubeconfig.conf"
	[[ -s "${proxy_dir}/config.conf" ]] || return 0
	sed -i -e 's/^\(  maxPerCore: \)null/\10/' -e 's/^\(  min: \)null/\10/' "${proxy_dir}/config.conf"
	kubectl -n kube-system create configmap kube-proxy \
		--from-file=config.conf="${proxy_dir}/config.conf" \
		--from-file=kubeconfig.conf="${proxy_dir}/kubeconfig.conf" \
		--dry-run=client -o yaml | kubectl apply -f - > /dev/null 2>&1 || true
	kubectl -n kube-system rollout restart daemonset kube-proxy > /dev/null 2>&1 || true
}

# failSwapOn belongs in the kubelet config file: the --fail-swap-on CLI flag
# is deprecated and will eventually disappear. The pod-level in-place
# vertical scaling gate is also set in this file on releases that allow
# disabling it: zek hands every node container the host's cgroup hierarchy
# (--cgroupns=host in zek.sh), so the kubelet's cgroup reads are not isolated
# to the pod it is looking at. With the gate on (its default before v1.38)
# the kubelet publishes the pod cgroup's bogus actuated `cpu` - a constant
# read from the shared cgroup, not the pod's - in every pod's status and then
# counts it in the node's own admission accounting, where it grows past the
# node's capacity until every new pod is rejected OutOfcpu on a node that
# reports itself nearly idle.
# kubeadm owns config.yaml, so enforce the kubelet settings here right before
# every kubelet start - that covers init, resume and all join paths regardless
# of what kubeadm's defaults write.
#
# v1.38 graduates the pod-level vertical scaling gate to GA and locks it on:
# a kubelet config that still asks for false makes the binary panic while
# loading the config ("feature is locked to true"), so only write the gate
# on releases that still allow disabling it, and drop any stale copy on
# v1.38+ before starting the kubelet.
#
# Returns 0 only for a parsed v1.x with x < 38. An unknown version must not
# select the false branch: that key would panic a v1.38+ kubelet, whereas
# omitting it is safe on older releases.
kubelet_allows_podlevel_gate_off() {
	local version major minor
	version="$(kubelet --version 2> /dev/null)" || return 1
	if [[ ${version} =~ Kubernetes[[:space:]]+v([0-9]+)\.([0-9]+) ]]; then
		major=${BASH_REMATCH[1]}
		minor=${BASH_REMATCH[2]}
	else
		return 1
	fi
	((10#${major} == 1 && 10#${minor} < 38))
}

ensure_kubelet_config() {
	[[ -f ${KUBELET_CONFIG} ]] || return 0
	sed -i 's/^failSwapOn:[[:space:]]*.*/failSwapOn: false/' "${KUBELET_CONFIG}"
	grep -q '^failSwapOn:[[:space:]]*false[[:space:]]*$' "${KUBELET_CONFIG}" \
		|| printf '\nfailSwapOn: false\n' >> "${KUBELET_CONFIG}"
	# The gate goes next to whatever kubeadm wrote itself: kubeadm writes an
	# empty featureGates as `{}` (its serializer uses block style only for a
	# populated map), and an indented key cannot follow an inline value, so
	# that shape is first normalized to a bare block key. An explicit `true`
	# from an older config is rewritten by the sed below.
	# shellcheck disable=SC2310  # the if handles the version check result
	if kubelet_allows_podlevel_gate_off; then
		sed -i 's/^featureGates:[[:space:]]*\({}\|null\)[[:space:]]*$/featureGates:/' "${KUBELET_CONFIG}"
		if ! grep -q '^featureGates:' "${KUBELET_CONFIG}"; then
			printf '\nfeatureGates:\n  InPlacePodLevelResourcesVerticalScaling: false\n' >> "${KUBELET_CONFIG}"
		elif ! grep -q '^  InPlacePodLevelResourcesVerticalScaling:' "${KUBELET_CONFIG}"; then
			sed -i '/^featureGates:/s/$/\n  InPlacePodLevelResourcesVerticalScaling: false/' "${KUBELET_CONFIG}"
		fi
		sed -i 's/^\(  InPlacePodLevelResourcesVerticalScaling:\).*/\1 false/' "${KUBELET_CONFIG}"
	else
		sed -i '/^[[:space:]]*InPlacePodLevelResourcesVerticalScaling:/d' "${KUBELET_CONFIG}"
	fi
}

# Keep kubelet alive and restart it when it exits. kubeadm writes its config
# and flags file, and without systemd we feed the kubeconfig args ourselves.
# The kubelet config appears mid-init (kubelet-start phase), not when init
# completes; kubelet.conf is written in the kubeconfig phase and marks the
# node as configured. Init does not put kubelet.conf on kubelet's default
# path, so it must always be passed on.
kubelet_supervisor() {
	trap 'exit 0' TERM INT
	while :; do
		if [[ -f ${KUBELET_CONFIG} ]]; then
			# kubeadm writes these files non-atomically during init/join
			# and removes them during reset; a transient read failure must
			# leave the supervisor alive instead of exiting the node
			# (this function inherits set -e).
			# shellcheck disable=SC2310  # failure is handled by the retry
			ensure_kubelet_config || {
				sleep 2
				continue
			}
			local -a kubelet_args=()
			if [[ -f ${KUBEADM_FLAGS} ]]; then
				# kubeadm generates this file at runtime, so shellcheck
				# cannot read it here. Declare the sourced variable local
				# so every kubelet restart starts from a clean value.
				local KUBELET_KUBEADM_ARGS=""
				# shellcheck source=/dev/null
				source "${KUBEADM_FLAGS}" 2> /dev/null || {
					sleep 2
					continue
				}
				# Drop any deprecated CLI copy kubeadm may still ship
				# in KUBELET_KUBEADM_ARGS; the config file carries
				# the setting now. Intentional word-splitting: the file
				# holds a flat space-separated flag string, not an array.
				local kubeadm_flag
				for kubeadm_flag in ${KUBELET_KUBEADM_ARGS:-}; do
					case "${kubeadm_flag}" in
						--fail-swap-on | --fail-swap-on=*) ;;
						*) kubelet_args+=("${kubeadm_flag}") ;;
					esac
				done
			fi
			if [[ -f /etc/kubernetes/bootstrap-kubelet.conf ]]; then
				kubelet_args+=(--bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf --kubeconfig=/etc/kubernetes/kubelet.conf)
			elif [[ -f /etc/kubernetes/kubelet.conf ]]; then
				kubelet_args+=(--kubeconfig=/etc/kubernetes/kubelet.conf)
			fi
			# Full kubelet log goes to /var/log/kubelet.log; docker logs
			# only gets warnings/errors/fatals and non-klog lines
			# (panics). At --v=2 klog's I-lines are per-pod sync spam
			# that used to flood `docker logs` of every node, and klog
			# renders big values (kubelet config, /proc/swaps) as a
			# multi-line `...=<` block with a tab-indented body and a
			# lone `>` closer that carry no I-prefix - awk drops those
			# with the header. fflush() keeps the sparse output
			# in real time through the pipe; wait returns the awk pid.
			# Kill a leftover kubelet by the flags it was started with,
			# not comm or argv[0]: older glibc kubelets run through
			# gcompat's musl loader (comm ld-musl-x86_64, argv[0] a full
			# path), while v1.38 ships a static binary (comm/argv[0]
			# "kubelet"). This is best effort (pkill does not wait), so a
			# truly stuck process could overlap the fresh start briefly;
			# it dies with the container namespace.
			pkill -f "kubelet --config" > /dev/null 2>&1 || true
			# cgroupfs matches containerd's default (SystemdCgroup=false);
			# switching this to systemd also requires flipping containerd's
			# config, or every container fails to start. Last on the line so
			# it beats kubeadm's generated config.yaml (flags > config file).
			kubelet --config "${KUBELET_CONFIG}" --hostname-override "${NODE_NAME}" \
				--v=2 "${kubelet_args[@]}" --cgroup-driver=cgroupfs 2>&1 \
				| tee -a /var/log/kubelet.log \
				| awk '
					inval {
						if (substr($0, 1, 1) == "\t" ||
							$0 ~ /^[[:space:]]*>[[:space:]]*$/) next
						inval = 0
					}
					/<$/ { inval = 1 }
					/^I[0-9]{4} / { next }
					{ print; fflush() }
				' &
			local filter_pid=$!
			log "kubelet running (full log: /var/log/kubelet.log)"
			wait "${filter_pid}" 2> /dev/null || true
			log "kubelet exited, restarting"
		fi
		sleep 2
	done
}

ensure_cni_dirs() {
	# Nodes start with no CNI; the user installs one whose installer runs as a
	# non-root pod user (e.g. calico uses uid 10001) and drops binaries/config
	# onto the node. Pre-create both paths world-writable so it works:
	# /usr/libexec/cni is where Alpine's packages put plugins, /opt/cni/bin
	# is where the CNI providers' installers drop theirs (containerd's
	# bin_dirs above searches both).
	local cni_dir
	for cni_dir in /etc/cni/net.d /opt/cni/bin; do mkdir -p "${cni_dir}" && chmod 0777 "${cni_dir}"; done
}

ensure_shared_mounts() {
	# Calico's eBPF bootstrap and cilium mount host fs types (bpffs) into pods
	# with mount propagation; kubelet rejects that unless the parent mounts are
	# shared. Applies to this container's mount namespace only.
	mount --make-rshared / 2> /dev/null || true
	mount --make-rshared /sys 2> /dev/null || true
	mount --make-rshared /run 2> /dev/null || true
}

ensure_bpffs() {
	# Pre-mount the BPF filesystem so eBPF CNIs (cilium, calico eBPF) start
	# cleanly instead of racing to mount it in-band on every start. A no-op
	# when a CNI already mounted it or the host lacks BPF support.
	grep -q " /sys/fs/bpf " /proc/mounts 2> /dev/null && return 0
	mkdir -p /sys/fs/bpf
	mount -t bpf bpf /sys/fs/bpf 2> /dev/null \
		|| warn "bpffs not mounted at /sys/fs/bpf (BPF-based CNIs may need it)"
}

node_setup() {
	preflight_host
	ensure_resolv_conf
	ensure_etc_kubernetes
	ensure_cni_dirs
	ensure_shared_mounts
	ensure_bpffs
	start_containerd
	cleanup_stale_cri
	kubelet_supervisor &
	SUPERVISOR_PID=$!
}

# Publish the credentials zek.sh reads (via docker exec) to hand to joining
# nodes. Everything is extracted first and written only once all of it is
# known, so a failure cannot leave a half-published set behind; admin.conf
# goes last and marks the set as complete (the resume path republishes when
# it is missing). The token and upload-certs both need a serving API, so
# they are retried briefly.
publish_cluster_credentials() {
	local join_token="" join_cert_key="" join_ca_hash="" upload_ok=""
	API_ENDPOINT="${API_ENDPOINT:-$(node_ip):6443}"
	mkdir -p "${CLUSTER_DIR}"
	# Explicit check: the resume path calls this from the right of || where
	# errexit is off, and a failed hash would only surface later as a
	# confusing "could not extract the join credentials".
	# shellcheck disable=SC2310  # failure is handled by the || die
	join_ca_hash="$(get_ca_hash)" || die "cannot hash the cluster CA (/etc/kubernetes/pki/ca.crt missing?)"
	# Generate the certificate key ourselves and pass it to upload-certs
	# instead of scraping it from kubeadm's human-readable output - that
	# wording changed between releases before (v1.37 moved it to its own
	# line) and would break extraction again. The key is a hex-encoded
	# 32-byte AES key, so 64 hex characters.
	join_cert_key="$(openssl rand -hex 32)"
	for _ in $(seq 1 60); do
		# Upload first: creating a token before the API works would leak
		# a never-expiring token on every failed retry. No tr needed -
		# command substitution already strips kubeadm's trailing newline.
		upload_ok=""
		kubeadm init phase upload-certs --upload-certs \
			--certificate-key "${join_cert_key}" > /dev/null 2>&1 && upload_ok=1
		join_token=""
		if [[ -n ${upload_ok} ]]; then
			join_token="$(kubeadm token create --ttl 0 2> /dev/null)" || join_token=""
		fi
		[[ -n ${join_token} ]] && [[ -n ${upload_ok} ]] && break
		sleep 2
	done
	[[ -n ${join_token} ]] && [[ -n ${upload_ok} ]] && [[ -n ${join_ca_hash} ]] \
		|| die "could not extract the join credentials (token/certificate key/CA hash)"
	printf '%s' "${join_token}" > "${CLUSTER_DIR}/token"
	printf '%s' "${join_cert_key}" > "${CLUSTER_DIR}/cert-key"
	echo "${API_ENDPOINT}" > "${CLUSTER_DIR}/api-endpoint"
	printf '%s' "${join_ca_hash}" > "${CLUSTER_DIR}/ca-hash"
	# Publish the config atomically: admin.conf is the completeness marker,
	# and a crash mid-copy must not leave a truncated file that later looks
	# like a valid credential set.
	cp /etc/kubernetes/admin.conf "${CLUSTER_DIR}/admin.conf.tmp"
	mv -f "${CLUSTER_DIR}/admin.conf.tmp" "${CLUSTER_DIR}/admin.conf"
	log "published join credentials to ${CLUSTER_DIR} (endpoint: ${API_ENDPOINT})"
}

# First control-plane node: kubeadm init against the API endpoint, then
# publish the credentials the manager hands to every joining node. The
# endpoint every kubeconfig points at: the load balancer's IP for an
# LB-backed cluster (multiple masters, or --lb), the first master's own
# address otherwise; zek.sh passes it as API_ENDPOINT, the :- default
# covers runs without it.
init_control_plane() {
	local advertise_ip k8s_version
	advertise_ip="$(node_ip)"
	API_ENDPOINT="${API_ENDPOINT:-${advertise_ip}:6443}"
	log "initializing control plane on ${NODE_NAME} (${advertise_ip})"
	mkdir -p "${CLUSTER_DIR}"
	# A reset wipes /etc/kubernetes but not the published copy: clear it so
	# a re-init that dies before publishing cannot later look complete.
	rm -f "${CLUSTER_DIR}/init-complete" "${CLUSTER_DIR}/admin.conf" \
		"${CLUSTER_DIR}/token" "${CLUSTER_DIR}/ca-hash" \
		"${CLUSTER_DIR}/cert-key" "${CLUSTER_DIR}/api-endpoint"
	# Pin the version the binaries report: kubeadm's compiled default can
	# skew ahead of them (v1.37.0 binaries defaulting to v1.37.1 images),
	# which would dodge the preloaded store and force a live registry pull
	# on every init - minutes lost on a slow day, fatal under parallel e2e
	# load. The Dockerfile preloads exactly the binary version, so pinning
	# here keeps init on the preloaded images. kubeadm must exist (it ships
	# in the image next to this script); without it nothing below can run,
	# so die loudly instead of exiting bare under `set -e`.
	k8s_version="$(kubeadm version -o short)" || die "cannot determine the kubeadm version"
	# kubeadm runs on CLI flags only, no --config document: its decoder
	# sniffs each document and parses flow-style YAML as strict JSON,
	# which fails. kubeadm's own defaults fill everything else (its
	# KubeletConfiguration generation replaces the cgroupDriver input).
	run_logged /var/log/kubeadm-init.log "kubeadm init failed" \
		kubeadm init \
		--kubernetes-version="${k8s_version}" \
		--apiserver-advertise-address="${advertise_ip}" \
		--apiserver-bind-port=6443 \
		--control-plane-endpoint="${API_ENDPOINT}" \
		--node-name="${NODE_NAME}" \
		--cri-socket=unix:///run/containerd/containerd.sock \
		--pod-network-cidr="${POD_CIDR}" \
		--ignore-preflight-errors=all
	# Every phase ran, including the bootstrap-token RBAC that lets joining
	# nodes fetch cluster-info; run_master uses this to tell a completed
	# init from one that died in wait-control-plane.
	touch "${CLUSTER_DIR}/init-complete"

	export KUBECONFIG=/etc/kubernetes/admin.conf
	patch_kube_proxy

	publish_cluster_credentials
	log "control plane ready (endpoint: ${API_ENDPOINT})"
	log "no CNI installed; nodes are NotReady until you install one (flannel, cilium, ...)"
}

# Additional control-plane node (the manager sets MASTER_JOIN=1): joins
# through the API endpoint with the certificate key published by the first
# master, becoming a member of the stacked etcd cluster.
join_control_plane() {
	[[ -n ${JOIN_TOKEN:-} ]] && [[ -n ${JOIN_CA_HASH:-} ]] && [[ -n ${JOIN_API_ENDPOINT:-} ]] \
		&& [[ -n ${JOIN_CERT_KEY:-} ]] \
		|| die "control-plane join needs JOIN_TOKEN, JOIN_CA_HASH, JOIN_API_ENDPOINT and JOIN_CERT_KEY (check --join-token/--join-ca-hash/--join-api-endpoint/--join-cert-key)"
	local join_token="${JOIN_TOKEN}" join_ca_hash="${JOIN_CA_HASH}" join_api_endpoint="${JOIN_API_ENDPOINT}"
	log "joining ${NODE_NAME} as a control-plane node via ${join_api_endpoint}"
	run_logged /var/log/kubeadm-join.log "control-plane join failed" \
		kubeadm join "${join_api_endpoint}" \
		--token "${join_token}" \
		--discovery-token-ca-cert-hash "sha256:${join_ca_hash}" \
		--certificate-key "${JOIN_CERT_KEY}" \
		--control-plane \
		--node-name "${NODE_NAME}" \
		--cri-socket=unix:///run/containerd/containerd.sock \
		--ignore-preflight-errors=all
	mkdir -p "${CLUSTER_DIR}"
	touch "${CLUSTER_DIR}/init-complete"
}

# Complete a first-master init that died after the control plane was up
# (static-pod manifests written, API serving) but before it published its
# credentials - typically a late phase like mark-control-plane losing a
# race under load. Wiping that with a reset would throw away a working
# cluster and re-roll the same lottery, so run only the tail phases with
# the same flags instead, then publish. Returns 1 when there is nothing
# completable (or the tail fails) so the caller falls back to reset and a
# full re-init - which is always safe, just slower.
complete_interrupted_init() {
	[[ -s /etc/kubernetes/admin.conf ]] || return 1
	[[ -n "$(ls -A /etc/kubernetes/manifests 2> /dev/null || true)" ]] || return 1
	export KUBECONFIG=/etc/kubernetes/admin.conf
	# Same default as init_control_plane (which never ran on this path):
	# a bare expansion would die on unbound variable under `set -u` even
	# inside the caller's `if !`, bypassing the reset fallback.
	API_ENDPOINT="${API_ENDPOINT:-$(node_ip):6443}"
	log "published credentials incomplete; republishing"
	# WAIT_TIMEOUT rides in from zek.sh (--timeout); default like the
	# kubectl role's wait below when running outside it.
	local tail_version advertise_ip deadline=$((SECONDS + WAIT_TIMEOUT))
	until curl -skf --connect-timeout 2 --max-time 5 \
		https://127.0.0.1:6443/readyz 2> /dev/null | grep -qx ok; do
		[[ ${SECONDS} -lt ${deadline} ]] || return 1
		sleep 2
	done
	# The tail phases are all safe to re-run (verified: mark-control-plane,
	# bootstrap-token, kubelet-finalize and addons succeed on an already
	# initialized node), so there is no "already done" shortcut here - a
	# partial run may have finished any subset of them, and skipping on a
	# partial signal (e.g. node labels present but bootstrap RBAC missing)
	# would leave joins broken. Any failure still falls back to reset.
	log "completing the interrupted init (tail phases only)"
	tail_version="$(kubeadm version -o short)" || return 1
	advertise_ip="$(node_ip)"
	# upload-config is NOT skipped: it creates kubeadm-config (and its
	# read RBAC for joining nodes), and an init that died before it is
	# exactly what leaves joins forbidden. Verified idempotent.
	if ! kubeadm init \
		--skip-phases=preflight,certs,kubeconfig,kubelet-start,control-plane,etcd,wait-control-plane \
		--kubernetes-version="${tail_version}" \
		--apiserver-advertise-address="${advertise_ip}" \
		--apiserver-bind-port=6443 \
		--control-plane-endpoint="${API_ENDPOINT}" \
		--node-name="${NODE_NAME}" \
		--cri-socket=unix:///run/containerd/containerd.sock \
		--pod-network-cidr="${POD_CIDR}" \
		--ignore-preflight-errors=all > /var/log/kubeadm-tail.log 2>&1; then
		tail -20 /var/log/kubeadm-tail.log >&2
		return 1
	fi
	patch_kube_proxy
	# publish dies on failure (exit), which would loop this resume forever
	# without ever resetting; run it in a subshell so a failure returns 1
	# and the caller falls back to reset + full re-init instead (the || is
	# the handling, hence the directive).
	# shellcheck disable=SC2310
	(publish_cluster_credentials) || return 1
	touch "${CLUSTER_DIR}/init-complete"
}

run_master() {
	node_setup

	# Recovery for a creation interrupted before kubeadm finished (crash,
	# power loss, host reboot during `up`): the partial certs/state cannot
	# be resumed by kubeadm, so wipe it and start over. Two interruption
	# points need handling:
	# - certs written but no kubelet.conf yet (interrupted very early);
	# - kubelet.conf present but the kubeadm run never finished. kubelet.conf
	#   is written in the kubeconfig phase, long before wait-control-plane,
	#   the bootstrap-token RBAC that lets nodes fetch cluster-info, and
	#   the addons - so an init that dies in wait-control-plane (4m budget,
	#   kubeadm's default; re-check `kubeadm init --help` on a k8s bump -
	#   parallel clusters can exceed it) would otherwise resume
	#   as a half-initialized cluster whose joins all 403 on
	#   cluster-info. The same holds for an interrupted control-plane
	#   join: its kubelet.conf also appears before the etcd member add
	#   and static-pod write finish. Without completion evidence (the
	#   init-complete marker, written when the kubeadm phases finish, or a
	#   fully published credential set, whose admin.conf is written last)
	#   a non-resumable run is wiped; a first-master init that still has
	#   manifests and admin.conf is handed to complete_interrupted_init
	#   instead of being reset.
	if [[ ! -f /etc/kubernetes/kubelet.conf ]] && [[ -f /etc/kubernetes/pki/ca.crt ]]; then
		log "interrupted control-plane setup detected; resetting partial state"
		kubeadm reset --force --ignore-preflight-errors=all > /dev/null 2>&1 || true
	elif [[ -f /etc/kubernetes/kubelet.conf ]] \
		&& [[ ! -f "${CLUSTER_DIR}/init-complete" ]] \
		&& [[ ! -s "${CLUSTER_DIR}/admin.conf" ]] \
		&& [[ ! -f "${CLUSTER_DIR}/token" ]]; then
		# An init that reached the static-pod manifests may have a serving
		# control plane behind it (it died late, e.g. in mark-control-plane
		# under load): resetting would wipe a working cluster, so hand that
		# state to the resume path to complete instead. A joining master
		# never completes (it would rotate credentials others already use),
		# and without manifests or kubeconfigs there is nothing servable to
		# complete - those reset exactly as before.
		if [[ ${MASTER_JOIN} -eq 1 || ! -f /etc/kubernetes/admin.conf ]] \
			|| [[ -z "$(ls -A /etc/kubernetes/manifests 2> /dev/null || true)" ]]; then
			log "interrupted control-plane init/join detected; resetting partial state"
			kubeadm reset --force --ignore-preflight-errors=all > /dev/null 2>&1 || true
		else
			log "control plane manifests present without published credentials; resuming to complete the init"
		fi
	fi

	# kubelet.conf exists after either kubeadm init or a control-plane join,
	# so it marks this node as already configured: only the supervisor needs
	# to come back up.
	if [[ -f /etc/kubernetes/kubelet.conf ]]; then
		log "control plane already set up, resuming"
		# Complete a first-master init that died after the control plane
		# was up but before it published (see above): anything the tail
		# cannot finish falls back to reset + full re-init. A joining
		# master is excluded - republishing would rotate the bootstrap
		# token and certificate key the stored credentials still point
		# at (kubeadm's upload-certs secret), breaking the next join.
		if [[ ${MASTER_JOIN} -ne 1 && ! -s "${CLUSTER_DIR}/admin.conf" ]]; then
			# shellcheck disable=SC2310
			if ! complete_interrupted_init; then
				log "completion failed; resetting and re-initializing"
				kubeadm reset --force --ignore-preflight-errors=all > /dev/null 2>&1 || true
				init_control_plane
			fi
		fi
	elif [[ ${MASTER_JOIN} -eq 1 ]]; then
		join_control_plane
	else
		init_control_plane
	fi

	wait "${SUPERVISOR_PID}"
}

run_worker() {
	node_setup

	if [[ -f /etc/kubernetes/kubelet.conf ]]; then
		log "node already joined, resuming"
	else
		# A join interrupted before it finished (crash/power loss) leaves
		# the downloaded cluster certs behind; wipe them so kubeadm join
		# starts clean. kubelet.conf marks a complete join.
		if [[ -f /etc/kubernetes/pki/ca.crt ]]; then
			log "interrupted join detected; resetting partial state"
			kubeadm reset --force --ignore-preflight-errors=all > /dev/null 2>&1 || true
		fi
		[[ -n ${JOIN_TOKEN:-} ]] && [[ -n ${JOIN_CA_HASH:-} ]] && [[ -n ${JOIN_API_ENDPOINT:-} ]] \
			|| die "worker join needs JOIN_TOKEN, JOIN_CA_HASH and JOIN_API_ENDPOINT (check --join-token/--join-ca-hash/--join-api-endpoint)"
		local join_token="${JOIN_TOKEN}" join_ca_hash="${JOIN_CA_HASH}" join_api_endpoint="${JOIN_API_ENDPOINT}"
		log "joining ${NODE_NAME} to ${join_api_endpoint}"
		run_logged /var/log/kubeadm-join.log "kubeadm join failed" \
			kubeadm join "${join_api_endpoint}" \
			--token "${join_token}" \
			--discovery-token-ca-cert-hash "sha256:${join_ca_hash}" \
			--node-name "${NODE_NAME}" \
			--cri-socket=unix:///run/containerd/containerd.sock \
			--ignore-preflight-errors=all
	fi

	wait "${SUPERVISOR_PID}"
}

# TCP load balancer in front of the control-plane nodes (LB-backed
# clusters: multiple masters, or --lb). The manager passes the node
# addresses as LB_BACKENDS (space-separated IPs); haproxy health-checks them
# so a dead master is taken out of rotation. The stats page on :8404 shows
# backend state.
run_lb() {
	[[ -n ${LB_BACKENDS:-} ]] || die "LB_BACKENDS must list the control-plane IPs (check --lb-backends)"
	local haproxy_cfg=/etc/haproxy/haproxy.cfg backend_index=1 backend_ip
	mkdir -p /etc/haproxy
	{
		# HAPROXY instead of EOF marks this as config: lint.sh checks
		# every EOF heredoc as canonical yamlfmt kyaml output, and runs
		# `haproxy -c` plus a tab/whitespace style check on the HAPROXY
		# ones (assembled with a synthetic backend server).
		cat << 'HAPROXY'
global
	maxconn 4096

defaults
	mode tcp
	timeout connect 5s
	# kubectl exec/attach/port-forward streams are long-lived: a 7-day
	# idle timeout instead of 0 keeps haproxy from warning on startup.
	timeout client 604800s
	timeout server 604800s

frontend k8s-api
	bind *:6443
	default_backend apiservers

backend apiservers
	balance roundrobin
	option tcp-check
HAPROXY
		for backend_ip in ${LB_BACKENDS}; do
			printf '\tserver cp%d %s:6443 check inter 2s fall 3 rise 2\n' "${backend_index}" "${backend_ip}"
			backend_index=$((backend_index + 1))
		done
		cat << 'HAPROXY'

frontend stats
	mode http
	timeout client 30s
	bind *:8404
	stats enable
	stats uri /
HAPROXY
	} > "${haproxy_cfg}"
	log "load balancer for: ${LB_BACKENDS}"
	exec haproxy -f "${haproxy_cfg}"
}

run_kubectl() {
	# KUBECONFIG (env or --kubeconfig) selects an explicit kubeconfig;
	# otherwise fall back to the cluster's published admin.conf, which every
	# `zek kubectl` call and every 2s poll during cluster bring-up waits for
	# - so only log when there is something to wait for: the common case is
	# "config already there".
	if [[ -z ${KUBECONFIG:-} ]]; then
		if [[ ! -s "${CLUSTER_DIR}/admin.conf" ]]; then
			log "waiting for the published cluster config (${CLUSTER_DIR}/admin.conf)"
			# Bounded by WAIT_TIMEOUT (zek.sh passes --timeout through,
			# default 600s) so a dead master fails this call instead of
			# hanging every `zek kubectl` poll for ten minutes.
			local deadline=$((SECONDS + WAIT_TIMEOUT))
			while [[ ${SECONDS} -lt ${deadline} ]]; do
				[[ -s "${CLUSTER_DIR}/admin.conf" ]] && break
				sleep 2
			done
		fi
		[[ -s "${CLUSTER_DIR}/admin.conf" ]] || die "no admin.conf found in ${CLUSTER_DIR}; is the master running?"
		KUBECONFIG="${CLUSTER_DIR}/admin.conf"
	fi
	export KUBECONFIG
	[[ $# -eq 0 ]] && exec bash
	exec kubectl "$@"
}

# Consume the configuration flags for the current role; every input env var
# except WAIT_TIMEOUT has a flag twin of the same name (see the header). What
# is left -
# everything unrecognized, plus `--` and everything after it - stays in
# ROLE_ARGS: for the kubectl role that is how kubectl arguments (and the
# `--` delimiter itself, which kubectl needs for exec/attach) pass through;
# the node roles die on stray arguments instead of ignoring them.
parse_role_flags() {
	ROLE_ARGS=()
	while [[ $# -gt 0 ]]; do
		# Reject an empty --flag=value before it can put an empty
		# path/name/CIDR into effect. Only value flags are listed: boolean
		# flags with a value fall through to their dedicated error, and
		# kubectl passthrough flags with empty values remain kubectl's
		# business. The space-separated spelling (including --flag "") is
		# checked per flag below, which also reports the env twin.
		case "$1" in
			--cluster-dir=* | --node-name=* | --pod-cidr=* | --node-dns=* | \
				--api-endpoint=* | --join-token=* | --join-ca-hash=* | \
				--join-api-endpoint=* | --join-cert-key=* | --lb-backends=* | \
				--kubeconfig=*)
				[[ -n ${1#*=} ]] || die "${1%%=*} needs a value"
				;;
			*) ;;
		esac
		case "$1" in
			--)
				# forward the delimiter: `kubectl exec POD -- CMD` needs it
				shift
				ROLE_ARGS+=("--" "$@")
				break
				;;
			--cluster-dir)
				[[ -n ${2:-} ]] || die "--cluster-dir needs a value (check --cluster-dir/CLUSTER_DIR)"
				CLUSTER_DIR="$2"
				shift 2
				;;
			--cluster-dir=*) CLUSTER_DIR="${1#*=}" && shift ;;
			--node-name)
				[[ -n ${2:-} ]] || die "--node-name needs a value (check --node-name/NODE_NAME)"
				NODE_NAME="$2"
				shift 2
				;;
			--node-name=*) NODE_NAME="${1#*=}" && shift ;;
			--pod-cidr)
				[[ -n ${2:-} ]] || die "--pod-cidr needs a value (check --pod-cidr/POD_CIDR)"
				POD_CIDR="$2"
				shift 2
				;;
			--pod-cidr=*) POD_CIDR="${1#*=}" && shift ;;
			--node-dns)
				[[ -n ${2:-} ]] || die "--node-dns needs a value (check --node-dns/NODE_DNS)"
				NODE_DNS="$2"
				shift 2
				;;
			--node-dns=*) NODE_DNS="${1#*=}" && shift ;;
			--api-endpoint)
				[[ -n ${2:-} ]] || die "--api-endpoint needs a value (check --api-endpoint/API_ENDPOINT)"
				API_ENDPOINT="$2"
				shift 2
				;;
			--api-endpoint=*) API_ENDPOINT="${1#*=}" && shift ;;
			--master-join | --master-join=1)
				MASTER_JOIN=1
				shift
				;;
			--master-join=*) die "--master-join is a boolean; use --master-join (or --master-join=1)" ;;
			--join-token)
				[[ -n ${2:-} ]] || die "--join-token needs a value (check --join-token/JOIN_TOKEN)"
				JOIN_TOKEN="$2"
				shift 2
				;;
			--join-token=*) JOIN_TOKEN="${1#*=}" && shift ;;
			--join-ca-hash)
				[[ -n ${2:-} ]] || die "--join-ca-hash needs a value (check --join-ca-hash/JOIN_CA_HASH)"
				JOIN_CA_HASH="$2"
				shift 2
				;;
			--join-ca-hash=*) JOIN_CA_HASH="${1#*=}" && shift ;;
			--join-api-endpoint)
				[[ -n ${2:-} ]] || die "--join-api-endpoint needs a value (check --join-api-endpoint/JOIN_API_ENDPOINT)"
				JOIN_API_ENDPOINT="$2"
				shift 2
				;;
			--join-api-endpoint=*) JOIN_API_ENDPOINT="${1#*=}" && shift ;;
			--join-cert-key)
				[[ -n ${2:-} ]] || die "--join-cert-key needs a value (check --join-cert-key/JOIN_CERT_KEY)"
				JOIN_CERT_KEY="$2"
				shift 2
				;;
			--join-cert-key=*) JOIN_CERT_KEY="${1#*=}" && shift ;;
			--lb-backends)
				[[ -n ${2:-} ]] || die "--lb-backends needs a value (check --lb-backends/LB_BACKENDS)"
				LB_BACKENDS="$2"
				shift 2
				;;
			--lb-backends=*) LB_BACKENDS="${1#*=}" && shift ;;
			--kubeconfig)
				[[ -n ${2:-} ]] || die "--kubeconfig needs a value (check --kubeconfig/KUBECONFIG)"
				KUBECONFIG="$2"
				shift 2
				;;
			--kubeconfig=*) KUBECONFIG="${1#*=}" && shift ;;
			--no-host-modules | --no-host-modules=1)
				NO_HOST_MODULES=1
				shift
				;;
			--no-host-modules=*) die "--no-host-modules is a boolean; use --no-host-modules (or --no-host-modules=1)" ;;
			*)
				# Only the kubectl role forwards arguments. A stray
				# argument on a node role would otherwise vanish
				# silently - e.g. a typo like `master --node-nam=x`
				# used to be ignored and start the node anyway.
				[[ ${ENTRYPOINT_ROLE} == kubectl ]] \
					|| die "unknown argument '${1}' for role ${ENTRYPOINT_ROLE} (only the kubectl role takes passthrough arguments)"
				ROLE_ARGS+=("$1")
				shift
				;;
		esac
	done
}

# Validate the role, drop it from the args, then parse the flags: what
# remains is what the role receives.
case "${1:-}" in
	master | worker | lb | kubectl)
		ENTRYPOINT_ROLE="$1"
		shift
		;;
	*)
		die "usage: $0 {master|worker|lb|kubectl} [flags] [kubectl-args...]"
		;;
esac
parse_role_flags "$@"
# Booleans are validated on the effective (post-flag) value, so a flag can
# override a bad env value (flag > env).
case "${MASTER_JOIN}" in
	0 | 1) ;;
	*) die "invalid MASTER_JOIN '${MASTER_JOIN}' (expected 0 or 1; same as --master-join)" ;;
esac
case "${NO_HOST_MODULES}" in
	0 | 1) ;;
	*) die "invalid NO_HOST_MODULES '${NO_HOST_MODULES}' (expected 0 or 1; same as --no-host-modules)" ;;
esac
# `--` bypasses the unknown-argument die above by design (kubectl needs the
# delimiter itself for `exec POD -- CMD`), so a node role that received one
# must still die here instead of silently ignoring the trailing args.
if [[ ${ENTRYPOINT_ROLE} != kubectl && ${#ROLE_ARGS[@]} -gt 0 ]]; then
	die "unknown argument '${ROLE_ARGS[0]}' for role ${ENTRYPOINT_ROLE} (only the kubectl role takes passthrough arguments)"
fi
"run_${ENTRYPOINT_ROLE}" "${ROLE_ARGS[@]}"

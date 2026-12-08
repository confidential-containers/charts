#!/usr/bin/env bash
#
# Helm Operations Script
# All Helm-related operations in one place
#
# Usage: helm-operations.sh COMMAND [OPTIONS]
#
# Commands:
#   update-dependencies [CHART_DIR]
#       Update Helm chart dependencies
#
#   validate [CHART_DIR]
#       Validate Helm chart using helm lint
#
#   install RELEASE_NAME [OPTIONS]
#       Install Helm chart
#       Options:
#         --namespace NAME       Kubernetes namespace (default: coco-system)
#         --values-file PATH     Path to values file (optional)
#         --extra-args ARGS      Extra Helm install arguments (optional)
#         --wait-timeout TIME    Timeout for helm install --wait (default: 15m)
#         --chart-dir DIR        Chart directory (default: current directory)

set -euo pipefail

# Parse command
if [ $# -lt 1 ]; then
    echo "Usage: $0 COMMAND [OPTIONS]"
    echo ""
    echo "Commands:"
    echo "  update-dependencies [CHART_DIR]"
    echo "  validate [CHART_DIR]"
    echo "  install RELEASE_NAME [OPTIONS]"
    exit 1
fi

COMMAND="$1"
shift

# Command implementations
cmd_update_dependencies() {
    local chart_dir="${1:-.}"
    
    cd "${chart_dir}"
    
    echo "📦 Updating Helm dependencies..."
    helm dependency update
    echo "✅ Dependencies updated"
}

cmd_validate() {
    local chart_dir="${1:-.}"
    
    cd "${chart_dir}"
    
    echo "🔍 Validating chart..."
    helm lint .
    echo "✅ Chart is valid"
}

# Collect diagnostics after a failed `helm install`. Distribution-agnostic and
# best effort: runs in a subshell, never fails and never changes the outcome of
# the install. Sections (each is skipped when its tool is missing):
#   1. versions                    helm / kubectl client+server
#   2. API server health           failing /readyz checks, unavailable APIServices
#   3. replay of helm's requests   OpenAPI v2/v3 and discovery with helm's Accept
#                                  headers; helm and kubectl use different ones,
#                                  so kubectl can work while helm gets HTTP 5xx
#   4. isolate the failing stage   re-run the install as --dry-run=server (which,
#                                  unlike a plain --dry-run, contacts the cluster),
#                                  with and without OpenAPI validation
#   5. control plane logs          journald of the distro's server unit and/or
#                                  the kube-apiserver pod, filtered for errors
#   6. cluster state               not-ready pods and recent warning events
# Usage: diagnose_install_failure "<full helm install command>"
diagnose_install_failure() {
    local install_cmd="$1"

    echo "::group::Helm failure diagnostics"
    (
        set +e +u
        local tmp proxy_pid="" port=""
        tmp=$(mktemp -d)
        trap '[ -n "${proxy_pid}" ] && { kill "${proxy_pid}"; wait "${proxy_pid}"; } 2>/dev/null; rm -rf "${tmp}"' EXIT

        echo "--- 1. Versions"
        helm version --short 2>&1
        kubectl version 2>&1

        echo "--- 2. API server health"
        echo "failing /readyz checks (none listed means all passed):"
        kubectl get --raw "/readyz?verbose" 2>&1 | grep -E '^\[-\]|failed|error' | head -n 20
        echo "APIServices that are not Available (none listed means all are):"
        kubectl get apiservice --no-headers 2>&1 | grep -v -E '\sTrue\s' | head -n 20

        echo "--- 3. Replaying helm's API requests (HTTP status per request)"
        # --port=0 lets kubectl pick a free port; it reports it on stdout.
        kubectl proxy --address=127.0.0.1 --port=0 >"${tmp}/proxy.out" 2>&1 &
        proxy_pid=$!
        for _ in {1..10}; do
            port=$(sed -n 's/.*127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "${tmp}/proxy.out" | head -n 1)
            [ -n "${port}" ] && break
            sleep 1
        done
        if [ -z "${port}" ]; then
            echo "could not start 'kubectl proxy':"
            cat "${tmp}/proxy.out"
        else
            local proto="application/com.github.proto-openapi.spec.v2@v1.0+protobuf"
            local disc="application/json;g=apidiscovery.k8s.io;v=v2;as=APIGroupDiscoveryList,application/json;g=apidiscovery.k8s.io;v=v2beta1;as=APIGroupDiscoveryList,application/json"
            local req path accept code
            # Format: "<path>|<Accept header>"
            for req in \
                "/openapi/v2|${proto}" \
                "/openapi/v2|application/json" \
                "/openapi/v3|application/json" \
                "/api|${disc}" \
                "/apis|${disc}"; do
                path="${req%%|*}"
                accept="${req#*|}"
                code=$(curl -s -o "${tmp}/body" -w '%{http_code}' --max-time 30 \
                    -H "Accept: ${accept}" "http://127.0.0.1:${port}${path}")
                case "${code}" in
                    2*) echo "HTTP ${code} ${path} (${accept:0:60})" ;;
                    *)
                        echo "HTTP ${code} ${path} (${accept:0:60})  <-- FAILED"
                        head -c 300 "${tmp}/body" | tr -c '[:print:]\n' '.'
                        echo
                        ;;
                esac
            done
        fi

        echo "--- 4. Isolating the failing stage (re-running install as --dry-run=server)"
        local flags out rc
        for flags in "" "--disable-openapi-validation"; do
            out=$(timeout 180 bash -c "${install_cmd} --dry-run=server ${flags}" 2>&1)
            rc=$?
            if [ "${rc}" -eq 0 ]; then
                echo "dry-run=server ${flags:-(default)}: OK"
            else
                echo "dry-run=server ${flags:-(default)}: FAILED (rc=${rc})"
                echo "${out}" | grep -E '^Error' | head -n 3
            fi
        done
        echo "(OK only without --disable-openapi-validation => OpenAPI validation is the cause;"
        echo " FAILED in both => chart rendering or cluster access, not validation)"

        echo "--- 5. Control plane logs (filtered)"
        local unit pattern='openapi|503|unavailable|aggregat|discovery|invalid|error'
        for unit in k0scontroller k3s rke2-server snap.microk8s.daemon-kubelite kubelet; do
            if systemctl cat "${unit}" >/dev/null 2>&1; then
                echo "journal: ${unit} (last 5 minutes)"
                sudo -n journalctl -u "${unit}" --no-pager --since "-5min" 2>/dev/null \
                    | grep -i -E "${pattern}" | tail -n 40 | cut -c1-400
            fi
        done
        echo "kube-apiserver pod logs (kubeadm-style clusters):"
        kubectl -n kube-system logs -l component=kube-apiserver --tail=300 2>&1 \
            | grep -i -E "${pattern}" | tail -n 40 | cut -c1-400

        echo "--- 6. Cluster state"
        echo "pods that are not Running/Succeeded:"
        kubectl get pods -A --no-headers 2>&1 | grep -v -E 'Running|Completed' | head -n 20
        echo "recent warning events:"
        kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 \
            | tail -n 20 | cut -c1-300
    )
    echo "::endgroup::"
}

cmd_install() {
    # Default values
    local namespace="coco-system"
    local values_file=""
    local extra_args=""
    local wait_timeout="15m"
    local chart_dir="."
    
    # Parse arguments
    if [ $# -lt 1 ]; then
        echo "Usage: $0 install RELEASE_NAME [OPTIONS]"
        echo ""
        echo "Options:"
        echo "  --namespace NAME       Kubernetes namespace (default: coco-system)"
        echo "  --values-file PATH     Path to values file (optional)"
        echo "  --extra-args ARGS      Extra Helm install arguments (optional)"
        echo "  --wait-timeout TIME    Timeout for helm install --wait (default: 15m)"
        echo "  --chart-dir DIR        Chart directory (default: current directory)"
        exit 1
    fi
    
    local release_name="$1"
    shift
    
    while [ $# -gt 0 ]; do
        case "$1" in
            --namespace)
                namespace="$2"
                shift 2
                ;;
            --values-file)
                values_file="$2"
                shift 2
                ;;
            --extra-args)
                extra_args="$2"
                shift 2
                ;;
            --wait-timeout)
                wait_timeout="$2"
                shift 2
                ;;
            --chart-dir)
                chart_dir="$2"
                shift 2
                ;;
            *)
                echo "Unknown option: $1"
                exit 1
                ;;
        esac
    done
    
    cd "${chart_dir}"
    
    echo "🚀 Installing chart: ${release_name}"
    echo "   Namespace: ${namespace}"
    echo "   Extra args: ${extra_args}"
    if [ -n "${values_file}" ]; then
      echo "   Values file: ${values_file}"
    fi
    
    local install_cmd="helm install ${release_name} . \
      --namespace ${namespace} \
      --create-namespace \
      --debug"
    
    if [ -n "${values_file}" ]; then
      install_cmd="${install_cmd} -f ${values_file}"
    fi
    
    if [ -n "${extra_args}" ]; then
      install_cmd="${install_cmd} ${extra_args}"
    fi
    
    echo "Running: ${install_cmd}"
    
    if eval "${install_cmd}"; then
      echo "✅ Chart installed successfully"
      if [ -n "${GITHUB_OUTPUT:-}" ]; then
        echo "result=success" >> "${GITHUB_OUTPUT}"
      fi
    else
      echo "❌ Chart installation failed"
      diagnose_install_failure "${install_cmd}"
      if [ -n "${GITHUB_OUTPUT:-}" ]; then
        echo "result=failed" >> "${GITHUB_OUTPUT}"
      fi
      exit 1
    fi
}

# Execute command
case "${COMMAND}" in
    update-dependencies)
        cmd_update_dependencies "$@"
        ;;
    validate)
        cmd_validate "$@"
        ;;
    install)
        cmd_install "$@"
        ;;
    *)
        echo "Unknown command: ${COMMAND}"
        echo "Available commands: update-dependencies, validate, install"
        exit 1
        ;;
esac

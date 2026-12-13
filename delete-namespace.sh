#!/bin/bash
set -euo pipefail

# Löscht einen mit create-namespace.sh angelegten Namespace samt allem, was
# außerhalb des Namespace liegt und von kubectl delete namespace nicht erfasst wird:
#   - ValidatingAdmissionPolicyBindings des Namespace (Istio-Modus)
#   - AuthorizationPolicy am Egress-Gateway (Istio-Modus mit externer Domain)
#   - kubeconfig unter namespaces/<namespace>.kubeconfig
#   - ClusterRole closed-namespace-admin und die ValidatingAdmissionPolicies,
#     sofern kein anderer Namespace sie mehr nutzt
#
# Löscht nur Namespaces mit dem Label app.kubernetes.io/managed-by=create-closed-namespace.
# Namespaces, die mit einer älteren Version von create-namespace.sh angelegt wurden,
# bekommen das Label durch einen erneuten Lauf von create-namespace.sh.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

usage() {
    cat <<EOF
Nutzung: $0 [-y|--yes] <namespace>

Optionen:
  -y, --yes    Ohne Rückfrage löschen
  -h, --help   Diese Hilfe anzeigen
EOF
}

ASSUME_YES="false"
ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -y|--yes) ASSUME_YES="true" ;;
        -h|--help) usage; exit 0 ;;
        --) shift; ARGS+=("$@"); break ;;
        -*) echo "Fehler: Unbekannte Option '$1'" >&2; echo "" >&2; usage >&2; exit 1 ;;
        *) ARGS+=("$1") ;;
    esac
    shift
done

if [[ ${#ARGS[@]} -ne 1 ]]; then
    usage >&2
    exit 1
fi

NAMESPACE="${ARGS[0]}"
KUBECONFIG_OUT="$SCRIPT_DIR/namespaces/${NAMESPACE}.kubeconfig"

validate_namespace "$NAMESPACE"
require_kubectl

if kubectl get namespace "$NAMESPACE" &>/dev/null; then
    MANAGED=$(kubectl get namespace "$NAMESPACE" \
        -o jsonpath="{.metadata.labels['app\.kubernetes\.io/managed-by']}")
    if [[ "$MANAGED" != "$MANAGED_BY_VALUE" ]]; then
        die "Namespace '$NAMESPACE' trägt nicht das Label $MANAGED_BY_LABEL=$MANAGED_BY_VALUE, wird nicht gelöscht"
    fi
    if [[ "$ASSUME_YES" != "true" ]]; then
        read -r -p "Namespace '$NAMESPACE' im Context '$(kubectl config current-context)' samt Inhalt löschen? [y/N] " CONFIRM
        case "$CONFIRM" in
            y|Y|yes|Yes|j|J|ja|Ja) ;;
            *) echo "Abgebrochen."; exit 1 ;;
        esac
    fi
    echo "Lösche Namespace '$NAMESPACE' (wartet, bis er vollständig entfernt ist)..."
    kubectl delete namespace "$NAMESPACE" --wait=true
else
    echo "Namespace '$NAMESPACE' existiert nicht, räume nur übrige Ressourcen auf."
fi

# Ressourcentypen, die es im Cluster nicht gibt (kein Istio, K8s < 1.30), liefern
# einen Fehler, der hier egal ist.
echo "Entferne Ressourcen außerhalb des Namespace..."
kubectl delete validatingadmissionpolicybinding \
    "closed-namespace-istio-psa-guard-${NAMESPACE}" "closed-namespace-istio-exportto-${NAMESPACE}" \
    --ignore-not-found 2>/dev/null || true
kubectl delete authorizationpolicy "closed-ns-${NAMESPACE}" -n "$ISTIO_EGRESS_NAMESPACE" \
    --ignore-not-found 2>/dev/null || true
rm -f "$KUBECONFIG_OUT"

# Clusterweite Objekte nur löschen, wenn sie niemand mehr referenziert.
REMAINING_BINDINGS=$(kubectl get rolebindings -A \
    -o jsonpath='{range .items[?(@.roleRef.name=="closed-namespace-admin")]}{.metadata.namespace}{"\n"}{end}')
if [[ -z "$REMAINING_BINDINGS" ]]; then
    kubectl delete clusterrole closed-namespace-admin --ignore-not-found
fi
for policy in closed-namespace-istio-psa-guard closed-namespace-istio-exportto; do
    users=$(kubectl get validatingadmissionpolicybindings \
        -o jsonpath="{range .items[?(@.spec.policyName==\"$policy\")]}{.metadata.name}{\"\\n\"}{end}" 2>/dev/null || true)
    if [[ -z "$users" ]]; then
        kubectl delete validatingadmissionpolicy "$policy" --ignore-not-found 2>/dev/null || true
    fi
done

echo "Namespace '$NAMESPACE' und zugehörige Ressourcen gelöscht."

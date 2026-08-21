#!/bin/bash
set -uo pipefail

# Integrationstest für create-namespace.sh gegen einen LAUFENDEN Cluster.
# Prüft hier selbst nur den gemeinsamen, modusunabhängigen Teil (PSA,
# ResourceQuota/LimitRange, gemeinsame NetworkPolicies, RBAC/kubeconfig,
# Auto-Erkennung, Idempotenz, Validierung) und ruft für den Mesh/Ingress-
# spezifischen Teil die beiden Subtests auf:
#   - test-create-namespace-istio.sh   (Istio-Isolation + echte Pod-Konnektivität)
#   - test-create-namespace-traefik.sh (Traefik/NetworkPolicy-Isolation + echte
#                                        Pod-Konnektivität)
# Legt echte Test-Namespaces an (Prefix "cnstest-") und räumt sie am Ende
# wieder auf.
#
# NICHT abgedeckt (würde die laufende Cluster-Installation beeinträchtigen):
#   - "weder Istio noch Traefik gefunden" / "beide gefunden" Fehlerpfade
#   - kind-Bestätigungsabfrage (nur gegen einen echten kind-Cluster sinnvoll
#     testbar — siehe kubectl config current-context)
#
# Nutzung:
#   ./test-create-namespace.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck disable=SC2034 # genutzt in test-lib.sh (run_create)
CREATE="$ROOT_DIR/create-namespace.sh"
PREFIX="cnstest-common"
# shellcheck source=test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

TEST_NAMESPACES=()
cleanup() {
    echo ""
    echo "[common] Räume Test-Namespaces auf..."
    for ns in "${TEST_NAMESPACES[@]}"; do
        kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1
        rm -f "$ROOT_DIR/namespaces/${ns}.kubeconfig"
    done
}
trap cleanup EXIT

CURRENT_CONTEXT=$(kubectl config current-context)
echo "Ziel-Cluster: $CURRENT_CONTEXT"
echo "Node(s):"
kubectl get nodes

# ---------------------------------------------------------------------------
# Test 1: gemeinsamer Teil (PSA, ResourceQuota/LimitRange, gemeinsame
# NetworkPolicies, RBAC, kubeconfig) — Modus hier egal, --istio nur für
# deterministisches Setup gewählt
# ---------------------------------------------------------------------------
# --traefik gewählt (nicht --istio): PSA "restricted" bleibt hier unangetastet, weil
# kein istio-init-Initcontainer injiziert wird — siehe create-namespace-istio.sh
# dazu, warum --istio dieselbe Assertion mit "privileged" beantworten würde.
section "Test 1: Gemeinsamer Teil (PSA, ResourceQuota/LimitRange, RBAC, kubeconfig)"
NS1="${PREFIX}-1"
TEST_NAMESPACES+=("$NS1")
if run_create "create-namespace.sh --traefik --yes $NS1" --traefik --yes "$NS1"; then
    assert_eq "Namespace hat PSA enforce=restricted" "restricted" \
        "$(kubectl get namespace "$NS1" -o jsonpath="{.metadata.labels['pod-security\.kubernetes\.io/enforce']}")"
    assert_get "ResourceQuota existiert" resourcequota "${NS1}-quota" -n "$NS1"
    assert_eq "ResourceQuota begrenzt requests.ephemeral-storage" "4Gi" \
        "$(kubectl get resourcequota "${NS1}-quota" -n "$NS1" -o jsonpath='{.spec.hard.requests\.ephemeral-storage}')"
    assert_eq "ResourceQuota begrenzt limits.ephemeral-storage" "8Gi" \
        "$(kubectl get resourcequota "${NS1}-quota" -n "$NS1" -o jsonpath='{.spec.hard.limits\.ephemeral-storage}')"
    assert_get "LimitRange existiert" limitrange "${NS1}-limits" -n "$NS1"
    assert_get "NetworkPolicy default-deny-all existiert" networkpolicy default-deny-all -n "$NS1"
    assert_get "NetworkPolicy allow-intra-namespace existiert" networkpolicy allow-intra-namespace -n "$NS1"
    assert_get "NetworkPolicy allow-dns-egress existiert" networkpolicy allow-dns-egress -n "$NS1"
    assert_get "NetworkPolicy allow-registry-egress existiert" networkpolicy allow-registry-egress -n "$NS1"
    assert_get "ServiceAccount ${NS1}-admin existiert" serviceaccount "${NS1}-admin" -n "$NS1"
    assert_get "RoleBinding ${NS1}-admin-binding existiert" rolebinding "${NS1}-admin-binding" -n "$NS1"
    assert_eq "default-ServiceAccount hat automount=false" "false" \
        "$(kubectl get serviceaccount default -n "$NS1" -o jsonpath='{.automountServiceAccountToken}')"
    assert_eq "eigener SA hat automount=false" "false" \
        "$(kubectl get serviceaccount "${NS1}-admin" -n "$NS1" -o jsonpath='{.automountServiceAccountToken}')"

    KCFG="$ROOT_DIR/namespaces/${NS1}.kubeconfig"
    if [[ -f "$KCFG" ]]; then
        pass "kubeconfig-Datei namespaces/${NS1}.kubeconfig wurde geschrieben"
        PERM=$(stat -c '%a' "$KCFG")
        assert_eq "kubeconfig-Datei hat Berechtigung 600" "600" "$PERM"
        assert_kubeconfig_ok "SA darf Pods im eigenen Namespace lesen" "$KCFG" get pods -n "$NS1"
        assert_kubeconfig_denied "SA darf NICHT auf Namespace 'default' zugreifen" "$KCFG" get pods -n default
        # "kubectl auth can-i get namespaces" (ohne --all-namespaces) liefert für
        # clusterweite Resources ein irreführendes "yes", siehe Warnung von kubectl
        # ("resource 'namespaces' is not namespace scoped") — der echte Request ist
        # der verlässliche Test, nicht das SelfSubjectAccessReview-Shortcut.
        assert_kubeconfig_denied "SA darf NICHT clusterweit Namespaces auflisten (echter Request)" "$KCFG" get namespaces
        # RBAC-Scoping (closed-namespace-admin statt eingebauter "admin"-ClusterRole,
        # siehe create-namespace.sh): Workload-Rechte bleiben, isolationsrelevante
        # Ressourcen sind nur noch lesbar, keine RBAC-Selbstbedienung.
        assert_kubeconfig_ok "SA darf weiterhin Pods anlegen (Workload-Rechte erhalten)" "$KCFG" auth can-i create pods -n "$NS1"
        assert_kubeconfig_ok "SA darf NetworkPolicies weiterhin LESEN" "$KCFG" auth can-i get networkpolicies -n "$NS1"
        assert_kubeconfig_denied "SA darf NetworkPolicies NICHT löschen (kann eigene Isolation nicht aufheben)" "$KCFG" auth can-i delete networkpolicies -n "$NS1"
        assert_kubeconfig_denied "SA darf ResourceQuota NICHT ändern" "$KCFG" auth can-i update resourcequotas -n "$NS1"
        assert_kubeconfig_denied "SA darf KEINE RoleBindings anlegen (keine RBAC-Selbstbedienung)" "$KCFG" auth can-i create rolebindings -n "$NS1"
        assert_kubeconfig_denied "SA darf KEINE Roles anlegen (keine RBAC-Selbstbedienung)" "$KCFG" auth can-i create roles -n "$NS1"
    else
        fail "kubeconfig-Datei namespaces/${NS1}.kubeconfig wurde geschrieben"
    fi

    # -----------------------------------------------------------------------
    # Test 1b: Echte Pod-Konnektivität — Egress zum Kubernetes-API-Server
    # -----------------------------------------------------------------------
    # Für default-deny-all + die gemeinsamen Egress-Ausnahmen (Intra-Namespace,
    # DNS nach kube-system, Registry) gibt es KEINE Regel, die Egress zum
    # API-Server erlaubt — weder hier noch in create-namespace-istio.sh/
    # -traefik.sh. Workloads, die selbst kubectl/client-go gegen die
    # Kubernetes-API sprechen (z.B. Operatoren, CI-Runner), werden von der
    # default-deny-all also stillschweigend geblockt, sofern die CNI
    # NetworkPolicy durchsetzt (k3s: ja, kind: nein — siehe oben). Gegen einen
    # echten k3s-Cluster verifiziert: in einem Namespace OHNE die
    # default-deny-Policy antwortet der API-Server mit HTTP 401 (erreichbar,
    # nur unauthentifiziert); im geschlossenen Namespace bricht die
    # TCP-Verbindung sofort mit "Could not connect to server" ab.
    if [[ "$CURRENT_CONTEXT" == kind-* ]]; then
        echo "Hinweis: Cluster ist kind — NetworkPolicy wird nicht durchgesetzt, der"
        echo "         folgende Konnektivitätstest ist hier NICHT aussagekräftig."
    fi
    section "Test 1b: Egress zum Kubernetes-API-Server (kein Pfad vorgesehen)"
    if deploy_test_pod "$NS1"; then
        pass "Test-Pod in $NS1 ist Ready"
        assert_curl_blocked "curl https://kubernetes.default.svc aus Pod muss blockiert werden (kein Egress-Pfad zum API-Server vorgesehen)" \
            "$NS1" "https://kubernetes.default.svc/healthz" -k
    else
        fail "Test-Pod in $NS1 wurde nicht Ready [kubectl describe pod/curltest -n $NS1 für Details]"
    fi
fi

# ---------------------------------------------------------------------------
# Test 2: Auto-Erkennung (kein --istio/--traefik)
# ---------------------------------------------------------------------------
section "Test 2: Auto-Erkennung"
NS2="${PREFIX}-auto"
TEST_NAMESPACES+=("$NS2")
ISTIO_PRESENT="false"
TRAEFIK_PRESENT="false"
kubectl get deployment istiod -n istio-system &>/dev/null && ISTIO_PRESENT="true"
kubectl get deployment traefik -n traefik &>/dev/null && TRAEFIK_PRESENT="true"

if [[ "$ISTIO_PRESENT" == "true" && "$TRAEFIK_PRESENT" == "false" ]]; then
    if run_create "create-namespace.sh --yes $NS2 (Auto-Modus)" --yes "$NS2"; then
        assert_get "PeerAuthentication existiert -> Auto-Modus hat 'istio' gewählt" peerauthentication default -n "$NS2"
    fi
elif [[ "$TRAEFIK_PRESENT" == "true" && "$ISTIO_PRESENT" == "false" ]]; then
    if run_create "create-namespace.sh --yes $NS2 (Auto-Modus)" --yes "$NS2"; then
        assert_not_get "PeerAuthentication existiert NICHT -> Auto-Modus hat 'traefik' gewählt" peerauthentication default -n "$NS2"
    fi
else
    echo "Übersprungen: Auto-Erkennung nur eindeutig testbar, wenn genau eines von"
    echo "  istiod/traefik installiert ist (istio=$ISTIO_PRESENT, traefik=$TRAEFIK_PRESENT)."
fi

# ---------------------------------------------------------------------------
# Test 3: Idempotenz — zweiter Lauf gegen denselben Namespace
# ---------------------------------------------------------------------------
section "Test 3: Idempotenz (zweiter Lauf gegen $NS1)"
run_create "create-namespace.sh erneut gegen $NS1 (Idempotenz)" --traefik --yes "$NS1"

# ---------------------------------------------------------------------------
# Test 4: Validierung — ungültiger Namespace-Name muss abgelehnt werden
# ---------------------------------------------------------------------------
section "Test 4: Validierung ungültiger Namespace-Name"
run_create_expect_failure "create-namespace.sh lehnt 'Invalid_NS' ab" --istio --yes "Invalid_NS"

# ---------------------------------------------------------------------------
# Subtests: Istio + Traefik (jeweils eigener Prozess, eigene Namespaces,
# eigenes Aufräumen)
# ---------------------------------------------------------------------------
section "Subtest: Istio"
if "$SCRIPT_DIR/test-create-namespace-istio.sh"; then
    pass "Istio-Subtest (test-create-namespace-istio.sh)"
else
    fail "Istio-Subtest (test-create-namespace-istio.sh) — Details siehe Ausgabe oben"
fi

section "Subtest: Traefik"
if "$SCRIPT_DIR/test-create-namespace-traefik.sh"; then
    pass "Traefik-Subtest (test-create-namespace-traefik.sh)"
else
    fail "Traefik-Subtest (test-create-namespace-traefik.sh) — Details siehe Ausgabe oben"
fi

print_summary
exit $?

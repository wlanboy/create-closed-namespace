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
        cleanup_test_namespace "$ns"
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
    assert_eq "Namespace hat Label managed-by=create-closed-namespace" "create-closed-namespace" \
        "$(kubectl get namespace "$NS1" -o jsonpath="{.metadata.labels['app\.kubernetes\.io/managed-by']}")"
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
        # CVE-2021-25740: eigene Endpoints könnten auf Pods in fremden Namespaces zeigen.
        assert_kubeconfig_ok "SA darf Endpoints LESEN" "$KCFG" auth can-i get endpoints -n "$NS1"
        assert_kubeconfig_denied "SA darf Endpoints NICHT anlegen (CVE-2021-25740)" "$KCFG" auth can-i create endpoints -n "$NS1"
        assert_kubeconfig_denied "SA darf EndpointSlices NICHT anlegen (CVE-2021-25740)" "$KCFG" auth can-i create endpointslices.discovery.k8s.io -n "$NS1"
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
    # NetworkPolicy durchsetzt (k3s und kind ab v0.24: ja). Gegen einen
    # echten k3s-Cluster verifiziert: in einem Namespace OHNE die
    # default-deny-Policy antwortet der API-Server mit HTTP 401 (erreichbar,
    # nur unauthentifiziert); im geschlossenen Namespace bricht die
    # TCP-Verbindung sofort mit "Could not connect to server" ab.
    netpol_enforced_or_warn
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
run_create_expect_failure "create-namespace.sh lehnt Domain mit Sonderzeichen ab (YAML-Injection)" \
    --traefik --yes "${PREFIX}-x" 'evil.com"'
run_create_expect_failure "create-namespace.sh lehnt IP-Adresse als Domain ab" --traefik --yes "${PREFIX}-x" 1.2.3.4
run_create_expect_failure "create-namespace.sh lehnt unbekannte Option '--expose' ab" --expose --yes "${PREFIX}-x"
if grep -q "Unbekannte Option '--expose'" /tmp/cnstest-out.log; then
    pass "Fehlermeldung nennt die unbekannte Option"
else
    fail "Fehlermeldung nennt die unbekannte Option [siehe /tmp/cnstest-out.log]"
fi
if "$CREATE" --help >/tmp/cnstest-out.log 2>&1 && grep -q -- '--rotate-token' /tmp/cnstest-out.log; then
    pass "--help beendet mit 0 und zeigt die Optionen"
else
    fail "--help beendet mit 0 und zeigt die Optionen"
fi
if QUOTA_LIMITS_CPU='4; rm' "$CREATE" --traefik --yes "${PREFIX}-x" >/tmp/cnstest-out.log 2>&1; then
    fail "ungültiger Quota-Wert aus Umgebungsvariable wird abgelehnt"
else
    pass "ungültiger Quota-Wert aus Umgebungsvariable wird abgelehnt"
fi
assert_not_get "Kein Namespace bei abgelehnten Aufrufen angelegt" namespace "${PREFIX}-x"

# ---------------------------------------------------------------------------
# Test 5: Einstellungen per Umgebungsvariable
# ---------------------------------------------------------------------------
section "Test 5: Quota per Umgebungsvariable"
NS5="${PREFIX}-env"
TEST_NAMESPACES+=("$NS5")
if QUOTA_PODS=7 QUOTA_LIMITS_CPU=8 run_create "QUOTA_PODS=7 QUOTA_LIMITS_CPU=8 create-namespace.sh --traefik $NS5" \
    --traefik --yes "$NS5"; then
    assert_eq "ResourceQuota pods=7" "7" \
        "$(kubectl get resourcequota "${NS5}-quota" -n "$NS5" -o jsonpath='{.spec.hard.pods}')"
    assert_eq "ResourceQuota limits.cpu=8" "8" \
        "$(kubectl get resourcequota "${NS5}-quota" -n "$NS5" -o jsonpath='{.spec.hard.limits\.cpu}')"
fi

# ---------------------------------------------------------------------------
# Test 6: --rotate-token macht alte Tokens ungültig
# ---------------------------------------------------------------------------
section "Test 6: Token-Rotation (--rotate-token)"
KCFG1="$ROOT_DIR/namespaces/${NS1}.kubeconfig"
OLD_KCFG=$(mktemp /tmp/cnstest-old-XXXXXX.kubeconfig)
cp "$KCFG1" "$OLD_KCFG"
run_create "create-namespace.sh erneut ohne --rotate-token" --traefik --yes "$NS1"
assert_kubeconfig_ok "altes Token bleibt ohne --rotate-token gültig" "$OLD_KCFG" get pods -n "$NS1"
if run_create "create-namespace.sh --rotate-token $NS1" --traefik --rotate-token --yes "$NS1"; then
    # Der API-Server cached erfolgreiche Token-Prüfungen etwa 10 s (gemessen auf
    # kind v0.33), so lange bleibt das alte Token noch gültig.
    for _ in $(seq 1 10); do
        KUBECONFIG="$OLD_KCFG" kubectl get pods -n "$NS1" &>/dev/null || break
        sleep 2
    done
    assert_kubeconfig_denied "altes Token ist nach --rotate-token ungültig (nach max. 20 s)" "$OLD_KCFG" get pods -n "$NS1"
    assert_kubeconfig_ok "neue kubeconfig funktioniert nach --rotate-token" "$KCFG1" get pods -n "$NS1"
fi
rm -f "$OLD_KCFG"

# ---------------------------------------------------------------------------
# Test 7: kubeconfig mit CA als Dateipfad (certificate-authority: statt -data)
# ---------------------------------------------------------------------------
section "Test 7: Quell-kubeconfig mit CA-Datei statt eingebetteter CA"
NS7="${PREFIX}-cafile"
TEST_NAMESPACES+=("$NS7")
CA_TMP_DIR=$(mktemp -d /tmp/cnstest-ca-XXXXXX)
kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
    | base64 -d > "$CA_TMP_DIR/ca.crt"
kubectl config view --minify --raw > "$CA_TMP_DIR/config"
CA_CLUSTER=$(kubectl config view --minify -o jsonpath='{.clusters[0].name}')
KUBECONFIG="$CA_TMP_DIR/config" kubectl config set-cluster "$CA_CLUSTER" \
    --certificate-authority="$CA_TMP_DIR/ca.crt" >/dev/null
KUBECONFIG="$CA_TMP_DIR/config" kubectl config unset "clusters.${CA_CLUSTER}.certificate-authority-data" >/dev/null
if KUBECONFIG="$CA_TMP_DIR/config" run_create "create-namespace.sh mit CA-Datei in der Quell-kubeconfig" \
    --traefik --yes "$NS7"; then
    assert_kubeconfig_ok "erzeugte kubeconfig funktioniert (CA eingebettet)" \
        "$ROOT_DIR/namespaces/${NS7}.kubeconfig" get pods -n "$NS7"
fi
rm -rf "$CA_TMP_DIR"

# ---------------------------------------------------------------------------
# Test 8: delete-namespace.sh
# ---------------------------------------------------------------------------
section "Test 8: delete-namespace.sh"
DELETE="$ROOT_DIR/delete-namespace.sh"
FOREIGN_NS="${PREFIX}-foreign"
TEST_NAMESPACES+=("$FOREIGN_NS")
kubectl create namespace "$FOREIGN_NS" >/dev/null
if "$DELETE" --yes "$FOREIGN_NS" >/tmp/cnstest-out.log 2>&1; then
    fail "delete-namespace.sh verweigert Namespace ohne managed-by-Label"
else
    pass "delete-namespace.sh verweigert Namespace ohne managed-by-Label"
fi
assert_get "fremder Namespace existiert weiterhin" namespace "$FOREIGN_NS"
if "$DELETE" --yes "$NS5" >/tmp/cnstest-out.log 2>&1; then
    pass "delete-namespace.sh --yes $NS5"
    assert_not_get "Namespace $NS5 ist gelöscht" namespace "$NS5"
    if [[ -e "$ROOT_DIR/namespaces/${NS5}.kubeconfig" ]]; then
        fail "kubeconfig von $NS5 ist gelöscht"
    else
        pass "kubeconfig von $NS5 ist gelöscht"
    fi
    assert_get "ClusterRole closed-namespace-admin bleibt (andere Namespaces nutzen sie)" clusterrole closed-namespace-admin
else
    fail "delete-namespace.sh --yes $NS5 [siehe /tmp/cnstest-out.log]"
    tail -20 /tmp/cnstest-out.log | sed 's/^/       /'
fi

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

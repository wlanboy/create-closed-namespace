#!/bin/bash
set -uo pipefail

# Traefik-Subtest für create-namespace.sh — kann eigenständig laufen oder von
# test-create-namespace.sh aufgerufen werden. Legt echte Test-Namespaces an
# (Prefix "cnstest-traefik-") und räumt sie am Ende wieder auf.
#
# Läuft auch, wenn Traefik selbst NICHT im Cluster installiert ist — getestet
# wird die reine Ressourcenerzeugung von create-namespace-traefik.sh
# (--traefik erzwungen), nicht eine echte Traefik-Anbindung.
#
# Deckt ab:
#   - --traefik ohne expose-ingress/externe Domain: kein istio-injection-Label,
#     keine Istio-CRDs, gemeinsame NetworkPolicies trotzdem vorhanden
#   - --traefik --expose-ingress mit externer Domain: NetworkPolicy
#     allow-ingress-traefik, IP-basierte allow-external-domain-egress
#   - echte Pod-Konnektivität: curl auf die erlaubte Domain (github.com) muss
#     klappen, curl auf eine NICHT erlaubte Domain (example.org) muss blockiert
#     werden — NUR aussagekräftig, wenn NetworkPolicy von der CNI durchgesetzt
#     wird (k3s und kind ab v0.24: ja, kind vor v0.24: nein)
#
# Nutzung:
#   ./test-create-namespace-traefik.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck disable=SC2034 # genutzt in test-lib.sh (run_create)
CREATE="$ROOT_DIR/create-namespace.sh"
PREFIX="cnstest-traefik"
# shellcheck source=test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

TEST_NAMESPACES=()
cleanup() {
    echo ""
    echo "[traefik-subtest] Räume Test-Namespaces auf..."
    for ns in "${TEST_NAMESPACES[@]}"; do
        cleanup_test_namespace "$ns"
    done
}
trap cleanup EXIT

echo "=== Traefik-Subtest (Ziel-Cluster: $(kubectl config current-context)) ==="
netpol_enforced_or_warn
if ! kubectl get deployment traefik -n "${TRAEFIK_NAMESPACE:-traefik}" &>/dev/null; then
    echo "Hinweis: traefik-Deployment (Namespace traefik) nicht gefunden — Traefik ist"
    echo "         nicht installiert. Getestet wird trotzdem die reine"
    echo "         Ressourcenerzeugung (--traefik erzwungen)."
fi

# ---------------------------------------------------------------------------
# Test 1: --traefik, ohne expose-ingress, ohne externe Domain
# ---------------------------------------------------------------------------
section "Test 1: --traefik (ohne expose-ingress, ohne externe Domain)"
NS1="${PREFIX}-1"
TEST_NAMESPACES+=("$NS1")
if run_create "create-namespace.sh --traefik --yes $NS1" --traefik --yes "$NS1"; then
    ISTIO_LABEL=$(kubectl get namespace "$NS1" -o jsonpath="{.metadata.labels['istio-injection']}")
    assert_eq "Namespace hat KEIN istio-injection-Label" "" "$ISTIO_LABEL"
    assert_eq "Namespace behält PSA enforce=restricted (kein istio-init, keine Herabstufung nötig)" "restricted" \
        "$(kubectl get namespace "$NS1" -o jsonpath="{.metadata.labels['pod-security\.kubernetes\.io/enforce']}")"
    assert_not_get "PeerAuthentication existiert NICHT" peerauthentication default -n "$NS1"
    assert_not_get "AuthorizationPolicy existiert NICHT" authorizationpolicy allow-same-namespace-only -n "$NS1"
    assert_not_get "Sidecar existiert NICHT" sidecar default -n "$NS1"
    assert_not_get "NetworkPolicy allow-ingress-traefik existiert NICHT (kein expose-ingress)" networkpolicy allow-ingress-traefik -n "$NS1"
    assert_get "Gemeinsame NetworkPolicy default-deny-all existiert trotzdem" networkpolicy default-deny-all -n "$NS1"
    assert_get "Gemeinsame NetworkPolicy allow-dns-egress existiert trotzdem" networkpolicy allow-dns-egress -n "$NS1"
fi

# ---------------------------------------------------------------------------
# Test 2: --traefik --expose-ingress + externe Domain (github.com) + echte
# Pod-Konnektivität (positiv: github.com, negativ: example.org)
# ---------------------------------------------------------------------------
section "Test 2: --traefik --expose-ingress mit externer Domain (github.com)"
NS2="${PREFIX}-2"
TEST_NAMESPACES+=("$NS2")
if run_create "create-namespace.sh --traefik --expose-ingress --yes $NS2 github.com" \
    --traefik --expose-ingress --yes "$NS2" github.com; then
    assert_get "NetworkPolicy allow-ingress-traefik existiert (expose-ingress)" networkpolicy allow-ingress-traefik -n "$NS2"
    assert_get "NetworkPolicy allow-external-domain-egress existiert" networkpolicy allow-external-domain-egress -n "$NS2"
    CIDR_COUNT=$(kubectl get networkpolicy allow-external-domain-egress -n "$NS2" \
        -o jsonpath='{.spec.egress[0].to[*].ipBlock.cidr}' | wc -w)
    if [[ "$CIDR_COUNT" -ge 1 ]]; then
        pass "Egress-Policy enthält mindestens ein aufgelöstes ipBlock-CIDR"
    else
        fail "Egress-Policy enthält mindestens ein aufgelöstes ipBlock-CIDR [0 gefunden]"
    fi

    section "Test 2b: Echte Pod-Konnektivität aus $NS2"
    if deploy_test_pod "$NS2"; then
        pass "Test-Pod in $NS2 ist Ready"
        assert_curl_ok "curl https://github.com aus Pod (erlaubte Domain, ipBlock) muss klappen" \
            "$NS2" "https://github.com."
        assert_curl_blocked "curl https://example.org aus Pod (NICHT erlaubte Domain) muss blockiert werden" \
            "$NS2" "https://example.org."
    else
        fail "Test-Pod in $NS2 wurde nicht Ready [kubectl describe pod/curltest -n $NS2 für Details]"
    fi
fi

# ---------------------------------------------------------------------------
# Test 3: Wechsel von --istio zu --traefik räumt die Istio-Reste auf
# ---------------------------------------------------------------------------
if kubectl get deployment istiod -n istio-system &>/dev/null; then
    section "Test 3: Wechsel von --istio zu --traefik"
    NS3="${PREFIX}-switch"
    TEST_NAMESPACES+=("$NS3")
    if run_create "create-namespace.sh --istio --yes $NS3 github.com" --istio --yes "$NS3" github.com \
        && run_create "create-namespace.sh --traefik --yes $NS3" --traefik --yes "$NS3"; then
        assert_eq "PSA enforce ist wieder restricted" "restricted" \
            "$(kubectl get namespace "$NS3" -o jsonpath="{.metadata.labels['pod-security\.kubernetes\.io/enforce']}")"
        assert_eq "istio-injection-Label ist entfernt" "" \
            "$(kubectl get namespace "$NS3" -o jsonpath="{.metadata.labels['istio-injection']}")"
        assert_not_get "VAP-Binding psa-guard ist entfernt" \
            validatingadmissionpolicybinding "closed-namespace-istio-psa-guard-$NS3"
        assert_not_get "VAP-Binding exportto ist entfernt" \
            validatingadmissionpolicybinding "closed-namespace-istio-exportto-$NS3"
        assert_not_get "ServiceEntry ist entfernt" serviceentry allow-external-domain -n "$NS3"
        assert_not_get "AuthorizationPolicy am Egress-Gateway ist entfernt" \
            authorizationpolicy "closed-ns-$NS3" -n "${ISTIO_EGRESS_NAMESPACE}"
        assert_not_get "NetworkPolicy allow-egress-gateway ist entfernt" networkpolicy allow-egress-gateway -n "$NS3"
    fi
fi

print_summary
exit $?

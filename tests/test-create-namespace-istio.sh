#!/bin/bash
set -uo pipefail

# Istio-Subtest für create-namespace.sh — kann eigenständig laufen oder von
# test-create-namespace.sh aufgerufen werden. Legt echte Test-Namespaces an
# (Prefix "cnstest-istio-") und räumt sie am Ende wieder auf.
#
# Deckt ab:
#   - --istio ohne expose-ingress/externe Domain: PeerAuthentication, Sidecar
#     REGISTRY_ONLY, AuthorizationPolicy nur eigener Namespace, kein ServiceEntry
#   - --istio --expose-ingress mit externer Domain: AuthorizationPolicy inkl.
#     istio-ingress, NetworkPolicy allow-ingressgateway, ServiceEntry
#   - echte Pod-Konnektivität: curl auf die erlaubte Domain (github.com) muss
#     klappen, curl auf eine NICHT erlaubte Domain (example.org) muss blockiert
#     werden (REGISTRY_ONLY ohne passendes ServiceEntry)
#
# Übersprungen, falls kein istiod in istio-system läuft.
#
# Nutzung:
#   ./test-create-namespace-istio.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck disable=SC2034 # genutzt in test-lib.sh (run_create)
CREATE="$ROOT_DIR/create-namespace.sh"
PREFIX="cnstest-istio"
# shellcheck source=test-lib.sh
source "$SCRIPT_DIR/test-lib.sh"

TEST_NAMESPACES=()
cleanup() {
    echo ""
    echo "[istio-subtest] Räume Test-Namespaces auf..."
    for ns in "${TEST_NAMESPACES[@]}"; do
        kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1
        kubectl delete validatingadmissionpolicybinding "closed-namespace-istio-psa-guard-${ns}" --ignore-not-found >/dev/null 2>&1
        rm -f "$ROOT_DIR/namespaces/${ns}.kubeconfig"
    done
}
trap cleanup EXIT

echo "=== Istio-Subtest (Ziel-Cluster: $(kubectl config current-context)) ==="

if ! kubectl get deployment istiod -n istio-system &>/dev/null; then
    echo "Übersprungen: istiod (Namespace istio-system) nicht gefunden — Istio ist nicht installiert."
    exit 0
fi

# ---------------------------------------------------------------------------
# Test 1: --istio, ohne expose-ingress, ohne externe Domain
# ---------------------------------------------------------------------------
section "Test 1: --istio (ohne expose-ingress, ohne externe Domain)"
NS1="${PREFIX}-1"
TEST_NAMESPACES+=("$NS1")
if run_create "create-namespace.sh --istio --yes $NS1" --istio --yes "$NS1"; then
    assert_eq "Namespace hat istio-injection=enabled" "enabled" \
        "$(kubectl get namespace "$NS1" -o jsonpath="{.metadata.labels['istio-injection']}")"
    assert_eq "Namespace hat PSA enforce=privileged (istio-init braucht NET_ADMIN/NET_RAW)" "privileged" \
        "$(kubectl get namespace "$NS1" -o jsonpath="{.metadata.labels['pod-security\.kubernetes\.io/enforce']}")"
    assert_get "NetworkPolicy allow-istio-controlplane-egress existiert" networkpolicy allow-istio-controlplane-egress -n "$NS1"
    assert_not_get "NetworkPolicy allow-ingressgateway existiert NICHT (kein expose-ingress)" networkpolicy allow-ingressgateway -n "$NS1"
    assert_get "PeerAuthentication default existiert" peerauthentication default -n "$NS1"
    assert_eq "PeerAuthentication mode=STRICT" "STRICT" \
        "$(kubectl get peerauthentication default -n "$NS1" -o jsonpath='{.spec.mtls.mode}')"
    assert_get "AuthorizationPolicy allow-same-namespace-only existiert" authorizationpolicy allow-same-namespace-only -n "$NS1"
    AUTHZ_COUNT=$(kubectl get authorizationpolicy allow-same-namespace-only -n "$NS1" \
        -o jsonpath='{.spec.rules[0].from[0].source.namespaces}' | tr ',' '\n' | grep -c .)
    assert_eq "AuthorizationPolicy erlaubt nur 1 Namespace (kein expose-ingress)" "1" "$AUTHZ_COUNT"
    assert_get "Sidecar default existiert" sidecar default -n "$NS1"
    assert_eq "Sidecar outboundTrafficPolicy=REGISTRY_ONLY" "REGISTRY_ONLY" \
        "$(kubectl get sidecar default -n "$NS1" -o jsonpath='{.spec.outboundTrafficPolicy.mode}')"
    assert_not_get "ServiceEntry existiert NICHT (keine externe Domain)" serviceentry allow-external-domain -n "$NS1"

    # PSA-Kompensationskontrolle (siehe create-namespace-istio.sh): PSA ist in diesem
    # Namespace auf "privileged" herabgestuft, die ValidatingAdmissionPolicy soll
    # trotzdem hostNetwork-Pods blocken. Übersprungen, falls der Cluster
    # ValidatingAdmissionPolicy nicht unterstützt (K8s < 1.30).
    if kubectl get validatingadmissionpolicy closed-namespace-istio-psa-guard &>/dev/null; then
        section "Test 1b: PSA-Kompensationskontrolle (ValidatingAdmissionPolicy)"
        if kubectl apply -n "$NS1" -f - >/dev/null 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: hostnet-probe
spec:
  hostNetwork: true
  containers:
  - name: probe
    image: curlimages/curl:latest
    command: ["sleep", "60"]
EOF
        then
            fail "hostNetwork-Pod wird von ValidatingAdmissionPolicy abgelehnt [wurde unerwartet angenommen]"
            kubectl delete pod hostnet-probe -n "$NS1" --ignore-not-found >/dev/null 2>&1
        else
            pass "hostNetwork-Pod wird von ValidatingAdmissionPolicy abgelehnt"
        fi

        # Weitere Umgehungsversuche per Server-Dry-Run (nichts wird angelegt).
        # Format je Fall: <Erwartung>|<Beschreibung>|<Pod-spec als YAML-Flow-Mapping>
        VAP_MAIN='{name: main, image: "curlimages/curl:latest", command: ["sleep", "60"]}'
        while IFS='|' read -r expect desc spec; do
            if kubectl apply --dry-run=server -n "$NS1" -f - >/dev/null 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: vap-probe
  annotations: {sidecar.istio.io/inject: "false"}
spec: $spec
EOF
            then result="allow"; else result="deny"; fi
            assert_eq "$desc" "$expect" "$result"
        done <<EOF
deny|privilegierter Init-Container wird abgelehnt|{initContainers: [{name: probe, image: "curlimages/curl:latest", securityContext: {privileged: true}}], containers: [$VAP_MAIN]}
deny|Container mit Capability SYS_ADMIN wird abgelehnt|{containers: [{name: main, image: "curlimages/curl:latest", securityContext: {capabilities: {add: [SYS_ADMIN]}}}]}
deny|selbst benannter 'istio-init' mit NET_ADMIN (ohne Istio-Injection) wird abgelehnt|{initContainers: [{name: istio-init, image: "curlimages/curl:latest", securityContext: {capabilities: {add: [NET_ADMIN]}}}], containers: [$VAP_MAIN]}
allow|Baseline-Capability NET_BIND_SERVICE bleibt erlaubt|{containers: [{name: main, image: "curlimages/curl:latest", securityContext: {capabilities: {add: [NET_BIND_SERVICE]}}}]}
EOF
    else
        echo "Übersprungen: ValidatingAdmissionPolicy wird von diesem Cluster nicht unterstützt."
    fi
fi

# ---------------------------------------------------------------------------
# Test 2: --istio --expose-ingress + externe Domain (github.com) + echte
# Pod-Konnektivität (positiv: github.com, negativ: example.org)
# ---------------------------------------------------------------------------
section "Test 2: --istio --expose-ingress mit externer Domain (github.com)"
NS2="${PREFIX}-2"
TEST_NAMESPACES+=("$NS2")
if run_create "create-namespace.sh --istio --expose-ingress --yes $NS2 github.com" \
    --istio --expose-ingress --yes "$NS2" github.com; then
    assert_get "NetworkPolicy allow-ingressgateway existiert (expose-ingress)" networkpolicy allow-ingressgateway -n "$NS2"
    AUTHZ_COUNT2=$(kubectl get authorizationpolicy allow-same-namespace-only -n "$NS2" \
        -o jsonpath='{.spec.rules[0].from[0].source.namespaces}' | tr ',' '\n' | grep -c .)
    assert_eq "AuthorizationPolicy erlaubt 2 Namespaces (eigener + istio-ingress)" "2" "$AUTHZ_COUNT2"
    assert_get "ServiceEntry allow-external-domain existiert" serviceentry allow-external-domain -n "$NS2"
    assert_eq "ServiceEntry Host = github.com" "github.com" \
        "$(kubectl get serviceentry allow-external-domain -n "$NS2" -o jsonpath='{.spec.hosts[0]}')"
    assert_get "NetworkPolicy allow-external-domain-egress existiert (nötig auf k3s, siehe create-namespace-istio.sh)" \
        networkpolicy allow-external-domain-egress -n "$NS2"
    CIDR_COUNT=$(kubectl get networkpolicy allow-external-domain-egress -n "$NS2" \
        -o jsonpath='{.spec.egress[0].to[*].ipBlock.cidr}' | wc -w)
    if [[ "$CIDR_COUNT" -ge 1 ]]; then
        pass "Egress-Policy enthält mindestens ein aufgelöstes ipBlock-CIDR"
    else
        fail "Egress-Policy enthält mindestens ein aufgelöstes ipBlock-CIDR [0 gefunden]"
    fi
    ZERO_CIDR_FOUND="false"
    for c in $(kubectl get networkpolicy allow-external-domain-egress -n "$NS2" \
        -o jsonpath='{.spec.egress[0].to[*].ipBlock.cidr}'); do
        [[ "$c" == "0.0.0.0/0" ]] && ZERO_CIDR_FOUND="true"
    done
    assert_eq "Egress-Policy ist NICHT mehr pauschal 0.0.0.0/0 (IP-Pinning statt Blanket-Allow)" "false" "$ZERO_CIDR_FOUND"

    section "Test 2b: Echte Pod-Konnektivität aus $NS2"
    if deploy_test_pod "$NS2"; then
        pass "Test-Pod in $NS2 ist Ready (inkl. Envoy-Sidecar)"
        assert_curl_ok "curl https://github.com aus Pod (erlaubte Domain, ServiceEntry) muss klappen" \
            "$NS2" "https://github.com."
        assert_curl_blocked "curl https://example.org aus Pod (NICHT erlaubte Domain, REGISTRY_ONLY) muss blockiert werden" \
            "$NS2" "https://example.org."
    else
        fail "Test-Pod in $NS2 wurde nicht Ready [kubectl describe pod/curltest -n $NS2 für Details]"
    fi
fi

print_summary
exit $?

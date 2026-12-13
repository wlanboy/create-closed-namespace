# shellcheck shell=bash
# Gemeinsame Helfer für test-create-namespace*.sh — wird gesourced, kein
# eigenständiges Skript (kein Shebang, kein "set -e": der aufrufende Test soll
# trotz einzelner fehlgeschlagener Assertions weiterlaufen und am Ende
# summieren).

PASS=0
FAIL=0
FAILED_TESTS=()

: "${ISTIO_EGRESS_NAMESPACE:=istio-egress}"

# Räumt einen Test-Namespace samt der Objekte außerhalb des Namespace auf (wie
# delete-namespace.sh, aber ohne auf das Löschen zu warten). $ROOT_DIR setzt das
# aufrufende Testskript.
cleanup_test_namespace() {
    local ns="$1"
    kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete validatingadmissionpolicybinding \
        "closed-namespace-istio-psa-guard-${ns}" "closed-namespace-istio-exportto-${ns}" \
        --ignore-not-found >/dev/null 2>&1
    kubectl delete authorizationpolicy "closed-ns-${ns}" -n "$ISTIO_EGRESS_NAMESPACE" \
        --ignore-not-found >/dev/null 2>&1
    rm -f "$ROOT_DIR/namespaces/${ns}.kubeconfig"
}

# True, wenn ein Istio-Egress-Gateway läuft (gleiche Erkennung wie
# create-namespace-istio.sh).
egress_gateway_present() {
    [[ -n "$(kubectl get service -n "$ISTIO_EGRESS_NAMESPACE" -l "istio=${ISTIO_EGRESS_SELECTOR:-egressgateway}" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)" ]]
}

pass() { echo "  OK   $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $1"; FAIL=$((FAIL + 1)); FAILED_TESTS+=("$1"); }
section() { echo ""; echo "=== $1 ==="; }

# kubectl get <args...> muss erfolgreich sein (Ressource existiert)
assert_get() {
    local desc="$1"; shift
    if kubectl get "$@" &>/dev/null; then
        pass "$desc"
    else
        fail "$desc [kubectl get $*]"
    fi
}

# kubectl get <args...> muss FEHLSCHLAGEN (Ressource darf nicht existieren)
assert_not_get() {
    local desc="$1"; shift
    if kubectl get "$@" &>/dev/null; then
        fail "$desc [kubectl get $* hat unerwartet Erfolg]"
    else
        pass "$desc"
    fi
}

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        pass "$desc"
    else
        fail "$desc [erwartet '$expected', erhalten '$actual']"
    fi
}

# KUBECONFIG=<kcfg> kubectl <args...> muss erfolgreich sein
assert_kubeconfig_ok() {
    local desc="$1" kcfg="$2"; shift 2
    if KUBECONFIG="$kcfg" kubectl "$@" &>/dev/null; then
        pass "$desc"
    else
        fail "$desc [KUBECONFIG=$kcfg kubectl $* fehlgeschlagen]"
    fi
}

# KUBECONFIG=<kcfg> kubectl <args...> muss FEHLSCHLAGEN (Forbidden)
assert_kubeconfig_denied() {
    local desc="$1" kcfg="$2"; shift 2
    if KUBECONFIG="$kcfg" kubectl "$@" &>/dev/null; then
        fail "$desc [KUBECONFIG=$kcfg kubectl $* hat unerwartet Erfolg]"
    else
        pass "$desc"
    fi
}

run_create() {
    local desc="$1"; shift
    if "$CREATE" "$@" >/tmp/cnstest-out.log 2>&1; then
        pass "$desc"
        return 0
    else
        fail "$desc [create-namespace.sh $* fehlgeschlagen, siehe /tmp/cnstest-out.log]"
        tail -20 /tmp/cnstest-out.log | sed 's/^/       /'
        return 1
    fi
}

run_create_expect_failure() {
    local desc="$1"; shift
    if "$CREATE" "$@" >/tmp/cnstest-out.log 2>&1; then
        fail "$desc [create-namespace.sh $* hätte fehlschlagen sollen]"
        return 1
    else
        pass "$desc"
        return 0
    fi
}

# Startet einen minimalen, PSA-"restricted"-konformen curl-Pod (Container-Name
# "curl") im Namespace und wartet, bis er Ready ist. curlimages/curl läuft
# bereits standardmäßig als non-root (UID 100).
deploy_test_pod() {
    local ns="$1"
    cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: curltest
  namespace: $ns
spec:
  containers:
  - name: curl
    image: curlimages/curl:latest
    command: ["sleep", "600"]
    securityContext:
      runAsNonRoot: true
      runAsUser: 100
      allowPrivilegeEscalation: false
      seccompProfile:
        type: RuntimeDefault
      capabilities:
        drop:
        - ALL
  restartPolicy: Never
EOF
    kubectl wait --for=condition=Ready pod/curltest -n "$ns" --timeout=180s &>/dev/null || return 1
    # kindnet setzt NetworkPolicy für einen neuen Pod erst einige Sekunden nach
    # dem Start durch (gemessen: direkt nach Ready war der API-Server noch
    # erreichbar, ab ca. 6 s blockiert). Ohne Wartezeit schlagen Negativtests
    # sporadisch fehl.
    sleep 10
}

# Erwartet, dass curl aus dem Test-Pod erfolgreich ist (Exit-Code 0). Weitere
# Argumente nach $url werden unverändert an curl durchgereicht (z.B. "-k" für
# Ziele mit clustereigenem/selbstsigniertem Zertifikat wie den API-Server).
#
# Externe Hostnamen in den Tests immer als FQDN mit abschließendem Punkt angeben
# (z.B. "https://github.com."): kind übernimmt die Search-Domains aus der
# resolv.conf des Hosts. Beantwortet der DNS-Server dort "<name>.<search-domain>"
# mit NOERROR statt NXDOMAIN, bricht der musl-Resolver im curl-Image die Suche ab
# und der eigentliche Name wird nie aufgelöst — unabhängig von den NetworkPolicies.
assert_curl_ok() {
    local desc="$1" ns="$2" url="$3"; shift 3
    if kubectl exec -n "$ns" curltest -c curl -- \
        curl -sS --max-time 10 --connect-timeout 5 -o /dev/null "$@" "$url" &>/dev/null; then
        pass "$desc"
    else
        fail "$desc [curl gegen $url aus Pod curltest/$ns fehlgeschlagen, sollte aber erlaubt sein]"
    fi
}

# Erwartet, dass curl aus dem Test-Pod BLOCKIERT wird (Exit-Code != 0). Weitere
# Argumente nach $url werden unverändert an curl durchgereicht (siehe
# assert_curl_ok) — wichtig, damit ein TLS-Zertifikatsfehler nicht fälschlich
# als "blockiert" durchgeht, obwohl die Verbindung network-seitig durchkam.
assert_curl_blocked() {
    local desc="$1" ns="$2" url="$3"; shift 3
    if kubectl exec -n "$ns" curltest -c curl -- \
        curl -sS --max-time 10 --connect-timeout 5 -o /dev/null "$@" "$url" &>/dev/null; then
        fail "$desc [curl gegen $url aus Pod curltest/$ns war erfolgreich, sollte aber blockiert sein]"
    else
        pass "$desc"
    fi
}

# Gibt einen Hinweis aus, falls der Cluster ein kind mit altem kindnet ohne
# NetworkPolicy-Unterstützung ist (vor kind v0.24 / kindnetd v20240813) — dann
# sind die Konnektivitätstests nicht aussagekräftig. Rückgabe 1 in diesem Fall.
netpol_enforced_or_warn() {
    local ctx image
    ctx=$(kubectl config current-context)
    [[ "$ctx" == kind-* ]] || return 0
    image=$(kubectl get daemonset kindnet -n kube-system \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
    if [[ "$image" =~ :v([0-9]{8})- ]] && [[ "${BASH_REMATCH[1]}" -ge 20240813 ]]; then
        return 0
    fi
    echo "Hinweis: kind-Cluster mit altem kindnet ('${image:-nicht gefunden}') —"
    echo "         NetworkPolicy wird nicht durchgesetzt, Konnektivitätstests sind"
    echo "         hier NICHT aussagekräftig."
    return 1
}

print_summary() {
    section "Zusammenfassung"
    echo "Bestanden: $PASS"
    echo "Fehlgeschlagen: $FAIL"
    if [[ "$FAIL" -gt 0 ]]; then
        echo ""
        echo "Fehlgeschlagene Tests:"
        for t in "${FAILED_TESTS[@]}"; do
            echo "  - $t"
        done
        return 1
    fi
    echo ""
    echo "Alle Tests bestanden."
    return 0
}

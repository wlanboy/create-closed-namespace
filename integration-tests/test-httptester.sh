#!/bin/bash
set -uo pipefail

# Erweiterter Integrationstest mit dem httptester (~/git/httptester, lokal
# gebautes Image, siehe Nutzung unten). Anders als die Tests unter tests/ laufen hier echte
# Anwendungs-Pods in den geschlossenen Namespaces; die Verbindungen werden über
# die Web-API des httptester ausgelöst (POST / mit Formularfeld "url", POST
# /resolve für DNS) und an der Antwort ausgewertet.
#
# Je Modus (traefik immer, istio nur wenn istiod läuft) wird ein Namespace mit
# --expose-ingress und erlaubter Domain github.com angelegt. Darin laufen zwei
# httptester: "app" (mit Service) und "client". Dazu kommt ein offener
# Namespace mit einem httptester "outside" als Gegenstelle.
#
# Geprüft wird:
#   - Intra-Namespace: client -> app                         erlaubt
#   - DNS aus dem geschlossenen Namespace                    erlaubt
#   - Egress auf die erlaubte Domain (github.com)            erlaubt
#   - Egress auf eine andere Domain (example.org)            blockiert
#   - Egress in einen anderen Namespace (outside)            blockiert
#   - Egress zum Kubernetes-API-Server                       blockiert
#   - Ingress aus einem anderen Namespace (outside -> app)   blockiert
#   - Ingress vom Ingress-Namespace (expose-ingress)         erlaubt, nach
#     erneutem Lauf ohne --expose-ingress                    blockiert
#   - traefik: PSA "restricted" lehnt einen root-Pod ab
#
# Ingress im istio-Modus läuft über den echten istio-ingressgateway (Gateway +
# VirtualService, kubectl port-forward auf einen freien lokalen Port). Im
# traefik-Modus wird der Ingress-Controller durch einen httptester im Namespace
# "traefik" ersetzt, sofern dieser Namespace noch nicht existiert.
#
# Externe Hostnamen werden als FQDN mit abschließendem Punkt angefragt, siehe
# Kommentar bei assert_curl_ok in tests/test-lib.sh.
#
# Nutzung (Image vorher bauen und in den Cluster laden, Beispiel kind):
#   docker build -t http-tester:local ~/git/httptester
#   kind load docker-image http-tester:local --name <cluster>
#   ./integration-tests/test-httptester.sh
#
# Anderes Image: HTTPTESTER_IMAGE=<image> ./integration-tests/test-httptester.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck disable=SC2034 # genutzt in test-lib.sh (run_create)
CREATE="$ROOT_DIR/create-namespace.sh"
# shellcheck source=../tests/test-lib.sh
source "$ROOT_DIR/tests/test-lib.sh"

IMAGE="${HTTPTESTER_IMAGE:-http-tester:local}"
PREFIX="cnsit"
OUTSIDE_NS="${PREFIX}-outside"
ALLOWED_DOMAIN="github.com"

TEST_NAMESPACES=()
PF_PIDS=()
CREATED_TRAEFIK_NS="false"
cleanup() {
    echo ""
    echo "[httptester] Räume auf..."
    for pid in "${PF_PIDS[@]}"; do
        kill "$pid" 2>/dev/null
    done
    for ns in "${TEST_NAMESPACES[@]}"; do
        cleanup_test_namespace "$ns"
    done
    if [[ "$CREATED_TRAEFIK_NS" == "true" ]]; then
        kubectl delete namespace traefik --ignore-not-found --wait=false >/dev/null 2>&1
    fi
}
trap cleanup EXIT

# Freier lokaler TCP-Port (nicht der Standard-Port 5000 des httptester).
free_port() {
    local port
    while true; do
        port=$((20000 + RANDOM % 10000))
        if ! ss -ltn "sport = :$port" | grep -q LISTEN; then
            echo "$port"
            return
        fi
    done
}

# deploy_httptester <namespace> <name> [with-service]
# Pod-Spec wie im tester-chart des httptester (non-root, readOnlyRootFilesystem),
# damit er PSA "restricted" erfüllt. Die Sidecar-Annotationen sind nur im
# istio-Modus wirksam: ohne sie zählt jeder Pod 2 CPU Limit gegen das Quota (siehe
# create-namespace-istio.sh), und schon der zweite Pod würde abgelehnt.
deploy_httptester() {
    local ns="$1" name="$2" with_service="${3:-}"
    cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $ns
  labels:
    app: $name
  annotations:
    sidecar.istio.io/proxyCPU: 50m
    sidecar.istio.io/proxyCPULimit: 200m
    sidecar.istio.io/proxyMemory: 64Mi
    sidecar.istio.io/proxyMemoryLimit: 256Mi
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
  - name: httptester
    image: $IMAGE
    imagePullPolicy: IfNotPresent
    ports:
    - name: http
      containerPort: 5000
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
    resources:
      requests: {cpu: 50m, memory: 64Mi}
      limits: {cpu: 200m, memory: 128Mi}
    readinessProbe:
      httpGet: {path: /healthz, port: http}
      initialDelaySeconds: 2
      periodSeconds: 3
EOF
    if [[ -n "$with_service" ]]; then
        cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Service
metadata:
  name: $name
  namespace: $ns
spec:
  selector:
    app: $name
  ports:
  - name: http
    port: 5000
    targetPort: http
EOF
    fi
}

wait_ready() {
    local ns="$1" name="$2"
    if kubectl wait --for=condition=Ready "pod/$name" -n "$ns" --timeout=180s &>/dev/null; then
        # Wartezeit, bis die CNI die NetworkPolicy für den neuen Pod durchsetzt
        # (siehe deploy_test_pod in tests/test-lib.sh).
        sleep 10
        pass "httptester $ns/$name ist Ready"
        return 0
    fi
    fail "httptester $ns/$name ist Ready [kubectl describe pod/$name -n $ns]"
    return 1
}

# Startet einen port-forward auf den httptester und merkt sich den lokalen Port
# in PF_PORT[<ns>/<name>]. port-forward läuft über den kubelet und ist von den
# NetworkPolicies nicht betroffen, er steuert nur die Web-API des httptester an.
declare -A PF_PORT
start_port_forward() {
    local ns="$1" name="$2" port
    port=$(free_port)
    kubectl port-forward -n "$ns" "pod/$name" "$port:5000" >/dev/null 2>&1 &
    PF_PIDS+=("$!")
    for _ in $(seq 1 30); do
        if curl -s --max-time 2 "http://127.0.0.1:$port/healthz" >/dev/null; then
            PF_PORT["$ns/$name"]="$port"
            return 0
        fi
        sleep 1
    done
    fail "port-forward auf $ns/$name (Port $port) erreichbar"
    return 1
}

# probe <ns> <name> <url>: lässt den httptester einen GET auf <url> ausführen
# (Timeout im httptester: 5 s, keine Redirects). Ausgabe: HTTP-Status oder "ERR".
probe() {
    local ns="$1" name="$2" url="$3" port html
    port="${PF_PORT[$ns/$name]:-}"
    [[ -n "$port" ]] || { echo "ERR"; return; }
    html=$(curl -s --max-time 20 "http://127.0.0.1:$port/" \
        --data-urlencode "url=$url" --data-urlencode "method=GET")
    grep -oP '<p class="status"><strong>\K[0-9]{3}' <<<"$html" || echo "ERR"
}

# assert_reach <allow|deny> <beschreibung> <ns> <name> <url>
# allow: jeder HTTP-Status zählt als erreichbar (auch 4xx/5xx der Gegenstelle),
#        bis zu 5 Versuche, weil Istio-Konfiguration kurz verzögert ankommt.
# deny:  kein HTTP-Status, oder 403/503 vom Envoy-Sidecar der Gegenstelle bzw.
#        502 (BlackHoleCluster) vom eigenen Sidecar.
assert_reach() {
    local expect="$1" desc="$2" ns="$3" name="$4" url="$5" code attempts=1
    [[ "$expect" == "allow" ]] && attempts=5
    for _ in $(seq 1 "$attempts"); do
        code=$(probe "$ns" "$name" "$url")
        if [[ "$expect" == "allow" && "$code" != "ERR" && "$code" != "502" && "$code" != "503" ]]; then
            pass "$desc (HTTP $code)"
            return
        fi
        if [[ "$expect" == "deny" ]]; then
            case "$code" in
                ERR|403|502|503) pass "$desc ($code)"; return ;;
            esac
            fail "$desc [$url aus $ns/$name lieferte HTTP $code, sollte blockiert sein]"
            return
        fi
        sleep 3
    done
    fail "$desc [$url aus $ns/$name lieferte $code, sollte erreichbar sein]"
}

assert_resolves() {
    local desc="$1" ns="$2" name="$3" host="$4" port html
    port="${PF_PORT[$ns/$name]:-}"
    html=$(curl -s --max-time 20 "http://127.0.0.1:$port/resolve" --data-urlencode "hostname=$host")
    if grep -q 'IP-Adresse:' <<<"$html"; then
        pass "$desc"
    else
        fail "$desc [/resolve für $host aus $ns/$name ohne IP-Adresse]"
    fi
}

echo "=== httptester-Integrationstest (Ziel-Cluster: $(kubectl config current-context), Image: $IMAGE) ==="
netpol_enforced_or_warn

ISTIO_PRESENT="false"
kubectl get deployment istiod -n istio-system &>/dev/null && ISTIO_PRESENT="true"
MODES=(traefik)
[[ "$ISTIO_PRESENT" == "true" ]] && MODES+=(istio)

# ---------------------------------------------------------------------------
# Gegenstelle in einem offenen Namespace (ohne Policies, ohne Sidecar)
# ---------------------------------------------------------------------------
section "Setup: offener Namespace $OUTSIDE_NS"
TEST_NAMESPACES+=("$OUTSIDE_NS")
kubectl create namespace "$OUTSIDE_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
deploy_httptester "$OUTSIDE_NS" outside with-service
wait_ready "$OUTSIDE_NS" outside && start_port_forward "$OUTSIDE_NS" outside
assert_reach allow "outside erreicht $ALLOWED_DOMAIN (Gegenprobe ohne Policies)" \
    "$OUTSIDE_NS" outside "https://${ALLOWED_DOMAIN}./"
assert_reach allow "outside erreicht example.org (Gegenprobe ohne Policies)" \
    "$OUTSIDE_NS" outside "https://example.org./"

for MODE in "${MODES[@]}"; do
    NS="${PREFIX}-${MODE}"
    TEST_NAMESPACES+=("$NS")

    section "[$MODE] Namespace $NS anlegen (--expose-ingress, $ALLOWED_DOMAIN)"
    if ! run_create "create-namespace.sh --$MODE --expose-ingress --yes $NS $ALLOWED_DOMAIN" \
        "--$MODE" --expose-ingress --yes "$NS" "$ALLOWED_DOMAIN"; then
        continue
    fi

    deploy_httptester "$NS" app with-service
    deploy_httptester "$NS" client
    wait_ready "$NS" app || continue
    wait_ready "$NS" client || continue
    start_port_forward "$NS" client || continue

    section "[$MODE] Egress aus $NS"
    assert_reach allow "client -> app im selben Namespace" "$NS" client "http://app:5000/healthz"
    assert_resolves "DNS: client löst kubernetes.default.svc.cluster.local auf" \
        "$NS" client "kubernetes.default.svc.cluster.local"
    assert_reach allow "client -> https://${ALLOWED_DOMAIN}. (erlaubte Domain)" \
        "$NS" client "https://${ALLOWED_DOMAIN}./"
    assert_reach deny "client -> https://example.org. (nicht erlaubte Domain)" \
        "$NS" client "https://example.org./"
    assert_reach deny "client -> outside.$OUTSIDE_NS (anderer Namespace)" \
        "$NS" client "http://outside.$OUTSIDE_NS:5000/healthz"
    # Klartext-HTTP auf den TLS-Port: ist der API-Server erreichbar, antwortet er
    # mit HTTP 400 ("Client sent an HTTP request to an HTTPS server").
    assert_reach deny "client -> kubernetes.default:443 (API-Server)" \
        "$NS" client "http://kubernetes.default:443/"

    section "[$MODE] Ingress nach $NS"
    assert_reach deny "outside -> app.$NS (Zugriff aus anderem Namespace)" \
        "$OUTSIDE_NS" outside "http://app.$NS:5000/healthz"

    if [[ "$MODE" == "istio" ]]; then
        INGRESS_HOST="app.${NS}.test"
        # Gateway und VirtualService legt der Tenant selbst an (kubeconfig aus
        # create-namespace.sh). Die exportTo-Policy verlangt dabei exportTo; der
        # Ingress-Namespace muss enthalten sein, damit das Gateway die Route sieht.
        if ! KUBECONFIG="$ROOT_DIR/namespaces/${NS}.kubeconfig" kubectl apply -f - >/dev/null <<EOF
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: app
  namespace: $NS
spec:
  selector:
    istio: ingressgateway
  servers:
  - port: {number: 80, name: http, protocol: HTTP}
    hosts: ["$INGRESS_HOST"]
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: app
  namespace: $NS
spec:
  hosts: ["$INGRESS_HOST"]
  exportTo: [".", "${ISTIO_INGRESS_NAMESPACE:-istio-ingress}"]
  gateways: [app]
  http:
  - route:
    - destination:
        host: app.$NS.svc.cluster.local
        port: {number: 5000}
EOF
        then
            fail "Tenant legt Gateway + VirtualService (exportTo '.', Ingress-Namespace) an"
        else
            pass "Tenant legt Gateway + VirtualService (exportTo '.', Ingress-Namespace) an"
        fi
        GW_PORT=$(free_port)
        kubectl port-forward -n istio-ingress svc/istio-ingressgateway "$GW_PORT:80" >/dev/null 2>&1 &
        PF_PIDS+=("$!")
        gw_code() {
            curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                -H "Host: $INGRESS_HOST" "http://127.0.0.1:$GW_PORT/healthz"
        }
        CODE="000"
        for _ in $(seq 1 20); do
            CODE=$(gw_code)
            [[ "$CODE" == "200" ]] && break
            sleep 2
        done
        assert_eq "istio-ingressgateway -> app (expose-ingress)" "200" "$CODE"

        section "[$MODE] Erneuter Lauf ohne --expose-ingress"
        run_create "create-namespace.sh --$MODE --yes $NS $ALLOWED_DOMAIN" "--$MODE" --yes "$NS" "$ALLOWED_DOMAIN"
        assert_not_get "NetworkPolicy allow-ingressgateway wurde entfernt" networkpolicy allow-ingressgateway -n "$NS"
        # Abgewiesen heißt hier: 403 (AuthorizationPolicy), 503/504 vom Gateway oder
        # Timeout (000), wenn die NetworkPolicy die Verbindung schon vorher verwirft.
        for _ in $(seq 1 20); do
            CODE=$(gw_code)
            [[ "$CODE" != "200" ]] && break
            sleep 2
        done
        case "$CODE" in
            403|503|504|000) pass "istio-ingressgateway -> app wird abgewiesen ($CODE)" ;;
            *) fail "istio-ingressgateway -> app wird abgewiesen [HTTP $CODE]" ;;
        esac
    else
        if kubectl get namespace traefik &>/dev/null; then
            echo "Übersprungen: Namespace traefik existiert bereits, kein simulierter Ingress-Client."
        else
            CREATED_TRAEFIK_NS="true"
            kubectl create namespace traefik >/dev/null
            deploy_httptester traefik ingress-sim
            if wait_ready traefik ingress-sim && start_port_forward traefik ingress-sim; then
                assert_reach allow "traefik-Namespace -> app (expose-ingress)" \
                    traefik ingress-sim "http://app.$NS:5000/healthz"

                section "[$MODE] Erneuter Lauf ohne --expose-ingress"
                run_create "create-namespace.sh --$MODE --yes $NS $ALLOWED_DOMAIN" "--$MODE" --yes "$NS" "$ALLOWED_DOMAIN"
                assert_not_get "NetworkPolicy allow-ingress-traefik wurde entfernt" networkpolicy allow-ingress-traefik -n "$NS"
                assert_reach deny "traefik-Namespace -> app wird blockiert" \
                    traefik ingress-sim "http://app.$NS:5000/healthz"
            fi
        fi

        section "[$MODE] Pod Security Admission"
        if kubectl run root-probe -n "$NS" --image="$IMAGE" --image-pull-policy=IfNotPresent --restart=Never \
            --overrides='{"spec":{"securityContext":{"runAsUser":0}}}' \
            --dry-run=server >/dev/null 2>&1; then
            fail "PSA restricted lehnt root-Pod ab [wurde angenommen]"
        else
            pass "PSA restricted lehnt root-Pod ab"
        fi
    fi

    section "[$MODE] Erneuter Lauf ohne externe Domain"
    run_create "create-namespace.sh --$MODE --yes $NS" "--$MODE" --yes "$NS"
    assert_not_get "NetworkPolicy allow-external-domain-egress wurde entfernt" \
        networkpolicy allow-external-domain-egress -n "$NS"
    if [[ "$MODE" == "istio" ]]; then
        assert_not_get "ServiceEntry allow-external-domain wurde entfernt" \
            serviceentry allow-external-domain -n "$NS"
    fi
    sleep 3
    assert_reach deny "client -> https://${ALLOWED_DOMAIN}. nach Entzug der Freigabe" \
        "$NS" client "https://${ALLOWED_DOMAIN}./"
done

print_summary
exit $?

# shellcheck shell=bash
# Gemeinsame Funktionen und Einstellungen für create-namespace*.sh und
# delete-namespace.sh. Wird gesourced, kein eigenständiges Skript.

# ---------------------------------------------------------------------------
# Einstellungen, per Umgebungsvariable überschreibbar
# ---------------------------------------------------------------------------
: "${REGISTRY_NAMESPACE:=registry}"
: "${REGISTRY_PORT:=5000}"
: "${ISTIO_INGRESS_NAMESPACE:=istio-ingress}"
: "${ISTIO_EGRESS_NAMESPACE:=istio-egress}"
# Wert des Labels "istio" an den Egress-Gateway-Pods (Helm-Chart istio/gateway
# mit Release-Name "istio-egressgateway" setzt istio=egressgateway).
: "${ISTIO_EGRESS_SELECTOR:=egressgateway}"
: "${TRAEFIK_NAMESPACE:=traefik}"

# Label, an dem delete-namespace.sh erkennt, dass ein Namespace von
# create-namespace.sh angelegt wurde.
# shellcheck disable=SC2034 # genutzt von den einbindenden Skripten
MANAGED_BY_LABEL="app.kubernetes.io/managed-by"
# shellcheck disable=SC2034
MANAGED_BY_VALUE="create-closed-namespace"

die() {
    echo "Fehler: $*" >&2
    exit 1
}

require_kubectl() {
    command -v kubectl &>/dev/null || die "kubectl ist nicht installiert"
}

# DNS-1123-Label, wie es Kubernetes für Namespace-Namen verlangt.
validate_namespace() {
    local ns="$1"
    if (( ${#ns} > 63 )) || ! [[ "$ns" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
        die "'$ns' ist kein gültiger Kubernetes-Namespace-Name"
    fi
}

# Hostname mit mindestens einem Punkt, Labels nach DNS-1123, letzte Stelle beginnt
# mit einem Buchstaben (schließt IP-Adressen aus). Keine Wildcards: Die
# ServiceEntry nutzt resolution: DNS, und die IP-Auflösung braucht einen festen Namen.
validate_domain() {
    local domain="$1"
    local label='[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?'
    local tld='[a-z]([-a-z0-9]{0,61}[a-z0-9])?'
    if (( ${#domain} > 253 )) || ! [[ "$domain" =~ ^(${label}\.)+${tld}$ ]]; then
        die "'$domain' ist kein gültiger Hostname (Kleinbuchstaben, Ziffern, '-' und '.', z. B. api.stripe.com)"
    fi
}

# Kubernetes-Quantity wie "2", "500m", "4Gi".
validate_quantity() {
    local name="$1" value="$2"
    [[ "$value" =~ ^[0-9]+(\.[0-9]+)?(m|k|M|G|T|Ki|Mi|Gi|Ti)?$ ]] \
        || die "$name='$value' ist keine gültige Kubernetes-Mengenangabe"
}

validate_bool() {
    local name="$1" value="$2"
    [[ "$value" == "true" || "$value" == "false" ]] || die "$name muss 'true' oder 'false' sein, nicht '$value'"
}

# True, wenn der Cluster ValidatingAdmissionPolicy kennt (K8s >= 1.30).
vap_supported() {
    kubectl api-resources --api-group=admissionregistration.k8s.io 2>/dev/null \
        | grep -q '^validatingadmissionpolicies[[:space:]]'
}

# Löst DOMAIN mehrfach auf und schreibt eine NetworkPolicy, die Egress auf Port 443
# nur zu den gefundenen IPv4-Adressen erlaubt. Setzt RESOLVED_IPS.
#
# Mehrfach auflösen, weil viele Domains (z. B. github.com) pro Anfrage andere IPs
# aus einem Pool liefern. Das sampelt einen größeren Teil des Pools, garantiert
# aber nicht alle IPs, die ein Resolver im Cluster später bekommt.
apply_ip_egress_policy() {
    local namespace="$1" domain="$2"
    local ip ipblocks=""

    echo "Löse '$domain' auf, um eine IP-basierte Egress-NetworkPolicy zu bauen..."
    RESOLVED_IPS=()
    for _ in 1 2 3 4 5; do
        mapfile -t -O "${#RESOLVED_IPS[@]}" RESOLVED_IPS < <(getent ahostsv4 "$domain" | awk '{print $1}')
    done
    mapfile -t RESOLVED_IPS < <(printf '%s\n' "${RESOLVED_IPS[@]}" | sed '/^$/d' | sort -u)
    if [[ ${#RESOLVED_IPS[@]} -eq 0 ]]; then
        die "'$domain' konnte nicht aufgelöst werden, keine Egress-Policy erstellt"
    fi
    echo "  Aufgelöste IPs: ${RESOLVED_IPS[*]}"

    for ip in "${RESOLVED_IPS[@]}"; do
        ipblocks+="    - ipBlock:
        cidr: ${ip}/32
"
    done

    cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-external-domain-egress
  namespace: $namespace
spec:
  podSelector: {}
  policyTypes:
  - Egress
  egress:
  - to:
${ipblocks}    ports:
    - protocol: TCP
      port: 443
EOF
}

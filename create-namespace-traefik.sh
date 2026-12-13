#!/bin/bash
set -euo pipefail

# Traefik-spezifischer Teil von create-namespace.sh. Wird von dort aufgerufen, kann
# aber auch eigenständig gegen einen mit create-namespace.sh erstellten Namespace
# laufen.
#
# Traefik ist ein reiner Ingress-Controller ohne Sidecar/Mesh. Anders als bei
# Istio gibt es hier kein mTLS zwischen Pods, keine L7-AuthorizationPolicy, kein
# REGISTRY_ONLY und keine FQDN-basierte Egress-Freigabe. Die gesamte Isolation läuft
# über NetworkPolicy (L3/L4) und greift nur, wenn die CNI sie durchsetzt.
#
# Setzt:
#   - Pod Security Admission "restricted" (falls der Namespace vorher im
#     Istio-Modus lief)
#   - NetworkPolicy Ingress vom Traefik-Namespace (nur mit expose-ingress)
#   - NetworkPolicy Egress auf eine optionale externe Domain, als ipBlock über
#     die beim Lauf aufgelösten IPs (Port 443)
#
# Nutzung:
#   ./create-namespace-traefik.sh <namespace> <expose-ingress:true|false> [external-domain]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo "Nutzung: $0 <namespace> <expose-ingress:true|false> [external-domain]"
    exit 1
fi

NAMESPACE="$1"
EXPOSE_INGRESS="$2"
EXTERNAL_DOMAIN="${3:-}"

require_kubectl
validate_namespace "$NAMESPACE"
validate_bool "expose-ingress" "$EXPOSE_INGRESS"
[[ -z "$EXTERNAL_DOMAIN" ]] || validate_domain "$EXTERNAL_DOMAIN"

# Reste aus einem früheren Lauf im Istio-Modus entfernen: Injection-Label,
# PSA-Herabstufung, VAP-Bindings, Istio-Ressourcen und die AuthorizationPolicy am
# Egress-Gateway. Die Istio-Ressourcentypen gibt es ohne Istio nicht, daher
# Fehler ignorieren.
kubectl label namespace "$NAMESPACE" istio-injection- >/dev/null 2>&1 || true
kubectl label namespace "$NAMESPACE" \
    pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/audit=restricted \
    pod-security.kubernetes.io/warn=restricted \
    --overwrite >/dev/null
kubectl delete validatingadmissionpolicybinding \
    "closed-namespace-istio-psa-guard-${NAMESPACE}" "closed-namespace-istio-exportto-${NAMESPACE}" \
    --ignore-not-found >/dev/null 2>&1 || true
kubectl delete serviceentry,gateway,virtualservice,destinationrule allow-external-domain \
    -n "$NAMESPACE" --ignore-not-found >/dev/null 2>&1 || true
kubectl delete authorizationpolicy "closed-ns-${NAMESPACE}" -n "$ISTIO_EGRESS_NAMESPACE" \
    --ignore-not-found >/dev/null 2>&1 || true
kubectl delete networkpolicy allow-istio-controlplane-egress allow-ingressgateway allow-egress-gateway \
    -n "$NAMESPACE" --ignore-not-found >/dev/null

if [[ "$EXPOSE_INGRESS" == "true" ]]; then
    echo "Erlaube eingehenden Traffic von Traefik (Namespace '$TRAEFIK_NAMESPACE')..."
    cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingress-traefik
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Ingress
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: $TRAEFIK_NAMESPACE
EOF
else
    # Erneuter Lauf ohne --expose-ingress: Freigabe aus einem früheren Lauf entfernen.
    kubectl delete networkpolicy allow-ingress-traefik -n "$NAMESPACE" --ignore-not-found >/dev/null
fi

if [[ -n "$EXTERNAL_DOMAIN" ]]; then
    apply_ip_egress_policy "$NAMESPACE" "$EXTERNAL_DOMAIN"
else
    # Erneuter Lauf ohne external-domain: Freigabe aus einem früheren Lauf entfernen.
    kubectl delete networkpolicy allow-external-domain-egress -n "$NAMESPACE" --ignore-not-found >/dev/null
fi

echo ""
echo "Traefik-Teil für Namespace '$NAMESPACE' abgeschlossen."
if [[ -n "$EXTERNAL_DOMAIN" ]]; then
    echo "  WARNUNG: '$EXTERNAL_DOMAIN' ist nur für die eben aufgelösten IPs freigegeben."
    echo "    Bei rotierenden IPs schlagen Verbindungen sporadisch fehl (siehe readme.md)."
fi

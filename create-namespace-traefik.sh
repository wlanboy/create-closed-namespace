#!/bin/bash
set -euo pipefail

# Traefik-spezifischer Teil von create-namespace.sh — wird von dort aufgerufen,
# kann aber auch eigenständig gegen einen bereits mit create-namespace.sh
# erstellten Namespace laufen.
#
# Traefik ist ein reiner Ingress-Controller ohne Sidecar/Mesh (siehe
# traefik/istio-vs-traefik.md) — anders als bei Istio gibt es hier:
#   - kein mTLS zwischen Pods (PeerAuthentication existiert nicht)
#   - keine L7-AuthorizationPolicy
#   - keine Sidecar-Ressource / kein REGISTRY_ONLY-Egress-Lockdown
#   - kein ServiceEntry für FQDN-basierten Egress
# Die gesamte Durchsetzung läuft daher ausschließlich über NetworkPolicy (L3/L4) —
# und die wird nur enforced, wenn die CNI das unterstützt (k3s und kind ab v0.24:
# ja, kind vor v0.24: nein — siehe Ausgabe von create-namespace.sh).
#
# Setzt:
#   - NetworkPolicy Ingress vom Traefik-Namespace (nur mit expose-ingress)
#   - NetworkPolicy Egress auf eine optionale externe Domain, als ipBlock über
#     die aktuell aufgelösten IPs (Port 443) — best effort, siehe Warnung unten
#
# Nutzung:
#   ./create-namespace-traefik.sh <namespace> <expose-ingress:true|false> [external-domain]

if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo "Nutzung: $0 <namespace> <expose-ingress:true|false> [external-domain]"
    exit 1
fi

NAMESPACE="$1"
EXPOSE_INGRESS="$2"
EXTERNAL_DOMAIN="${3:-}"
TRAEFIK_NAMESPACE="traefik"

if ! command -v kubectl &>/dev/null; then
    echo "Fehler: kubectl ist nicht installiert"
    exit 1
fi

# Falls der Namespace zuvor mit --istio angelegt wurde: Injection-Label wieder
# entfernen, damit keine verwaisten Envoy-Sidecars in neue Pods injiziert werden.
kubectl label namespace "$NAMESPACE" istio-injection- >/dev/null 2>&1 || true
# Ebenso die ValidatingAdmissionPolicyBinding der PSA-Kompensationskontrolle aus dem
# Istio-Modus aufräumen (siehe create-namespace-istio.sh) — sonst bleibt sie verwaist
# an einem Namespace hängen, der inzwischen "restricted" durchsetzt und sie nicht braucht.
kubectl delete validatingadmissionpolicybinding "closed-namespace-istio-psa-guard-${NAMESPACE}" \
    --ignore-not-found >/dev/null 2>&1 || true
# Die Egress-Freigabe zur Istio-Kontrollebene wird ohne Mesh nicht gebraucht.
kubectl delete networkpolicy allow-istio-controlplane-egress allow-ingressgateway \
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
    echo "Löse '$EXTERNAL_DOMAIN' auf, um eine IP-basierte Egress-NetworkPolicy zu bauen..."
    # Mehrfach auflösen und mergen: viele Domains (z.B. github.com) beantworten
    # DNS-Anfragen mit wechselnden IPs aus einem Pool statt immer derselben Antwort
    # (verifiziert: eine einmalige Auflösung traf nicht die IP, die ein anderer
    # Resolver im Cluster kurz danach bekam). Mehrere Abfragen samplen einen
    # größeren Teil des Pools, garantieren aber NICHT alle möglichen IPs — siehe
    # Warnung unten.
    RESOLVED_IPS=()
    for _ in 1 2 3 4 5; do
        mapfile -t -O "${#RESOLVED_IPS[@]}" RESOLVED_IPS < <(getent ahostsv4 "$EXTERNAL_DOMAIN" | awk '{print $1}')
    done
    mapfile -t RESOLVED_IPS < <(printf '%s\n' "${RESOLVED_IPS[@]}" | sort -u)
    if [[ ${#RESOLVED_IPS[@]} -eq 0 ]]; then
        echo "Fehler: '$EXTERNAL_DOMAIN' konnte nicht aufgelöst werden — keine Egress-Policy erstellt."
        exit 1
    fi
    echo "  Aufgelöste IPs: ${RESOLVED_IPS[*]}"

    IPBLOCK_YAML=""
    for ip in "${RESOLVED_IPS[@]}"; do
        IPBLOCK_YAML+="    - ipBlock:
        cidr: ${ip}/32
"
    done

    cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-external-domain-egress
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Egress
  egress:
  - to:
$IPBLOCK_YAML
    ports:
    - protocol: TCP
      port: 443
EOF
else
    # Erneuter Lauf ohne external-domain: Freigabe aus einem früheren Lauf entfernen.
    kubectl delete networkpolicy allow-external-domain-egress -n "$NAMESPACE" --ignore-not-found >/dev/null
fi

echo ""
echo "Traefik-Teil für Namespace '$NAMESPACE' abgeschlossen:"
echo "  - Kein Mesh, kein mTLS, keine L7-Policies — die Isolation hängt vollständig"
echo "    davon ab, dass die NetworkPolicy von der CNI durchgesetzt wird (k3s und"
echo "    kind ab v0.24: ja; kind vor v0.24: nein — dort ist der Namespace faktisch"
echo "    NICHT isoliert)."
if [[ -n "$EXTERNAL_DOMAIN" ]]; then
    echo "  - Egress auf '$EXTERNAL_DOMAIN' ist nur für die zum Erstellungszeitpunkt"
    echo "    aufgelösten IPs freigegeben (${RESOLVED_IPS[*]})."
    echo "    WARNUNG (empirisch bestätigt, nicht nur theoretisch): Domains mit mehreren"
    echo "    oder rotierenden A-Records (github.com u.v.a.) können sporadisch fehlschlagen,"
    echo "    weil ein anderer Client/Resolver im Cluster eine andere IP aus demselben Pool"
    echo "    bekommt als die hier gepinnten. Skript bei Bedarf erneut ausführen (idempotent),"
    echo "    das behebt es aber nur für den Moment — anders als bei Istio (ServiceEntry +"
    echo "    REGISTRY_ONLY) gibt es hier keine FQDN-basierte, dynamische Egress-Kontrolle."
fi
if [[ "$EXPOSE_INGRESS" == "true" ]]; then
    echo "  - Traffic vom Traefik-Namespace ('$TRAEFIK_NAMESPACE') ist erlaubt."
    echo "    IngressRoute für den öffentlichen Zugriff fehlt noch (siehe"
    echo "    traefik/install-traefik.sh als Vorlage)."
fi
echo ""
echo "Prüfen mit:"
echo "  kubectl get networkpolicy -n $NAMESPACE"

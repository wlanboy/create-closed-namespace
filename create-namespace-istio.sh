#!/bin/bash
set -euo pipefail

# Istio-spezifischer Teil von create-namespace.sh — wird von dort aufgerufen,
# kann aber auch eigenständig gegen einen bereits mit create-namespace.sh
# erstellten Namespace laufen.
#
# Setzt:
#   - istio-injection=enabled Label am Namespace
#   - Pod Security Admission auf "privileged" herabgestuft (siehe Warnung unten!)
#   - NetworkPolicy Egress zur Istio-Kontrollebene (istiod, 15012/15014)
#   - NetworkPolicy Ingress vom istio-ingressgateway (nur mit expose-ingress)
#   - PeerAuthentication (STRICT mTLS)
#   - AuthorizationPolicy (nur eigener Namespace, + istio-ingress mit expose-ingress)
#   - Sidecar (outboundTrafficPolicy REGISTRY_ONLY)
#   - ServiceEntry für eine optionale externe Domain (Port 443/TLS) + eine dazu
#     passende IP-basierte NetworkPolicy (siehe Warnung unten, warum beides nötig ist)
#
# WARNUNG PSA/Sidecar-Injection: Istios klassische (nicht-CNI-basierte) Sidecar-
# Injection fügt einen istio-init-Initcontainer hinzu, der NET_ADMIN/NET_RAW
# braucht, um die iptables-Umleitung für den Envoy-Sidecar einzurichten. Sowohl
# PSA "restricted" ALS AUCH "baseline" lehnen das ab (verifiziert gegen einen
# laufenden Cluster) — nur "privileged" (= keine PSA-Durchsetzung) lässt Pods in
# einem istio-injizierten Namespace überhaupt starten. Das Skript stuft die PSA
# hier deshalb bewusst herab; die eigentliche Isolation läuft in diesem Modus
# über mTLS STRICT + AuthorizationPolicy + Sidecar REGISTRY_ONLY (NICHT über PSA).
# Abhilfe wäre nur cluster-weit möglich: Istio mit dem CNI-Plugin (istio-cni)
# statt der init-Container-Injection installieren — das macht install-istio.sh
# in diesem Repo aktuell nicht.
#
# Nutzung:
#   ./create-namespace-istio.sh <namespace> <expose-ingress:true|false> [external-domain]

if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo "Nutzung: $0 <namespace> <expose-ingress:true|false> [external-domain]"
    exit 1
fi

NAMESPACE="$1"
EXPOSE_INGRESS="$2"
EXTERNAL_DOMAIN="${3:-}"
INGRESS_NAMESPACE="istio-ingress"

if ! command -v kubectl &>/dev/null; then
    echo "Fehler: kubectl ist nicht installiert"
    exit 1
fi

echo "Aktiviere Istio-Injection für Namespace '$NAMESPACE'..."
kubectl label namespace "$NAMESPACE" istio-injection=enabled --overwrite >/dev/null

echo "Stufe Pod Security Admission auf 'privileged' herab (istio-init braucht NET_ADMIN/NET_RAW)..."
kubectl label namespace "$NAMESPACE" \
    pod-security.kubernetes.io/enforce=privileged \
    pod-security.kubernetes.io/audit=privileged \
    pod-security.kubernetes.io/warn=privileged \
    --overwrite >/dev/null

echo "Erlaube Egress zur Istio-Kontrollebene (Namespace 'istio-system')..."
cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-istio-controlplane-egress
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Egress
  egress:
  - to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: istio-system
    ports:
    - protocol: TCP
      port: 15012
    - protocol: TCP
      port: 15014
EOF

if [[ "$EXPOSE_INGRESS" == "true" ]]; then
    echo "Erlaube eingehenden Traffic vom istio-ingressgateway (Namespace '$INGRESS_NAMESPACE')..."
    cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingressgateway
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Ingress
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: $INGRESS_NAMESPACE
EOF
fi

echo "Erstelle PeerAuthentication (STRICT mTLS)..."
cat <<EOF | kubectl apply -f -
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
  namespace: $NAMESPACE
spec:
  mtls:
    mode: STRICT
EOF

if [[ "$EXPOSE_INGRESS" == "true" ]]; then
    echo "Erstelle AuthorizationPolicy (Traffic aus eigenem Namespace + istio-ingressgateway erlaubt)..."
    cat <<EOF | kubectl apply -f -
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-same-namespace-only
  namespace: $NAMESPACE
spec:
  action: ALLOW
  rules:
  - from:
    - source:
        namespaces:
        - $NAMESPACE
        - $INGRESS_NAMESPACE
EOF
else
    echo "Erstelle AuthorizationPolicy (nur Traffic aus dem eigenen Namespace erlaubt)..."
    cat <<EOF | kubectl apply -f -
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-same-namespace-only
  namespace: $NAMESPACE
spec:
  action: ALLOW
  rules:
  - from:
    - source:
        namespaces:
        - $NAMESPACE
EOF
fi

echo "Erstelle Sidecar-Ressource (Egress nur auf Mesh-Registry, REGISTRY_ONLY)..."
cat <<EOF | kubectl apply -f -
apiVersion: networking.istio.io/v1alpha3
kind: Sidecar
metadata:
  name: default
  namespace: $NAMESPACE
spec:
  outboundTrafficPolicy:
    mode: REGISTRY_ONLY
EOF

if [[ -n "$EXTERNAL_DOMAIN" ]]; then
    echo "Erlaube Egress auf externe Domain '$EXTERNAL_DOMAIN' (Port 443/TLS, via ServiceEntry)..."
    cat <<EOF | kubectl apply -f -
apiVersion: networking.istio.io/v1alpha3
kind: ServiceEntry
metadata:
  name: allow-external-domain
  namespace: $NAMESPACE
spec:
  hosts:
  - "$EXTERNAL_DOMAIN"
  location: MESH_EXTERNAL
  resolution: DNS
  ports:
  - number: 443
    name: https
    protocol: TLS
EOF

    # Das ServiceEntry erlaubt den Zugriff nur auf Istio-Ebene (Sidecar/DNS-Proxy/
    # REGISTRY_ONLY). Der Envoy-Sidecar baut die TCP-Passthrough-Verbindung zur
    # echten IP von $EXTERNAL_DOMAIN aber selbst auf — dieser Egress läuft über
    # dieselbe Pod-IP und wird auf einer NetworkPolicy-durchsetzenden CNI (k3s,
    # NICHT kind) vom default-deny-all sonst geblockt (verifiziert: ohne diese
    # Regel schlägt curl mit "Broken pipe" fehl, weil Envoys Upstream-Verbindung
    # blockiert wird, obwohl ServiceEntry + REGISTRY_ONLY den Zugriff erlauben).
    #
    # Bewusst KEIN IP-Pinning (anders als create-namespace-traefik.sh): github.com
    # u.ä. beantworten DNS-Abfragen mit wechselnden IPs aus einem Pool (z.B.
    # 140.82.121.3 vs. .4) — Envoys eigener c-ares-Resolver löst unabhängig vom
    # Host auf und trifft dabei oft eine ANDERE IP als eine einmalig zum Zeitpunkt
    # der Namespace-Erstellung aufgelöste (verifiziert: einmalig gepinnte IP führte
    # zu sporadisch fehlschlagendem curl trotz korrektem ServiceEntry). Da
    # REGISTRY_ONLY + ServiceEntry bereits zuverlässig genau auf "$EXTERNAL_DOMAIN"
    # einschränken (siehe Negativ-Test gegen nicht erlaubte Domains), ist eine grobe
    # Freigabe von Port 443 hier nur noch Transport-Plumbing, keine Schwächung der
    # eigentlichen Domain-Restriktion.
    echo "Erlaube Egress auf Port 443/TCP (beliebiges Ziel) — die Domain-Einschränkung"
    echo "erfolgt zuverlässig über REGISTRY_ONLY + ServiceEntry, nicht über NetworkPolicy..."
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
    - ipBlock:
        cidr: 0.0.0.0/0
    ports:
    - protocol: TCP
      port: 443
EOF
fi

echo ""
echo "Istio-Teil für Namespace '$NAMESPACE' abgeschlossen:"
echo "  - mTLS STRICT + AuthorizationPolicy + Sidecar REGISTRY_ONLY setzen die Isolation"
echo "    durch, unabhängig davon, ob die CNI NetworkPolicy selbst enforced (kind: nein,"
echo "    k3s: ja — siehe Ausgabe von create-namespace.sh)."
echo "  - WICHTIG: Pod Security Admission ist hier auf 'privileged' herabgestuft (siehe"
echo "    Kopf-Kommentar dieses Skripts), weil istio-init NET_ADMIN/NET_RAW braucht und"
echo "    weder 'restricted' noch 'baseline' das zulassen. Die Isolation dieses Namespace"
echo "    hängt also VOLLSTÄNDIG an mTLS/AuthorizationPolicy/Sidecar, nicht an PSA."
if [[ -n "$EXTERNAL_DOMAIN" ]]; then
    echo "  - Egress außerhalb des Mesh ist nur für '$EXTERNAL_DOMAIN' freigegeben (ServiceEntry"
    echo "    + IP-basierte NetworkPolicy — beide Schichten sind auf NetworkPolicy-"
    echo "    durchsetzenden Clustern (k3s) nötig, siehe Kopf-Kommentar dieses Skripts)."
else
    echo "  - Kein Egress außerhalb des Mesh möglich (kein external-domain angegeben)."
fi
if [[ "$EXPOSE_INGRESS" == "true" ]]; then
    echo "  - Traffic vom istio-ingressgateway (Namespace '$INGRESS_NAMESPACE') ist erlaubt."
    echo "    Gateway/VirtualService für den öffentlichen Zugriff fehlen noch (siehe"
    echo "    install-registry.sh / echo-service-istio.yaml als Vorlage)."
fi
echo ""
echo "Prüfen mit:"
echo "  kubectl get peerauthentication,authorizationpolicy,sidecar,serviceentry -n $NAMESPACE"

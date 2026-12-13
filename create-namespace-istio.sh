#!/bin/bash
set -euo pipefail

# Istio-spezifischer Teil von create-namespace.sh. Wird von dort aufgerufen, kann
# aber auch eigenständig gegen einen mit create-namespace.sh erstellten Namespace
# laufen.
#
# Setzt:
#   - istio-injection=enabled Label am Namespace
#   - Pod Security Admission auf "privileged" herabgestuft (siehe unten)
#   - ValidatingAdmissionPolicy "closed-namespace-istio-psa-guard" als Ausgleich
#     für die PSA-Herabstufung (blockt hostNetwork/hostPID/hostIPC/hostPath/
#     privileged, erlaubt nur Baseline-Capabilities; NET_ADMIN/NET_RAW nur für
#     Istios injizierten Init-Container)
#   - ValidatingAdmissionPolicy "closed-namespace-istio-exportto": VirtualService
#     und DestinationRule, die Identitäten des Namespace anlegen, müssen exportTo
#     auf den eigenen Namespace (und optional den Ingress-Namespace) beschränken
#   - NetworkPolicy Egress zur Istio-Kontrollebene (istiod, 15012/15014)
#   - NetworkPolicy Ingress vom istio-ingressgateway (nur mit expose-ingress)
#   - PeerAuthentication (STRICT mTLS)
#   - AuthorizationPolicy (nur eigener Namespace, + Ingress-Namespace mit expose-ingress)
#   - Sidecar (outboundTrafficPolicy REGISTRY_ONLY)
#   - für eine optionale externe Domain (Port 443/TLS): ServiceEntry und
#       a) mit Egress-Gateway: Gateway, VirtualService und DestinationRule, die den
#          Traffic per mTLS über das
#          Egress-Gateway leiten, NetworkPolicy nur zum Egress-Gateway und eine
#          AuthorizationPolicy am Gateway, die für diesen Namespace nur die eigene
#          Domain (SNI) durchlässt
#       b) ohne Egress-Gateway: NetworkPolicy auf die beim Lauf aufgelösten IPs
#
# PSA: Istios klassische Sidecar-Injection fügt den Init-Container istio-init
# hinzu, der NET_ADMIN/NET_RAW für die iptables-Umleitung braucht. PSA
# "restricted" und "baseline" lehnen das ab, nur "privileged" lässt die Pods
# starten. Abhilfe wäre nur clusterweit möglich: Istio mit istio-cni installieren.
#
# Nutzung:
#   ./create-namespace-istio.sh <namespace> <expose-ingress:true|false> [external-domain]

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
EXTERNAL_NAME="allow-external-domain"
EGRESS_AUTHZ_NAME="closed-ns-${NAMESPACE}"

require_kubectl
validate_namespace "$NAMESPACE"
validate_bool "expose-ingress" "$EXPOSE_INGRESS"
[[ -z "$EXTERNAL_DOMAIN" ]] || validate_domain "$EXTERNAL_DOMAIN"

echo "Aktiviere Istio-Injection für Namespace '$NAMESPACE'..."
kubectl label namespace "$NAMESPACE" istio-injection=enabled --overwrite >/dev/null

# create-namespace.sh setzt "privileged" schon beim Anlegen; hier nur für den
# eigenständigen Aufruf.
echo "Setze Pod Security Admission auf 'privileged' (istio-init braucht NET_ADMIN/NET_RAW)..."
kubectl label namespace "$NAMESPACE" \
    pod-security.kubernetes.io/enforce=privileged \
    pod-security.kubernetes.io/audit=privileged \
    pod-security.kubernetes.io/warn=privileged \
    --overwrite >/dev/null

VAP_ACTIVE="false"
if vap_supported; then
    VAP_ACTIVE="true"
    # Ausgleich für PSA "privileged": ohne diese Policy könnte jeder Pod hier
    # hostNetwork/hostPID/hostIPC/hostPath oder privilegierte Container nutzen und
    # auf den Node ausbrechen.
    echo "Erstelle ValidatingAdmissionPolicy gegen host*/privileged/zusätzliche Capabilities..."
    cat <<EOF | kubectl apply -f -
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: closed-namespace-istio-psa-guard
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
    - apiGroups: [""]
      apiVersions: ["v1"]
      operations: ["CREATE", "UPDATE"]
      # pods/ephemeralcontainers: "kubectl debug" hängt Container über diese
      # Subressource an, ohne dass die Regel für "pods" allein greift.
      resources: ["pods", "pods/ephemeralcontainers"]
  variables:
  # Alle Container-Arten in einer Liste, damit privileged/Capabilities nicht über
  # initContainers oder ephemeralContainers an der Prüfung vorbeigehen.
  - name: allContainers
    expression: >-
      object.spec.containers +
      (has(object.spec.initContainers) ? object.spec.initContainers : []) +
      (has(object.spec.ephemeralContainers) ? object.spec.ephemeralContainers : [])
  # Capabilities, die PSA "baseline" zusätzlich erlaubt. Mehr soll auch hier nicht gehen.
  - name: baselineCaps
    expression: >-
      ["AUDIT_WRITE", "CHOWN", "DAC_OVERRIDE", "FOWNER", "FSETID", "KILL", "MKNOD",
       "NET_BIND_SERVICE", "SETFCAP", "SETGID", "SETPCAP", "SETUID", "SYS_CHROOT"]
  validations:
  - expression: "!has(object.spec.hostNetwork) || object.spec.hostNetwork == false"
    message: "hostNetwork ist verboten (PSA ist im Istio-Modus auf 'privileged' herabgestuft, siehe create-namespace-istio.sh)."
  - expression: "!has(object.spec.hostPID) || object.spec.hostPID == false"
    message: "hostPID ist verboten (siehe create-namespace-istio.sh)."
  - expression: "!has(object.spec.hostIPC) || object.spec.hostIPC == false"
    message: "hostIPC ist verboten (siehe create-namespace-istio.sh)."
  - expression: "!has(object.spec.volumes) || object.spec.volumes.all(v, !has(v.hostPath))"
    message: "hostPath-Volumes sind verboten (siehe create-namespace-istio.sh)."
  - expression: "variables.allContainers.all(c, !has(c.securityContext) || !has(c.securityContext.privileged) || c.securityContext.privileged == false)"
    message: "Privilegierte Container (auch init/ephemeral) sind verboten (siehe create-namespace-istio.sh)."
  # Capabilities: nur das Baseline-Set, NET_ADMIN/NET_RAW zusätzlich ausschließlich
  # für die Init-Container, die Istio selbst injiziert. Der Name allein ist kein
  # Beweis, deshalb muss der Pod zusätzlich Istios Injection-Status-Annotation
  # tragen. Auch das kann setzen, wer den Pod selbst schreibt; hart schließen lässt
  # sich die Lücke nur mit istio-cni.
  - expression: >-
      variables.allContainers.all(c,
        !has(c.securityContext) || !has(c.securityContext.capabilities) ||
        !has(c.securityContext.capabilities.add) ||
        c.securityContext.capabilities.add.all(cap,
          cap in variables.baselineCaps ||
          ((cap == "NET_ADMIN" || cap == "NET_RAW") &&
           (c.name == "istio-init" || c.name == "istio-validation") &&
           has(object.spec.initContainers) &&
           object.spec.initContainers.exists(i, i.name == c.name) &&
           has(object.metadata.annotations) &&
           "sidecar.istio.io/status" in object.metadata.annotations)
        )
      )
    message: "Nur Baseline-Capabilities erlaubt; NET_ADMIN/NET_RAW nur für Istios injizierten Init-Container ('istio-init'/'istio-validation')."
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: closed-namespace-istio-psa-guard-$NAMESPACE
spec:
  policyName: closed-namespace-istio-psa-guard
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: $NAMESPACE
EOF

    # VirtualService und DestinationRule gelten ohne exportTo für alle Namespaces
    # des Mesh. Ein Tenant könnte damit das Routing für Hosts anderer Namespaces
    # überschreiben. Die Policy greift nur für ServiceAccounts des Namespace selbst
    # (also auch die kubeconfig aus create-namespace.sh), nicht für Cluster-Admins.
    echo "Erstelle ValidatingAdmissionPolicy für exportTo von VirtualService/DestinationRule..."
    cat <<EOF | kubectl apply -f -
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: closed-namespace-istio-exportto
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
    - apiGroups: ["networking.istio.io"]
      apiVersions: ["*"]
      operations: ["CREATE", "UPDATE"]
      resources: ["virtualservices", "destinationrules"]
  matchConditions:
  - name: namespace-serviceaccount
    expression: >-
      request.userInfo.username.startsWith("system:serviceaccount:" + request.namespace + ":")
  validations:
  - expression: >-
      has(object.spec.exportTo) && size(object.spec.exportTo) > 0 &&
      object.spec.exportTo.all(e, e == "." || e == request.namespace || e == "$ISTIO_INGRESS_NAMESPACE")
    messageExpression: >-
      "spec.exportTo muss gesetzt sein und darf nur '.', '" + request.namespace +
      "' oder '$ISTIO_INGRESS_NAMESPACE' enthalten (siehe create-namespace-istio.sh)."
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: closed-namespace-istio-exportto-$NAMESPACE
spec:
  policyName: closed-namespace-istio-exportto
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: $NAMESPACE
EOF
else
    echo "WARNUNG: ValidatingAdmissionPolicy wird von diesem Cluster nicht unterstützt"
    echo "         (Kubernetes < 1.30). PSA ist hier 'privileged' OHNE Ausgleich:"
    echo "         hostNetwork/hostPath/privileged-Pods sind NICHT blockiert, und"
    echo "         VirtualServices dürfen mesh-weit exportiert werden."
fi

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

AUTHZ_NAMESPACES="        - $NAMESPACE"
if [[ "$EXPOSE_INGRESS" == "true" ]]; then
    echo "Erlaube eingehenden Traffic vom Ingress-Gateway (Namespace '$ISTIO_INGRESS_NAMESPACE')..."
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
          kubernetes.io/metadata.name: $ISTIO_INGRESS_NAMESPACE
EOF
    AUTHZ_NAMESPACES+=$'\n'"        - $ISTIO_INGRESS_NAMESPACE"
else
    # Erneuter Lauf ohne --expose-ingress: Freigabe aus einem früheren Lauf entfernen.
    kubectl delete networkpolicy allow-ingressgateway -n "$NAMESPACE" --ignore-not-found >/dev/null
fi
# Rest aus einem früheren Lauf im Traefik-Modus entfernen.
kubectl delete networkpolicy allow-ingress-traefik -n "$NAMESPACE" --ignore-not-found >/dev/null

echo "Erstelle PeerAuthentication (STRICT mTLS), AuthorizationPolicy und Sidecar (REGISTRY_ONLY)..."
cat <<EOF | kubectl apply -f -
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
  namespace: $NAMESPACE
spec:
  mtls:
    mode: STRICT
---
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
$AUTHZ_NAMESPACES
---
apiVersion: networking.istio.io/v1
kind: Sidecar
metadata:
  name: default
  namespace: $NAMESPACE
spec:
  outboundTrafficPolicy:
    mode: REGISTRY_ONLY
EOF

# ---------------------------------------------------------------------------
# Externe Domain
# ---------------------------------------------------------------------------
delete_egress_gateway_route() {
    kubectl delete virtualservice,gateway,destinationrule "$EXTERNAL_NAME" -n "$NAMESPACE" --ignore-not-found >/dev/null
    kubectl delete networkpolicy allow-egress-gateway -n "$NAMESPACE" --ignore-not-found >/dev/null
    kubectl delete authorizationpolicy "$EGRESS_AUTHZ_NAME" -n "$ISTIO_EGRESS_NAMESPACE" \
        --ignore-not-found >/dev/null 2>&1 || true
}

# Egress-Gateway: Service mit Selector istio=<ISTIO_EGRESS_SELECTOR> im
# Egress-Namespace, der Port 443 anbietet.
EGRESS_SVC=""
EGRESS_TARGET_PORT=""
if [[ -n "$EXTERNAL_DOMAIN" ]]; then
    EGRESS_SVC=$(kubectl get service -n "$ISTIO_EGRESS_NAMESPACE" -l "istio=$ISTIO_EGRESS_SELECTOR" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    if [[ -n "$EGRESS_SVC" ]]; then
        EGRESS_TARGET_PORT=$(kubectl get service "$EGRESS_SVC" -n "$ISTIO_EGRESS_NAMESPACE" \
            -o jsonpath='{.spec.ports[?(@.port==443)].targetPort}')
        if ! [[ "$EGRESS_TARGET_PORT" =~ ^[0-9]+$ ]]; then
            die "Service $ISTIO_EGRESS_NAMESPACE/$EGRESS_SVC hat keinen Port 443 mit numerischem targetPort ('$EGRESS_TARGET_PORT')"
        fi
    fi
fi

if [[ -n "$EXTERNAL_DOMAIN" && -n "$EGRESS_SVC" ]]; then
    EGRESS_HOST="${EGRESS_SVC}.${ISTIO_EGRESS_NAMESPACE}.svc.cluster.local"
    echo "Leite Egress auf '$EXTERNAL_DOMAIN' über das Egress-Gateway $ISTIO_EGRESS_NAMESPACE/$EGRESS_SVC..."
    # ServiceEntry und VirtualService müssen für das Egress-Gateway sichtbar sein,
    # aber nicht für andere Namespaces (sonst könnten deren Sidecars die Domain mit
    # REGISTRY_ONLY ebenfalls erreichen).
    cat <<EOF | kubectl apply -f -
apiVersion: networking.istio.io/v1
kind: ServiceEntry
metadata:
  name: $EXTERNAL_NAME
  namespace: $NAMESPACE
spec:
  hosts:
  - "$EXTERNAL_DOMAIN"
  exportTo:
  - "."
  - "$ISTIO_EGRESS_NAMESPACE"
  location: MESH_EXTERNAL
  resolution: DNS
  ports:
  - number: 443
    name: tls
    protocol: TLS
---
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: $EXTERNAL_NAME
  namespace: $NAMESPACE
spec:
  selector:
    istio: $ISTIO_EGRESS_SELECTOR
  servers:
  - port:
      number: 443
      name: tls
      protocol: TLS
    hosts:
    - "$EXTERNAL_DOMAIN"
    tls:
      mode: ISTIO_MUTUAL
---
# Sidecar -> Egress-Gateway per mTLS, mit der Domain als SNI. Erst damit kennt das
# Gateway den Quell-Namespace (für die AuthorizationPolicy unten) und routet
# unabhängig davon, welche SNI die Anwendung innen verwendet.
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: $EXTERNAL_NAME
  namespace: $NAMESPACE
spec:
  host: $EGRESS_HOST
  exportTo:
  - "."
  trafficPolicy:
    portLevelSettings:
    - port:
        number: 443
      tls:
        mode: ISTIO_MUTUAL
        sni: "$EXTERNAL_DOMAIN"
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: $EXTERNAL_NAME
  namespace: $NAMESPACE
spec:
  hosts:
  - "$EXTERNAL_DOMAIN"
  exportTo:
  - "."
  - "$ISTIO_EGRESS_NAMESPACE"
  gateways:
  - mesh
  - $EXTERNAL_NAME
  tls:
  - match:
    - gateways: [mesh]
      port: 443
      sniHosts: ["$EXTERNAL_DOMAIN"]
    route:
    - destination:
        host: $EGRESS_HOST
        port:
          number: 443
  tcp:
  - match:
    - gateways: [$EXTERNAL_NAME]
      port: 443
    route:
    - destination:
        host: "$EXTERNAL_DOMAIN"
        port:
          number: 443
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-egress-gateway
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Egress
  egress:
  - to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: $ISTIO_EGRESS_NAMESPACE
      podSelector:
        matchLabels:
          istio: $ISTIO_EGRESS_SELECTOR
    ports:
    - protocol: TCP
      port: $EGRESS_TARGET_PORT
EOF

    # Das Egress-Gateway ist für alle Namespaces dasselbe. Ohne diese Policy könnte
    # ein Pod hier (z. B. über eine eigene DestinationRule) die SNI einer Domain
    # schicken, die ein anderer Namespace freigegeben hat. connection.sni ist hier
    # die SNI der mTLS-Verbindung vom Sidecar, nach der das Gateway auch routet.
    cat <<EOF | kubectl apply -f -
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: $EGRESS_AUTHZ_NAME
  namespace: $ISTIO_EGRESS_NAMESPACE
  labels:
    $MANAGED_BY_LABEL: $MANAGED_BY_VALUE
spec:
  selector:
    matchLabels:
      istio: $ISTIO_EGRESS_SELECTOR
  action: DENY
  rules:
  - from:
    - source:
        namespaces: ["$NAMESPACE"]
    when:
    - key: connection.sni
      notValues: ["$EXTERNAL_DOMAIN"]
EOF
    # Rest aus einem früheren Lauf ohne Egress-Gateway entfernen.
    kubectl delete networkpolicy allow-external-domain-egress -n "$NAMESPACE" --ignore-not-found >/dev/null

elif [[ -n "$EXTERNAL_DOMAIN" ]]; then
    echo "Kein Egress-Gateway gefunden (Service mit istio=$ISTIO_EGRESS_SELECTOR in '$ISTIO_EGRESS_NAMESPACE'),"
    echo "erlaube Egress auf '$EXTERNAL_DOMAIN' per ServiceEntry und IP-Pinning..."
    cat <<EOF | kubectl apply -f -
apiVersion: networking.istio.io/v1
kind: ServiceEntry
metadata:
  name: $EXTERNAL_NAME
  namespace: $NAMESPACE
spec:
  hosts:
  - "$EXTERNAL_DOMAIN"
  exportTo:
  - "."
  location: MESH_EXTERNAL
  resolution: DNS
  ports:
  - number: 443
    name: tls
    protocol: TLS
EOF
    # Die ServiceEntry erlaubt die Domain nur auf Istio-Ebene. Envoy baut die
    # Verbindung zur echten IP aber selbst auf, und die blockt default-deny-all auf
    # einer durchsetzenden CNI. Deshalb zusätzlich eine NetworkPolicy auf die
    # aufgelösten IPs statt eines pauschalen 0.0.0.0/0:443.
    apply_ip_egress_policy "$NAMESPACE" "$EXTERNAL_DOMAIN"
    delete_egress_gateway_route
else
    # Erneuter Lauf ohne external-domain: Freigaben aus einem früheren Lauf entfernen.
    kubectl delete serviceentry "$EXTERNAL_NAME" -n "$NAMESPACE" --ignore-not-found >/dev/null
    kubectl delete networkpolicy allow-external-domain-egress -n "$NAMESPACE" --ignore-not-found >/dev/null
    delete_egress_gateway_route
fi

echo ""
echo "Istio-Teil für Namespace '$NAMESPACE' abgeschlossen."
if [[ "$VAP_ACTIVE" != "true" ]]; then
    echo "  WARNUNG: PSA ist 'privileged' ohne ValidatingAdmissionPolicy als Ausgleich."
fi
if [[ -n "$EXTERNAL_DOMAIN" && -z "$EGRESS_SVC" ]]; then
    echo "  WARNUNG: '$EXTERNAL_DOMAIN' ist nur für die eben aufgelösten IPs freigegeben."
    echo "    Bei rotierenden IPs schlagen Verbindungen sporadisch fehl. Abhilfe: Egress-Gateway"
    echo "    installieren (siehe readme.md) und das Skript erneut ausführen."
fi

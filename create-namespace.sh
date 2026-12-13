#!/bin/bash
set -euo pipefail

# Legt einen isolierten Namespace an:
#   a) Namespace mit Pod Security Admission ("restricted", im Istio-Modus
#      "privileged", siehe create-namespace-istio.sh)
#   b) Mesh/Ingress-Anbindung (Istio ODER Traefik, an ein Sub-Skript delegiert)
#   c) ResourceQuota + LimitRange
#   d) NetworkPolicy Default-Deny (Ingress+Egress) mit Ausnahmen für
#      Intra-Namespace, DNS, Registry und optional eine externe Domain
#   e) Eigener ServiceAccount mit RoleBinding auf die eingeschränkte ClusterRole
#      "closed-namespace-admin" + default-ServiceAccount ohne Token-Automount
#   f) kubeconfig für den ServiceAccount unter namespaces/<namespace>.kubeconfig
#
# Istio oder Traefik wird anhand des laufenden Clusters erkannt (istiod in
# istio-system bzw. Deployment traefik im Traefik-Namespace); --istio/--traefik
# übersteuert die Erkennung. Hintergrund, Einschränkungen und die per
# Umgebungsvariable einstellbaren Werte stehen in readme.md.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

: "${QUOTA_REQUESTS_CPU:=2}"
: "${QUOTA_REQUESTS_MEMORY:=2Gi}"
: "${QUOTA_REQUESTS_EPHEMERAL_STORAGE:=4Gi}"
: "${QUOTA_LIMITS_CPU:=4}"
: "${QUOTA_LIMITS_MEMORY:=4Gi}"
: "${QUOTA_LIMITS_EPHEMERAL_STORAGE:=8Gi}"
: "${QUOTA_PODS:=20}"

usage() {
    cat <<EOF
Nutzung: $0 [Optionen] <namespace> [external-domain]

Optionen:
  --istio            Istio-Modus erzwingen (statt Auto-Erkennung)
  --traefik          Traefik-Modus erzwingen (statt Auto-Erkennung)
  --expose-ingress   Traffic vom Ingress-Namespace erlauben ($ISTIO_INGRESS_NAMESPACE bzw. $TRAEFIK_NAMESPACE)
  --rotate-token     ServiceAccount neu anlegen, damit alle bisher ausgestellten Tokens ungültig werden
  -y, --yes          Bestätigungsabfrage bei kind mit altem kindnet überspringen
  -h, --help         Diese Hilfe anzeigen

Beispiele:
  $0 payments
  $0 --traefik --expose-ingress shop api.stripe.com
  $0 --istio payments api.stripe.com
EOF
}

MODE="auto"
EXPOSE_INGRESS="false"
ASSUME_YES="false"
ROTATE_TOKEN="false"
ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --istio) MODE="istio" ;;
        --traefik) MODE="traefik" ;;
        --expose-ingress) EXPOSE_INGRESS="true" ;;
        --rotate-token) ROTATE_TOKEN="true" ;;
        -y|--yes) ASSUME_YES="true" ;;
        -h|--help) usage; exit 0 ;;
        --) shift; ARGS+=("$@"); break ;;
        -*) echo "Fehler: Unbekannte Option '$1'" >&2; echo "" >&2; usage >&2; exit 1 ;;
        *) ARGS+=("$1") ;;
    esac
    shift
done

if [[ ${#ARGS[@]} -lt 1 || ${#ARGS[@]} -gt 2 ]]; then
    usage >&2
    exit 1
fi

NAMESPACE="${ARGS[0]}"
EXTERNAL_DOMAIN="${ARGS[1]:-}"
SA_NAME="${NAMESPACE}-admin"
KUBECONFIG_OUT="$SCRIPT_DIR/namespaces/${NAMESPACE}.kubeconfig"

validate_namespace "$NAMESPACE"
[[ -z "$EXTERNAL_DOMAIN" ]] || validate_domain "$EXTERNAL_DOMAIN"
for var in QUOTA_REQUESTS_CPU QUOTA_REQUESTS_MEMORY QUOTA_REQUESTS_EPHEMERAL_STORAGE \
    QUOTA_LIMITS_CPU QUOTA_LIMITS_MEMORY QUOTA_LIMITS_EPHEMERAL_STORAGE QUOTA_PODS; do
    validate_quantity "$var" "${!var}"
done
[[ "$REGISTRY_PORT" =~ ^[0-9]+$ ]] || die "REGISTRY_PORT='$REGISTRY_PORT' ist keine Portnummer"
require_kubectl

# ---------------------------------------------------------------------------
# Cluster-Erkennung: kind mit altem kindnet (vor kind v0.24) setzt NetworkPolicy
# nicht durch. Erkannt am Datums-Tag des kindnetd-Images (vYYYYMMDD-<hash>);
# NetworkPolicy-Unterstützung kam mit v20240813. Sonst Annahme: k3s.
# ---------------------------------------------------------------------------
CURRENT_CONTEXT=$(kubectl config current-context)
KINDNET_ENFORCES="unknown"
if [[ "$CURRENT_CONTEXT" == kind-* ]]; then
    KINDNET_IMAGE=$(kubectl get daemonset kindnet -n kube-system \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
    if [[ "$KINDNET_IMAGE" =~ :v([0-9]{8})- ]]; then
        if [[ "${BASH_REMATCH[1]}" -ge 20240813 ]]; then
            KINDNET_ENFORCES="true"
        else
            KINDNET_ENFORCES="false"
        fi
    fi
fi
if [[ "$CURRENT_CONTEXT" == kind-* && "$KINDNET_ENFORCES" == "true" ]]; then
    echo "Cluster-Erkennung: kind-Cluster '$CURRENT_CONTEXT' mit $KINDNET_IMAGE (setzt NetworkPolicy durch)."
elif [[ "$CURRENT_CONTEXT" == kind-* ]]; then
    echo "WARNUNG: '$CURRENT_CONTEXT' sieht nach kind aus, kindnet setzt NetworkPolicy aber"
    echo "vermutlich NICHT durch (kindnetd-Image: '${KINDNET_IMAGE:-nicht gefunden}', nötig ist"
    echo "kind >= v0.24). Im Traefik-Modus ist der Namespace damit faktisch nicht isoliert,"
    echo "im Istio-Modus fehlt die NetworkPolicy-Schicht unter dem Sidecar."
    if [[ "$ASSUME_YES" != "true" ]]; then
        read -r -p "Trotzdem fortfahren? [y/N] " CONFIRM
        case "$CONFIRM" in
            y|Y|yes|Yes|j|J|ja|Ja) ;;
            *) echo "Abgebrochen."; exit 1 ;;
        esac
    fi
else
    echo "Cluster-Erkennung: Context '$CURRENT_CONTEXT' (Annahme: k3s, NetworkPolicy wird durchgesetzt)."
fi

# ---------------------------------------------------------------------------
# Istio/Traefik-Erkennung, falls nicht per Flag erzwungen
# ---------------------------------------------------------------------------
if [[ "$MODE" == "auto" ]]; then
    ISTIO_FOUND="false"
    TRAEFIK_FOUND="false"
    kubectl get deployment istiod -n istio-system &>/dev/null && ISTIO_FOUND="true"
    kubectl get deployment traefik -n "$TRAEFIK_NAMESPACE" &>/dev/null && TRAEFIK_FOUND="true"

    if [[ "$ISTIO_FOUND" == "true" && "$TRAEFIK_FOUND" == "true" ]]; then
        die "Sowohl istiod (istio-system) als auch traefik ($TRAEFIK_NAMESPACE) gefunden, bitte --istio oder --traefik angeben"
    elif [[ "$ISTIO_FOUND" == "true" ]]; then
        MODE="istio"
        echo "Erkannt: istiod läuft in istio-system → Modus 'istio'."
    elif [[ "$TRAEFIK_FOUND" == "true" ]]; then
        MODE="traefik"
        echo "Erkannt: traefik läuft in $TRAEFIK_NAMESPACE → Modus 'traefik'."
    else
        die "Weder istiod (istio-system) noch traefik ($TRAEFIK_NAMESPACE) gefunden. Erst Istio oder Traefik installieren oder den Modus mit --istio/--traefik erzwingen"
    fi
fi

SUBSCRIPT="$SCRIPT_DIR/create-namespace-${MODE}.sh"
[[ -x "$SUBSCRIPT" ]] || die "$SUBSCRIPT nicht gefunden oder nicht ausführbar"

# ---------------------------------------------------------------------------
# a) Namespace + Pod Security Admission
# ---------------------------------------------------------------------------
# Im Istio-Modus gleich "privileged" setzen, statt erst "restricted" und danach im
# Sub-Skript herabzustufen. Sonst würden Pods, die genau dazwischen starten, bei
# jedem erneuten Lauf abgelehnt.
if [[ "$MODE" == "istio" ]]; then
    PSA_LEVEL="privileged"
else
    PSA_LEVEL="restricted"
fi
echo "Erstelle Namespace '$NAMESPACE' (Modus: $MODE, Pod Security Admission: $PSA_LEVEL)..."
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: $NAMESPACE
  labels:
    $MANAGED_BY_LABEL: $MANAGED_BY_VALUE
    pod-security.kubernetes.io/enforce: $PSA_LEVEL
    pod-security.kubernetes.io/audit: $PSA_LEVEL
    pod-security.kubernetes.io/warn: $PSA_LEVEL
EOF

# ---------------------------------------------------------------------------
# c) ResourceQuota + LimitRange
# ---------------------------------------------------------------------------
echo "Erstelle ResourceQuota und LimitRange..."
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ResourceQuota
metadata:
  name: ${NAMESPACE}-quota
  namespace: $NAMESPACE
spec:
  hard:
    requests.cpu: "$QUOTA_REQUESTS_CPU"
    requests.memory: "$QUOTA_REQUESTS_MEMORY"
    requests.ephemeral-storage: "$QUOTA_REQUESTS_EPHEMERAL_STORAGE"
    limits.cpu: "$QUOTA_LIMITS_CPU"
    limits.memory: "$QUOTA_LIMITS_MEMORY"
    limits.ephemeral-storage: "$QUOTA_LIMITS_EPHEMERAL_STORAGE"
    pods: "$QUOTA_PODS"
---
apiVersion: v1
kind: LimitRange
metadata:
  name: ${NAMESPACE}-limits
  namespace: $NAMESPACE
spec:
  limits:
  - type: Container
    defaultRequest:
      cpu: 50m
      memory: 64Mi
      ephemeral-storage: 128Mi
    default:
      cpu: 200m
      memory: 128Mi
      ephemeral-storage: 512Mi
    # Istios Envoy-Sidecar setzt standardmäßig limits.cpu=2/limits.memory=1Gi.
    # max muss das abdecken, sonst lehnt der LimitRange jeden Pod mit Sidecar ab.
    max:
      cpu: "2"
      memory: 1Gi
      ephemeral-storage: 2Gi
    min:
      cpu: 10m
      memory: 16Mi
      ephemeral-storage: 32Mi
EOF

# ---------------------------------------------------------------------------
# d) NetworkPolicy: Default-Deny + gemeinsame Ausnahmen (Intra-Namespace, DNS,
#    Registry)
# ---------------------------------------------------------------------------
echo "Erstelle NetworkPolicies (Default-Deny)..."
cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Ingress
  - Egress
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-intra-namespace
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Ingress
  - Egress
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: $NAMESPACE
  egress:
  - to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: $NAMESPACE
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-egress
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Egress
  egress:
  - to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: kube-system
    ports:
    - protocol: UDP
      port: 53
    - protocol: TCP
      port: 53
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-registry-egress
  namespace: $NAMESPACE
spec:
  podSelector: {}
  policyTypes:
  - Egress
  egress:
  - to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: $REGISTRY_NAMESPACE
    ports:
    - protocol: TCP
      port: $REGISTRY_PORT
EOF

# ---------------------------------------------------------------------------
# b) Mesh/Ingress-spezifischer Teil
# ---------------------------------------------------------------------------
echo ""
echo "Führe $(basename "$SUBSCRIPT") aus..."
"$SUBSCRIPT" "$NAMESPACE" "$EXPOSE_INGRESS" "$EXTERNAL_DOMAIN"
echo ""

# ---------------------------------------------------------------------------
# e) Eigener ServiceAccount statt default-SA
# ---------------------------------------------------------------------------
echo "Deaktiviere Token-Automount für die default-ServiceAccount..."
kubectl patch serviceaccount default -n "$NAMESPACE" \
    -p '{"automountServiceAccountToken": false}' >/dev/null

# Die eingebaute ClusterRole "admin" erlaubt Schreibzugriff auf NetworkPolicies und
# Roles/RoleBindings im eigenen Namespace. Damit könnte der Namespace-Owner seine
# eigene Isolation aufheben. Diese Rolle deckt die üblichen Workload-Ressourcen ab,
# lässt isolationsrelevante Ressourcen nur lesend zu und lässt RBAC ganz weg.
echo "Erstelle ClusterRole 'closed-namespace-admin'..."
cat <<EOF | kubectl apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: closed-namespace-admin
rules:
- apiGroups: [""]
  resources: ["pods", "pods/log", "pods/exec", "pods/portforward", "services", "configmaps", "secrets", "persistentvolumeclaims", "serviceaccounts", "events"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
- apiGroups: ["apps"]
  resources: ["deployments", "replicasets", "statefulsets", "daemonsets"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
- apiGroups: ["batch"]
  resources: ["jobs", "cronjobs"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
- apiGroups: ["autoscaling"]
  resources: ["horizontalpodautoscalers"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
- apiGroups: ["policy"]
  resources: ["poddisruptionbudgets"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
- apiGroups: ["networking.k8s.io"]
  resources: ["ingresses"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
- apiGroups: ["networking.istio.io"]
  resources: ["virtualservices", "gateways", "destinationrules"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
# Nur lesend: Endpoints. Mit Schreibrecht könnte ein Service samt Ingress auf
# Pod-IPs in fremden Namespaces zeigen, und der Ingress-Controller würde den
# Traffic über die Namespace-Grenze leiten (CVE-2021-25740). EndpointSlices fehlen
# aus demselben Grund ganz.
- apiGroups: [""]
  resources: ["endpoints"]
  verbs: ["get", "list", "watch"]
# Nur lesend: alles, was die Isolation durchsetzt.
- apiGroups: ["networking.k8s.io"]
  resources: ["networkpolicies"]
  verbs: ["get", "list", "watch"]
- apiGroups: [""]
  resources: ["resourcequotas", "limitranges"]
  verbs: ["get", "list", "watch"]
- apiGroups: ["security.istio.io"]
  resources: ["peerauthentications", "authorizationpolicies"]
  verbs: ["get", "list", "watch"]
- apiGroups: ["networking.istio.io"]
  resources: ["sidecars", "serviceentries"]
  verbs: ["get", "list", "watch"]
EOF

# Gebundene Tokens hängen an der UID des ServiceAccount. Wird er gelöscht und neu
# angelegt, sind alle bisher ausgestellten Tokens ungültig.
if [[ "$ROTATE_TOKEN" == "true" ]]; then
    echo "Lege ServiceAccount '$SA_NAME' neu an (bisherige Tokens werden nach etwa 10 s ungültig)..."
    kubectl delete serviceaccount "$SA_NAME" -n "$NAMESPACE" --ignore-not-found --wait=true >/dev/null
fi

echo "Erstelle ServiceAccount '$SA_NAME' mit RoleBinding auf 'closed-namespace-admin'..."
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ServiceAccount
metadata:
  name: $SA_NAME
  namespace: $NAMESPACE
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${SA_NAME}-binding
  namespace: $NAMESPACE
subjects:
- kind: ServiceAccount
  name: $SA_NAME
  namespace: $NAMESPACE
roleRef:
  kind: ClusterRole
  name: closed-namespace-admin
  apiGroup: rbac.authorization.k8s.io
EOF

# ---------------------------------------------------------------------------
# f) kubeconfig für den ServiceAccount
# ---------------------------------------------------------------------------
echo "Erstelle kubeconfig für '$SA_NAME'..."
mkdir -p "$SCRIPT_DIR/namespaces"

CLUSTER_NAME=$(kubectl config view --minify -o jsonpath='{.contexts[0].context.cluster}')
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
# --flatten bettet eine per Dateipfad referenzierte CA (certificate-authority:) als
# certificate-authority-data ein, so dass beide Varianten hier ankommen.
CA_DATA=$(kubectl config view --minify --flatten \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
if [[ -z "$CA_DATA" ]]; then
    die "Die aktuelle kubeconfig enthält für Cluster '$CLUSTER_NAME' keine CA (z. B. insecure-skip-tls-verify), keine kubeconfig geschrieben"
fi
CA_FILE=$(mktemp /tmp/create-namespace-ca-XXXXXX.crt)
trap 'rm -f "$CA_FILE"' EXIT
base64 -d <<<"$CA_DATA" > "$CA_FILE"
TOKEN=$(kubectl create token "$SA_NAME" -n "$NAMESPACE" --duration=8760h)

KUBECONFIG="$KUBECONFIG_OUT" kubectl config set-cluster "$CLUSTER_NAME" \
    --server="$SERVER" --certificate-authority="$CA_FILE" --embed-certs=true >/dev/null
KUBECONFIG="$KUBECONFIG_OUT" kubectl config set-credentials "$SA_NAME" \
    --token="$TOKEN" >/dev/null
KUBECONFIG="$KUBECONFIG_OUT" kubectl config set-context "$NAMESPACE" \
    --cluster="$CLUSTER_NAME" --user="$SA_NAME" --namespace="$NAMESPACE" >/dev/null
KUBECONFIG="$KUBECONFIG_OUT" kubectl config use-context "$NAMESPACE" >/dev/null
chmod 600 "$KUBECONFIG_OUT"

echo ""
echo "Namespace '$NAMESPACE' erstellt und isoliert (Modus: $MODE)."
if [[ "$KINDNET_ENFORCES" == "false" ]]; then
    echo "  ACHTUNG: Dieser kind-Cluster setzt NetworkPolicy nicht durch (altes kindnet)."
fi
echo "  kubeconfig: namespaces/${NAMESPACE}.kubeconfig (Token 1 Jahr gültig)"
echo "    KUBECONFIG=namespaces/${NAMESPACE}.kubeconfig kubectl get pods"
echo "  Hintergrund und Einschränkungen: readme.md"

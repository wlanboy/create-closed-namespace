#!/bin/bash
set -euo pipefail

# Legt einen isolierten Namespace an:
#   a) Namespace
#   b) Mesh/Ingress-Anbindung (Istio-Injection ODER Traefik, siehe unten)
#   c) ResourceQuota + LimitRange
#   d) NetworkPolicy Default-Deny (Ingress+Egress) + Egress-Lockdown
#      (Zugriff von außen verboten, Zugriff nach außen verboten,
#       außer optional auf eine explizit erlaubte externe Domain)
#   e) Pod Security Admission "restricted" (non-root, keine Capabilities,
#      kein Privilege-Escalation, seccomp)
#   f) Eigener ServiceAccount (RoleBinding auf die eingeschränkte ClusterRole
#      "closed-namespace-admin", nur im eigenen Namespace — kein Schreibzugriff auf
#      NetworkPolicy/ResourceQuota/LimitRange/Roles/RoleBindings, siehe unten)
#      + default-ServiceAccount ohne Token-Automount
#   g) kubectl-Config für den ServiceAccount unter namespaces/<namespace>.kubeconfig
#      (enthält ein Secret-Token, wird über .gitignore von git ausgeschlossen)
#
# b) + Teile von d) werden je nach Ingress-Lösung an ein Sub-Skript delegiert:
#   --istio (Default)  -> create-namespace-istio.sh   (Mesh, mTLS, ServiceEntry)
#   --traefik           -> create-namespace-traefik.sh (reiner Ingress, nur NetworkPolicy)
# Details/Einschränkungen der jeweiligen Variante stehen in den Sub-Skripten und
# werden am Ende von diesen mit ausgegeben.
#
# Funktioniert gegen kind- UND k3s-Cluster (reine kubectl-Aufrufe), die tatsächliche
# Durchsetzung von d) unterscheidet sich aber je nach CNI — siehe Ausgabe am Skriptende:
#   - kind (kindnet):  NetworkPolicy wird NICHT durchgesetzt.
#   - k3s (Flannel + kube-router-Controller): NetworkPolicy wird durchgesetzt.
#
# Istio/Traefik wird automatisch anhand des laufenden Clusters erkannt (istiod in
# istio-system bzw. traefik-Deployment im traefik-Namespace); mit --istio/--traefik
# lässt sich das übersteuern. Ist der aktuelle kubectl-Context ein kind-Cluster
# (Context-Präfix "kind-"), erscheint eine Warnung mit Bestätigungsabfrage, da kind
# NetworkPolicy nicht durchsetzt (siehe oben) — Default-Annahme ist sonst k3s.
#
# Nutzung:
#   ./create-namespace.sh [--istio|--traefik] [--expose-ingress] [--yes] <namespace> [external-domain]
#
# --istio             Erzwingt Istio-Mesh statt Auto-Erkennung. Isolation zusätzlich
#                      über mTLS STRICT + AuthorizationPolicy + Sidecar REGISTRY_ONLY.
# --traefik           Erzwingt Traefik statt Auto-Erkennung. Isolation ausschließlich
#                      über NetworkPolicy (siehe CNI-Hinweis oben).
# --expose-ingress    Erlaubt zusätzlich Traffic vom jeweiligen Ingress-Namespace
#                      (istio-ingress bzw. traefik) — nötig, wenn im Namespace ein
#                      Dienst öffentlich gehostet wird. Ohne dieses Flag bleibt der
#                      Namespace vollständig isoliert.
# --yes               Überspringt die kind-Bestätigungsabfrage (für Automatisierung).
#
# Beispiel:
#   ./create-namespace.sh payments
#   ./create-namespace.sh --traefik --expose-ingress shop api.stripe.com
#   ./create-namespace.sh --istio payments api.stripe.com

MODE="auto"
EXPOSE_INGRESS="false"
ASSUME_YES="false"
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --istio)
            MODE="istio"
            ;;
        --traefik)
            MODE="traefik"
            ;;
        --expose-ingress)
            EXPOSE_INGRESS="true"
            ;;
        --yes|-y)
            ASSUME_YES="true"
            ;;
        *)
            ARGS+=("$arg")
            ;;
    esac
done
set -- "${ARGS[@]}"

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Nutzung: $0 [--istio|--traefik] [--expose-ingress] [--yes] <namespace> [external-domain]"
    echo "Beispiel: $0 --traefik --expose-ingress shop api.stripe.com"
    exit 1
fi

NAMESPACE="$1"
EXTERNAL_DOMAIN="${2:-}"
REGISTRY_NAMESPACE="registry"
SA_NAME="${NAMESPACE}-admin"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KUBECONFIG_OUT="$SCRIPT_DIR/namespaces/${NAMESPACE}.kubeconfig"

if ! [[ "$NAMESPACE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
    echo "Fehler: '$NAMESPACE' ist kein gültiger Kubernetes-Namespace-Name"
    exit 1
fi

if ! command -v kubectl &>/dev/null; then
    echo "Fehler: kubectl ist nicht installiert"
    exit 1
fi

# ---------------------------------------------------------------------------
# Cluster-Erkennung: kind erfordert Bestätigung (NetworkPolicy wird nicht
# durchgesetzt), Default-Annahme ist sonst k3s.
# ---------------------------------------------------------------------------
CURRENT_CONTEXT=$(kubectl config current-context)
if [[ "$CURRENT_CONTEXT" == kind-* ]]; then
    echo "WARNUNG: Aktueller kubectl-Context '$CURRENT_CONTEXT' sieht nach einem"
    echo "kind-Cluster aus. kind setzt NetworkPolicy standardmäßig NICHT durch"
    echo "(kindnet, siehe kind-local.yaml: disableDefaultCNI: false) — im"
    echo "--traefik-Modus ist der Namespace damit faktisch NICHT isoliert, im"
    echo "--istio-Modus greift die Isolation nur über den Sidecar (Defense-in-Depth"
    echo "über NetworkPolicy fehlt)."
    if [[ "$ASSUME_YES" != "true" ]]; then
        read -r -p "Trotzdem fortfahren? [y/N] " CONFIRM
        case "$CONFIRM" in
            y|Y|yes|Yes|j|J|ja|Ja)
                ;;
            *)
                echo "Abgebrochen."
                exit 1
                ;;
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
    kubectl get deployment traefik -n traefik &>/dev/null && TRAEFIK_FOUND="true"

    if [[ "$ISTIO_FOUND" == "true" && "$TRAEFIK_FOUND" == "true" ]]; then
        echo "Fehler: Sowohl istiod (Namespace istio-system) als auch traefik (Namespace traefik)"
        echo "        gefunden — bitte explizit mit --istio oder --traefik wählen."
        exit 1
    elif [[ "$ISTIO_FOUND" == "true" ]]; then
        MODE="istio"
        echo "Erkannt: istiod läuft in istio-system → Modus 'istio'."
    elif [[ "$TRAEFIK_FOUND" == "true" ]]; then
        MODE="traefik"
        echo "Erkannt: traefik läuft im Namespace traefik → Modus 'traefik'."
    else
        echo "Fehler: Weder istiod (Namespace istio-system) noch traefik (Namespace traefik)"
        echo "        gefunden. Erst Istio (install-istio.sh) oder Traefik"
        echo "        (traefik/install-traefik.sh) installieren, oder Modus explizit mit"
        echo "        --istio/--traefik erzwingen."
        exit 1
    fi
fi

SUBSCRIPT="$SCRIPT_DIR/create-namespace-${MODE}.sh"
if [[ ! -x "$SUBSCRIPT" ]]; then
    echo "Fehler: $SUBSCRIPT nicht gefunden oder nicht ausführbar"
    exit 1
fi

# ---------------------------------------------------------------------------
# a) Namespace + e) Pod Security Admission (restricted)
# ---------------------------------------------------------------------------
echo "Erstelle Namespace '$NAMESPACE' (Modus: $MODE) mit Pod Security Admission (restricted)..."
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: $NAMESPACE
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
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
    requests.cpu: "2"
    requests.memory: 2Gi
    requests.ephemeral-storage: 4Gi
    limits.cpu: "4"
    limits.memory: 4Gi
    limits.ephemeral-storage: 8Gi
    pods: "20"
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
    # Istios injizierter Envoy-Sidecar setzt standardmäßig limits.cpu=2/limits.memory=1Gi
    # (global.proxy.resources) — max muss das abdecken, sonst wird JEDER Pod in einem
    # istio-injizierten Namespace vom LimitRange-Admission-Webhook abgelehnt.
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
# d) NetworkPolicy: Default-Deny + minimal notwendige Ausnahmen (gemeinsamer Teil,
#    unabhängig von Istio/Traefik: Intra-Namespace, DNS, lokale Registry)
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
      port: 5000
EOF

# ---------------------------------------------------------------------------
# b) + d) Mesh/Ingress-spezifischer Teil: an Sub-Skript delegiert
# ---------------------------------------------------------------------------
echo ""
echo "Führe $SUBSCRIPT aus..."
"$SUBSCRIPT" "$NAMESPACE" "$EXPOSE_INGRESS" "$EXTERNAL_DOMAIN"
echo ""

# ---------------------------------------------------------------------------
# f) Eigener ServiceAccount statt default-SA
# ---------------------------------------------------------------------------
echo "Deaktiviere Token-Automount für die default-ServiceAccount..."
kubectl patch serviceaccount default -n "$NAMESPACE" \
    -p '{"automountServiceAccountToken": false}'

echo "Erstelle ClusterRole 'closed-namespace-admin' (eingeschränkt statt der eingebauten 'admin'-Rolle)..."
# Die eingebaute ClusterRole "admin" erlaubt u.a. Schreibzugriff auf NetworkPolicies
# und auf Roles/RoleBindings im eigenen Namespace (inkl. "escalate"/"bind") — eine
# damit ausgestattete ServiceAccount könnte also ihre eigene Isolation aufheben
# oder sich über neue RoleBindings zusätzliche Rechte verschaffen. Diese Rolle hier
# deckt die üblichen Workload-Ressourcen vollständig ab, lässt isolationsrelevante
# Ressourcen (NetworkPolicy, ResourceQuota/LimitRange, Istio mTLS/AuthorizationPolicy/
# Sidecar/ServiceEntry) aber nur lesend zu und lässt Roles/RoleBindings/ClusterRoles
# komplett weg (keine RBAC-Selbstbedienung im Namespace).
cat <<EOF | kubectl apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: closed-namespace-admin
rules:
- apiGroups: [""]
  resources: ["pods", "pods/log", "pods/exec", "pods/portforward", "services", "endpoints", "configmaps", "secrets", "persistentvolumeclaims", "serviceaccounts", "events"]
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
# Nur lesend: NetworkPolicy/ResourceQuota/LimitRange sowie die Istio-Ressourcen,
# die die Isolation durchsetzen (PeerAuthentication/AuthorizationPolicy/Sidecar/
# ServiceEntry) — verhindert, dass der Namespace-eigene ServiceAccount seine
# eigene Isolation lockert oder aufhebt.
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

echo "Erstelle ServiceAccount '$SA_NAME' mit eingeschränkten Admin-Rechten (nur im Namespace '$NAMESPACE')..."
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
# g) kubectl-Config für den ServiceAccount schreiben
# ---------------------------------------------------------------------------
echo "Erstelle kubectl-Config für '$SA_NAME' unter namespaces/${NAMESPACE}.kubeconfig..."
mkdir -p "$SCRIPT_DIR/namespaces"

CLUSTER_NAME=$(kubectl config view --minify -o jsonpath='{.contexts[0].context.cluster}')
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
CA_FILE=$(mktemp /tmp/create-namespace-ca-XXXXXX.crt)
kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
    | base64 -d > "$CA_FILE"
TOKEN=$(kubectl create token "$SA_NAME" -n "$NAMESPACE" --duration=8760h)

KUBECONFIG="$KUBECONFIG_OUT" kubectl config set-cluster "$CLUSTER_NAME" \
    --server="$SERVER" --certificate-authority="$CA_FILE" --embed-certs=true >/dev/null
KUBECONFIG="$KUBECONFIG_OUT" kubectl config set-credentials "$SA_NAME" \
    --token="$TOKEN" >/dev/null
KUBECONFIG="$KUBECONFIG_OUT" kubectl config set-context "$NAMESPACE" \
    --cluster="$CLUSTER_NAME" --user="$SA_NAME" --namespace="$NAMESPACE" >/dev/null
KUBECONFIG="$KUBECONFIG_OUT" kubectl config use-context "$NAMESPACE" >/dev/null
rm -f "$CA_FILE"
chmod 600 "$KUBECONFIG_OUT"

echo ""
echo "Namespace '$NAMESPACE' erstellt und isoliert (Modus: $MODE)."
echo ""
echo "WICHTIG — Unterschiede kind vs. k3s (CNI-abhängig):"
echo "  NetworkPolicy-Durchsetzung:"
echo "    - kind (kind-local.yaml: disableDefaultCNI: false → kindnet): setzt"
echo "      NetworkPolicy NICHT durch."
echo "    - k3s (cluster/install-k3s.sh, kein --disable-network-policy gesetzt):"
echo "      Flannel + der eingebaute kube-router-NetworkPolicy-Controller sind aktiv"
echo "      → NetworkPolicy wird hier tatsächlich durchgesetzt."
if [[ "$MODE" == "istio" ]]; then
    echo "    Im --istio-Modus ist das nur Defense-in-Depth: die tatsächliche Isolation"
    echo "    läuft zusätzlich über den Istio-Sidecar (mTLS STRICT, AuthorizationPolicy,"
    echo "    Sidecar REGISTRY_ONLY) — Details siehe Ausgabe von create-namespace-istio.sh."
else
    echo "    Im --traefik-Modus gibt es diese Zusatzschicht NICHT — auf kind ist der"
    echo "    Namespace damit faktisch NICHT isoliert (siehe Ausgabe von"
    echo "    create-namespace-traefik.sh)."
fi
echo "  Lokale Registry (Namespace '$REGISTRY_NAMESPACE', Port 5000):"
echo "    - kind: ExternalName-Service auf einen Docker-Container außerhalb des"
echo "      Cluster-Netzes (siehe install-registry-kindhost.sh). Die"
echo "      allow-registry-egress-NetworkPolicy greift hier nicht (kein Pod im"
echo "      Namespace '$REGISTRY_NAMESPACE'); node-seitige Image-Pulls über containerd"
echo "      sind davon ohnehin nicht betroffen."
echo "    - k3s: echte Deployment/PVC-Registry im Namespace '$REGISTRY_NAMESPACE'"
echo "      (siehe cluster/install-registry.sh). Hier greift die NetworkPolicy real —"
echo "      ohne die allow-registry-egress-Regel könnten Build-Pods (Tekton/Kaniko)"
echo "      dort nicht mehr pushen/pullen."
echo "  Identisch auf kind und k3s: ResourceQuota/LimitRange und RBAC"
echo "    (ServiceAccount/RoleBinding) — reine K8s-APIs, ohne CNI-Abhängigkeit."
if [[ "$MODE" == "traefik" ]]; then
    echo "  - Pod Security Admission 'restricted' ist am Namespace aktiv: Workloads müssen"
    echo "    non-root laufen, dürfen keine Capabilities hinzufügen, kein Privilege-Escalation"
    echo "    nutzen und brauchen ein seccompProfile (RuntimeDefault). Pods, die dagegen"
    echo "    verstoßen, werden vom API-Server abgelehnt."
else
    echo "  - Pod Security Admission wurde von create-namespace-istio.sh auf 'privileged'"
    echo "    (= keine PSA-Durchsetzung) HERABGESTUFT: Istios istio-init-Initcontainer"
    echo "    braucht NET_ADMIN/NET_RAW, was weder 'restricted' noch 'baseline' erlauben"
    echo "    (verifiziert). Die Isolation läuft hier stattdessen über mTLS/"
    echo "    AuthorizationPolicy/Sidecar REGISTRY_ONLY — siehe Ausgabe oben."
fi
echo "  - default-ServiceAccount im Namespace hat keinen Token-Automount mehr."
echo "    Stattdessen: ServiceAccount '$SA_NAME' mit ClusterRole 'closed-namespace-admin',"
echo "    gebunden nur innerhalb von '$NAMESPACE' (RoleBinding, kein ClusterRoleBinding) —"
echo "    kein Zugriff auf 'default' oder andere Namespaces. Die Rolle ist enger als die"
echo "    eingebaute 'admin'-ClusterRole: kein Schreibzugriff auf NetworkPolicy/"
echo "    ResourceQuota/LimitRange/Roles/RoleBindings, damit die eigene Isolation nicht"
echo "    durch den Namespace-Owner selbst aufgehoben werden kann."
echo "  - kubectl-Config geschrieben nach: namespaces/${NAMESPACE}.kubeconfig"
echo "    Token ist 1 Jahr gültig (kubectl create token --duration=8760h), danach"
echo "    Skript erneut ausführen, um die Datei zu erneuern (Zugriff wird jedes"
echo "    Mal neu erstellt, ist also idempotent)."
echo "    Nutzung: KUBECONFIG=namespaces/${NAMESPACE}.kubeconfig kubectl get pods"
echo ""
echo "Prüfen mit:"
echo "  kubectl get namespace $NAMESPACE -o jsonpath='{.metadata.labels}'"
echo "  kubectl get networkpolicy,resourcequota,limitrange -n $NAMESPACE"
echo "  kubectl get sa,rolebinding -n $NAMESPACE"

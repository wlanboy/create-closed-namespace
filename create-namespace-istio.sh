#!/bin/bash
set -euo pipefail

# Istio-spezifischer Teil von create-namespace.sh — wird von dort aufgerufen,
# kann aber auch eigenständig gegen einen bereits mit create-namespace.sh
# erstellten Namespace laufen.
#
# Setzt:
#   - istio-injection=enabled Label am Namespace
#   - Pod Security Admission auf "privileged" herabgestuft (siehe Warnung unten!)
#   - ValidatingAdmissionPolicy als Kompensationskontrolle für die PSA-Herabstufung
#     (blockt hostNetwork/hostPID/hostIPC/hostPath/privileged, erlaubt nur Baseline-
#     Capabilities; NET_ADMIN/NET_RAW nur für Istios injizierten Init-Container) —
#     sofern vom Cluster unterstützt (K8s >= 1.30)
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

# Kompensationskontrolle für die PSA-Herabstufung: PSA "privileged" bedeutet KEINE
# Durchsetzung mehr — ohne Gegenmaßnahme könnte jeder Pod in diesem Namespace
# hostNetwork/hostPID/hostIPC/hostPath oder privilegierte Container nutzen und vom
# Namespace auf den Node ausbrechen. ValidatingAdmissionPolicy (nativ im API-Server,
# keine zusätzliche Komponente wie Kyverno/OPA nötig) blockt das gezielt, erlaubt
# NET_ADMIN/NET_RAW aber weiterhin für den Istio-init-Initcontainer. Erfordert
# Kubernetes >= 1.30 (GA) bzw. aktiviertes Feature-Gate auf älteren Versionen —
# wird das nicht unterstützt, bleibt PSA ohne Kompensationskontrolle (Warnung unten).
echo "Prüfe Unterstützung für ValidatingAdmissionPolicy (Kompensationskontrolle für PSA=privileged)..."
if kubectl api-resources --api-group=admissionregistration.k8s.io 2>/dev/null | grep -q '^validatingadmissionpolicies[[:space:]]'; then
    echo "Erstelle ValidatingAdmissionPolicy (blockt hostNetwork/hostPID/hostIPC/hostPath/privileged,"
    echo "nur Baseline-Capabilities; NET_ADMIN/NET_RAW nur für Istios Init-Container)..."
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
  # Capabilities, die PSA "baseline" zusätzlich erlaubt — mehr soll auch hier nicht gehen.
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
  # Capabilities: nur das Baseline-Set, NET_ADMIN/NET_RAW zusätzlich ausschließlich für
  # die Init-Container, die Istio selbst injiziert. Der Name allein ist kein Beweis
  # (jeder Pod kann einen Init-Container "istio-init" nennen) — deshalb muss der Pod
  # zusätzlich das Injection-Status-Annotation von Istio tragen. Auch das kann ein
  # Angreifer setzen, wenn er den Pod selbst schreibt; eine harte Lösung gibt es
  # nur mit istio-cni (dann braucht kein Container mehr NET_ADMIN).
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
EOF

    cat <<EOF | kubectl apply -f -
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
else
    echo "WARNUNG: ValidatingAdmissionPolicy wird von diesem Cluster nicht unterstützt"
    echo "         (Kubernetes < 1.30 oder Feature-Gate deaktiviert). PSA ist in diesem"
    echo "         Namespace auf 'privileged' herabgestuft, OHNE Kompensationskontrolle:"
    echo "         hostNetwork/hostPath/privileged-Pods sind hier technisch NICHT blockiert."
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
else
    # Erneuter Lauf ohne --expose-ingress: Freigabe aus einem früheren Lauf entfernen.
    kubectl delete networkpolicy allow-ingressgateway -n "$NAMESPACE" --ignore-not-found >/dev/null
fi
# Rest aus einem früheren Lauf im Traefik-Modus entfernen.
kubectl delete networkpolicy allow-ingress-traefik -n "$NAMESPACE" --ignore-not-found >/dev/null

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
apiVersion: networking.istio.io/v1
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
apiVersion: networking.istio.io/v1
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
    # kind ab v0.24) vom default-deny-all sonst geblockt (verifiziert: ohne diese
    # Regel schlägt curl mit "Broken pipe" fehl, weil Envoys Upstream-Verbindung
    # blockiert wird, obwohl ServiceEntry + REGISTRY_ONLY den Zugriff erlauben).
    #
    # IP-Pinning wie in create-namespace-traefik.sh (statt eines pauschalen
    # 0.0.0.0/0:443): Domain-Einschränkung läuft zwar bereits zuverlässig über
    # REGISTRY_ONLY + ServiceEntry, eine pauschale 0.0.0.0/0-Freigabe auf Port 443
    # ist damit zwar "nur" Transport-Plumbing, aber unnötig groß als Defense-in-
    # Depth-Schicht — sie würde auch Egress zu jedem anderen Ziel auf Port 443
    # durchlassen (z.B. Cloud-Metadata-Endpunkte, falls dort exponiert), ohne dass
    # ServiceEntry/REGISTRY_ONLY das auf NetworkPolicy-Ebene abfangen. Mehrfach-
    # Auflösung + Merge wie beim Traefik-Modus schränkt das ein; WARNUNG: Domains
    # mit rotierenden IP-Pools (z.B. github.com) können dadurch weiterhin sporadisch
    # fehlschlagen, falls Envoys Resolver eine nicht gesampelte IP trifft — bei
    # Bedarf Skript erneut ausführen (idempotent), siehe auch die Warnung in
    # create-namespace-traefik.sh.
    echo "Löse '$EXTERNAL_DOMAIN' auf, um eine IP-basierte Egress-NetworkPolicy zu bauen..."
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

    echo "Erlaube Egress auf die aufgelösten IPs von '$EXTERNAL_DOMAIN' (Port 443/TCP) —"
    echo "die eigentliche Domain-Einschränkung erfolgt zuverlässig über REGISTRY_ONLY +"
    echo "ServiceEntry, diese NetworkPolicy ist zusätzliches Defense-in-Depth..."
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
    # Erneuter Lauf ohne external-domain: Freigaben aus einem früheren Lauf entfernen.
    kubectl delete serviceentry allow-external-domain -n "$NAMESPACE" --ignore-not-found >/dev/null
    kubectl delete networkpolicy allow-external-domain-egress -n "$NAMESPACE" --ignore-not-found >/dev/null
fi

echo ""
echo "Istio-Teil für Namespace '$NAMESPACE' abgeschlossen:"
echo "  - mTLS STRICT + AuthorizationPolicy + Sidecar REGISTRY_ONLY setzen die Isolation"
echo "    durch, unabhängig davon, ob die CNI NetworkPolicy selbst enforced (k3s und"
echo "    kind ab v0.24: ja — siehe Ausgabe von create-namespace.sh)."
echo "  - WICHTIG: Pod Security Admission ist hier auf 'privileged' herabgestuft (siehe"
echo "    Kopf-Kommentar dieses Skripts), weil istio-init NET_ADMIN/NET_RAW braucht und"
echo "    weder 'restricted' noch 'baseline' das zulassen. Die Isolation dieses Namespace"
echo "    hängt also VOLLSTÄNDIG an mTLS/AuthorizationPolicy/Sidecar, nicht an PSA."
if kubectl get validatingadmissionpolicy closed-namespace-istio-psa-guard &>/dev/null; then
    echo "    Kompensationskontrolle aktiv: ValidatingAdmissionPolicy blockt"
    echo "    hostNetwork/hostPID/hostIPC/hostPath/privileged (alle Container-Arten),"
    echo "    erlaubt nur Baseline-Capabilities; NET_ADMIN/NET_RAW nur für den von Istio"
    echo "    injizierten Init-Container."
else
    echo "    WARNUNG: Keine Kompensationskontrolle aktiv (ValidatingAdmissionPolicy nicht"
    echo "    unterstützt) — hostNetwork/hostPath/privileged-Pods sind hier NICHT blockiert."
fi
echo "  - ResourceQuota: Der injizierte Sidecar setzt ohne weitere Angaben"
echo "    limits.cpu=2/limits.memory=1Gi pro Pod. Mit dem Quota von create-namespace.sh"
echo "    (limits.cpu=4) passt so nur EIN Pod in den Namespace. Workloads sollten die"
echo "    Sidecar-Limits per Pod-Annotation verkleinern, z.B.:"
echo "      sidecar.istio.io/proxyCPU: 50m        sidecar.istio.io/proxyCPULimit: 200m"
echo "      sidecar.istio.io/proxyMemory: 64Mi    sidecar.istio.io/proxyMemoryLimit: 256Mi"
if [[ -n "$EXTERNAL_DOMAIN" ]]; then
    echo "  - Egress außerhalb des Mesh ist nur für '$EXTERNAL_DOMAIN' freigegeben (ServiceEntry"
    echo "    + IP-basierte NetworkPolicy — beide Schichten sind auf NetworkPolicy-"
    echo "    durchsetzenden Clustern (k3s, kind ab v0.24) nötig, siehe Skript-Kommentar)."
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

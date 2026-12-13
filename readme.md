# create-closed-namespace

Legt einen vollständig isolierten Kubernetes-Namespace an: Default-Deny-NetworkPolicies,
Pod Security Admission "restricted", ResourceQuota/LimitRange und ein eigener
ServiceAccount (statt der default-SA) samt kubeconfig. Je nach Cluster kommt
zusätzlich Istio-Mesh-Isolation (mTLS STRICT, AuthorizationPolicy, Sidecar
REGISTRY_ONLY) oder reine Traefik/NetworkPolicy-Isolation dazu.

Funktioniert gegen kind- und k3s-Cluster. Die tatsächliche Durchsetzung der
NetworkPolicies hängt von der CNI ab: k3s (Flannel mit kube-router) und kind ab
v0.24 (kindnetd ab v20240813) setzen sie durch, ältere kind-Versionen nicht.
`create-namespace.sh` liest die kindnetd-Version aus und fragt nur bei einem alten
kindnet nach. Details stehen in der Ausgabe der Skripte.

Im Istio-Modus stuft das Skript PSA auf "privileged" herab, weil der
`istio-init`-Container `NET_ADMIN`/`NET_RAW` braucht. Als Ausgleich blockt eine
ValidatingAdmissionPolicy hostNetwork/hostPID/hostIPC/hostPath und privilegierte
Container aller Art und lässt nur Baseline-Capabilities zu. `NET_ADMIN`/`NET_RAW`
gibt es nur für den Init-Container, den Istio selbst injiziert.

## Voraussetzungen

- `bash`, `kubectl` und `getent` (für die Auflösung der externen Domain)
- ein kubectl-Context mit Cluster-Admin-Rechten, weil das Skript eine
  ClusterRole und im Istio-Modus eine ValidatingAdmissionPolicy anlegt
- kind oder k3s mit installiertem Istio (`istiod` in `istio-system`) oder
  Traefik (Deployment `traefik` im Namespace `traefik`)
- für die ValidatingAdmissionPolicy im Istio-Modus Kubernetes ab 1.30. Auf
  älteren Clustern läuft das Skript weiter, warnt aber, dass PSA dann ohne
  Ausgleich auf "privileged" steht.

## Skripte

| Skript | Zweck |
|--------|-------|
| `create-namespace.sh` | Haupteinstieg: Namespace, PSA, ResourceQuota/LimitRange, gemeinsame NetworkPolicies, RBAC/kubeconfig. Delegiert den Mesh/Ingress-Teil an eines der beiden Sub-Skripte. |
| `create-namespace-istio.sh` | Istio-spezifischer Teil (istio-injection-Label, PeerAuthentication, AuthorizationPolicy, Sidecar, ServiceEntry). Wird von `create-namespace.sh` aufgerufen, kann aber auch eigenständig gegen einen bestehenden Namespace laufen. |
| `create-namespace-traefik.sh` | Traefik-spezifischer Teil (NetworkPolicy für Ingress/Egress, kein Mesh/mTLS). Wird von `create-namespace.sh` aufgerufen, kann aber auch eigenständig laufen. |

Ob Istio oder Traefik verwendet wird, erkennt `create-namespace.sh` automatisch
anhand des laufenden Clusters (istiod in `istio-system` bzw. `traefik`-Deployment
im Namespace `traefik`); mit `--istio`/`--traefik` lässt sich das erzwingen.
Laufen beide oder keines von beiden, bricht das Skript ohne Flag ab.

Die Sub-Skripte erwarten Positionsargumente statt Flags:

```
./create-namespace-istio.sh   <namespace> <expose-ingress:true|false> [external-domain]
./create-namespace-traefik.sh <namespace> <expose-ingress:true|false> [external-domain]
```

## Nutzung

```
./create-namespace.sh [--istio|--traefik] [--expose-ingress] [--yes] <namespace> [external-domain]
```

- `--istio` / `--traefik`: Erzwingt den Modus statt Auto-Erkennung.
- `--expose-ingress`: Erlaubt zusätzlich Traffic vom jeweiligen Ingress-Namespace
  (`istio-ingress` bzw. `traefik`), nötig für öffentlich gehostete Dienste. Ohne
  dieses Flag bleibt der Namespace vollständig isoliert.
- `--yes` / `-y`: Überspringt die Bestätigungsabfrage bei kind-Clustern mit altem
  kindnet (für Automatisierung).
- `<namespace>`: Name des anzulegenden Namespace (muss gültiger k8s-Name sein).
- `[external-domain]`: Optionale externe Domain, für die Egress auf Port 443
  erlaubt wird. Es ist genau eine Domain möglich.

Beispiele:

```
./create-namespace.sh payments
./create-namespace.sh --traefik --expose-ingress shop api.stripe.com
./create-namespace.sh --istio payments api.stripe.com
```

Der ServiceAccount-Zugriff wird nach `namespaces/<namespace>.kubeconfig`
geschrieben (600, per .gitignore von git ausgeschlossen):

```
KUBECONFIG=namespaces/<namespace>.kubeconfig kubectl get pods
```

Das Token ist ein Jahr gültig (`kubectl create token --duration=8760h`). Ein
erneuter Lauf des Skripts stellt ein neues Token aus und überschreibt die Datei.

Mit `--expose-ingress` ist nur der Netzwerkpfad vom Ingress-Namespace offen. Das
Routing selbst (Gateway und VirtualService bei Istio, IngressRoute oder Ingress
bei Traefik) legt der Namespace-Owner mit der kubeconfig selbst an.

### Erneut ausführen und Modus wechseln

Alle Skripte sind idempotent. Ein zweiter Lauf gleicht den Namespace an die
neuen Argumente an:

- ohne `--expose-ingress` entfernt er die Ingress-Freigabe eines früheren Laufs
- ohne `external-domain` entfernt er ServiceEntry und Egress-Freigabe
- ein Wechsel von Istio zu Traefik entfernt das `istio-injection`-Label, die
  Istio-spezifischen NetworkPolicies und das Binding der
  ValidatingAdmissionPolicy und setzt PSA wieder auf "restricted"
- ein Wechsel von Traefik zu Istio entfernt `allow-ingress-traefik`

PeerAuthentication, AuthorizationPolicy und Sidecar bleiben beim Wechsel zu
Traefik als Ressourcen liegen. Ohne injizierten Sidecar sind sie wirkungslos.

### Namespace entfernen

```
kubectl delete namespace <namespace>
kubectl delete validatingadmissionpolicybinding closed-namespace-istio-psa-guard-<namespace> --ignore-not-found
rm namespaces/<namespace>.kubeconfig
```

Das Binding ist cluster-weit und verschwindet nicht mit dem Namespace. Die
ClusterRole `closed-namespace-admin` und die ValidatingAdmissionPolicy
`closed-namespace-istio-psa-guard` teilen sich alle geschlossenen Namespaces;
sie bleiben stehen.

## Was angelegt wird

### Gemeinsamer Teil (beide Modi)

| Ressource | Inhalt |
|-----------|--------|
| Namespace | PSA-Labels `enforce`/`audit`/`warn` = `restricted` |
| ResourceQuota `<ns>-quota` | requests: 2 CPU, 2Gi RAM, 4Gi ephemeral; limits: 4 CPU, 4Gi RAM, 8Gi ephemeral; max. 20 Pods |
| LimitRange `<ns>-limits` | pro Container Default-Request 50m/64Mi, Default-Limit 200m/128Mi, Maximum 2 CPU/1Gi (deckt den Istio-Sidecar ab) |
| NetworkPolicy `default-deny-all` | blockt Ingress und Egress für alle Pods |
| NetworkPolicy `allow-intra-namespace` | Ingress und Egress innerhalb des Namespace |
| NetworkPolicy `allow-dns-egress` | Egress nach `kube-system`, Port 53 UDP/TCP |
| NetworkPolicy `allow-registry-egress` | Egress zum Namespace `registry`, Port 5000 (lokale Registry) |
| ServiceAccount `default` | `automountServiceAccountToken: false` |
| ServiceAccount `<ns>-admin` | eigener Zugang für den Namespace-Owner, ebenfalls ohne Automount |
| RoleBinding `<ns>-admin-binding` | bindet `<ns>-admin` nur im eigenen Namespace an `closed-namespace-admin` |
| ClusterRole `closed-namespace-admin` | siehe [RBAC](#rbac) |

### Istio-Modus

| Ressource | Inhalt |
|-----------|--------|
| Namespace-Labels | `istio-injection=enabled`, PSA auf `privileged` |
| ValidatingAdmissionPolicy `closed-namespace-istio-psa-guard` + Binding je Namespace | Ausgleich für die PSA-Herabstufung, siehe unten |
| NetworkPolicy `allow-istio-controlplane-egress` | Egress nach `istio-system`, Ports 15012/15014 (istiod) |
| NetworkPolicy `allow-ingressgateway` | nur mit `--expose-ingress`: Ingress aus `istio-ingress` |
| PeerAuthentication `default` | mTLS STRICT |
| AuthorizationPolicy `allow-same-namespace-only` | nur Quellen aus dem eigenen Namespace, mit `--expose-ingress` zusätzlich `istio-ingress` |
| Sidecar `default` | `outboundTrafficPolicy: REGISTRY_ONLY` |
| ServiceEntry `allow-external-domain` | nur mit Domain: Host auf Port 443 (TLS) |
| NetworkPolicy `allow-external-domain-egress` | nur mit Domain: Egress auf die aufgelösten IPs, Port 443 |

Die NetworkPolicy für die Domain ist auch im Istio-Modus nötig, weil Envoy die
Verbindung zur externen IP selbst aufbaut. Auf einer durchsetzenden CNI würde
`default-deny-all` sie sonst blocken. Die eigentliche Einschränkung auf die
Domain leisten ServiceEntry und REGISTRY_ONLY.

### Traefik-Modus

| Ressource | Inhalt |
|-----------|--------|
| NetworkPolicy `allow-ingress-traefik` | nur mit `--expose-ingress`: Ingress aus `traefik` |
| NetworkPolicy `allow-external-domain-egress` | nur mit Domain: Egress auf die aufgelösten IPs, Port 443 |

Traefik ist ein reiner Ingress-Controller. Es gibt kein mTLS, keine L7-Policies
und keine FQDN-basierte Egress-Kontrolle; die Isolation hängt vollständig an
der NetworkPolicy und damit an der CNI.

## Sicherheitsmodell

### RBAC

Die eingebaute ClusterRole `admin` erlaubt Schreibzugriff auf NetworkPolicies
sowie auf Roles und RoleBindings im eigenen Namespace. Ein ServiceAccount mit
dieser Rolle könnte seine eigene Isolation aufheben. `closed-namespace-admin`
ist deshalb enger:

- Vollzugriff auf übliche Workload-Ressourcen: Pods (inkl. log, exec,
  portforward), Services, ConfigMaps, Secrets, PVCs, ServiceAccounts,
  Deployments, StatefulSets, DaemonSets, Jobs, CronJobs, HPAs, PDBs, Ingresses,
  VirtualServices, Gateways, DestinationRules
- nur lesend: NetworkPolicies, ResourceQuota, LimitRange, PeerAuthentication,
  AuthorizationPolicy, Sidecar, ServiceEntry
- kein Zugriff auf Roles, RoleBindings und ClusterRoles

### PSA im Istio-Modus

Die klassische Sidecar-Injection fügt den Init-Container `istio-init` ein, der
`NET_ADMIN`/`NET_RAW` für die iptables-Umleitung braucht. Weder "restricted"
noch "baseline" lassen das zu, also stuft das Istio-Skript PSA auf
"privileged" herab. Die ValidatingAdmissionPolicy prüft stattdessen bei
CREATE und UPDATE von Pods und `pods/ephemeralcontainers` (`kubectl debug`):

- kein `hostNetwork`, `hostPID`, `hostIPC`, keine `hostPath`-Volumes
- keine privilegierten Container, auch nicht als Init- oder Ephemeral-Container
- nur die Capabilities, die PSA "baseline" erlaubt
- `NET_ADMIN`/`NET_RAW` nur für Init-Container namens `istio-init` oder
  `istio-validation` in Pods mit der Annotation `sidecar.istio.io/status`

Zur verbleibenden Lücke siehe [Einschränkungen](#einschränkungen).

## Tests

Die Tests liegen unter [tests/](tests/) und laufen als Integrationstests gegen
einen echten, laufenden Cluster (kind oder k3s), und zwar gegen den aktuellen
kubectl-Context. Sie legen echte Test-Namespaces mit Prefix `cnstest-` an und
räumen diese am Ende wieder auf.

```
./tests/test-create-namespace.sh
```

Das ist der Haupttest: Er deckt den gemeinsamen, modusunabhängigen Teil ab
(PSA, ResourceQuota/LimitRange, gemeinsame NetworkPolicies, RBAC/kubeconfig,
gesperrter Egress zum API-Server, Auto-Erkennung, Idempotenz, Validierung) und
ruft anschließend die beiden Subtests auf:

- `tests/test-create-namespace-istio.sh`: Istio-Isolation inkl.
  ValidatingAdmissionPolicy und echter Pod-Konnektivität (übersprungen, falls
  kein istiod im Cluster läuft).
- `tests/test-create-namespace-traefik.sh`: Traefik/NetworkPolicy-Isolation
  inkl. echter Pod-Konnektivität (läuft auch ohne installiertes Traefik, testet
  dann nur die reine Ressourcenerzeugung).

Die Konnektivitätstests prüfen `github.com` als erlaubte und `example.org` als
gesperrte Domain. Auf kind mit altem kindnet sind die Ergebnisse im
Traefik-Modus nicht aussagekräftig, weil dort keine NetworkPolicy greift.

Beide Subtests können auch eigenständig ausgeführt werden. Gemeinsame
Hilfsfunktionen (Assertions, Testpod-Deployment) liegen in
`tests/test-lib.sh` und werden von den drei Testskripten eingebunden.

Nicht abgedeckt sind die Fehlerpfade "weder Istio noch Traefik" bzw. "beide
gefunden" und die Bestätigungsabfrage bei altem kindnet, weil sie die laufende
Cluster-Installation verändern würden.

Externe Hostnamen fragen die Tests als FQDN mit abschließendem Punkt an
(`https://github.com.`). kind übernimmt die Search-Domains des Hosts, und
manche DNS-Server beantworten `<name>.<search-domain>` mit NOERROR statt
NXDOMAIN. Dann löst der musl-Resolver im curl-Image den eigentlichen Namen nie auf.

### Erweiterter Test mit httptester

[integration-tests/test-httptester.sh](integration-tests/test-httptester.sh)
startet echte Anwendungs-Pods ([httptester](https://github.com/wlanboy/httptester))
in geschlossenen Namespaces und löst die Verbindungen über deren Web-API aus.
Geprüft werden je Modus:

| Verbindung | Erwartung |
|------------|-----------|
| Intra-Namespace (client → app) | erlaubt |
| DNS aus dem geschlossenen Namespace | erlaubt |
| Egress auf die erlaubte Domain (`github.com`) | erlaubt |
| Egress auf eine andere Domain (`example.org`) | blockiert |
| Egress in einen anderen Namespace | blockiert |
| Egress zum Kubernetes-API-Server | blockiert |
| Ingress aus einem anderen Namespace | blockiert |
| Ingress über den Ingress-Namespace (`--expose-ingress`) | erlaubt |
| derselbe Ingress nach erneutem Lauf ohne Flag | blockiert |
| root-Pod im Traefik-Modus (PSA "restricted") | abgelehnt |

Im Istio-Modus läuft der Ingress über den echten `istio-ingressgateway`
(Gateway und VirtualService, Zugriff per `kubectl port-forward` auf einen freien
lokalen Port). Ohne installiertes Traefik übernimmt ein httptester im Namespace
`traefik` die Rolle des Ingress-Controllers (nur wenn es diesen Namespace noch
nicht gibt). Der Istio-Teil läuft nur, wenn istiod im Cluster läuft.

Das Image wird lokal gebaut und in den Cluster geladen:

```
docker build -t http-tester:local ~/git/httptester
kind load docker-image http-tester:local --name <cluster>
./integration-tests/test-httptester.sh
```

Ein anderes Image lässt sich mit `HTTPTESTER_IMAGE=<image>` setzen.

## Einschränkungen

### Kein Zugriff auf den API-Server

Kein Egress-Pfad zum Kubernetes-API-Server vorgesehen. Die gemeinsamen
NetworkPolicies (`default-deny-all` + Ausnahmen für Intra-Namespace, DNS nach
`kube-system`, Registry) erlauben keinen Zugriff auf die `kubernetes`-Service-IP
(Namespace `default`). Workloads, die selbst per `kubectl`/Client-Go gegen die
Kubernetes-API sprechen müssen (z. B. Operatoren, CI-Runner), werden vom
`default-deny-all` stillschweigend geblockt, sofern die NetworkPolicy von der
CNI durchgesetzt wird (k3s und kind ab v0.24 ja, siehe oben).

Wer den Zugriff braucht, muss eine zusätzliche NetworkPolicy den Egress zur
`kubernetes.default.svc`-ClusterIP (Port 443) explizit erlauben. Test dazu:
[tests/test-create-namespace.sh](tests/test-create-namespace.sh), Test 1b.

### Verzögerte Durchsetzung auf kind

kindnet setzt die NetworkPolicies für einen neuen Pod erst nach einigen
Sekunden durch. Gemessen auf kind v0.33: Direkt nach dem Start war der
API-Server aus dem Pod noch erreichbar, nach etwa 6 Sekunden blockiert. Für
Workloads, die schon in den ersten Sekunden nichts erreichen dürfen, reicht das
nicht. Die Tests warten deshalb nach dem Pod-Start 10 Sekunden.

### Externe Domain über gepinnte IPs

Die NetworkPolicy für die externe Domain enthält die IPv4-Adressen, die das
Skript beim Lauf auflöst (fünf Abfragen, zusammengeführt). Domains mit
rotierenden IP-Pools wie `github.com` können später eine IP liefern, die nicht
in der Liste steht; die Verbindung schlägt dann sporadisch fehl. Ein erneuter
Lauf aktualisiert die Liste, behebt das aber nur für den Moment. Im
Traefik-Modus ist das die einzige Egress-Kontrolle. Im Istio-Modus übernimmt
die Domain-Einschränkung REGISTRY_ONLY, die Fehlschläge durch fehlende IPs
treten dort aber genauso auf.

Freigegeben wird nur Port 443, IPv6-Adressen werden nicht berücksichtigt.

### Lokale Registry

`allow-registry-egress` erwartet die Registry im Namespace `registry` auf
Port 5000. Auf kind ist das typischerweise ein ExternalName-Service auf einen
Docker-Container außerhalb des Clusters; dort greift die Regel nicht, und
Image-Pulls über containerd sind von NetworkPolicies ohnehin nicht betroffen.
Auf k3s mit einer Registry als Deployment im Namespace `registry` brauchen
Build-Pods (z. B. Kaniko) diese Regel zum Pushen und Pullen.

### Sidecar-Limits im Istio-Modus

Im Istio-Modus passt ohne weitere Angaben nur ein Pod in die ResourceQuota. Der
injizierte Sidecar setzt `limits.cpu=2`/`limits.memory=1Gi` pro Pod, das Quota
erlaubt `limits.cpu=4`. Workloads sollten die Sidecar-Limits per Annotation
verkleinern:

```yaml
metadata:
  annotations:
    sidecar.istio.io/proxyCPU: 50m
    sidecar.istio.io/proxyCPULimit: 200m
    sidecar.istio.io/proxyMemory: 64Mi
    sidecar.istio.io/proxyMemoryLimit: 256Mi
```

### Erkennung des Istio-Init-Containers

Die ValidatingAdmissionPolicy erkennt Istios Init-Container am Namen und an der
Annotation `sidecar.istio.io/status`. Wer einen Pod selbst schreibt, kann beides
setzen und so `NET_ADMIN`/`NET_RAW` bekommen. Diese Lücke schließt nur istio-cni,
weil dann kein Container mehr diese Capabilities braucht.

## Lizenz

Apache License 2.0, siehe [LICENSE](LICENSE).

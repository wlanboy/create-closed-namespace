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
kindnet nach. Im Traefik-Modus ist ein Namespace auf so einem Cluster faktisch nicht
isoliert, im Istio-Modus fehlt die NetworkPolicy-Schicht unter dem Sidecar.

Im Istio-Modus setzt das Skript PSA auf "privileged", weil der
`istio-init`-Container `NET_ADMIN`/`NET_RAW` braucht. Als Ausgleich blockt eine
ValidatingAdmissionPolicy hostNetwork/hostPID/hostIPC/hostPath und privilegierte
Container aller Art und lässt nur Baseline-Capabilities zu. `NET_ADMIN`/`NET_RAW`
gibt es nur für den Init-Container, den Istio selbst injiziert.

## Skripte

| Skript | Zweck |
|--------|-------|
| `create-namespace.sh` | Haupteinstieg: Namespace, PSA, ResourceQuota/LimitRange, gemeinsame NetworkPolicies, RBAC/kubeconfig. Delegiert den Mesh/Ingress-Teil an eines der beiden Sub-Skripte. |
| `create-namespace-istio.sh` | Istio-spezifischer Teil (istio-injection-Label, ValidatingAdmissionPolicies, PeerAuthentication, AuthorizationPolicy, Sidecar, externe Domain). Wird von `create-namespace.sh` aufgerufen, kann aber auch eigenständig gegen einen bestehenden Namespace laufen. |
| `create-namespace-traefik.sh` | Traefik-spezifischer Teil (NetworkPolicy für Ingress/Egress, kein Mesh/mTLS). Wird von `create-namespace.sh` aufgerufen, kann aber auch eigenständig laufen. |
| `delete-namespace.sh` | Löscht einen angelegten Namespace samt der Objekte außerhalb des Namespace (siehe [Löschen](#löschen)). |
| `lib.sh` | Gemeinsame Funktionen und Einstellungen, wird von den anderen Skripten eingebunden. |

Ob Istio oder Traefik verwendet wird, erkennt `create-namespace.sh` automatisch
anhand des laufenden Clusters (istiod in `istio-system` bzw. `traefik`-Deployment
im Namespace `traefik`); mit `--istio`/`--traefik` lässt sich das erzwingen.

## Nutzung

```
./create-namespace.sh [Optionen] <namespace> [external-domain]
```

- `--istio` / `--traefik`: Erzwingt den Modus statt Auto-Erkennung.
- `--expose-ingress`: Erlaubt zusätzlich Traffic vom jeweiligen Ingress-Namespace
  (`istio-ingress` bzw. `traefik`), nötig für öffentlich gehostete Dienste. Ohne
  dieses Flag bleibt der Namespace vollständig isoliert.
- `--rotate-token`: Legt den ServiceAccount neu an, damit alle bisher
  ausgestellten Tokens ungültig werden (siehe [Token](#token)).
- `-y`, `--yes`: Überspringt die Bestätigungsabfrage bei kind-Clustern mit altem
  kindnet (für Automatisierung).
- `-h`, `--help`: Zeigt die Hilfe.
- `<namespace>`: Name des anzulegenden Namespace (muss ein gültiger k8s-Name sein).
- `[external-domain]`: Optionaler Hostname, für den Egress auf Port 443 erlaubt
  wird, z. B. `api.stripe.com`. Keine IP-Adressen, keine Wildcards.

Beispiele:

```
./create-namespace.sh payments
./create-namespace.sh --traefik --expose-ingress shop api.stripe.com
./create-namespace.sh --istio payments api.stripe.com
```

Das Skript kann beliebig oft gegen denselben Namespace laufen. Fehlt beim
erneuten Lauf `--expose-ingress` oder die Domain, entfernt es die zugehörigen
Freigaben wieder. Auch ein Wechsel zwischen `--istio` und `--traefik` räumt die
Reste des anderen Modus ab.

Der ServiceAccount-Zugriff wird nach `namespaces/<namespace>.kubeconfig`
geschrieben (600, per .gitignore von git ausgeschlossen):

```
KUBECONFIG=namespaces/<namespace>.kubeconfig kubectl get pods
```

### Einstellungen

Diese Umgebungsvariablen überschreiben die Vorgaben:

| Variable | Vorgabe | Bedeutung |
|----------|---------|-----------|
| `QUOTA_REQUESTS_CPU` | `2` | ResourceQuota `requests.cpu` |
| `QUOTA_REQUESTS_MEMORY` | `2Gi` | ResourceQuota `requests.memory` |
| `QUOTA_REQUESTS_EPHEMERAL_STORAGE` | `4Gi` | ResourceQuota `requests.ephemeral-storage` |
| `QUOTA_LIMITS_CPU` | `4` | ResourceQuota `limits.cpu` |
| `QUOTA_LIMITS_MEMORY` | `4Gi` | ResourceQuota `limits.memory` |
| `QUOTA_LIMITS_EPHEMERAL_STORAGE` | `8Gi` | ResourceQuota `limits.ephemeral-storage` |
| `QUOTA_PODS` | `20` | ResourceQuota `pods` |
| `REGISTRY_NAMESPACE` | `registry` | Namespace der lokalen Registry |
| `REGISTRY_PORT` | `5000` | Port der lokalen Registry |
| `ISTIO_INGRESS_NAMESPACE` | `istio-ingress` | Namespace des Istio-Ingress-Gateways |
| `ISTIO_EGRESS_NAMESPACE` | `istio-egress` | Namespace des Istio-Egress-Gateways |
| `ISTIO_EGRESS_SELECTOR` | `egressgateway` | Wert des Labels `istio` am Egress-Gateway |
| `TRAEFIK_NAMESPACE` | `traefik` | Namespace von Traefik |

Beispiel mit größerem Quota für den Istio-Modus:

```
QUOTA_LIMITS_CPU=16 QUOTA_LIMITS_MEMORY=16Gi ./create-namespace.sh --istio payments
```

Die Namespace-Variablen müssen bei jedem Lauf gleich gesetzt sein, auch bei
`delete-namespace.sh`. Sonst findet das Skript die Objekte aus früheren Läufen nicht.

## Was im Namespace gilt

- **Pod Security Admission**: Im Traefik-Modus "restricted". Workloads laufen
  non-root, fügen keine Capabilities hinzu, nutzen kein Privilege-Escalation und
  brauchen `seccompProfile: RuntimeDefault`. Im Istio-Modus "privileged" mit der
  ValidatingAdmissionPolicy als Ausgleich (siehe oben).
- **NetworkPolicies**: `default-deny-all` für Ingress und Egress, Ausnahmen für
  Traffic innerhalb des Namespace, DNS nach `kube-system`, die Registry und je nach
  Modus Istio-Kontrollebene, Ingress-Namespace und externe Domain.
- **RBAC**: Der ServiceAccount `<namespace>-admin` bekommt per RoleBinding nur im
  eigenen Namespace die ClusterRole `closed-namespace-admin`. Sie ist enger als die
  eingebaute `admin`-Rolle: Workloads, Services, Secrets, ConfigMaps, Ingresses und
  Istio-Routing darf er verwalten. NetworkPolicy, ResourceQuota, LimitRange,
  PeerAuthentication, AuthorizationPolicy, Sidecar, ServiceEntry und Endpoints darf
  er nur lesen. Roles, RoleBindings und EndpointSlices fehlen ganz. Schreibrecht auf
  Endpoints würde es erlauben, über einen eigenen Service samt Ingress Traffic an
  Pods in fremden Namespaces zu leiten (CVE-2021-25740).
- **default-ServiceAccount**: ohne Token-Automount.
- **exportTo (Istio-Modus)**: VirtualService und DestinationRule, die ein
  ServiceAccount des Namespace anlegt, brauchen ein `exportTo` mit nur `.`, dem
  eigenen Namespace oder dem Ingress-Namespace. Ohne `exportTo` gelten sie für das
  ganze Mesh und könnten das Routing anderer Namespaces überschreiben. Eine
  VirtualService für das Ingress-Gateway sieht so aus:

  ```yaml
  spec:
    hosts: ["app.example.com"]
    exportTo: [".", "istio-ingress"]
    gateways: [app]
  ```

  Clusterweit lässt sich dasselbe über die meshConfig erreichen
  (`defaultVirtualServiceExportTo: ["."]`, `defaultDestinationRuleExportTo: ["."]`).
  Das ändert aber die Vorgabe für alle Namespaces im Mesh.

## Externe Domain

### Istio mit Egress-Gateway

Läuft im Namespace `istio-egress` ein Egress-Gateway (Service mit Label
`istio=egressgateway`), leitet das Skript den Traffic zur Domain über dieses
Gateway:

- Die NetworkPolicy erlaubt Egress nur zu den Gateway-Pods, nicht ins Internet.
- Sidecar und Gateway sprechen mTLS, die Domain steht als SNI in dieser Verbindung.
  Das Gateway sieht so, aus welchem Namespace die Verbindung kommt.
- Eine AuthorizationPolicy `closed-ns-<namespace>` am Gateway lässt für den
  Namespace nur die eigene Domain durch. Ohne sie könnte ein Pod über das
  gemeinsame Gateway die Domain eines anderen Namespace erreichen.
- ServiceEntry und VirtualService sind nur für den eigenen Namespace und das
  Gateway sichtbar.

Weil das Gateway die Domain selbst auflöst, entfällt das IP-Pinning. Rotierende
IP-Pools wie bei github.com sind damit kein Problem.

Egress-Gateway installieren (Helm, wie das Ingress-Gateway):

```
helm upgrade --install istio-egressgateway istio/gateway \
    -n istio-egress --create-namespace --wait --set service.type=ClusterIP
```

Bestehende Namespaces stellt ein erneuter Lauf von `create-namespace.sh` um.

### Istio ohne Egress-Gateway und Traefik

Ohne Egress-Gateway löst das Skript die Domain beim Lauf fünfmal auf und erlaubt
Egress auf Port 443 nur zu den gefundenen IPv4-Adressen. Im Istio-Modus kommt eine
ServiceEntry dazu, damit der Sidecar trotz REGISTRY_ONLY durchlässt.

Domains mit mehreren oder wechselnden A-Records (github.com u. v. a.) schlagen
dabei sporadisch fehl, wenn ein Resolver im Cluster eine IP bekommt, die beim Lauf
nicht dabei war. Ein erneuter Lauf hilft nur für den Moment. Traefik hat keine
FQDN-basierte Egress-Kontrolle, im Istio-Modus löst das Egress-Gateway das
Problem.

## Token

Die kubeconfig enthält ein Token mit einem Jahr Laufzeit
(`kubectl create token --duration=8760h`). Jeder Lauf von `create-namespace.sh`
stellt ein neues Token aus und schreibt die kubeconfig neu. Ältere Tokens bleiben
bis zu ihrem Ablauf gültig. Wer eine weitergegebene kubeconfig sperren will, ruft
das Skript mit `--rotate-token` auf. Dann löscht es den ServiceAccount und legt ihn
neu an. Gebundene Tokens hängen an der UID des ServiceAccount und werden damit
ungültig. Weil der API-Server erfolgreiche Token-Prüfungen kurz zwischenspeichert,
funktioniert ein altes Token danach noch etwa 10 Sekunden (gemessen auf kind v0.33).

## Löschen

```
./delete-namespace.sh [--yes] <namespace>
```

Löscht den Namespace und wartet, bis er weg ist. Danach entfernt es die
ValidatingAdmissionPolicyBindings des Namespace, die AuthorizationPolicy am
Egress-Gateway und die kubeconfig. Die ClusterRole `closed-namespace-admin` und die
ValidatingAdmissionPolicies löscht es, sobald kein anderer Namespace sie mehr nutzt.

Das Skript löscht nur Namespaces mit dem Label
`app.kubernetes.io/managed-by=create-closed-namespace`. Namespaces aus einer älteren
Version von `create-namespace.sh` bekommen das Label durch einen erneuten Lauf.

## Lokale Registry

Die NetworkPolicy `allow-registry-egress` erlaubt Egress zum Namespace `registry`
auf Port 5000.

- **kind**: Die Registry ist meist ein Docker-Container außerhalb des Clusters, im
  Namespace `registry` steht nur ein ExternalName-Service. Die Regel greift dann
  nicht. Image-Pulls laufen über containerd auf dem Node und sind von den
  NetworkPolicies ohnehin nicht betroffen.
- **k3s**: Die Registry läuft als Deployment im Namespace `registry`. Hier greift die
  Regel. Ohne sie könnten Build-Pods (Tekton, Kaniko) nicht pushen oder pullen.

## Tests

Die Tests liegen unter [tests/](tests/) und laufen als Integrationstests gegen
einen echten, laufenden Cluster (kind oder k3s). Sie legen echte Test-Namespaces
mit Prefix `cnstest-` an und räumen diese am Ende wieder auf.

```
./tests/test-create-namespace.sh
```

Das ist der Haupttest: Er deckt den gemeinsamen, modusunabhängigen Teil ab
(PSA, ResourceQuota/LimitRange, gemeinsame NetworkPolicies, RBAC/kubeconfig,
Auto-Erkennung, Idempotenz, Validierung, Umgebungsvariablen, Token-Rotation,
kubeconfig mit CA-Datei, `delete-namespace.sh`) und ruft anschließend die beiden
Subtests auf:

- `tests/test-create-namespace-istio.sh`: Istio-Isolation inkl. echter
  Pod-Konnektivität, exportTo-Policy und, falls ein Egress-Gateway läuft, der
  Sperre fremder Domains am Gateway (übersprungen, falls kein istiod im Cluster läuft).
- `tests/test-create-namespace-traefik.sh`: Traefik/NetworkPolicy-Isolation
  inkl. echter Pod-Konnektivität und Wechsel von Istio zu Traefik (läuft auch ohne
  installiertes Traefik, testet dann nur die reine Ressourcenerzeugung).

Beide Subtests können auch eigenständig ausgeführt werden. Gemeinsame
Hilfsfunktionen (Assertions, Testpod-Deployment, Aufräumen) liegen in
`tests/test-lib.sh` und werden von den Testskripten eingebunden.

Externe Hostnamen fragen die Tests als FQDN mit abschließendem Punkt an
(`https://github.com.`). kind übernimmt die Search-Domains des Hosts, und
manche DNS-Server beantworten `<name>.<search-domain>` mit NOERROR statt
NXDOMAIN. Dann löst der musl-Resolver im curl-Image den eigentlichen Namen nie auf.

### Erweiterter Test mit httptester

[integration-tests/test-httptester.sh](integration-tests/test-httptester.sh)
startet echte Anwendungs-Pods ([httptester](https://github.com/wlanboy/httptester))
in geschlossenen Namespaces und löst die Verbindungen über deren Web-API aus.
Geprüft werden je Modus: Intra-Namespace, DNS, erlaubte und gesperrte externe
Domain, Egress in andere Namespaces und zum API-Server, Ingress aus fremden
Namespaces, Ingress über den Ingress-Namespace (`--expose-ingress`) und das
Entfernen der Freigaben bei einem erneuten Lauf ohne Flag bzw. Domain. Im
Istio-Modus läuft der Ingress über den echten `istio-ingressgateway`, Gateway und
VirtualService legt dabei der Tenant mit seiner kubeconfig an. Ohne
installiertes Traefik übernimmt ein httptester im Namespace `traefik` die Rolle
des Ingress-Controllers (nur wenn es diesen Namespace noch nicht gibt).

Das Image wird lokal gebaut und in den Cluster geladen:

```
docker build -t http-tester:local ~/git/httptester
kind load docker-image http-tester:local --name <cluster>
./integration-tests/test-httptester.sh
```

Ein anderes Image lässt sich mit `HTTPTESTER_IMAGE=<image>` setzen.

## Einschränkungen

Kein Egress-Pfad zum Kubernetes-API-Server vorgesehen. Die gemeinsamen
NetworkPolicies (`default-deny-all` + Ausnahmen für Intra-Namespace, DNS nach
`kube-system`, Registry) erlauben keinen Zugriff auf die `kubernetes`-Service-IP
(Namespace `default`). Workloads, die selbst per `kubectl`/Client-Go gegen die
Kubernetes-API sprechen müssen (z. B. Operatoren, CI-Runner), werden vom
`default-deny-all` stillschweigend geblockt, sofern die NetworkPolicy von der
CNI durchgesetzt wird (k3s und kind ab v0.24 ja, siehe oben).

Wer den Zugriff braucht, muss mit einer zusätzlichen NetworkPolicy den Egress zur
`kubernetes.default.svc`-ClusterIP (Port 443) explizit erlauben. Test dazu:
[tests/test-create-namespace.sh](tests/test-create-namespace.sh), Test 1b.

kindnet setzt die NetworkPolicies für einen neuen Pod erst nach einigen
Sekunden durch. Gemessen auf kind v0.33: Direkt nach dem Start war der
API-Server aus dem Pod noch erreichbar, nach etwa 6 Sekunden blockiert. Für
Workloads, die schon in den ersten Sekunden nichts erreichen dürfen, reicht das
nicht. Die Tests warten deshalb nach dem Pod-Start 10 Sekunden.

Im Istio-Modus passt ohne weitere Angaben nur ein Pod in die ResourceQuota. Der
injizierte Sidecar setzt `limits.cpu=2`/`limits.memory=1Gi` pro Pod, das Quota
erlaubt `limits.cpu=4`. Workloads sollten die Sidecar-Limits per Annotation
verkleinern, alternativ das Quota per `QUOTA_LIMITS_CPU`/`QUOTA_LIMITS_MEMORY`
anheben:

```yaml
metadata:
  annotations:
    sidecar.istio.io/proxyCPU: 50m
    sidecar.istio.io/proxyCPULimit: 200m
    sidecar.istio.io/proxyMemory: 64Mi
    sidecar.istio.io/proxyMemoryLimit: 256Mi
```

Die ValidatingAdmissionPolicy erkennt Istios Init-Container am Namen und an der
Annotation `sidecar.istio.io/status`. Wer einen Pod selbst schreibt, kann beides
setzen und so `NET_ADMIN`/`NET_RAW` bekommen. Diese Lücke schließt nur istio-cni,
weil dann kein Container mehr diese Capabilities braucht.

Ein Tenant darf Istio-`Gateway`-Ressourcen anlegen, um Dienste über das
Ingress-Gateway zu veröffentlichen. Die exportTo-Policy verhindert nicht, dass er
dabei einen Hostnamen belegt, den ein anderer Namespace schon nutzt. Wer das
ausschließen will, braucht eine Policy, die Hostnamen pro Namespace vorgibt.

Ohne ValidatingAdmissionPolicy (Kubernetes < 1.30) fehlen im Istio-Modus beide
Policies: PSA ist dann "privileged" ohne Ausgleich, und VirtualServices dürfen
mesh-weit exportiert werden. Das Skript warnt in diesem Fall.

## Lizenz

Apache License 2.0, siehe [LICENSE](LICENSE).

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

## Skripte

| Skript | Zweck |
|--------|-------|
| `create-namespace.sh` | Haupteinstieg: Namespace, PSA, ResourceQuota/LimitRange, gemeinsame NetworkPolicies, RBAC/kubeconfig. Delegiert den Mesh/Ingress-Teil an eines der beiden Sub-Skripte. |
| `create-namespace-istio.sh` | Istio-spezifischer Teil (istio-injection-Label, PeerAuthentication, AuthorizationPolicy, Sidecar, ServiceEntry). Wird von `create-namespace.sh` aufgerufen, kann aber auch eigenständig gegen einen bestehenden Namespace laufen. |
| `create-namespace-traefik.sh` | Traefik-spezifischer Teil (NetworkPolicy für Ingress/Egress, kein Mesh/mTLS). Wird von `create-namespace.sh` aufgerufen, kann aber auch eigenständig laufen. |

Ob Istio oder Traefik verwendet wird, erkennt `create-namespace.sh` automatisch
anhand des laufenden Clusters (istiod in `istio-system` bzw. `traefik`-Deployment
im Namespace `traefik`); mit `--istio`/`--traefik` lässt sich das erzwingen.

## Nutzung

```
./create-namespace.sh [--istio|--traefik] [--expose-ingress] [--yes] <namespace> [external-domain]
```

- `--istio` / `--traefik` — Erzwingt den Modus statt Auto-Erkennung.
- `--expose-ingress` — Erlaubt zusätzlich Traffic vom jeweiligen Ingress-Namespace
  (`istio-ingress` bzw. `traefik`), nötig für öffentlich gehostete Dienste. Ohne
  dieses Flag bleibt der Namespace vollständig isoliert.
- `--yes` — Überspringt die Bestätigungsabfrage bei kind-Clustern mit altem kindnet (für Automatisierung).
- `<namespace>` — Name des anzulegenden Namespace (muss gültiger k8s-Name sein).
- `[external-domain]` — Optionale externe Domain, für die Egress explizit erlaubt wird.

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

## Tests

Die Tests liegen unter [tests/](tests/) und laufen als Integrationstests gegen
einen echten, laufenden Cluster (kind oder k3s). Sie legen echte Test-Namespaces
mit Prefix `cnstest-` an und räumen diese am Ende wieder auf.

```
./tests/test-create-namespace.sh
```

Das ist der Haupttest: Er deckt den gemeinsamen, modusunabhängigen Teil ab
(PSA, ResourceQuota/LimitRange, gemeinsame NetworkPolicies, RBAC/kubeconfig,
Auto-Erkennung, Idempotenz, Validierung) und ruft anschließend die beiden
Subtests auf:

- `tests/test-create-namespace-istio.sh` — Istio-Isolation inkl. echter
  Pod-Konnektivität (übersprungen, falls kein istiod im Cluster läuft).
- `tests/test-create-namespace-traefik.sh` — Traefik/NetworkPolicy-Isolation
  inkl. echter Pod-Konnektivität (läuft auch ohne installiertes Traefik, testet
  dann nur die reine Ressourcenerzeugung).

Beide Subtests können auch eigenständig ausgeführt werden. Gemeinsame
Hilfsfunktionen (Assertions, Testpod-Deployment) liegen in
`tests/test-lib.sh` und werden von den drei Testskripten eingebunden.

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
Istio-Modus läuft der Ingress über den echten `istio-ingressgateway`. Ohne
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

Wer den Zugriff braucht, muss eine zusätzliche NetworkPolicy den Egress zur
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
verkleinern:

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
setzen und so `NET_ADMIN`/`NET_RAW` bekommen. Ganz schließen lässt sich das nur
mit istio-cni, dann braucht kein Container mehr diese Capabilities.

## Lizenz

Apache License 2.0, siehe [LICENSE](LICENSE).

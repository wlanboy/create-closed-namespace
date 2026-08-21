# create-closed-namespace

Legt einen vollständig isolierten Kubernetes-Namespace an: Default-Deny-NetworkPolicies,
Pod Security Admission "restricted", ResourceQuota/LimitRange und ein eigener
ServiceAccount (statt der default-SA) samt kubeconfig. Je nach Cluster kommt
zusätzlich Istio-Mesh-Isolation (mTLS STRICT, AuthorizationPolicy, Sidecar
REGISTRY_ONLY) oder reine Traefik/NetworkPolicy-Isolation dazu.

Funktioniert gegen kind- und k3s-Cluster. Die tatsächliche Durchsetzung der
NetworkPolicies hängt von der CNI ab: kind/kindnet setzt sie nicht durch,
k3s/Flannel mit kube-router schon. Details dazu stehen in der Ausgabe der Skripte.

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
- `--yes` — Überspringt die Bestätigungsabfrage bei kind-Clustern (für Automatisierung).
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

## Einschränkungen

Kein Egress-Pfad zum Kubernetes-API-Server vorgesehen: Die gemeinsamen
NetworkPolicies (`default-deny-all` + Ausnahmen für Intra-Namespace, DNS nach
`kube-system`, Registry) erlauben keinen Zugriff auf die `kubernetes`-Service-IP
(Namespace `default`). Workloads, die selbst per `kubectl`/Client-Go gegen die
Kubernetes-API sprechen müssen (z. B. Operatoren, CI-Runner), werden davon vom
`default-deny-all` stillschweigend geblockt — auf Clustern, die NetworkPolicy
durchsetzen (k3s; auf kind nicht, siehe oben). Gegen einen echten k3s-Cluster
verifiziert: In einem Namespace ohne `default-deny-all` antwortet der
API-Server auf `curl` mit HTTP 401 (erreichbar, nur unauthentifiziert); im
geschlossenen Namespace bricht dieselbe Verbindung sofort mit "Could not
connect to server" ab. Wird der Zugriff gebraucht, muss eine zusätzliche
NetworkPolicy den Egress zur `kubernetes.default.svc`-ClusterIP (Port 443)
explizit erlauben. Ein Test dafür liegt in
[tests/test-create-namespace.sh](tests/test-create-namespace.sh) (Test 1b).

## Lizenz

Apache License 2.0, siehe [LICENSE](LICENSE).

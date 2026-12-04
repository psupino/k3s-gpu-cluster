# k3s con GPU NVIDIA, nessuna porta esposta

Diario delle attività sul cluster k3s a nodo singolo, configurato senza esporre servizi su internet e con GPU NVIDIA (NVIDIA Container Toolkit già installato sull'host).

## Stato attuale

| Area | Stato |
|------|-------|
| Installazione k3s | ✅ reinstallato con i default (traefik e servicelb attivi: 80/443 aperte sull'host) |
| Firewall (ufw) | ⏳ da attivare: ora è lui a chiudere 6443/10250 |
| Flannel VXLAN 8472/udp | ⏳ da verificare |
| Test porte dall'esterno | ⏳ da fare |
| Runtime NVIDIA rilevato | ⏳ da verificare |
| Device plugin NVIDIA | ⏳ da installare |
| Pod di test `nvidia-smi` | ⏳ da fare |
| KServe + agentgateway (Helm) | ✅ installati; script riscritto (branch `refactor/kserve-script-portabile`), da rilanciare con `GATEWAY_SERVICE_TYPE=ClusterIP` |
| Test `mock-llm` | ⏳ da fare |

## Diario

### 2026-12-04 — Installazione

```bash
curl -sfL https://get.k3s.io | sh -s - --bind-address 127.0.0.1 --disable traefik --disable servicelb --kube-proxy-arg nodeport-addresses=127.0.0.1/32
```

- `--bind-address 127.0.0.1`: API server (6443) raggiungibile solo dalla macchina.
- `--disable traefik --disable servicelb`: nessuna porta 80/443 aperta sull'host.
- `--kube-proxy-arg nodeport-addresses=127.0.0.1/32`: NodePort non esposte sull'IP pubblico.

### 2026-12-04 — Verifica porte

`sudo ss -tulpn | grep -E 'k3s|containerd|flannel'`: tutte le porte TCP di k3s e containerd sono in ascolto solo su `127.0.0.1` / `[::1]`, kubelet (10250) compreso. Nessuna porta 80/443.

Restano da controllare:

- **Flannel VXLAN (8472/udp)**: è un socket del kernel e il grep sopra non lo mostra. Comando: `sudo ss -uln | grep 8472`. Se è su `0.0.0.0`, chiuderlo dal firewall oppure (solo con nodo singolo) reinstallare aggiungendo `--flannel-backend=host-gw`.
- **NodePort e test esterno**: le NodePort usano regole iptables, non socket, quindi `ss` non le mostra. Da un'altra macchina: `nc -zv -w3 <IP_PUBBLICO> 6443 10250 80 443`, con tutte le porte chiuse o in timeout.

### 2026-12-04 — Problema: i pod non raggiungono l'API server

Dopo il primo lancio dello script: `coredns` non Ready, `local-path-provisioner`, `metrics-server`, `helm-install-gateway-api-crd` e `cert-manager-cainjector` in CrashLoop.

**Causa:** `--bind-address 127.0.0.1` lega API server e kubelet a localhost, ma i pod raggiungono l'API tramite il Service `kubernetes` (10.43.0.1), che punta all'IP del nodo. Da dentro un pod `127.0.0.1` è il pod stesso, quindi la connessione fallisce. Allo stesso modo `metrics-server` non raggiunge il kubelet su `<IP nodo>:10250`. Lezione: su k3s non si chiude l'API server con il bind, lo si chiude col firewall.

**Seconda scoperta:** k3s v1.37 include già i CRD Gateway API (HelmChart `gateway-api-crd`, chart 1.7.1, con `takeOwnership` e `forceConflicts`). Sovrascriverebbe i CRD installati dal nostro script. Lo disabilitiamo, così la versione la decide solo lo script.

**Fix:** reinstallazione (rilanciare lo script di install aggiorna il servizio esistente) + firewall:

```bash
curl -sfL https://get.k3s.io | sh -s - --disable traefik --disable servicelb --disable gateway-api-crd --kube-proxy-arg nodeport-addresses=127.0.0.1/32

sudo ufw allow OpenSSH
sudo ufw allow from 10.42.0.0/16   # pod
sudo ufw allow from 10.43.0.0/16   # service
sudo ufw default deny incoming
sudo ufw enable
```

### 2026-12-04 — Reinstallazione k3s con i default

Il fix sopra non è stato applicato: k3s è stato reinstallato senza flag. Tutti i pod di `kube-system` ora sono Running. Traefik e servicelb sono attivi, quindi le porte 80/443 sono aperte sull'host, e nessun firewall è ancora attivo.

Rilanciando lo script, i CRD Gateway API v1.7.0 sono stati applicati, ma l'apply della `ValidatingAdmissionPolicy` dello stesso bundle è andato in conflitto con il manager `helm`, cioè l'HelmChart `gateway-api-crd` di k3s. Lo script si è fermato lì. Ora lo script salta i CRD Gateway API se trova quell'HelmChart e lascia che sia k3s a gestirli.

### 2026-12-04 — Script completato, svclb del Gateway in Pending

cert-manager, KServe e agentgateway sono Running. Il primo `ErrImagePull` di `cr.agentgateway.dev/controller:v1.8.1` era temporaneo: l'immagine esiste, per amd64 e arm64. Il Gateway ha creato un Service `LoadBalancer`; con servicelb attivo, k3s ha lanciato `svclb-kserve-ingress-gateway`, che resta Pending perché la porta 80 dell'host è già occupata da `svclb-traefik`. Se partisse, esporrebbe il Gateway sull'host. Fix nello script: `AgentgatewayParameters` con `service.spec.type: ClusterIP`, referenziato dal Gateway.

### 2026-12-04 — Script non rieseguibile

Al rilancio `helm upgrade kserve-llmisvc-resources` (Helm 4, server-side apply) va in conflitto con `kubectl` sulla CRD `inferencepools`: il passo GAIE con `--force-conflicts` ne aveva preso la proprietà. Lo script si fermava prima di applicare `AgentgatewayParameters`, quindi il Service del Gateway, cancellato a mano, è stato ricreato `LoadBalancer`. Primo fix: `--force-conflicts` solo su quel `helm upgrade`. Al lancio successivo è fallito `kserve-runtime-configs`, in conflitto con il controller KServe (`manager`), che normalizza le CPU nelle `LLMInferenceServiceConfig`. Fix definitivo: `--force-conflicts` su tutti gli `helm upgrade`. I valori del chart vengono riaffermati e il passo GAIE riporta la CRD InferencePool alla v1.6.2.

### 2026-12-04 — Script riscritto per altri ambienti

Confronto con le documentazioni ufficiali (guida agentgateway per KServe, KServe v0.21, k3s, Helm 4): lo script era già quasi identico alla guida agentgateway, ma tre aggiunte lo legavano a questo server.

- Il salto dei CRD Gateway API guardava l'HelmChart di k3s. Ora controlla se il CRD esiste, su qualsiasi distribuzione.
- `--force-conflicts` su tutti gli `helm upgrade` serviva solo a rilanciare lo script con Helm 4 (server-side apply). L'unico conflitto reale è la CRD `inferencepools.inference.networking.k8s.io`: il chart KServe ha la v1.5.0-rc.2, il passo GAIE la porta alla v1.6.2. Rilanciando, la CRD veniva declassata e poi riaggiornata a ogni giro. `kserve.llmisvc.createGIECRDs=false` non risolve: esclude anche le CRD `llm-d.ai` e `inference.networking.x-k8s.io` v1alpha2, che il bundle GAIE non contiene. Ora le release già installate vengono saltate.
- Il Service `ClusterIP` era fisso. Ora è la variabile `GATEWAY_SERVICE_TYPE`.

## Prossimi passi: GPU

1. Runtime: `sudo k3s kubectl get runtimeclass` deve mostrare `nvidia`. Se manca, eseguire `sudo systemctl restart k3s`.
2. Device plugin:
   ```bash
   sudo k3s kubectl create -f https://raw.githubusercontent.com/NVIDIA/k8s-device-plugin/v0.20.2/deployments/static/nvidia-device-plugin.yml
   sudo k3s kubectl -n kube-system patch ds nvidia-device-plugin-daemonset --type merge -p '{"spec":{"template":{"spec":{"runtimeClassName":"nvidia"}}}}'
   sudo k3s kubectl describe node | grep nvidia.com/gpu
   ```
3. Test:
   ```bash
   sudo k3s kubectl run gpu-test --rm -it --restart=Never --image=nvidia/cuda:13.5.0-base-ubuntu24.04 --overrides='{"spec":{"runtimeClassName":"nvidia","containers":[{"name":"gpu-test","image":"nvidia/cuda:13.5.0-base-ubuntu24.04","command":["nvidia-smi"],"resources":{"limits":{"nvidia.com/gpu":1}}}]}}'
   ```

## Prossimi passi: KServe + agentgateway

Versioni verificate come ultime stabili il 2026-12-04 (release GitHub + chart OCI). Ordine preso dalla [guida agentgateway per KServe](https://agentgateway.dev/docs/kubernetes/latest/integrations/llm/routing/kserve/): Gateway API v1.7.0, Inference Extension v1.6.2, cert-manager v1.21.3, KServe v0.21.0 (modalità Standard, LLMInferenceService), agentgateway v1.8.1.

### 0. kubeconfig e Helm (una volta sola)

```bash
mkdir -p ~/.kube && sudo k3s kubectl config view --raw > ~/.kube/config && chmod 600 ~/.kube/config
echo 'export KUBECONFIG=~/.kube/config' >> ~/.bashrc && export KUBECONFIG=~/.kube/config
helm version || curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4 | bash
```

### 1. Installazione

Lanciare [`scripts/02-kserve-agentgateway.sh`](scripts/02-kserve-agentgateway.sh) sul server. Su questo k3s, con `servicelb` attivo:

```bash
GATEWAY_SERVICE_TYPE=ClusterIP bash scripts/02-kserve-agentgateway.sh
```

Lo script segue la guida agentgateway passo per passo. Rispetto alla guida aggiunge solo:

- **CRD Gateway API già presenti** (k3s >= 1.37, AKS, ...): li salta e stampa la versione trovata (la guida è testata con la v1.7.0).
- **Rieseguibile senza `--force-conflicts`:** le release Helm già installate vengono saltate, quindi gli upgrade si fanno a mano. `--force-conflicts` resta solo sul passo GAIE, come nella guida.
- **`GATEWAY_SERVICE_TYPE`** (default `LoadBalancer`, come la guida): finisce in un `AgentgatewayParameters` `kserve-ingress-gateway`, collegato al Gateway con `infrastructure.parametersRef`.

**Perché `deploymentMode=Standard`:** il controller di `LLMInferenceService` (KServe v0.21.0, `pkg/controller/v1alpha2/llmisvc`) non legge il deployment mode e non usa Knative Serving: crea sempre `Deployment` (o `LeaderWorkerSet` per il multi-nodo). Il flag finisce solo nella ConfigMap condivisa `inferenceservice-config`, usata dal vecchio `InferenceService`. Il default del chart è `Knative`; lo impostiamo a `Standard` perché Knative non è installato.

Con `ClusterIP` il Gateway non apre porte sull'host nemmeno con `servicelb` attivo. Si accede con `port-forward`.

Dopo il primo lancio dello script nuovo su questo cluster, l'`AgentgatewayParameters` della versione precedente non è più referenziato e si può cancellare: `kubectl -n kserve delete agentgatewayparameters clusterip-only`.

### 2. Test con modello finto

```bash
kubectl apply -f manifests/mock-llm.yaml
kubectl wait --for=condition=Ready llminferenceservice/mock-llm -n kserve-test --timeout=300s
kubectl port-forward -n kserve service/kserve-ingress-gateway 8080:80 &
curl -i http://localhost:8080/kserve-test/mock-llm/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"model":"mock-llm","messages":[{"role":"user","content":"Hello"}]}'
```

Atteso: `HTTP/1.1 200 OK`.

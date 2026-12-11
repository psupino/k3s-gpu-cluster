# k3s con GPU NVIDIA, nessuna porta esposta

Diario delle attività sul cluster k3s a nodo singolo, configurato senza esporre servizi su internet e con GPU NVIDIA (NVIDIA Container Toolkit già installato sull'host).

## Stato attuale

| Area | Stato |
|------|-------|
| Installazione k3s | ✅ reinstallato con i default (traefik e servicelb attivi: 80/443 aperte sull'host) |
| Firewall (ufw) | ⏳ da attivare: ora è lui a chiudere 6443/10250 |
| Flannel VXLAN 8472/udp | ⏳ da verificare |
| Test porte dall'esterno | ⏳ da fare |
| Runtime NVIDIA rilevato | ✅ RuntimeClass `nvidia` presente |
| Device plugin NVIDIA | ✅ v0.20.2 con `runtimeClassName: nvidia` |
| Pod di test `nvidia-smi` | ✅ GPU visibile nel pod (RTX 4000 SFF Ada 20 GB) |
| KServe + agentgateway (Helm) | ✅ installati, script completato, Gateway senza svclb (ClusterIP) |
| Test `mock-llm` | ⏳ da fare |
| Gemma 4 12B su GPU | ✅ risponde via Gateway (`hf://`, download HTTP lento) |
| Ministral 3 8B da PVC | ⏳ manifest pronti |
| kagent 1.0.1 + Agent Substrate 1.0.0 | ✅ installati con `kagent install`; agent su Gemma via KServe, UI via tunnel SSH |
| Tool `k8s_get_resources` su `gemma-assistant` | ⏳ manifest pronti, `kagent-tools` in sola lettura |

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

### 2026-12-04 — Device plugin in crash

- `nvidia-smi` sull'host restituisce `Driver/library version mismatch` (libreria NVML 595.112): il driver è stato aggiornato, ma il modulo del kernel caricato è ancora quello vecchio. Fix: riavviare, poi `sudo apt-mark hold` sui pacchetti del driver per evitare aggiornamenti automatici.
- La patch `runtimeClassName: nvidia` sul DaemonSet del device plugin non era stata applicata.
- Dopo il riavvio: driver 595.112.07 (CUDA 13.2), GPU NVIDIA RTX 4000 SFF Ada da 20 GB. L'immagine di test passa a `nvidia/cuda:13.2.1`, perché la 13.5 richiede un driver più recente. vLLM v0.34.0 è compilato con CUDA 13.0.3, quindi è compatibile.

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
   sudo k3s kubectl run gpu-test --rm -it --restart=Never --image=nvidia/cuda:13.2.1-base-ubuntu24.04 --overrides='{"spec":{"runtimeClassName":"nvidia","containers":[{"name":"gpu-test","image":"nvidia/cuda:13.2.1-base-ubuntu24.04","command":["nvidia-smi"],"resources":{"limits":{"nvidia.com/gpu":1}}}]}}'
   ```

## Prossimi passi: KServe + agentgateway

Versioni verificate come ultime stabili il 2026-12-04 (release GitHub + chart OCI). Ordine preso dalla [guida agentgateway per KServe](https://agentgateway.dev/docs/kubernetes/latest/integrations/llm/routing/kserve/): Gateway API v1.7.0, Inference Extension v1.6.2, cert-manager v1.21.3, KServe v0.21.0 (modalità Standard, LLMInferenceService), agentgateway v1.8.1.

### 0. kubeconfig e Helm (una volta sola)

```bash
mkdir -p ~/.kube && sudo k3s kubectl config view --raw > ~/.kube/config && chmod 600 ~/.kube/config
echo 'export KUBECONFIG=~/.kube/config' >> ~/.bashrc && export KUBECONFIG=~/.kube/config
helm version || curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
```

### 1. Installazione

Lanciare [`scripts/02-kserve-agentgateway.sh`](scripts/02-kserve-agentgateway.sh) sul server (`bash 02-kserve-agentgateway.sh`).

**Perché `deploymentMode=Standard`:** il controller di `LLMInferenceService` (KServe v0.21.0, `pkg/controller/v1alpha2/llmisvc`) non legge il deployment mode e non usa Knative Serving: crea sempre `Deployment` (o `LeaderWorkerSet` per il multi-nodo). Il flag finisce solo nella ConfigMap condivisa `inferenceservice-config`, usata dal vecchio `InferenceService`. Il default del chart è `Knative`; lo impostiamo a `Standard` perché Knative non è installato.

Il Service del Gateway è forzato a `ClusterIP` (`AgentgatewayParameters` `clusterip-only`, collegato dal Gateway con `infrastructure.parametersRef`). Così non apre porte sull'host nemmeno con `servicelb` attivo. Si accede con `port-forward`.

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

## Modello reale: Gemma 4 12B su GPU

Manifest: [`manifests/gemma-4-12b.yaml`](manifests/gemma-4-12b.yaml). Prima servono il RuntimeClass `nvidia` e il device plugin (sezione GPU sopra).

Differenze rispetto al manifest di partenza:

- `apiVersion: serving.kserve.io/v1alpha2`, la versione di storage in KServe v0.21.0 (v1alpha1 è ancora servita).
- `nvidia.com/gpu` invece di `nvidia.com/gpu.shared`: il nome `.shared` esiste solo con il time-slicing configurato nel device plugin.
- Immagine `vllm/vllm-openai:v0.34.0` invece di `latest`. Questa versione ha `--tool-call-parser gemma4`, `--reasoning-parser gemma4` ed `examples/tool_chat_template_gemma4.jinja`.
- Chat template con percorso assoluto (`/vllm-workspace/examples/...`).
- Rimossi `--dtype auto` (è il default) e `--quantization compressed-tensors` (vLLM la legge da `config.json`).
- Aggiunto il Namespace `llmisvc`.
- `securityContext.runAsNonRoot: false` resta necessario: il template KServe imposta `true` e l'immagine vllm-openai gira come root.
- `initContainers` `storage-initializer`: con il limite di default (1Gi) il download va in `Init:OOMKilled`, sia con hf-xet (anche con 8Gi; con 12Gi poi si è bloccato a 3,7 GB) sia senza. Senza Xet, huggingface_hub 0.32.4 usa hf_transfer, che con `HF_TRANSFER_CONCURRENCY=100` e chunk da 10 MB tiene in memoria circa 1 GB. Fix: `HF_HUB_DISABLE_XET=1` e `HF_HUB_ENABLE_HF_TRANSFER=0`, cioè download HTTP in streaming con la memoria di default. Le env dell'override vincono, perché KServe aggiunge i suoi default HF solo se mancano.
- `rolloutStrategy: {maxSurge: 0, maxUnavailable: 1}`: con una sola GPU il rolling update di default crea il pod nuovo prima di fermare il vecchio, e uno dei due resta Pending per mancanza di GPU.```bash
kubectl apply -f manifests/gemma-4-12b.yaml
kubectl wait --for=condition=Ready llminferenceservice/gemma-4-12b-qat-gpu -n llmisvc --timeout=30m
kubectl port-forward -n kserve service/kserve-ingress-gateway 8080:80 &
curl -s http://localhost:8080/llmisvc/gemma-4-12b-qat-gpu/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"model":"gemma-4-12b","messages":[{"role":"user","content":"Ciao, chi sei?"}]}'
```

## Modello da PVC: Ministral 3 8B

[`mistralai/Ministral-3-8B-Instruct-2512`](https://huggingface.co/mistralai/Ministral-3-8B-Instruct-2512): Apache 2.0, non gated, pesi FP8 (supportato nativamente dalla RTX 4000 Ada), testo + immagini. Il modello non si scarica nel pod: un Job lo scarica una volta sola nel PVC `models` con Xet nativo (~75 MB/s), poi il servizio lo legge con `uri: pvc://models/ministral-3-8b-instruct-2512`.

- [`manifests/models-pvc.yaml`](manifests/models-pvc.yaml): PVC `models` (local-path, condiviso da tutti i modelli in `llmisvc`).
- [`manifests/download-ministral-3-8b.yaml`](manifests/download-ministral-3-8b.yaml): Job di download (`huggingface_hub[hf_xet]==2.5.0`, limite 12Gi). Il repo contiene i pesi due volte, in formato Mistral e come shard HF (~21 GB in tutto): si scarica solo il formato Mistral (~10,4 GB).
- [`manifests/ministral-3-8b.yaml`](manifests/ministral-3-8b.yaml): LLMInferenceService con i flag della model card (`--tokenizer-mode/--config-format/--load-format mistral`, `--tool-call-parser mistral`) e `--max-model-len 16384` (il default è 256k).

C'è una sola GPU: prima di avviare Ministral va tolto il 12B.

```bash
kubectl apply -f manifests/models-pvc.yaml
kubectl apply -f manifests/download-ministral-3-8b.yaml
kubectl logs -n llmisvc job/download-ministral-3-8b -f        # attendere ls + du finali (~10 GB)
kubectl delete llminferenceservice -n llmisvc gemma-4-12b-qat-gpu
kubectl apply -f manifests/ministral-3-8b.yaml
kubectl wait --for=condition=Ready llminferenceservice/ministral-3-8b-gpu -n llmisvc --timeout=15m
GW=$(kubectl get svc -n kserve kserve-ingress-gateway -o jsonpath='{.spec.clusterIP}')
curl -sS http://$GW/llmisvc/ministral-3-8b-gpu/v1/chat/completions -H "Content-Type: application/json" \
  -d '{"model":"ministral-3-8b","messages":[{"role":"user","content":"Ciao! In una frase: chi sei?"}],"max_tokens":200}'
```

## kagent 1.0 con Agent Substrate

kagent 1.0.1 esegue ogni agent su Agent Substrate 1.0.0, in sandbox gVisor sospese quando sono inattive. Il provider di default è il nostro KServe: Gemma 4 12B dietro agentgateway, che espone un'API compatibile con OpenAI, senza chiave.

File in [`kagent/`](kagent/):

- [`kagent-values.yaml`](kagent/kagent-values.yaml): valori per il chart kagent. Il ModelConfig `default-model-config` usa `provider: OpenAI` con `baseUrl` uguale al Service del Gateway KServe, `apiFormat: chatCompletions` (la CLI imposterebbe `responses`, pensato per gpt-5-mini) e `apiKeySecretRef: ""` (nessun Secret).
- [`kagent-config.yaml`](kagent/kagent-config.yaml): configurazione della CLI che passa quei valori a `kagent install`.
- [`export/`](kagent/export/): comandi Helm e valori di ogni release, generati con `--dry-run`. È il record dell'installazione e non contiene segreti (la chiave è solo il riferimento `${OPENAI_API_KEY}`).
- [`gemma-agent.yaml`](kagent/gemma-agent.yaml): AgentTemplate e Agent `gemma-assistant` sulla Harness `kagent-default`.

Installazione (opzione "CLI con Postgres di sviluppo"):

```bash
curl -sL https://kagent.dev/install | bash -s -- --version v1.0.1
cd ~/k3s-gpu-cluster/kagent
kagent --config kagent-config.yaml install --namespace kagent --dry-run --output-dir ./export   # solo export, non tocca il cluster
OPENAI_API_KEY=unused kagent --config kagent-config.yaml install
kubectl apply -f gemma-agent.yaml
```

- `OPENAI_API_KEY` deve essere non vuota, altrimenti la CLI si ferma. Il valore non viene usato: senza `apiKeySecretRef` il chart non crea il Secret.
- La CLI installa, nell'ordine: CRD, chiavi CA/JWT di Substrate, controller dei Pod Certificate, Postgres di sviluppo (`kagent-postgresql`, 500Mi, accesso con Pod Certificate), `atelet`, Substrate e kagent, con la WorkerPool gVisor `kagent-default` e le Harness `kagent-default`, `codex-default` e `claude-default`. Prerequisiti verificati: Kubernetes 1.37 (API `ClusterTrustBundle` e `PodCertificateRequest`) e dominio `cluster.local`.
- Il Postgres di sviluppo non ha `pgvector` (niente memoria a lungo termine) e, se si perde il suo volume, si perdono tutte le sessioni. Per usare un Postgres esistente: `--skip-database-setup`, dopo aver eseguito gli script SQL di kagent e Substrate e creato i Secret `kagent-postgres-owner`, `kagent-postgres-readwrite` (namespace `kagent`), `substrate-postgres-owner` e `substrate-postgres-readwrite` (namespace `ate-system`).
- Dopo l'installazione le release si gestiscono solo con Helm (`export/install.sh` o `helm upgrade`): rilanciare `kagent install` sovrascriverebbe le modifiche fatte ai valori.
- Gli agent escono solo dal gateway di uscita di Substrate (`atenet-egress`), che consente le destinazioni ricavate dal ModelConfig: `kserve-ingress-gateway.kserve.svc.cluster.local:80` è consentito senza configurazione. Le richieste negate compaiono come 403 in `kubectl logs -n ate-system deploy/atenet-egress -c agentgateway`.
- kagent manda sempre una lista di tool con `tool_choice: auto`: vLLM deve avere `--enable-auto-tool-choice` e il parser giusto (Gemma: `gemma4`). Se si sostituisce Gemma con Ministral, va aggiornato anche il ModelConfig.

Chat da CLI (sul server):

```bash
export SESSION_ID=$(kagent agent session create --agent gemma-assistant -o json | jq -r '.session.id')
kagent agent invoke --session $SESSION_ID --task "Quanto fa 2+2?"
```

UI dal proprio PC, senza esporre porte: port-forward su `localhost` del server dentro un tunnel SSH, poi http://localhost:8082. Il comando lanciato via SSH non carica il profilo, quindi il kubeconfig va passato esplicitamente (altrimenti il `kubectl` di k3s legge `/etc/rancher/k3s/k3s.yaml`, leggibile solo da root).

```bash
ssh -L 8082:localhost:8082 psupino@<IP-server> kubectl --kubeconfig .kube/config port-forward -n kagent svc/kagent-ui 8082:8080
```

### Tool: elenco delle risorse Kubernetes

`gemma-assistant` ha un solo tool, `k8s_get_resources`, preso dal server MCP integrato di kagent (`kagent-tools`, registrato come RemoteMCPServer `kagent-tool-server`). Il binding sta in `spec.tools` dell'AgentTemplate ([`gemma-agent.yaml`](kagent/gemma-agent.yaml)): l'agent vede solo i tool elencati lì.

Di default `kagent-tools` registra anche tool di scrittura (`shell`) e la sua ServiceAccount è `cluster-admin`. In [`kagent-values.yaml`](kagent/kagent-values.yaml) il server è ridotto al provider Kubernetes in sola lettura: `--read-only` toglie i tool di scrittura, `rbac.readOnly` sostituisce `cluster-admin` con un ClusterRole di soli `get/list/watch` (Secret esclusi).

Applicazione (sul server):

```bash
cd ~/k3s-gpu-cluster/kagent
kubectl get remotemcpserver -n kagent    # kagent-tool-server deve essere ACCEPTED=True
export KAGENT_VERSION=$(helm get metadata kagent -n kagent -o json | jq -r .version)
helm upgrade kagent oci://ghcr.io/kagent-dev/kagent/helm/kagent -n kagent --version "$KAGENT_VERSION" --reuse-values -f kagent-values.yaml --wait
kubectl apply -f gemma-agent.yaml
kubectl get agent gemma-assistant -n kagent -o jsonpath='{.status.desiredRevision}{"\t"}{.status.latestSuccessfulRevision}{"\n"}'   # i due valori devono coincidere
```

- Una Session resta sulla revisione da cui è nata: per usare il tool serve una sessione nuova.
- kagent non controlla che i nomi dei tool esistano sul server: un nome sbagliato produce un agent che non chiama mai il tool. Elenco dei tool disponibili: `kubectl get remotemcpserver kagent-tool-server -n kagent -o jsonpath='{range .status.discoveredTools[*]}{.name}{"\n"}{end}'`.
- L'egress di Substrate consente da solo l'host del server MCP collegato all'AgentTemplate.

Prova:

```bash
export SESSION_ID=$(kagent agent session create --agent gemma-assistant -o json | jq -r '.session.id')
kagent agent invoke --session $SESSION_ID --task "Quali pod girano nel namespace kagent?"
```

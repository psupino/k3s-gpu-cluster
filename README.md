# k3s con GPU NVIDIA, nessuna porta esposta

Diario delle attività sul cluster k3s a nodo singolo, configurato senza esporre servizi su internet e con GPU NVIDIA (NVIDIA Container Toolkit già installato sull'host).

## Stato attuale

| Area | Stato |
|------|-------|
| Installazione k3s | ✅ fatto |
| Porte TCP solo su localhost | ✅ verificato con `ss` |
| Flannel VXLAN 8472/udp | ⏳ da verificare |
| Test porte dall'esterno | ⏳ da fare |
| Runtime NVIDIA rilevato | ⏳ da verificare |
| Device plugin NVIDIA | ⏳ da installare |
| Pod di test `nvidia-smi` | ⏳ da fare |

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

## Prossimi passi: GPU

1. Runtime: `sudo k3s kubectl get runtimeclass` deve mostrare `nvidia`. Se manca, eseguire `sudo systemctl restart k3s`.
2. Device plugin:
   ```bash
   sudo k3s kubectl create -f https://raw.githubusercontent.com/NVIDIA/k8s-device-plugin/v0.17.0/deployments/static/nvidia-device-plugin.yml
   sudo k3s kubectl -n kube-system patch ds nvidia-device-plugin-daemonset --type merge -p '{"spec":{"template":{"spec":{"runtimeClassName":"nvidia"}}}}'
   sudo k3s kubectl describe node | grep nvidia.com/gpu
   ```
3. Test:
   ```bash
   sudo k3s kubectl run gpu-test --rm -it --restart=Never --image=nvidia/cuda:12.4.1-base-ubuntu22.04 --overrides='{"spec":{"runtimeClassName":"nvidia","containers":[{"name":"gpu-test","image":"nvidia/cuda:12.4.1-base-ubuntu22.04","command":["nvidia-smi"],"resources":{"limits":{"nvidia.com/gpu":1}}}]}}'
   ```

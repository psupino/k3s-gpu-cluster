#!/usr/bin/env bash
# Installa KServe (LLMInferenceService) dietro agentgateway via Helm.
# Ordine e versioni dalla guida agentgateway: https://agentgateway.dev/docs/kubernetes/latest/integrations/llm/routing/kserve/
# L'ordine conta: CRD GAIE dopo KServe, agentgateway dopo i CRD GAIE.
set -euo pipefail

GATEWAY_API_VERSION=v1.7.0
GAIE_VERSION=v1.6.2
CERT_MANAGER_VERSION=v1.21.3
KSERVE_VERSION=v0.21.0
AGENTGATEWAY_VERSION=v1.8.1

# Helm 4 usa server-side apply: al rilancio i chart vanno in conflitto con altri manager degli stessi campi
# (kubectl sulla CRD InferencePool, il controller KServe che normalizza le CPU). --force-conflicts riafferma i valori del chart.

# Senza kubeconfig kubectl ripiega su localhost:8080 e fallisce a metà: fermarsi subito.
if ! kubectl get --raw /readyz >/dev/null 2>&1; then
  echo "ERRORE: kubectl non raggiunge il cluster. Prepara il kubeconfig (README, passo 0):" >&2
  echo "  mkdir -p ~/.kube && sudo k3s kubectl config view --raw > ~/.kube/config && chmod 600 ~/.kube/config && export KUBECONFIG=~/.kube/config" >&2
  exit 1
fi

# k3s >= 1.37 installa già i CRD Gateway API (HelmChart kube-system/gateway-api-crd): non toccarli,
# altrimenti l'apply va in conflitto con il manager "helm" sulla ValidatingAdmissionPolicy.
if kubectl -n kube-system get helmchart gateway-api-crd >/dev/null 2>&1; then
  echo "==> Gateway API CRDs gestiti da k3s (bundle $(kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}')), salto"
else
  echo "==> Gateway API CRDs ${GATEWAY_API_VERSION}"
  kubectl apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
fi

echo "==> cert-manager ${CERT_MANAGER_VERSION} (webhook certs di KServe)"
helm upgrade -i --force-conflicts cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version "${CERT_MANAGER_VERSION}" --namespace cert-manager --create-namespace \
  --set crds.enabled=true --wait

echo "==> KServe ${KSERVE_VERSION}"
kubectl create namespace kserve --dry-run=client -o yaml | kubectl apply -f -
helm upgrade -i --force-conflicts kserve-llmisvc-crd oci://ghcr.io/kserve/charts/kserve-llmisvc-crd \
  --version "${KSERVE_VERSION}" --namespace kserve
helm upgrade -i --force-conflicts kserve-llmisvc-resources oci://ghcr.io/kserve/charts/kserve-llmisvc-resources \
  --version "${KSERVE_VERSION}" --namespace kserve \
  --set kserve.controller.deploymentMode=Standard \
  --set kserve.controller.gateway.ingressGateway.enableGatewayApi=true \
  --set kserve.controller.gateway.ingressGateway.createGateway=false \
  --set kserve.controller.gateway.ingressGateway.kserveGateway=kserve/kserve-ingress-gateway \
  --set kserve.controller.gateway.ingressGateway.className=agentgateway \
  --set kserve.controller.gateway.disableIstioVirtualHost=true \
  --set kserve.controller.gateway.disableIngressCreation=false \
  --set kserve.controller.knativeAddressableResolver.enabled=false \
  --set kserve.controller.gateway.localGateway.gateway="" \
  --set kserve.controller.gateway.localGateway.gatewayService=""
kubectl rollout status deployment/llmisvc-controller-manager --namespace kserve --timeout=240s
helm upgrade -i --force-conflicts kserve-runtime-configs oci://ghcr.io/kserve/charts/kserve-runtime-configs \
  --version "${KSERVE_VERSION}" --namespace kserve \
  --set kserve.llmisvcConfigs.enabled=true

echo "==> Gateway API Inference Extension CRDs ${GAIE_VERSION}"
# --force-conflicts: il chart KServe installa una InferencePool CRD più vecchia
kubectl apply --server-side --force-conflicts -f "https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/${GAIE_VERSION}/manifests.yaml"

echo "==> agentgateway ${AGENTGATEWAY_VERSION}"
helm upgrade -i --force-conflicts agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds \
  --version "${AGENTGATEWAY_VERSION}" --namespace agentgateway-system --create-namespace
helm upgrade -i --force-conflicts agentgateway oci://cr.agentgateway.dev/charts/agentgateway \
  --version "${AGENTGATEWAY_VERSION}" --namespace agentgateway-system \
  --set inferenceExtension.enabled=true

echo "==> Gateway condiviso kserve-ingress-gateway"
# Service ClusterIP invece di LoadBalancer: con servicelb attivo, un LoadBalancer aprirebbe la porta 80 sull'host.
kubectl apply -f - <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayParameters
metadata:
  name: clusterip-only
  namespace: kserve
spec:
  service:
    spec:
      type: ClusterIP
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: kserve-ingress-gateway
  namespace: kserve
spec:
  gatewayClassName: agentgateway
  infrastructure:
    labels:
      serving.kserve.io/gateway: kserve-ingress-gateway
    parametersRef:
      group: agentgateway.dev
      kind: AgentgatewayParameters
      name: clusterip-only
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: All
EOF
kubectl wait --for=condition=Programmed gateway/kserve-ingress-gateway --namespace kserve --timeout=180s

echo "==> Fatto"

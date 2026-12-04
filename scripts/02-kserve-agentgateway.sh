#!/usr/bin/env bash
# Installa KServe (LLMInferenceService) dietro agentgateway, come da guida ufficiale:
#   https://agentgateway.dev/docs/kubernetes/latest/integrations/llm/routing/kserve/
# Rieseguibile: salta CRD Gateway API e release Helm già presenti (gli upgrade si fanno a mano).
# GATEWAY_SERVICE_TYPE: tipo del Service del Gateway (default LoadBalancer).
set -euo pipefail

GATEWAY_API_VERSION=v1.7.0
GAIE_VERSION=v1.6.2
CERT_MANAGER_VERSION=v1.21.3
KSERVE_VERSION=v0.21.0
AGENTGATEWAY_VERSION=v1.8.1
GATEWAY_SERVICE_TYPE=${GATEWAY_SERVICE_TYPE:-LoadBalancer}

# install <release> <namespace> <chart> <versione> [argomenti helm]
install() {
  if helm status "$1" --namespace "$2" >/dev/null 2>&1; then echo "    $1 già installata, salto"; return; fi
  helm upgrade --install "$1" "$3" --version "$4" --namespace "$2" --create-namespace "${@:5}"
}

echo "==> Gateway API CRDs"
# Alcune distribuzioni (k3s >= 1.37, AKS, ...) li installano già.
if kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  echo "    già presenti ($(kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}')), salto"
else
  kubectl apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
fi

echo "==> cert-manager"
install cert-manager cert-manager oci://quay.io/jetstack/charts/cert-manager "$CERT_MANAGER_VERSION" \
  --set crds.enabled=true --wait

echo "==> KServe"
install kserve-llmisvc-crd kserve oci://ghcr.io/kserve/charts/kserve-llmisvc-crd "$KSERVE_VERSION"
install kserve-llmisvc-resources kserve oci://ghcr.io/kserve/charts/kserve-llmisvc-resources "$KSERVE_VERSION" \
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
install kserve-runtime-configs kserve oci://ghcr.io/kserve/charts/kserve-runtime-configs "$KSERVE_VERSION" \
  --set kserve.llmisvcConfigs.enabled=true

echo "==> Gateway API Inference Extension CRDs"
# Dopo KServe: il suo chart installa una CRD InferencePool più vecchia, --force-conflicts la aggiorna.
kubectl apply --server-side --force-conflicts \
  -f "https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/${GAIE_VERSION}/manifests.yaml"

echo "==> agentgateway"
install agentgateway-crds agentgateway-system oci://cr.agentgateway.dev/charts/agentgateway-crds "$AGENTGATEWAY_VERSION"
install agentgateway agentgateway-system oci://cr.agentgateway.dev/charts/agentgateway "$AGENTGATEWAY_VERSION" \
  --set inferenceExtension.enabled=true

echo "==> Gateway kserve-ingress-gateway (Service ${GATEWAY_SERVICE_TYPE})"
kubectl apply -f - <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayParameters
metadata:
  name: kserve-ingress-gateway
  namespace: kserve
spec:
  service:
    spec:
      type: ${GATEWAY_SERVICE_TYPE}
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
      name: kserve-ingress-gateway
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: All
EOF
kubectl wait --for=condition=Programmed gateway/kserve-ingress-gateway --namespace kserve --timeout=180s

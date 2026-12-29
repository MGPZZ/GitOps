{{- define "waiting-room.image" -}}
{{- $repo := .image -}}
{{- if .root.Values.ecrRegistry -}}
{{- printf "%s/%s" (trimSuffix "/" .root.Values.ecrRegistry) $repo -}}
{{- else -}}
{{- $repo -}}
{{- end -}}
{{- end -}}

{{- define "waiting-room.redisEnv" -}}
{{- if .Values.valkey.existingSecret }}
- name: REDIS_HOST
  valueFrom:
    secretKeyRef:
      name: {{ .Values.valkey.existingSecret | quote }}
      key: host
- name: REDIS_PORT
  valueFrom:
    secretKeyRef:
      name: {{ .Values.valkey.existingSecret | quote }}
      key: port
{{- else }}
- name: REDIS_HOST
  value: {{ .Values.valkey.host | quote }}
- name: REDIS_PORT
  value: {{ .Values.valkey.port | quote }}
{{- end }}
- name: REDIS_TLS
  value: "true"
- name: REDIS_CLUSTER
  value: "true"
{{- end -}}

{{- define "waiting-room.upstreamEnv" -}}
- name: FRONTEND_NAMESPACE
  value: {{ .Values.frontendNamespace | quote }}
- name: FRONTEND_STABLE_SERVICE
  value: {{ .Values.frontendStableService | quote }}
- name: FRONTEND_CANARY_SERVICE
  value: {{ .Values.frontendCanaryService | quote }}
- name: FRONTEND_SERVICE_PORT
  value: {{ .Values.frontendServicePort | quote }}
- name: UPSTREAM_HTTP_ROUTE_NAME
  value: {{ .Values.upstreamHttpRouteName | quote }}
{{- end -}}

{{- define "waiting-room.backendTargets" -}}
{{- $targets := dict -}}
{{- range $name, $config := .Values.backendQueue.ports -}}
{{- $url := printf "http://%s.%s.svc.cluster.local:8080" $name $.Values.backendNamespace -}}
{{- $_ := set $targets $name (dict "port" $config.port "url" $url "requestsPerPod" $config.requestsPerPod "maxWaitMs" $.Values.backendQueue.maxWaitMs "requestMs" $config.requestMs) -}}
{{- end -}}
{{- toJson $targets -}}
{{- end -}}

{{- define "waiting-room.routeSwitch" -}}
const { readFileSync } = require("node:fs");
const { setTimeout: delay } = require("node:timers/promises");

const enabled = process.env.WAITING_ROOM_ENABLED;
const frontendNamespace = encodeURIComponent(process.env.FRONTEND_NAMESPACE);
const backendNamespace = encodeURIComponent(process.env.BACKEND_NAMESPACE);
const backendPorts = JSON.parse(process.env.BACKEND_QUEUE_PORTS);
const appPath = "/apis/argoproj.io/v1alpha1/namespaces/argocd/applications/route-author";
const routePath = "/apis/gateway.networking.k8s.io/v1/namespaces/" + frontendNamespace + "/httproutes/";
const tokenPath = "/var/run/secrets/kubernetes.io/serviceaccount/token";
const authorization = "Bearer " + readFileSync(tokenPath, "utf8").trim();

async function request(method, path, patch) {
  const response = await fetch("https://kubernetes.default.svc" + path, {
    method,
    headers: { authorization, "content-type": "application/json-patch+json" },
    body: patch ? JSON.stringify(patch) : undefined,
    signal: AbortSignal.timeout(10000),
  });
  if (method === "GET" && response.status === 404) return null;
  if (!response.ok) {
    throw new Error(method + " " + path + " returned HTTP " + response.status + ": " + await response.text());
  }
  return response.json();
}

async function switchBackendRoutes() {
  const enabling = enabled === "true";
  const aliases = await Promise.all(Object.entries(backendPorts).map(async ([name, config]) => {
    const alias = name + "-api";
    const path = "/api/v1/namespaces/" + backendNamespace + "/services/" + alias;
    const service = await request("GET", path);
    if (!service && !enabling) return null;
    if (service?.metadata.labels?.["app.kubernetes.io/component"] !== "bank-api-alias" ||
        service.spec.ports.length !== 1 || service.spec.ports[0].port !== 8080) {
      throw new Error("Missing or invalid bank API alias " + alias);
    }
    const app = enabling ? "backend-queue" : name;
    const targetPort = enabling ? config.port : 8080;
    if (service.spec.selector?.app !== app || service.spec.ports[0].targetPort !== targetPort) {
      await request("PATCH", path, [
        { op: "test", path: "/metadata/resourceVersion", value: service.metadata.resourceVersion },
        { op: "replace", path: "/spec/selector/app", value: app },
        { op: "replace", path: "/spec/ports/0/targetPort", value: targetPort },
      ]);
    }
    return { alias, targetPort };
  }));
  const endpointPath = "/apis/discovery.k8s.io/v1/namespaces/" + backendNamespace + "/endpointslices?labelSelector=";
  for (let attempt = 0; attempt < 30; attempt++) {
    const settled = await Promise.all(aliases.filter(Boolean).map(async ({ alias, targetPort }) => {
      const endpoints = await request("GET", endpointPath + encodeURIComponent("kubernetes.io/service-name=" + alias));
      const readySlices = endpoints.items.filter(slice => slice.endpoints.some(endpoint => endpoint.conditions?.ready));
      return (!enabling || readySlices.length > 0) &&
        readySlices.every(slice => slice.ports.some(port => port.port === targetPort));
    }));
    if (settled.every(Boolean)) return;
    await delay(1000);
  }
  throw new Error("Bank API EndpointSlices did not switch to the expected ports.");
}

// route-author swaps the Gateway routes. The App of Apps root does not render helm.parameters,
// so its self-heal leaves the value written here alone.
async function setWaitingRoom() {
  const app = await request("GET", appPath);
  if (!app) {
    if (enabled === "false") return false;
    throw new Error("The route-author Argo CD Application is missing.");
  }

  const parameterName = "waitingRoom.enabled";
  const parameters = app.spec.source.helm.parameters ?? [];
  const existing = parameters.filter(parameter => parameter.name === parameterName);
  const patch = [
    { op: "test", path: "/metadata/resourceVersion", value: app.metadata.resourceVersion },
  ];
  if (existing.length !== 1 || existing[0].value !== enabled || existing[0].forceString) {
    patch.push({
      op: "add",
      path: "/spec/source/helm/parameters",
      value: [...parameters.filter(parameter => parameter.name !== parameterName), { name: parameterName, value: enabled }],
    });
  }

  if (patch.length > 1) await request("PATCH", appPath, patch);
  return true;
}

async function switchRoute() {
  await switchBackendRoutes();
  if (!await setWaitingRoom()) return;

  if (enabled === "false") {
    // Keep the waiting backends alive until Argo CD restores the direct frontend route.
    for (let attempt = 0; attempt < 60; attempt++) {
      const [directRoute, waitingRoute] = await Promise.all([
        request("GET", routePath + "mak-app-route"),
        request("GET", routePath + "mak-app-waiting-route"),
      ]);
      if (directRoute?.spec.parentRefs?.some(parent => parent.name === "my-gateway") && !waitingRoute) return;
      await delay(3000);
    }
    throw new Error("The direct bank route was not restored or the waiting-room route was not removed.");
  }
}

switchRoute().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
{{- end -}}


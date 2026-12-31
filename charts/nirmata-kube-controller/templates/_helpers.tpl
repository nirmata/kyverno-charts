{{- define "controller.imagePullSecret" }}
{{- printf "{\"auths\":{\"%s\":{\"auth\":\"%s\"}}}" .imageRegistry (printf "%s:%s" .registryUserName .registryPassword | b64enc) | b64enc }}
{{- end }}

{{/*
controller.imagePullSecretName: the Secret the controller and otel-agent pods pull images with,
or empty for none.
  - createSecret: true  -> the chart creates the Secret (imagePullSecret.yaml) under
                           global.imagePullSecretName, or nirmata-controller-registry-secret if unset.
  - createSecret: false -> an existing Secret named by global.imagePullSecretName; unset means none.
*/}}
{{- define "controller.imagePullSecretName" -}}
{{- if .Values.global.createSecret -}}
{{- default "nirmata-controller-registry-secret" .Values.global.imagePullSecretName -}}
{{- else -}}
{{- .Values.global.imagePullSecretName | default "" -}}
{{- end -}}
{{- end -}}

{{- define "controller.metricsEndpointDomain" }}
{{- $url := .Values.nirmataURL | default "wss://nirmata.io/tunnels" }}
{{- $withoutProtocol := $url | trimPrefix "wss://" | trimPrefix "ws://" | trimPrefix "https://" | trimPrefix "http://" }}
{{- $domain := $withoutProtocol | splitList "/" | first }}
{{- $domain }}
{{- end }}
{{/*
Proxy environment variables. Each variable is rendered only when its value is set,
so setting just proxy.httpsProxy is enough to route the wss/https traffic through the proxy.
*/}}
{{- define "controller.proxyEnv" }}
{{- with .Values.proxy.httpProxy }}
- name: HTTP_PROXY
  value: {{ . | quote }}
{{- end }}
{{- with .Values.proxy.httpsProxy }}
- name: HTTPS_PROXY
  value: {{ . | quote }}
{{- end }}
{{- with .Values.proxy.noProxy }}
- name: NO_PROXY
  value: {{ . | quote }}
{{- end }}
{{- end }}
{{/*
controller.otelExternalLabels renders the `external_labels` block of the otel-agent
prometheusremotewrite exporter (text, no leading/trailing newline), or nothing.

Why: after first registration the controller patches
`exporters.prometheusremotewrite.external_labels.{clusterId,tenantId}` into the live
`otel-agent-config` ConfigMap, and reads clusterId back from it on startup (a missing
clusterId triggers re-registration). Because the ConfigMap is Helm-managed, a plain
`helm upgrade` would re-render it without those labels and wipe the cluster identity.

Resolution order:
  1. LIVE ConfigMap (via `lookup`): if the existing `otel-agent-config` already holds a
     complete identity (clusterId AND tenantId, both non-empty strings) it is preserved
     verbatim. It always wins, so a stale pinned value can never overwrite an identity the
     controller freshly registered (e.g. after re-onboarding the cluster).
  2. Values fallback: `cluster.id` + `cluster.tenantId`, used only when the live ConfigMap
     has no complete identity: a fresh install, or a renderer with no cluster access
     (`helm template`, Argo CD), where `lookup` always returns nothing.
  3. Otherwise nothing is rendered and the controller registers itself and writes both IDs.

`cluster.id` and `cluster.tenantId` must be set together: the render fails whenever exactly
one of them is set, regardless of live state.

The live config.yaml is walked level by level, guarding each level with `kindIs "map"`
(sprig `dig` would panic on a non-map intermediate such as `exporters: null`), and live IDs
that are not strings (null, numbers, maps) are treated as absent.

The block is emitted ONLY when both IDs are known. With just one of them the controller
would skip registration (clusterId present) while the otel-agent `wait-for-tenantid`
initContainer waits forever for tenantId; emitting nothing instead lets the controller
re-register and write both.
*/}}
{{- define "controller.otelExternalLabels" -}}
{{- $cluster := .Values.cluster | default dict -}}
{{- if or (and $cluster.id (not $cluster.tenantId)) (and $cluster.tenantId (not $cluster.id)) -}}
  {{- fail "cluster.id and cluster.tenantId must be set together (or both left empty)" -}}
{{- end -}}
{{- $id := "" -}}
{{- $tenantId := "" -}}
{{- /* 1. Identity already present in the live ConfigMap wins. */ -}}
{{- $existing := lookup "v1" "ConfigMap" .Values.namespace "otel-agent-config" | default dict -}}
{{- $cfg := fromYaml (dig "data" "config.yaml" "" $existing) | default dict -}}
{{- $exporters := get $cfg "exporters" -}}
{{- if kindIs "map" $exporters -}}
  {{- $prw := get $exporters "prometheusremotewrite" -}}
  {{- if kindIs "map" $prw -}}
    {{- $labels := get $prw "external_labels" -}}
    {{- if kindIs "map" $labels -}}
      {{- $liveId := get $labels "clusterId" -}}
      {{- $liveTenantId := get $labels "tenantId" -}}
      {{- if and (kindIs "string" $liveId) (kindIs "string" $liveTenantId) $liveId $liveTenantId -}}
        {{- $id = $liveId -}}
        {{- $tenantId = $liveTenantId -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- /* 2. Fall back to the values (validated above to be both set or both empty). */ -}}
{{- if and (not $id) $cluster.id $cluster.tenantId -}}
  {{- $id = toString $cluster.id -}}
  {{- $tenantId = toString $cluster.tenantId -}}
{{- end -}}
{{- if and $id $tenantId -}}
external_labels:
  clusterId: {{ $id | quote }}
  tenantId: {{ $tenantId | quote }}
{{- end -}}
{{- end }}

{{/*
controller.policyExceptionKinds: the single source of truth for every PolicyException kind the
controller needs RBAC for and/or watches. nirmata-kube-controller.yaml renders it, via
`include "controller.policyExceptionKinds" . | fromYamlArray`, into FOUR places, so they can no
longer drift apart:

  1. nirmata:readonly                           get/list/watch      (always rendered)
  2. nirmata:policy-exceptions                  create/update/patch/delete (policyExceptions feature)
  3. nirmata:kyverno-cleanup-policy-exceptions  get/list/watch/delete      (policyExceptions feature
                                                and kyvernoCleanup.policyExceptionRbac.enabled)
  4. WatchedResources in nirmata-kube-controller-config (one `policyexceptions.<version>.<group>`
     line per entry of `watchVersions`)

This is a template and NOT a values.yaml key on purpose: `helm upgrade --reuse-values` keeps the
values of the previous release and a brand new values key would arrive empty, silently dropping
the RBAC rules and watch entries rendered from it.

Output: a YAML list; each item has
  group:         the API group of the PolicyException CRD. Gets RBAC rules in roles 1-3.
  watchVersions: the served versions NCH ingests events for, as `<version>` strings. Each one
                 becomes a `policyexceptions.<version>.<group>` WatchedResources line. It MUST only
                 contain versions the CRD serves (a watch on an unserved version fails). Use `[]`
                 to grant RBAC without watching.

Kinds (served versions taken from the Kyverno CRDs shipped by enterprise-kyverno 1.14 - 1.19):

  | group               | served versions                      | watched here  |
  |---------------------|--------------------------------------|---------------|
  | kyverno.io          | v2 (storage), v2beta1                | v2beta1, v2   |
  | policies.kyverno.io | v1alpha1 (1.14+), v1beta1 (1.16+),   | none          |
  |                     | v1 (1.17+)                           |               |

  kyverno.io v2alpha1 is NOT served by any Kyverno release, so it must never be watched.

policies.kyverno.io (the CEL based PolicyException) gets RBAC but is deliberately NOT watched:
NCH ingests exception events by kind only (K8sChangeEventsHandler -> PolicyExceptionUtils
.createFromJson) and cannot parse CEL exceptions, so streaming them would only produce events it
cannot handle. Set `watchVersions` for it here once NCH can ingest them.

To add a kind: append an item here. The chart's own readonly, write and cleanup roles and watch
list pick it up with no further template change, but three other places do NOT and must be updated
in the same change:

  - the chart test fixtures: `wantExceptionKinds` (and `unwatchedExceptionGroups` if the group must
    not be watched) in test/chart/exceptions_test.go, and the hard-coded group list in
    assertCleanupRole in test/chart/cleanup_rbac_test.go. `make test-chart` fails until they match.
  - the hand-kept java-cluster copies: K8sClientUtils.generateKubeControllerConfig (service-cluster),
    K8sUtils.generateKubeControllerConfig (lib-provider-k8s-cluster) and
    service-cluster/.../controller/policyexception-role.yaml, plus java-cluster's
    KubeControllerExceptionCoverageTest (its pinned EXCEPTION_GROUPS mirror of this list) and the
    exact-match role constants in K8sClientUtilsTests. java-cluster cannot render this chart and
    nothing compares the two, so a change here alone fails no java-cluster test.
  - the kinds table above and the README section "Helm chart: policy exception RBAC and watch
    list".

Note: `policyexceptions/status` is granted on every group (read and write roles); granting a
subresource that a given CRD does not define is harmless in RBAC.
*/}}
{{- define "controller.policyExceptionKinds" -}}
- group: kyverno.io
  watchVersions: [v2beta1, v2]
- group: policies.kyverno.io
  watchVersions: []
{{- end -}}
{{/*
controller.namespaceRoleRules renders the rules of the nirmata:controller-namespace Role, the
permissions of the nirmata ServiceAccount in the agent namespace:

- get on the Secrets the controller reads at start-up: the token Secret its ServiceAccount lists
  (nirmata-sa-secret, controllers/kubecontroller/account.go), the API token Secret (apiTokenSecret,
  main.go getAPIToken) and the Nirmata service account token Secret (main.go getServiceAccountToken),
  plus rbac.namespaceRole.extraSecretNames;
- create/update/delete on ConfigMaps: the report cache shards (controllers/reports/store.go, dynamic
  names), the labels the controller writes into otel-agent-config (controllers/kubecontroller/cluster.go)
  and Control Hub's cluster metadata ConfigMap. get/list/watch come from the `view` binding;
- rbac.namespaceRole.extraRules.

An extra rule fails the render if it would let the ServiceAccount reach into pods, mint tokens,
read Secrets, or create, change or delete pods, other workloads, RBAC or NetworkPolicies:
- with any verb (reads included): resource "*"; any Secrets rule (Secrets are granted only through
  extraSecretNames, get by name); pods/exec, pods/attach, pods/portforward, pods/proxy,
  pods/ephemeralcontainers, services/proxy and serviceaccounts/token, also as pods/*, services/*,
  serviceaccounts/* or under the parent "*". `get` matters too: some API servers authorize a websocket
  exec or attach with `get`;
- a write or delete verb (create, update, patch, delete, deletecollection, "*") on one of $forbidden
  (or a subresource of one), on any scale subresource (a name ending in /scale), or on API group "*".
  $forbidden holds the Kubernetes workloads and RBAC, plus the pod-creating resources of common
  operators (OpenShift DeploymentConfigs and builds, Argo Workflows and Rollouts, Tekton runs,
  KubeVirt virtual machines). It cannot know every custom resource whose controller creates pods;
- a write or delete verb on NetworkPolicies (any resource named *networkpolicies, such as Cilium's or
  Calico's): they would let the ServiceAccount lift the chart's NetworkPolicy;
- the verbs escalate, bind or impersonate on anything, and the verb "*", which includes them.
nonResourceURLs are not valid in a Role. Resource names and verbs are compared in lower case.
*/}}
{{- define "controller.namespaceRoleRules" -}}
{{- $rbac := .Values.rbac | default dict }}
{{- $nsRole := get $rbac "namespaceRole" | default dict }}
{{- $secretNames := list "nirmata-sa-secret" (.Values.apiTokenSecret | default "nirmata-api-token") "nirmata-service-account-token" }}
{{- range (get $nsRole "extraSecretNames" | default list) }}
{{- $secretNames = append $secretNames (toString .) }}
{{- end }}
{{- /* The ServiceAccount (and Control Hub through the tunnel) must not be able to read the tunnel
credential, and its Secret must not share a name with another Secret the chart renders. */}}
{{- with include "controller.tunnelCredentialSecretName" . }}
{{- if has . (append $secretNames "nirmata-api-token") }}
{{- fail (printf "tunnelCredential: Secret %q is one the agent ServiceAccount may read or the chart uses for another Secret (nirmata-sa-secret, nirmata-api-token, apiTokenSecret, nirmata-service-account-token, rbac.namespaceRole.extraSecretNames); give the credential a Secret of its own" .) }}
{{- end }}
{{- end }}
- apiGroups: [""]
  resources: ["secrets"]
  resourceNames: {{ $secretNames | uniq | toJson }}
  verbs: ["get"]
- apiGroups: [""]
  resources: ["configmaps"]
  verbs: ["create", "update", "delete"]
{{- $forbidden := list "pods" "podtemplates" "replicationcontrollers" "deployments" "replicasets" "statefulsets" "daemonsets" "jobs" "cronjobs" "roles" "rolebindings" "clusterroles" "clusterrolebindings" }}
{{- /* Pod-creating resources of common operators: OpenShift, Argo, Tekton, Shipwright, KubeVirt. */}}
{{- $forbidden = concat $forbidden (list "deploymentconfigs" "buildconfigs" "builds" "buildruns" "workflows" "cronworkflows" "rollouts" "taskruns" "pipelineruns" "virtualmachines" "virtualmachineinstances") }}
{{- /* Subresources refused with any verb, by parent resource ("*" stands for any parent). */}}
{{- $podAccess := list "exec" "attach" "portforward" "ephemeralcontainers" }}
{{- $anyVerbSubresources := dict "pods" (concat $podAccess (list "proxy" "*")) "services" (list "proxy" "*") "serviceaccounts" (list "token" "*") "*" (concat $podAccess (list "proxy" "token" "*")) }}
{{- $writeVerbs := list "create" "update" "patch" "delete" "deletecollection" "*" }}
{{- $neverVerbs := list "escalate" "bind" "impersonate" }}
{{- $extraRules := get $nsRole "extraRules" | default list }}
{{- range $i, $rule := $extraRules }}
{{- if not (kindIs "map" $rule) }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d] must be a Kubernetes PolicyRule (a map)" $i) }}
{{- end }}
{{- if hasKey $rule "nonResourceURLs" }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: nonResourceURLs are not valid in a Role" $i) }}
{{- end }}
{{- $verbs := get $rule "verbs" | default list }}
{{- $writes := false }}
{{- range $verbs }}
{{- /* Verbs are compared in lower case, like resources: "Delete" counts as delete. */}}
{{- $verb := lower (toString .) }}
{{- if has $verb $neverVerbs }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: the verb %q is not allowed" $i (toString .)) }}
{{- end }}
{{- if has $verb $writeVerbs }}
{{- $writes = true }}
{{- end }}
{{- end }}
{{- range (get $rule "resources" | default list) }}
{{- $resource := lower (toString .) }}
{{- $parts := splitList "/" $resource }}
{{- $parent := first $parts }}
{{- $sub := "" }}
{{- if gt (len $parts) 1 }}
{{- $sub = index $parts 1 }}
{{- end }}
{{- if eq $resource "*" }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: resource \"*\" is not allowed with any verb: it covers Secrets and the pods/exec, pods/attach, pods/portforward, pods/proxy, pods/ephemeralcontainers, services/proxy and serviceaccounts/token subresources" $i) }}
{{- end }}
{{- if eq $parent "secrets" }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: Secrets rules are not allowed (%q): list the Secret names in rbac.namespaceRole.extraSecretNames, which grants get on those names only" $i .) }}
{{- end }}
{{- if and $sub (has $sub (get $anyVerbSubresources $parent | default list)) }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: %q is not allowed with any verb: it would let the agent ServiceAccount run commands in, attach to, port-forward to, proxy to or add containers to pods, proxy to Services, or create ServiceAccount tokens" $i .) }}
{{- end }}
{{- end }}
{{- if $writes }}
{{- if has "*" (get $rule "apiGroups" | default list) }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: write or delete verbs on apiGroups \"*\" are not allowed" $i) }}
{{- end }}
{{- range (get $rule "resources" | default list) }}
{{- $resource := lower (toString .) }}
{{- $base := splitList "/" $resource | first }}
{{- if or (eq $base "*") (has $base $forbidden) (hasSuffix "/scale" $resource) }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: %v on %q is not allowed: the agent ServiceAccount must not create, change or delete workloads or RBAC" $i $verbs .) }}
{{- end }}
{{- if hasSuffix "networkpolicies" $base }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: %v on %q is not allowed: the agent ServiceAccount must not create, change or delete NetworkPolicies" $i $verbs .) }}
{{- end }}
{{- end }}
{{- end }}
{{- if has "*" $verbs }}
{{- fail (printf "rbac.namespaceRole.extraRules[%d]: the verb \"*\" is not allowed: it includes escalate, bind and impersonate; list the verbs the rule needs" $i) }}
{{- end }}
{{- end }}
{{- with $extraRules }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{- /*
controller.otelAgentServiceAccount: the otel-agent's ServiceAccount. A helper, not a values.yaml key,
so `helm upgrade --reuse-values` from an older release renders it too.
*/}}
{{- define "controller.otelAgentServiceAccount" -}}
nirmata-otel-agent
{{- end -}}

{{- /*
  The networkPolicy.nirmata.cidrs default. It stands for the Nirmata SaaS address list, which is not
  published yet; while the list holds it, no NetworkPolicy is rendered.
*/}}
{{- define "controller.networkPolicyPlaceholder" -}}
PENDING-NIRMATA-SAAS-ADDRESSES
{{- end -}}

{{- /*
  Whether the NetworkPolicy is rendered: "off" (networkPolicy.enabled is not set), "placeholder"
  (enabled, but networkPolicy.nirmata.cidrs still holds the placeholder) or "on".
*/}}
{{- define "controller.networkPolicyState" -}}
{{- $np := .Values.networkPolicy | default dict }}
{{- $nirmata := $np.nirmata | default dict }}
{{- if not $np.enabled }}off
{{- else if and (kindIs "slice" ($nirmata.cidrs | default list)) (has (include "controller.networkPolicyPlaceholder" .) ($nirmata.cidrs | default list)) }}placeholder
{{- else }}on
{{- end }}
{{- end -}}
{{/*
controller.tunnelCredentialSecretName returns the name of the Secret whose `credential` key the
kube-controller presents to the tunnel at registration (env NIRMATA_TUNNEL_CREDENTIAL), or nothing
when tunnelCredential.enabled is false: tunnelCredential.existingSecret when set, otherwise
tunnelCredential.secretName (default nirmata-tunnel-credential), which the chart manages.
It never reads the cluster.
*/}}
{{- define "controller.tunnelCredentialSecretName" -}}
{{- $tc := .Values.tunnelCredential | default dict -}}
{{- if get $tc "enabled" -}}
{{- get $tc "existingSecret" | default (get $tc "secretName") | default "nirmata-tunnel-credential" -}}
{{- end -}}
{{- end -}}

{{/*
controller.tunnelCredentialData returns the base64 `data.credential` of the Secret the chart manages,
or nothing when the feature is off or tunnelCredential.existingSecret names a Secret the chart does not
manage. Include it once per render: a fresh install generates a new random value on every call.

Resolution order:
  1. tunnelCredential.value, at least 32 bytes (both value and existingSecret set fails);
  2. the live Secret (via `lookup`), so `helm upgrade` keeps the value ops hold the hash of; a live
     Secret without a `credential` key fails rather than being overwritten;
  3. a new random value: 32 bytes from crypto/rand (sprig randBytes), base64url without padding.
Step 3 runs only when the chart can read the cluster. `helm template` (Argo CD and other GitOps tools)
and a client-side `--dry-run` render with no cluster, where `lookup` returns nothing: generating there
would replace the credential on every render, so the render fails and asks for value or existingSecret.
The probe is the kube-system Namespace, which every cluster has.
*/}}
{{- define "controller.tunnelCredentialData" -}}
{{- $tc := .Values.tunnelCredential | default dict -}}
{{- if and (get $tc "enabled") (get $tc "existingSecret") (get $tc "value") -}}
  {{- fail "tunnelCredential: set either value or existingSecret, not both" -}}
{{- end -}}
{{- if and (get $tc "enabled") (not (get $tc "existingSecret")) -}}
{{- $name := include "controller.tunnelCredentialSecretName" . -}}
{{- $value := get $tc "value" | default "" | toString -}}
{{- if $value -}}
  {{- if lt (len $value) 32 -}}
    {{- fail "tunnelCredential.value must be at least 32 bytes; leave it empty to have the chart generate one" -}}
  {{- end -}}
  {{- $value | b64enc -}}
{{- else -}}
  {{- $live := lookup "v1" "Secret" .Values.namespace $name | default dict -}}
  {{- if $live -}}
    {{- $data := dig "data" "credential" "" $live -}}
    {{- if not $data -}}
      {{- fail (printf "tunnelCredential: Secret %s/%s exists but has no 'credential' key; delete it to have a new credential generated, or set tunnelCredential.existingSecret or tunnelCredential.value" .Values.namespace $name) -}}
    {{- end -}}
    {{- $data -}}
  {{- else if not (lookup "v1" "Namespace" "" "kube-system") -}}
    {{- fail "tunnelCredential: the chart cannot read the cluster (helm template, GitOps or a client-side --dry-run), so it cannot keep a generated credential across renders; set tunnelCredential.existingSecret or tunnelCredential.value" -}}
  {{- else -}}
    {{- randBytes 32 | replace "+" "-" | replace "/" "_" | trimSuffix "=" | b64enc -}}
  {{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

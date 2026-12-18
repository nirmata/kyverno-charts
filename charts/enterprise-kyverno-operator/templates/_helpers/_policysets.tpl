{{- /*
Policy set selection (CS-3864).

The operator chart does not install Kyverno, so the Kyverno version is detected, in this order:
  1. policies.kyvernoVersion (explicit; a version or an image reference such as ghcr.io/nirmata/kyverno:v1.18.0-n4k.nirmata.6)
  2. the image tag (or app.kubernetes.io/version label) of the Kyverno admission controller Deployment
     (.Values.kyvernoNamespace/.Values.kyvernoDeployment), read with lookup. lookup returns nothing with
     helm template, --dry-run=client and Argo CD, so this step is skipped there.
  3. API discovery of the policies.kyverno.io ValidatingPolicy versions the cluster serves, which gives a
     minimum: v1 => 1.17, v1beta1 => 1.16, v1alpha1 => 1.14 (1.14 and 1.15 both serve only v1alpha1).
  4. unknown.

Kyverno version support:
  - CEL policy types (policies.kyverno.io ValidatingPolicy, ...) are supported from Kyverno 1.15.
  - ClusterPolicy (kyverno.io) is deprecated from 1.19 and unsupported from 1.20: the legacy engine is
    deleted, so ClusterPolicies are never enforced, and the webhook denies their create and spec update.
    The ClusterPolicy CRD is still served in 1.20 (to read and delete old objects), and 1.19 and 1.20 serve
    the same policy APIs, so API discovery cannot tell them apart.
policies.policyType "auto" (default) therefore picks, per policy set:
  - Kyverno 1.20 or later (known from policies.kyvernoVersion or the Deployment), or a cluster that no longer
    serves kyverno.io/v1 ClusterPolicy: the CEL variant. A policy set without a usable CEL variant fails.
  - Otherwise ClusterPolicy (unchanged behaviour; the CEL variant is opt-in), including a version known only
    from API discovery (helm template, Argo CD): >= 1.17 can be 1.19 or 1.20, so switching an existing install
    to CEL there would be a silent change. NOTES then asks for policies.kyvernoVersion.
"clusterpolicy" and "cel" force one type ("clusterpolicy" fails on Kyverno 1.20 or later); a "-cel" name
always selects the CEL variant.

The built-in CEL sets are pinned to the policies.celPolicySets.branch, by default the release branch
release/enterprise-kyverno-operator-<chart major>.<chart minor> of nirmata/kyverno-policies (see
"enterprise-kyverno.celPolicySetsBranch"), so a chart version always installs the same policies.
*/ -}}

{{- /* Normalizes a version or an image reference to "X.Y.Z", or "" when none is found. */ -}}
{{- define "enterprise-kyverno.normalizeKyvernoVersion" -}}
{{- $s := toString . | trim -}}
{{- /* Image reference: keep the tag of the last path segment, drop a digest. */ -}}
{{- $s = last (splitList "/" $s) -}}
{{- $s = first (splitList "@" $s) -}}
{{- if contains ":" $s -}}{{- $s = last (splitList ":" $s) -}}{{- end -}}
{{- $v := regexFind "^v?[0-9]+\\.[0-9]+(\\.[0-9]+)?" $s | trimPrefix "v" -}}
{{- if and $v (eq (len (splitList "." $v)) 2) -}}{{- $v = printf "%s.0" $v -}}{{- end -}}
{{- $v -}}
{{- end -}}

{{- /* YAML: {version, source, minimumOnly, clusterPolicyServed} */ -}}
{{- define "enterprise-kyverno.kyvernoVersion" -}}
{{- $version := "" -}}
{{- $source := "" -}}
{{- $minimumOnly := false -}}
{{- with .Values.policies.kyvernoVersion -}}
  {{- $version = include "enterprise-kyverno.normalizeKyvernoVersion" . -}}
  {{- if not $version -}}
    {{- fail (printf "policies.kyvernoVersion: %q is not a Kyverno version (expected e.g. 1.18.0 or an image reference with that tag)" (toString .)) -}}
  {{- end -}}
  {{- $source = "policies.kyvernoVersion" -}}
{{- end -}}
{{- if not $version -}}
  {{- $ns := .Values.kyvernoNamespace | default "kyverno" -}}
  {{- $name := .Values.kyvernoDeployment | default "kyverno-admission-controller" -}}
  {{- $dep := lookup "apps/v1" "Deployment" $ns $name -}}
  {{- if $dep -}}
    {{- range $c := $dep.spec.template.spec.containers -}}
      {{- if and (not $version) (eq $c.name "kyverno") -}}
        {{- $version = include "enterprise-kyverno.normalizeKyvernoVersion" $c.image -}}
      {{- end -}}
    {{- end -}}
    {{- if not $version -}}
      {{- $version = include "enterprise-kyverno.normalizeKyvernoVersion" (dig "metadata" "labels" "app.kubernetes.io/version" "" $dep) -}}
    {{- end -}}
    {{- if $version -}}{{- $source = printf "Deployment %s/%s" $ns $name -}}{{- end -}}
  {{- end -}}
{{- end -}}
{{- if not $version -}}
  {{- $minimumOnly = true -}}
  {{- if .Capabilities.APIVersions.Has "policies.kyverno.io/v1/ValidatingPolicy" -}}
    {{- $version = "1.17.0" -}}
    {{- $source = "API discovery (policies.kyverno.io/v1 ValidatingPolicy)" -}}
  {{- else if .Capabilities.APIVersions.Has "policies.kyverno.io/v1beta1/ValidatingPolicy" -}}
    {{- $version = "1.16.0" -}}
    {{- $source = "API discovery (policies.kyverno.io/v1beta1 ValidatingPolicy)" -}}
  {{- else if .Capabilities.APIVersions.Has "policies.kyverno.io/v1alpha1/ValidatingPolicy" -}}
    {{- $version = "1.14.0" -}}
    {{- $source = "API discovery (policies.kyverno.io/v1alpha1 ValidatingPolicy)" -}}
  {{- end -}}
{{- end -}}
{{- /* Only a positive answer is trusted: a cluster without Kyverno serves neither API. */ -}}
{{- $cpolServed := true -}}
{{- if and (.Capabilities.APIVersions.Has "policies.kyverno.io/v1/ValidatingPolicy") (not (.Capabilities.APIVersions.Has "kyverno.io/v1/ClusterPolicy")) -}}
  {{- $cpolServed = false -}}
{{- end -}}
{{- toYaml (dict "version" $version "source" ($source | default "unknown") "minimumOnly" $minimumOnly "clusterPolicyServed" $cpolServed) -}}
{{- end -}}

{{- /* Built-in policy sets. helm: the ClusterPolicy chart; celDir/celMin: the CEL variant (Kustomize directory
       of policies.celPolicySets) and the minimum Kyverno version its policy API versions need; celReportsRbac:
       resources ({apiGroup: [resources]}) the CEL policies match that the Kyverno reports controller cannot read
       by default (it aggregates "view"). Without get/list/watch on them Kyverno marks the policies not ready
       (RBACPermissionsGranted=False), so templates/clusterrole-policyset-reports.yaml grants it. */ -}}
{{- define "enterprise-kyverno.builtinPolicySets" -}}
k8s-best-practices:
  helm: [kubernetes-best-practice-policies, "0.2.1"]
pod-security-baseline:
  helm: [pss-baseline-policies, "0.3.1"]
  celDir: pod-security-vpol/baseline
  celMin: "1.15.0"
pod-security-restricted:
  helm: [pss-restricted-policies, "0.4.1"]
  celDir: pod-security-vpol/restricted
  celMin: "1.15.0"
rbac-best-practices:
  helm: [rbac-best-practice-policies, "0.1.2"]
  celDir: rbac-best-practices-vpol
  celMin: "1.15.0"
  celReportsRbac:
    rbac.authorization.k8s.io: [roles, clusterroles, rolebindings, clusterrolebindings]
multitenancy-best-practices:
  helm: [multitenancy-best-practice-policies, "0.2.1"]
  celDir: multitenancy-benchmarks-vpol
  celMin: "1.17.0"
{{- end -}}

{{- /* YAML: {kyverno: <kyvernoVersion>, policyType, sets: [{name, type: helm|cel, chart, version, dir, reportsRbac}]} */ -}}
{{- define "enterprise-kyverno.resolvedPolicySets" -}}
{{- $builtin := include "enterprise-kyverno.builtinPolicySets" . | fromYaml -}}
{{- $kyv := include "enterprise-kyverno.kyvernoVersion" . | fromYaml -}}
{{- $ver := $kyv.version -}}
{{- $mode := .Values.policies.policyType | default "auto" -}}
{{- if not (has $mode (list "auto" "clusterpolicy" "cel")) -}}
  {{- fail (printf "policies.policyType: %q is not one of auto, clusterpolicy, cel" $mode) -}}
{{- end -}}
{{- /* ClusterPolicy is known not to work: Kyverno 1.20 or later, or the API is no longer served. */ -}}
{{- $cpolUnsupported := or (not $kyv.clusterPolicyServed) (and $ver (not $kyv.minimumOnly) (semverCompare ">=1.20.0" $ver)) -}}
{{- $verDesc := ternary "unknown" (printf "%s%s (%s)" (ternary ">= " "" $kyv.minimumOnly) $ver $kyv.source) (empty $ver) -}}

{{- /* Exact names, trimmed and de-duplicated. "" and the "[]" placeholder select nothing. */ -}}
{{- $selected := list -}}
{{- range $p := splitList "," (include "enterprise-kyverno.enabledPolicysets" .) -}}
  {{- $p = trim $p -}}
  {{- if and $p (ne $p "[]") (not (has $p $selected)) -}}
    {{- $selected = append $selected $p -}}
  {{- end -}}
{{- end -}}

{{- $names := list -}}
{{- $sets := list -}}
{{- range $p := $selected -}}
  {{- $base := trimSuffix "-cel" $p -}}
  {{- $def := get $builtin $base -}}
  {{- if not $def -}}
    {{- $valid := list -}}
    {{- range $n, $d := $builtin -}}
      {{- $valid = append $valid $n -}}
      {{- if $d.celDir -}}{{- $valid = append $valid (printf "%s-cel" $n) -}}{{- end -}}
    {{- end -}}
    {{- fail (printf "policies.policySets: unknown policy set %q. Built-in policy sets: %s. Add other policy sets with policies.customPolicySets" $p (sortAlpha $valid | join ", ")) -}}
  {{- end -}}
  {{- if and (hasSuffix "-cel" $p) (not $def.celDir) -}}
    {{- fail (printf "policies.policySets: %q has no CEL variant" $base) -}}
  {{- end -}}
  {{- $type := "helm" -}}
  {{- if or (hasSuffix "-cel" $p) (eq $mode "cel") -}}
    {{- $type = "cel" -}}
  {{- else if eq $mode "auto" -}}
    {{- if and $cpolUnsupported $def.celDir -}}
      {{- $type = "cel" -}}
    {{- end -}}
  {{- end -}}
  {{- if eq $type "cel" -}}
    {{- if not $def.celDir -}}
      {{- fail (printf "policies.policySets: %q has no CEL variant; use policies.policyType=auto or clusterpolicy, or remove it" $base) -}}
    {{- end -}}
    {{- /* A discovered version is only a minimum: v1alpha1 alone is 1.14 or 1.15, so it cannot rule out a
           1.15 minimum; any higher minimum needs an API version the cluster does not serve. */ -}}
    {{- if and $ver (semverCompare (printf "<%s" $def.celMin) $ver) (or (not $kyv.minimumOnly) (semverCompare ">1.15.0" $def.celMin)) -}}
      {{- fail (printf "policies.policySets: the CEL variant of %q needs Kyverno >= %s, detected Kyverno %s. Use the ClusterPolicy variant (policies.policyType=clusterpolicy), upgrade Kyverno, or set policies.kyvernoVersion if the detection is wrong" $base $def.celMin $verDesc) -}}
    {{- end -}}
    {{- $n := printf "%s-cel" $base -}}
    {{- if not (has $n $names) -}}
      {{- $names = append $names $n -}}
      {{- $sets = append $sets (dict "name" $n "type" "cel" "dir" $def.celDir "reportsRbac" ($def.celReportsRbac | default dict)) -}}
    {{- end -}}
  {{- else -}}
    {{- if $cpolUnsupported -}}
      {{- fail (printf "policies.policySets: %q is a ClusterPolicy policy set, and ClusterPolicy is not supported by Kyverno %s (from Kyverno 1.20 ClusterPolicies are never enforced and cannot be created). %s" $base $verDesc (ternary "Use its CEL variant (policies.policyType=auto or cel)" "It has no CEL variant: remove it from policies.policySets, or add a CEL policy set with policies.customPolicySets" (not (empty $def.celDir)))) -}}
    {{- end -}}
    {{- if not (has $base $names) -}}
      {{- $names = append $names $base -}}
      {{- $sets = append $sets (dict "name" $base "type" "helm" "chart" (index $def.helm 0) "version" (index $def.helm 1)) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{- /* The restricted Helm chart holds only the policies beyond baseline, so restricted needs baseline (unless
       the baseline CEL set, or the restricted CEL set, which includes it, already provides it). */ -}}
{{- if and (has "pod-security-restricted" $names) (not (has "pod-security-baseline" $names)) (not (has "pod-security-baseline-cel" $names)) (not (has "pod-security-restricted-cel" $names)) -}}
  {{- $def := get $builtin "pod-security-baseline" -}}
  {{- $sets = prepend $sets (dict "name" "pod-security-baseline" "type" "helm" "chart" (index $def.helm 0) "version" (index $def.helm 1)) -}}
{{- end -}}
{{- /* The restricted CEL set already includes baseline (its kustomization has ../baseline as a resource):
       a separate baseline set, CEL or ClusterPolicy, would enforce the baseline controls twice. */ -}}
{{- if has "pod-security-restricted-cel" $names -}}
  {{- $keep := list -}}
  {{- range $s := $sets -}}
    {{- if not (has $s.name (list "pod-security-baseline-cel" "pod-security-baseline")) -}}{{- $keep = append $keep $s -}}{{- end -}}
  {{- end -}}
  {{- $sets = $keep -}}
{{- end -}}
{{- toYaml (dict "kyverno" $kyv "kyvernoDescription" $verDesc "policyType" $mode "sets" $sets) -}}
{{- end -}}


{{- /* Git branch of the built-in CEL policy sets: policies.celPolicySets.branch, or the kyverno-policies release
       branch of this chart's minor version (cut for every chart release), so that what a chart version installs
       is fixed and changes only through backports to that branch. */ -}}
{{- define "enterprise-kyverno.celPolicySetsBranch" -}}
{{- $b := (.Values.policies.celPolicySets | default dict).branch -}}
{{- if $b -}}
{{- $b -}}
{{- else -}}
{{- $v := semver .Chart.Version -}}
{{- printf "release/enterprise-kyverno-operator-%d.%d" $v.Major $v.Minor -}}
{{- end -}}
{{- end -}}

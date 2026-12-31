package controller

// What a tenant gets. These match platform/tenants (the Helm chart that
// defines tenant-a and tenant-b) object for object, so a tenant made by the
// operator is indistinguishable from one made by the chart.

import (
	"fmt"

	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/util/intstr"

	platformv1alpha1 "github.com/Bernard-Baah/aws-architect-portfolio/06-eks-platform/operator/api/v1alpha1"
)

const (
	// TenantLabel marks a tenant namespace. Kyverno's policies and the
	// platform's tests select tenant namespaces by it.
	TenantLabel = "platform.bernard/tenant"
	// ArgoNamespace is where Argo CD keeps its AppProjects.
	ArgoNamespace = "argocd"
)

// AppProjectGVK is Argo CD's project type. The operator manages it as
// unstructured data, so it needs no Argo CD Go dependency.
var AppProjectGVK = schema.GroupVersionKind{Group: "argoproj.io", Version: "v1alpha1", Kind: "AppProject"}

// quota is a parsed, validated Quota.
type quota struct {
	cpu, memory, memoryLimit, pods resource.Quantity
}

func parseQuota(q platformv1alpha1.Quota) (quota, error) {
	var out quota
	for _, f := range []struct {
		name, value, fallback string
		into                  *resource.Quantity
	}{
		{"cpu", q.CPU, "1", &out.cpu},
		{"memory", q.Memory, "1Gi", &out.memory},
		{"memoryLimit", q.MemoryLimit, "2Gi", &out.memoryLimit},
		{"pods", q.Pods, "10", &out.pods},
	} {
		v := f.value
		if v == "" {
			v = f.fallback
		}
		parsed, err := resource.ParseQuantity(v)
		if err != nil {
			return quota{}, fmt.Errorf("quota.%s %q is not a valid quantity", f.name, f.value)
		}
		*f.into = parsed
	}
	return out, nil
}

func setLabels(labels map[string]string, kv map[string]string) map[string]string {
	if labels == nil {
		labels = map[string]string{}
	}
	for k, v := range kv {
		labels[k] = v
	}
	return labels
}

// Namespace labels: tenant marker plus Pod Security "restricted".
func namespaceLabels(name string) map[string]string {
	return map[string]string{
		TenantLabel:                                  name,
		"pod-security.kubernetes.io/enforce":         "restricted",
		"pod-security.kubernetes.io/enforce-version": "latest",
		"pod-security.kubernetes.io/warn":            "restricted",
	}
}

func quotaSpec(q quota) corev1.ResourceQuotaSpec {
	return corev1.ResourceQuotaSpec{Hard: corev1.ResourceList{
		"requests.cpu":           q.cpu,
		"requests.memory":        q.memory,
		"limits.memory":          q.memoryLimit,
		"pods":                   q.pods,
		"services.loadbalancers": resource.MustParse("0"), // no public load balancers without the platform team
	}}
}

func limitRangeSpec() corev1.LimitRangeSpec {
	return corev1.LimitRangeSpec{Limits: []corev1.LimitRangeItem{{
		Type: corev1.LimitTypeContainer,
		DefaultRequest: corev1.ResourceList{
			corev1.ResourceCPU:    resource.MustParse("50m"),
			corev1.ResourceMemory: resource.MustParse("64Mi"),
		},
		Default: corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("128Mi")},
		Max: corev1.ResourceList{
			corev1.ResourceCPU:    resource.MustParse("1"),
			corev1.ResourceMemory: resource.MustParse("1Gi"),
		},
	}}}
}

func port(proto corev1.Protocol, p int) networkingv1.NetworkPolicyPort {
	pr := proto
	n := intstr.FromInt32(int32(p))
	return networkingv1.NetworkPolicyPort{Protocol: &pr, Port: &n}
}

// networkPolicies returns name -> spec for the four tenant policies.
func networkPolicies() map[string]networkingv1.NetworkPolicySpec {
	ingress, egress := networkingv1.PolicyTypeIngress, networkingv1.PolicyTypeEgress
	sameNamespace := []networkingv1.NetworkPolicyPeer{{PodSelector: &metav1.LabelSelector{}}}
	return map[string]networkingv1.NetworkPolicySpec{
		// Nothing in or out unless a rule below allows it.
		"default-deny": {
			PodSelector: metav1.LabelSelector{},
			PolicyTypes: []networkingv1.PolicyType{ingress, egress},
		},
		// Pods in the same tenant may talk to each other.
		"allow-same-tenant": {
			PodSelector: metav1.LabelSelector{},
			PolicyTypes: []networkingv1.PolicyType{ingress, egress},
			Ingress:     []networkingv1.NetworkPolicyIngressRule{{From: sameNamespace}},
			Egress:      []networkingv1.NetworkPolicyEgressRule{{To: sameNamespace}},
		},
		// Name lookups through CoreDNS, and nothing else, outside the namespace.
		"allow-dns": {
			PodSelector: metav1.LabelSelector{},
			PolicyTypes: []networkingv1.PolicyType{egress},
			Egress: []networkingv1.NetworkPolicyEgressRule{{
				To: []networkingv1.NetworkPolicyPeer{{
					NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{"kubernetes.io/metadata.name": "kube-system"}},
					PodSelector:       &metav1.LabelSelector{MatchLabels: map[string]string{"k8s-app": "kube-dns"}},
				}},
				Ports: []networkingv1.NetworkPolicyPort{port(corev1.ProtocolUDP, 53), port(corev1.ProtocolTCP, 53)},
			}},
		},
		// The platform's blackbox prober may reach the app port, and nothing
		// else in the monitoring namespace may.
		"allow-monitoring": {
			PodSelector: metav1.LabelSelector{},
			PolicyTypes: []networkingv1.PolicyType{ingress},
			Ingress: []networkingv1.NetworkPolicyIngressRule{{
				From: []networkingv1.NetworkPolicyPeer{{
					NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{"kubernetes.io/metadata.name": "monitoring"}},
					PodSelector:       &metav1.LabelSelector{MatchLabels: map[string]string{"app.kubernetes.io/name": "prometheus-blackbox-exporter"}},
				}},
				Ports: []networkingv1.NetworkPolicyPort{port(corev1.ProtocolTCP, 8080)},
			}},
		},
	}
}

// What a tenant developer may do in their own namespace: run and change
// workloads, but only read the guardrails.
func developerRules() []rbacv1.PolicyRule {
	all := []string{"*"}
	read := []string{"get", "list", "watch"}
	return []rbacv1.PolicyRule{
		{APIGroups: []string{""}, Resources: []string{"pods", "pods/log", "pods/exec", "services", "configmaps", "secrets", "serviceaccounts", "persistentvolumeclaims"}, Verbs: all},
		{APIGroups: []string{"apps"}, Resources: []string{"deployments", "statefulsets", "replicasets"}, Verbs: all},
		{APIGroups: []string{"batch"}, Resources: []string{"jobs", "cronjobs"}, Verbs: all},
		{APIGroups: []string{"autoscaling"}, Resources: []string{"horizontalpodautoscalers"}, Verbs: all},
		{APIGroups: []string{""}, Resources: []string{"events", "resourcequotas", "limitranges"}, Verbs: read},
		{APIGroups: []string{"networking.k8s.io"}, Resources: []string{"networkpolicies"}, Verbs: read},
	}
}

// appProjectSpec: the tenant's apps may deploy only into its own namespace,
// only from the platform repo, never cluster-wide resources or guardrails.
func appProjectSpec(name, repoURL string) map[string]interface{} {
	blacklist := []interface{}{}
	for _, gk := range [][2]string{
		{"", "ResourceQuota"}, {"", "LimitRange"},
		{"networking.k8s.io", "NetworkPolicy"},
		{"rbac.authorization.k8s.io", "Role"}, {"rbac.authorization.k8s.io", "RoleBinding"},
	} {
		blacklist = append(blacklist, map[string]interface{}{"group": gk[0], "kind": gk[1]})
	}
	return map[string]interface{}{
		"description": "Apps owned by " + name,
		"sourceRepos": []interface{}{repoURL},
		"destinations": []interface{}{
			map[string]interface{}{"server": "https://kubernetes.default.svc", "namespace": name},
		},
		"clusterResourceWhitelist":   []interface{}{},
		"namespaceResourceBlacklist": blacklist,
	}
}

func newAppProject(name string) *unstructured.Unstructured {
	u := &unstructured.Unstructured{}
	u.SetGroupVersionKind(AppProjectGVK)
	u.SetNamespace(ArgoNamespace)
	u.SetName(name)
	return u
}

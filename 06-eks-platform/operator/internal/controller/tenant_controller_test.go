package controller

import (
	"context"
	"testing"

	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"

	platformv1alpha1 "github.com/Bernard-Baah/aws-architect-portfolio/06-eks-platform/operator/api/v1alpha1"
)

const repo = "https://github.com/Bernard-Baah/aws-architect-portfolio.git"

func newScheme(t *testing.T) *runtime.Scheme {
	t.Helper()
	s := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(s); err != nil {
		t.Fatal(err)
	}
	if err := platformv1alpha1.AddToScheme(s); err != nil {
		t.Fatal(err)
	}
	// Argo CD's AppProject, handled as unstructured data like in the operator.
	s.AddKnownTypeWithName(AppProjectGVK, &unstructured.Unstructured{})
	listGVK := AppProjectGVK
	listGVK.Kind += "List"
	s.AddKnownTypeWithName(listGVK, &unstructured.UnstructuredList{})
	return s
}

func newTenant(name string) *platformv1alpha1.Tenant {
	return &platformv1alpha1.Tenant{
		ObjectMeta: metav1.ObjectMeta{Name: name, Generation: 1, UID: types.UID("uid-" + name)},
		Spec: platformv1alpha1.TenantSpec{
			Group: name + "-devs",
			Quota: platformv1alpha1.Quota{CPU: "2", Memory: "1Gi", MemoryLimit: "2Gi", Pods: "10"},
		},
	}
}

func setup(t *testing.T, objs ...client.Object) (*TenantReconciler, client.Client) {
	t.Helper()
	s := newScheme(t)
	c := fake.NewClientBuilder().WithScheme(s).
		WithStatusSubresource(&platformv1alpha1.Tenant{}).
		WithObjects(objs...).Build()
	return &TenantReconciler{Client: c, Scheme: s, RepoURL: repo, ArgoCD: true}, c
}

func reconcile(t *testing.T, r *TenantReconciler, name string) {
	t.Helper()
	if _, err := r.Reconcile(context.Background(), ctrl.Request{NamespacedName: client.ObjectKey{Name: name}}); err != nil {
		t.Fatalf("reconcile: %v", err)
	}
}

func readyCondition(t *testing.T, c client.Client, name string) *metav1.Condition {
	t.Helper()
	var got platformv1alpha1.Tenant
	if err := c.Get(context.Background(), client.ObjectKey{Name: name}, &got); err != nil {
		t.Fatal(err)
	}
	return meta.FindStatusCondition(got.Status.Conditions, "Ready")
}

func mustGet(t *testing.T, c client.Client, key client.ObjectKey, obj client.Object) {
	t.Helper()
	if err := c.Get(context.Background(), key, obj); err != nil {
		t.Fatalf("get %T %s: %v", obj, key, err)
	}
	owner := metav1.GetControllerOf(obj)
	if owner == nil || owner.Kind != "Tenant" {
		t.Fatalf("%T %s is not controlled by its Tenant (owner %+v)", obj, key, owner)
	}
}

func TestCreatesNamespaceAndEveryGuardrail(t *testing.T) {
	r, c := setup(t, newTenant("tenant-c"))
	reconcile(t, r, "tenant-c")
	ns := "tenant-c"

	var namespace corev1.Namespace
	mustGet(t, c, client.ObjectKey{Name: ns}, &namespace)
	for k, v := range map[string]string{
		TenantLabel:                          ns,
		"pod-security.kubernetes.io/enforce": "restricted",
	} {
		if namespace.Labels[k] != v {
			t.Errorf("namespace label %s = %q, want %q", k, namespace.Labels[k], v)
		}
	}

	var rq corev1.ResourceQuota
	mustGet(t, c, client.ObjectKey{Namespace: ns, Name: "tenant-quota"}, &rq)
	if got := rq.Spec.Hard["requests.cpu"]; got.String() != "2" {
		t.Errorf("quota requests.cpu = %s, want 2", got.String())
	}
	if got := rq.Spec.Hard["services.loadbalancers"]; got.String() != "0" {
		t.Errorf("quota services.loadbalancers = %s, want 0", got.String())
	}

	mustGet(t, c, client.ObjectKey{Namespace: ns, Name: "tenant-defaults"}, &corev1.LimitRange{})
	for _, np := range []string{"default-deny", "allow-same-tenant", "allow-dns", "allow-monitoring"} {
		mustGet(t, c, client.ObjectKey{Namespace: ns, Name: np}, &networkingv1.NetworkPolicy{})
	}
	mustGet(t, c, client.ObjectKey{Namespace: ns, Name: "tenant-developer"}, &rbacv1.Role{})

	var rb rbacv1.RoleBinding
	mustGet(t, c, client.ObjectKey{Namespace: ns, Name: "tenant-developers"}, &rb)
	if len(rb.Subjects) != 1 || rb.Subjects[0].Name != "tenant-c-devs" {
		t.Errorf("role binding subjects = %+v, want group tenant-c-devs", rb.Subjects)
	}

	ap := newAppProject(ns)
	mustGet(t, c, client.ObjectKey{Namespace: ArgoNamespace, Name: ns}, ap)
	dests, _, _ := unstructured.NestedSlice(ap.Object, "spec", "destinations")
	if len(dests) != 1 || dests[0].(map[string]interface{})["namespace"] != ns {
		t.Errorf("app project destinations = %v, want only namespace %s", dests, ns)
	}

	if cond := readyCondition(t, c, ns); cond == nil || cond.Status != metav1.ConditionTrue {
		t.Errorf("Ready condition = %+v, want True", cond)
	}
}

func TestPutsBackADeletedQuota(t *testing.T) {
	r, c := setup(t, newTenant("tenant-c"))
	reconcile(t, r, "tenant-c")

	key := client.ObjectKey{Namespace: "tenant-c", Name: "tenant-quota"}
	if err := c.Delete(context.Background(), &corev1.ResourceQuota{ObjectMeta: metav1.ObjectMeta{Name: key.Name, Namespace: key.Namespace}}); err != nil {
		t.Fatal(err)
	}
	reconcile(t, r, "tenant-c") // in the cluster, the delete event triggers this
	mustGet(t, c, key, &corev1.ResourceQuota{})
}

func TestUpdatesQuotaWhenSpecChanges(t *testing.T) {
	r, c := setup(t, newTenant("tenant-c"))
	reconcile(t, r, "tenant-c")

	var tenant platformv1alpha1.Tenant
	if err := c.Get(context.Background(), client.ObjectKey{Name: "tenant-c"}, &tenant); err != nil {
		t.Fatal(err)
	}
	tenant.Spec.Quota.CPU = "3"
	if err := c.Update(context.Background(), &tenant); err != nil {
		t.Fatal(err)
	}
	reconcile(t, r, "tenant-c")

	var rq corev1.ResourceQuota
	mustGet(t, c, client.ObjectKey{Namespace: "tenant-c", Name: "tenant-quota"}, &rq)
	if got := rq.Spec.Hard["requests.cpu"]; got.String() != "3" {
		t.Errorf("quota requests.cpu = %s, want 3", got.String())
	}
}

func TestRefusesANamespaceItDoesNotOwn(t *testing.T) {
	taken := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "tenant-a"}} // made by the Helm chart
	r, c := setup(t, newTenant("tenant-a"), taken)
	reconcile(t, r, "tenant-a")

	cond := readyCondition(t, c, "tenant-a")
	if cond == nil || cond.Status != metav1.ConditionFalse || cond.Reason != ReasonNamespaceTaken {
		t.Fatalf("Ready condition = %+v, want False/%s", cond, ReasonNamespaceTaken)
	}
	if err := c.Get(context.Background(), client.ObjectKey{Namespace: "tenant-a", Name: "tenant-quota"}, &corev1.ResourceQuota{}); err == nil {
		t.Error("made a quota in a namespace it doesn't own")
	}
}

func TestReportsAnInvalidQuota(t *testing.T) {
	bad := newTenant("tenant-c")
	bad.Spec.Quota.CPU = "lots"
	r, c := setup(t, bad)
	reconcile(t, r, "tenant-c")

	cond := readyCondition(t, c, "tenant-c")
	if cond == nil || cond.Reason != ReasonInvalidSpec {
		t.Fatalf("Ready condition = %+v, want reason %s", cond, ReasonInvalidSpec)
	}
}

func TestWorksWithoutArgoCD(t *testing.T) {
	r, c := setup(t, newTenant("tenant-c"))
	r.ArgoCD = false
	reconcile(t, r, "tenant-c")

	if cond := readyCondition(t, c, "tenant-c"); cond == nil || cond.Status != metav1.ConditionTrue {
		t.Fatalf("Ready condition = %+v, want True", cond)
	}
	if err := c.Get(context.Background(), client.ObjectKey{Namespace: ArgoNamespace, Name: "tenant-c"}, newAppProject("tenant-c")); err == nil {
		t.Error("made an Argo CD project with ArgoCD=false")
	}
}

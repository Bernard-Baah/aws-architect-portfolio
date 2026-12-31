// Package controller reconciles Tenants: for each one it keeps a namespace
// and its guardrails in the state the Tenant describes, and puts back
// anything that is changed or deleted by hand.
package controller

import (
	"context"
	"fmt"

	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	platformv1alpha1 "github.com/Bernard-Baah/aws-architect-portfolio/06-eks-platform/operator/api/v1alpha1"
)

// Condition reasons reported on a Tenant.
const (
	ReasonReady          = "Reconciled"
	ReasonInvalidSpec    = "InvalidSpec"
	ReasonNamespaceTaken = "NamespaceTaken"
	ReasonFailed         = "ReconcileFailed"
)

// TenantReconciler builds each Tenant's namespace and guardrails.
type TenantReconciler struct {
	client.Client
	Scheme *runtime.Scheme
	// RepoURL is the only Git repo a tenant's Argo CD apps may come from.
	RepoURL string
	// ArgoCD is true when the AppProject type exists in the cluster; without
	// Argo CD there is no project to make.
	ArgoCD bool
}

// Reconcile brings one Tenant's objects to the desired state.
func (r *TenantReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	log := logf.FromContext(ctx)

	var t platformv1alpha1.Tenant
	if err := r.Get(ctx, req.NamespacedName, &t); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	if !t.DeletionTimestamp.IsZero() {
		// Everything the Tenant made has it as owner, so Kubernetes garbage
		// collection deletes the namespace (and all in it) and the project.
		return ctrl.Result{}, nil
	}

	q, err := parseQuota(t.Spec.Quota)
	if err != nil {
		return r.setReady(ctx, &t, false, ReasonInvalidSpec, err.Error())
	}

	// Never take over a namespace someone else made (tenant-a from the Helm
	// chart, say, or kube-system).
	existing := &corev1.Namespace{}
	switch err := r.Get(ctx, client.ObjectKey{Name: t.Name}, existing); {
	case err == nil && !metav1.IsControlledBy(existing, &t):
		return r.setReady(ctx, &t, false, ReasonNamespaceTaken,
			fmt.Sprintf("namespace %q already exists and is not managed by this Tenant", t.Name))
	case err != nil && !apierrors.IsNotFound(err):
		return ctrl.Result{}, err
	}

	if err := r.reconcileObjects(ctx, &t, q); err != nil {
		log.Error(err, "reconcile failed")
		if _, statusErr := r.setReady(ctx, &t, false, ReasonFailed, err.Error()); statusErr != nil {
			log.Error(statusErr, "could not update status")
		}
		return ctrl.Result{}, err // retried with backoff
	}
	return r.setReady(ctx, &t, true, ReasonReady, "namespace and guardrails in place")
}

func (r *TenantReconciler) reconcileObjects(ctx context.Context, t *platformv1alpha1.Tenant, q quota) error {
	name := t.Name

	ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name}}
	if err := r.ensure(ctx, t, ns, func() error {
		ns.Labels = setLabels(ns.Labels, namespaceLabels(name))
		return nil
	}); err != nil {
		return fmt.Errorf("namespace: %w", err)
	}

	rq := &corev1.ResourceQuota{ObjectMeta: metav1.ObjectMeta{Name: "tenant-quota", Namespace: name}}
	if err := r.ensure(ctx, t, rq, func() error { rq.Spec = quotaSpec(q); return nil }); err != nil {
		return fmt.Errorf("resource quota: %w", err)
	}

	lr := &corev1.LimitRange{ObjectMeta: metav1.ObjectMeta{Name: "tenant-defaults", Namespace: name}}
	if err := r.ensure(ctx, t, lr, func() error { lr.Spec = limitRangeSpec(); return nil }); err != nil {
		return fmt.Errorf("limit range: %w", err)
	}

	for policyName, spec := range networkPolicies() {
		np := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: policyName, Namespace: name}}
		if err := r.ensure(ctx, t, np, func() error { np.Spec = spec; return nil }); err != nil {
			return fmt.Errorf("network policy %s: %w", policyName, err)
		}
	}

	role := &rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Name: "tenant-developer", Namespace: name}}
	if err := r.ensure(ctx, t, role, func() error { role.Rules = developerRules(); return nil }); err != nil {
		return fmt.Errorf("role: %w", err)
	}

	rb := &rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{Name: "tenant-developers", Namespace: name}}
	if err := r.ensure(ctx, t, rb, func() error {
		rb.Subjects = []rbacv1.Subject{{Kind: rbacv1.GroupKind, Name: t.Spec.Group, APIGroup: rbacv1.GroupName}}
		rb.RoleRef = rbacv1.RoleRef{Kind: "Role", Name: "tenant-developer", APIGroup: rbacv1.GroupName}
		return nil
	}); err != nil {
		return fmt.Errorf("role binding: %w", err)
	}

	if r.ArgoCD {
		ap := newAppProject(name)
		if err := r.ensure(ctx, t, ap, func() error {
			return unstructured.SetNestedField(ap.Object, appProjectSpec(name, r.RepoURL), "spec")
		}); err != nil {
			return fmt.Errorf("argo cd project: %w", err)
		}
	}
	return nil
}

// ensure creates obj or updates it to what mutate sets, and makes the Tenant
// its controlling owner (which is also what triggers a reconcile when the
// object is changed or deleted).
func (r *TenantReconciler) ensure(ctx context.Context, t *platformv1alpha1.Tenant, obj client.Object, mutate func() error) error {
	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, obj, func() error {
		if err := mutate(); err != nil {
			return err
		}
		return controllerutil.SetControllerReference(t, obj, r.Scheme)
	})
	if err == nil && op != controllerutil.OperationResultNone {
		logf.FromContext(ctx).Info("reconciled", "kind", fmt.Sprintf("%T", obj), "name", obj.GetName(), "operation", op)
	}
	return err
}

func (r *TenantReconciler) setReady(ctx context.Context, t *platformv1alpha1.Tenant, ok bool, reason, msg string) (ctrl.Result, error) {
	status := metav1.ConditionFalse
	if ok {
		status = metav1.ConditionTrue
		t.Status.Namespace = t.Name
	}
	meta.SetStatusCondition(&t.Status.Conditions, metav1.Condition{
		Type: "Ready", Status: status, Reason: reason, Message: msg, ObservedGeneration: t.Generation,
	})
	t.Status.ObservedGeneration = t.Generation
	return ctrl.Result{}, r.Status().Update(ctx, t)
}

// SetupWithManager watches Tenants and everything they own.
func (r *TenantReconciler) SetupWithManager(mgr ctrl.Manager) error {
	b := ctrl.NewControllerManagedBy(mgr).
		For(&platformv1alpha1.Tenant{}).
		Owns(&corev1.Namespace{}).
		Owns(&corev1.ResourceQuota{}).
		Owns(&corev1.LimitRange{}).
		Owns(&networkingv1.NetworkPolicy{}).
		Owns(&rbacv1.Role{}).
		Owns(&rbacv1.RoleBinding{})
	if r.ArgoCD {
		b = b.Owns(newAppProject(""))
	}
	return b.Named("tenant").Complete(r)
}

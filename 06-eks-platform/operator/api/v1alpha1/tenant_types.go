// Package v1alpha1 holds the Tenant API: one object per tenant team, from
// which the operator builds the namespace and every guardrail around it.
package v1alpha1

import (
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/scheme"
)

var (
	// GroupVersion is the API group and version of Tenant.
	GroupVersion = schema.GroupVersion{Group: "platform.bernard.dev", Version: "v1alpha1"}

	// SchemeBuilder registers Tenant and TenantList with a runtime.Scheme.
	SchemeBuilder = &scheme.Builder{GroupVersion: GroupVersion}

	// AddToScheme adds the types in this group to a scheme.
	AddToScheme = SchemeBuilder.AddToScheme
)

// Quota is the tenant's share of the cluster. Values are Kubernetes
// quantities ("1", "500m", "1Gi"); the CRD fills in defaults.
type Quota struct {
	CPU         string `json:"cpu,omitempty"`         // total CPU requests
	Memory      string `json:"memory,omitempty"`      // total memory requests
	MemoryLimit string `json:"memoryLimit,omitempty"` // total memory limits
	Pods        string `json:"pods,omitempty"`        // number of pods
}

// TenantSpec is what the platform team asks for.
type TenantSpec struct {
	// Group is the Kubernetes group the team's identities map to; it gets
	// the tenant-developer role in the tenant's namespace.
	Group string `json:"group"`
	Quota Quota  `json:"quota,omitempty"`
}

// TenantStatus is what the operator reports back.
type TenantStatus struct {
	Namespace          string             `json:"namespace,omitempty"`
	ObservedGeneration int64              `json:"observedGeneration,omitempty"`
	Conditions         []metav1.Condition `json:"conditions,omitempty"`
}

// Tenant is a tenant team. It is cluster-scoped: its name is the name of the
// namespace it owns.
type Tenant struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   TenantSpec   `json:"spec,omitempty"`
	Status TenantStatus `json:"status,omitempty"`
}

// TenantList is a list of Tenants.
type TenantList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []Tenant `json:"items"`
}

func init() {
	SchemeBuilder.Register(&Tenant{}, &TenantList{})
}

// --- Deep copies (what controller-gen would generate) ------------------------

// DeepCopyInto copies the receiver into out.
func (in *TenantStatus) DeepCopyInto(out *TenantStatus) {
	*out = *in
	if in.Conditions != nil {
		out.Conditions = make([]metav1.Condition, len(in.Conditions))
		for i := range in.Conditions {
			in.Conditions[i].DeepCopyInto(&out.Conditions[i])
		}
	}
}

// DeepCopyInto copies the receiver into out.
func (in *Tenant) DeepCopyInto(out *Tenant) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	out.Spec = in.Spec // only strings, so a plain copy is deep
	in.Status.DeepCopyInto(&out.Status)
}

// DeepCopy returns a deep copy of the receiver.
func (in *Tenant) DeepCopy() *Tenant {
	if in == nil {
		return nil
	}
	out := new(Tenant)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyObject implements runtime.Object.
func (in *Tenant) DeepCopyObject() runtime.Object { return in.DeepCopy() }

// DeepCopyInto copies the receiver into out.
func (in *TenantList) DeepCopyInto(out *TenantList) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ListMeta.DeepCopyInto(&out.ListMeta)
	if in.Items != nil {
		out.Items = make([]Tenant, len(in.Items))
		for i := range in.Items {
			in.Items[i].DeepCopyInto(&out.Items[i])
		}
	}
}

// DeepCopy returns a deep copy of the receiver.
func (in *TenantList) DeepCopy() *TenantList {
	if in == nil {
		return nil
	}
	out := new(TenantList)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyObject implements runtime.Object.
func (in *TenantList) DeepCopyObject() runtime.Object { return in.DeepCopy() }

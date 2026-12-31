// The tenant operator: watches Tenant objects and keeps a namespace with the
// platform's guardrails for each one.
package main

import (
	"flag"
	"os"

	"k8s.io/apimachinery/pkg/runtime"
	utilruntime "k8s.io/apimachinery/pkg/util/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	platformv1alpha1 "github.com/Bernard-Baah/aws-architect-portfolio/06-eks-platform/operator/api/v1alpha1"
	"github.com/Bernard-Baah/aws-architect-portfolio/06-eks-platform/operator/internal/controller"
)

func main() {
	var metricsAddr, probeAddr, repoURL string
	flag.StringVar(&metricsAddr, "metrics-bind-address", ":8080", "Address for Prometheus metrics; 0 turns them off.")
	flag.StringVar(&probeAddr, "health-probe-bind-address", ":8081", "Address for the liveness and readiness probes.")
	flag.StringVar(&repoURL, "repo-url", "https://github.com/Bernard-Baah/aws-architect-portfolio.git",
		"The only Git repo a tenant's Argo CD apps may deploy from.")
	opts := zap.Options{}
	opts.BindFlags(flag.CommandLine)
	flag.Parse()
	ctrl.SetLogger(zap.New(zap.UseFlagOptions(&opts)))
	log := ctrl.Log.WithName("setup")

	scheme := runtime.NewScheme()
	utilruntime.Must(clientgoscheme.AddToScheme(scheme))
	utilruntime.Must(platformv1alpha1.AddToScheme(scheme))

	mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), ctrl.Options{
		Scheme:                 scheme,
		Metrics:                metricsserver.Options{BindAddress: metricsAddr},
		HealthProbeBindAddress: probeAddr,
	})
	if err != nil {
		log.Error(err, "unable to create manager")
		os.Exit(1)
	}

	_, mapErr := mgr.GetRESTMapper().RESTMapping(controller.AppProjectGVK.GroupKind(), controller.AppProjectGVK.Version)
	argo := mapErr == nil // Argo CD installed: give each tenant a project
	log.Info("starting", "argoCDProjects", argo, "repoURL", repoURL)

	if err := (&controller.TenantReconciler{
		Client:  mgr.GetClient(),
		Scheme:  mgr.GetScheme(),
		RepoURL: repoURL,
		ArgoCD:  argo,
	}).SetupWithManager(mgr); err != nil {
		log.Error(err, "unable to set up the Tenant controller")
		os.Exit(1)
	}
	utilruntime.Must(mgr.AddHealthzCheck("healthz", healthz.Ping))
	utilruntime.Must(mgr.AddReadyzCheck("readyz", healthz.Ping))

	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		log.Error(err, "manager stopped")
		os.Exit(1)
	}
}

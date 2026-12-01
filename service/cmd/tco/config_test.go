package main

import (
	"math"
	"strings"
	"testing"
)

func testConfig() config {
	return config{
		sandbox: "gvisor", machine: "c3-standard-4", nodes: 2, workers: 10,
		agents: 120, compress: 6, duration: "30m", idle: "2s", price: "cud3",
		peak: "×2 average", waveStart: 10, waveStep: 10, waveIntvl: "3m",
		workload: "personal", tasksPerDay: 8, thinkScale: 4, scriptSuspend: "driver",
	}
}

func TestCodingWorkloadEnvAndPreview(t *testing.T) {
	c := testConfig()
	pPer, _, pN := c.costPreview()
	pDemand := c.demand()

	c.workload = "coding-session"
	env := strings.Join(c.env(), "\n")
	for _, want := range []string{"WORKLOAD=coding-session", "THINK_SCALE=4", "SCRIPT_SUSPEND=driver", "SESSIONS_PER_DAY=8", "WAKES_PER_DAY=0"} {
		if !strings.Contains(env, want) {
			t.Errorf("env missing %s:\n%s", want, env)
		}
	}
	per, _, n := c.costPreview()
	if math.IsNaN(per) || math.IsInf(per, 0) || per <= 0 || n <= 0 {
		t.Errorf("coding preview per=%v n=%v", per, n)
	}
	if per == pPer || n == pN {
		t.Errorf("coding preview should differ from personal: per %v vs %v, n %v vs %v", per, pPer, n, pN)
	}
	if d := c.demand(); d <= 0 || d == pDemand {
		t.Errorf("coding demand %v (personal %v)", d, pDemand)
	}
	// idle mode holds workers through short think gaps: never cheaper than driver
	c.scriptSuspend = "idle"
	perIdle, _, _ := c.costPreview()
	if perIdle < per {
		t.Errorf("idle preview %v cheaper than driver %v", perIdle, per)
	}
	if c.demand() < 0 {
		t.Error("negative demand")
	}
}

func TestPersonalEnvHasNoTaskOverrides(t *testing.T) {
	env := strings.Join(testConfig().env(), "\n")
	if strings.Contains(env, "SESSIONS_PER_DAY") || strings.Contains(env, "WAKES_PER_DAY") {
		t.Errorf("personal workload must leave lib.sh defaults alone:\n%s", env)
	}
	if !strings.Contains(env, "WORKLOAD=personal") {
		t.Error("WORKLOAD=personal missing")
	}
}

// The install contract with experiment/lib.sh: the machine type under the
// name setup-gcp reads, a kubeconfig of the harness's own, the snapshot
// location ate-setup requires, and no registry override (lib.sh picks the
// Artifact Registry repository stage 1 creates).
func TestInstallEnv(t *testing.T) {
	t.Setenv("KUBECONFIG", "")
	t.Setenv("TCO_CACHE_DIR", "/cache/tco")
	t.Setenv("SUBSTRATE_GKE_REPO", "")
	c := testConfig()
	c.project, c.zone, c.cluster, c.subsRepo = "proj", "us-central1-c", "agents-tco", "/src/substrate"
	env := strings.Join(c.env(), "\n")
	for _, want := range []string{
		"NODE_MACHINE_TYPE=c3-standard-4",
		"KUBECONFIG=/cache/tco/kubeconfig/gke_proj_us-central1-c_agents-tco.yaml",
		"SUBSTRATE_GKE_REPO=/src/substrate-gke",
		"BUCKET_NAME=snapshot-agents-tco-proj",
		"SNAPSHOT_LOCATION=gs://snapshot-agents-tco-proj/",
	} {
		if !strings.Contains(env, want) {
			t.Errorf("env missing %s:\n%s", want, env)
		}
	}
	for _, stale := range []string{"GVISOR_NODE_MACHINE_TYPE", "KO_DOCKER_REPO", "gcr.io"} {
		if strings.Contains(env, stale) {
			t.Errorf("env still carries %s:\n%s", stale, env)
		}
	}
	t.Setenv("KUBECONFIG", "/home/me/kube.yaml")
	if got := c.kubeconfig(); got != "/home/me/kube.yaml" {
		t.Errorf("an exported KUBECONFIG must be respected, got %s", got)
	}
	t.Setenv("SUBSTRATE_GKE_REPO", "/elsewhere/gke")
	if got := c.gkeRepo(); got != "/elsewhere/gke" {
		t.Errorf("SUBSTRATE_GKE_REPO must win, got %s", got)
	}
}

func TestClusterProbeHelpers(t *testing.T) {
	for v, want := range map[string]bool{"1.36.4": true, "1.37.0": false, "1.38.1": false, "": false, "latest": false} {
		if tooOld(v) != want {
			t.Errorf("tooOld(%q) = %v, want %v", v, !want, want)
		}
	}
	pools := []poolInfo{{Name: "substrate-node-pool", Count: 2}, {Name: "ate-system-infra", Count: 1}, {Name: "ate-postgres", Count: 1}}
	if n := systemNodes(pools); n != 2 {
		t.Errorf("systemNodes = %d, want 2", n)
	}
	// A 4-node cluster with two system nodes has 2 worker nodes: the Nodes
	// knob must not become 4 (stage 1 would resize the worker pool to it).
	a := &App{cfg: defaultConfig()}
	a.prefillFromCluster(clusterInfo{exists: true, nodes: 4, pools: pools})
	if a.cfg.nodes != 2 {
		t.Errorf("prefilled nodes = %d, want 2", a.cfg.nodes)
	}
}

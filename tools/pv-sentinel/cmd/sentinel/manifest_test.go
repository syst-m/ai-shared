package main

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	k8syaml "k8s.io/apimachinery/pkg/util/yaml"
)

// requiredHostMounts is every hostPath the container must mount, and how.
//
// It is one table for every DaemonSet in the repo rather than a per-file
// expectation because they all run the same container: k8s-manifests/daemonset.yaml
// is what the lab runs, and the published examples/daemonset-remediate.yaml is
// that pod with the modes flipped. A mount present in one and missing from the
// other is a bug in one of them, so the test refuses to let the two drift.
var requiredHostMounts = []struct {
	name string
	path string // mountPath, which must also be the hostPath — see TestManifestVolumePairing
	// readOnly is false for kubelet on purpose: the probe writes a file into each
	// volume directory under it, so a read-only mount there would fail the very
	// detection this pod exists to perform.
	readOnly    bool
	propagation string
}{
	// The mount detector's input. HostToContainer is what makes volumes mounted
	// after this pod started visible inside it.
	{name: "kubelet", path: "/var/lib/kubelet", propagation: "HostToContainer"},

	// The resize detector's input. iscsiadm builds its target list from the
	// host's iSCSI database, and the image ships its own near-empty copy of that
	// directory — so without this mount the container reads the image's copy and
	// answers "No active sessions" on a node that has four, making
	// MODE_RESIZE=remediate a rescan of nothing.
	{name: "iscsi-db", path: "/var/lib/iscsi", readOnly: true},

	// iscsiadm's config file, which is where node_dir (the path above) is set.
	// Mounting the host's copy points the image's binary at the host's database.
	{name: "iscsi-config", path: "/etc/iscsi", readOnly: true},
}

// namedDaemonSet pairs a manifest path with its decoded spec, so a failure names
// the file that caused it.
type namedDaemonSet struct {
	path string
	ds   appsv1.DaemonSet
}

// daemonSetsInRepo decodes every DaemonSet manifest in the repo, wherever it
// lives. It walks rather than listing so a manifest added under a new directory
// is covered without the test learning a new path, and it decodes the real
// appsv1 type rather than grepping text: a manifest that is not valid
// Kubernetes must fail here, not at apply time.
func daemonSetsInRepo(t *testing.T) []namedDaemonSet {
	t.Helper()

	var out []namedDaemonSet
	err := filepath.Walk(filepath.Join("..", ".."), func(p string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		if info.IsDir() {
			if info.Name() == ".git" {
				return filepath.SkipDir
			}
			return nil
		}
		if ext := strings.ToLower(filepath.Ext(p)); ext != ".yaml" && ext != ".yml" {
			return nil
		}
		// #nosec G304 G122 -- the path comes from walking this repo, not from
		// input, so there is no untrusted path to validate and no symlink race to
		// root-scope against: the fixture is the checkout itself.
		data, err := os.ReadFile(p)
		if err != nil {
			return err
		}

		// Multi-document manifests (rbac.yaml ships more than one) are split
		// first, so every document in every file gets inspected.
		r := k8syaml.NewYAMLReader(bufio.NewReader(bytes.NewReader(data)))
		for {
			doc, err := r.Read()
			if err == io.EOF {
				break
			}
			if err != nil {
				return fmt.Errorf("read %s: %w", p, err)
			}
			if len(bytes.TrimSpace(doc)) == 0 {
				continue
			}
			var meta metav1.TypeMeta
			if err := k8syaml.Unmarshal(doc, &meta); err != nil {
				return fmt.Errorf("parse %s: %w", p, err)
			}
			if meta.Kind != "DaemonSet" {
				continue
			}
			var ds appsv1.DaemonSet
			if err := k8syaml.Unmarshal(doc, &ds); err != nil {
				return fmt.Errorf("decode DaemonSet in %s: %w", p, err)
			}
			out = append(out, namedDaemonSet{path: filepath.ToSlash(p), ds: ds})
		}
		return nil
	})
	if err != nil {
		t.Fatalf("walk repo for manifests: %v", err)
	}

	sort.Slice(out, func(i, j int) bool { return out[i].path < out[j].path })
	return out
}

func TestManifestHostMounts(t *testing.T) {
	sets := daemonSetsInRepo(t)
	if len(sets) == 0 {
		t.Fatal("no DaemonSet manifest found in the repo")
	}

	for _, s := range sets {
		t.Run(s.path, func(t *testing.T) {
			c := s.ds.Spec.Template.Spec.Containers
			if len(c) != 1 {
				t.Fatalf("%d containers, want exactly 1", len(c))
			}

			mounts := make(map[string]corev1.VolumeMount, len(c[0].VolumeMounts))
			for _, m := range c[0].VolumeMounts {
				mounts[m.Name] = m
			}

			for _, want := range requiredHostMounts {
				got, ok := mounts[want.name]
				if !ok {
					t.Errorf("missing volumeMount %q (want %s)", want.name, want.path)
					continue
				}
				if got.MountPath != want.path {
					t.Errorf("volumeMount %q mountPath = %q, want %q", want.name, got.MountPath, want.path)
				}
				if got.ReadOnly != want.readOnly {
					t.Errorf("volumeMount %q readOnly = %v, want %v", want.name, got.ReadOnly, want.readOnly)
				}
				// MountPropagation is a *MountPropagationMode that kubelet leaves
				// nil when unset, so an unset field reads as the empty string —
				// which is what "no propagation requested" has to compare equal to.
				gotProp := ""
				if got.MountPropagation != nil {
					gotProp = string(*got.MountPropagation)
				}
				if gotProp != want.propagation {
					t.Errorf("volumeMount %q mountPropagation = %q, want %q",
						want.name, gotProp, want.propagation)
				}
			}
		})
	}
}

func TestManifestVolumePairing(t *testing.T) {
	// The classic half-finished hostPath change: the volumeMounts entry lands and
	// the volumes[] entry does not, and the pod fails at schedule time rather than
	// at review time. Both halves of that typo are checked here, and the hostPath
	// is checked against the mountPath because mounting the host's iSCSI database
	// at any other container path is the same bug wearing a costume — iscsiadm
	// looks at /var/lib/iscsi, not at wherever we felt like putting it.
	for _, s := range daemonSetsInRepo(t) {
		t.Run(s.path, func(t *testing.T) {
			vols := make(map[string]corev1.Volume, len(s.ds.Spec.Template.Spec.Volumes))
			for _, v := range s.ds.Spec.Template.Spec.Volumes {
				vols[v.Name] = v
			}
			mounts := make(map[string]corev1.VolumeMount, len(s.ds.Spec.Template.Spec.Containers[0].VolumeMounts))
			for _, m := range s.ds.Spec.Template.Spec.Containers[0].VolumeMounts {
				mounts[m.Name] = m
			}

			for _, m := range s.ds.Spec.Template.Spec.Containers[0].VolumeMounts {
				v, ok := vols[m.Name]
				if !ok {
					t.Errorf("volumeMount %q names no volume in spec.template.spec.volumes", m.Name)
					continue
				}
				if v.HostPath == nil {
					t.Errorf("volume %q is not a hostPath volume", m.Name)
					continue
				}
				if v.HostPath.Path != m.MountPath {
					t.Errorf("volume %q hostPath %q != mountPath %q", m.Name, v.HostPath.Path, m.MountPath)
				}
			}
			for name := range vols {
				if _, ok := mounts[name]; !ok {
					t.Errorf("volume %q is declared but never mounted", name)
				}
			}
		})
	}
}

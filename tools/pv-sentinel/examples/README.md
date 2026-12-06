# Examples

Deployment variants of the DaemonSet, for reading side by side rather than
choosing between. The canonical manifest lives one directory up at
[`../k8s-manifests/daemonset.yaml`](../k8s-manifests/daemonset.yaml) and is what
runs in the lab; this directory holds the postures that manifest is *not* in.

| File | Posture | What it changes |
|------|---------|-----------------|
| `daemonset-remediate.yaml` | `MODE_RESIZE=remediate`, `MODE_RO_MOUNT=report` | Turns on the iSCSI rescan while leaving pod deletion in report |
| *(the canonical manifest, for contrast)* | `MODE_RO_MOUNT=remediate`, `MODE_RESIZE=report` | What the lab actually runs: pod deletion armed, rescan still reporting |

The two rows are the two off-diagonals of the same 2×2, and reading them together
is the point. `MODE` alone can only express the two diagonals — report/report and
remediate/remediate — so every asymmetric posture needs an explicit override, and
these are the two asymmetric postures that exist.

## Why the modes are split

`MODE` is a single default for every detector, and `MODE_RO_MOUNT` /
`MODE_RESIZE` override it per detector (an unset override inherits `MODE`). The
split exists because the two detectors' actions are not comparable in cost:

| Detector | Action | Cost of being wrong |
|----------|--------|---------------------|
| `ro-mount` | delete the pod consuming a read-only volume | Disruptive; for a bare pod with no `ownerRefs`, permanent — nothing recreates it |
| `resize` | `iscsiadm --mode session --rescan` | Near-zero: a read-only initiator query that makes the kernel re-read a LUN's size. Touches no filesystem, deletes nothing |

The cost table predicts the cheap one goes first, and that is the posture
`daemonset-remediate.yaml` shows. The lab went the other way, and the reason is
worth stating because it is the actual decision rule: **arm the detector whose
evidence you have, not the one whose action is cheapest.** The mount detector had
nine verified remediations behind it — nine volumes named read-only, deleted by
hand, all nine back writable, cross-checked against an independent write-test of
every mount on all five nodes. The resize detector had never executed at all,
because the deployed image predated it. "Cheapest action" is a proxy for risk;
verified detection is the real measure, and here the two disagreed.

## Before enabling `MODE_RESIZE=remediate`

The image has to actually contain `iscsiadm`. The `Dockerfile` installs `open-iscsi`
behind `ARG TARGETARCH`, because Alpine ships that package for x86_64 only while CI
builds arm64 too. On an image without the binary, `remediate` is not silently
skipped — it returns `ErrNoISCSIADM` and counts a `failed` remediation, which is the
correct answer but not a fix. Check the image, then flip the mode.

`v0.2.0`
(`sha256:67df4fb4ffdc73aff82a92e298cc3a03f33a30602275c44fbb302ec745b04e6a`) is the
first image that satisfies that check. `v0.1.0`, which this example used to pin, had
no `iscsiadm` at all — so the example as shipped would have returned `failed` on
every stuck volume, which is precisely the failure its own paragraph warns about.
It pins v0.2.0 now, for the same reason the canonical manifest does.

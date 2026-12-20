# AppArmor profile for containers

`cri-containerd.apparmor.d` is the corrected default profile for all
containers, rendered from containerd **v2.3.8-k3s1**'s own template
(`contrib/apparmor/template.go` in `k3s-io/containerd`). It is vendored
here because the kernel-level bug it fixes has a trap: containerd's
`LoadDefaultProfile` only generates a profile **if one does not already
exist under the same name** — so a node that ever ran an older containerd
keeps the old, broken profile in its kernel forever, no matter how many
times containerd is upgraded.

The bug (upstream k3s#15079): on Ubuntu 26.04 hosts where
`kernel.apparmor_restrict_unprivileged_unconfined=1` is the distro
default, runc's profile transition becomes an AppArmor **stack** and every
container is labeled `cri-containerd.apparmor.d//&unconfined` — a peer
the stock profile never grants `signal` to. No signal between two
processes inside any container ever succeeds. The added lines are the two
stacked-peer rules near the top:

```
signal (send,receive) peer=cri-containerd.apparmor.d//&unconfined,
ptrace (trace,tracedby,read,readby) peer=cri-containerd.apparmor.d//&unconfined,
```

## Applying it

The install scripts (`install-server.sh`, `install-agent.sh`) install and
load this profile as part of every install. On a node that predates the
fix, apply it by hand — profile replacement takes effect on running
containers immediately, no restart needed:

```bash
sudo install -m 0644 cluster/apparmor/cri-containerd.apparmor.d /etc/apparmor.d/cri-containerd.apparmor.d
sudo apparmor_parser -r /etc/apparmor.d/cri-containerd.apparmor.d
```

Verify with a busybox signal probe (a `kill` of its own child fails with
`Permission denied` before the fix, succeeds after):

```bash
kubectl run sigtest --rm -it --restart=Never --image=busybox:1.37 -- \
  sh -c 'sleep 30 & kill $! && echo SIGNAL-OK || echo SIGNAL-EPERM'
```

Remove this vendored file when k3s ships a containerd whose
`LoadDefaultProfile` unconditionally replaces the kernel's copy, or when
Ubuntu changes the stacking default.

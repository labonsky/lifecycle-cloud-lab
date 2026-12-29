# lifecycle-cloud-lab

Park and restart the existing [cloud lab](https://github.com/labonsky/cloud-lab) without rebuilding anything.

## Run on the physical host

- Use the regular libvirt user, without sudo. Keep both repos under `~/projects`.
- Update both checkouts together. From Fish, run `git -C ~/projects/cloud-lab pull --ff-only && git -C ~/projects/lifecycle-cloud-lab pull --ff-only`.
- Requires the completed lab, both virtual environments, the SSH keys and known host entries for both guests, and the existing files in `cloud-lab/private/`. No activation needed.
- Stop [Basalt](https://labonsky.com/local-ai/inference-engines/basalt) before `start`. Leave the Redfish emulator running until `park` stops it.
- From Fish, run **one** command at a time.

```fish
bash ~/projects/lifecycle-cloud-lab/lifecycle.sh status
```

```fish
bash ~/projects/lifecycle-cloud-lab/lifecycle.sh park
```

```fish
bash ~/projects/lifecycle-cloud-lab/lifecycle.sh start
```

## Cold start

- `start` reads the internal VIP from `cloud-lab/kolla/globals.d/10-base.yml`. It checks the database port (3306) and Keystone discovery before calling Nova and Ironic. After confirming `br-ex` exists, it waits for the same Kolla container health check used in final verification. These checks share one 420-second retry window.
- Redfish connection retries are quiet. If discovery times out, check `private/sushy.log` and the single-target allowlist.
- A failed Kolla systemd unit stops the wait early. Temporary SSH failures and normal service startup are retried quietly. A timeout names the last blocked check.
- A failed start report shows failed Kolla units, IPv4 nonlocal binding, VIP presence and container problems when SSH is available. The script never restarts Kolla services.
- If the VIP is missing after reboot, check [nonlocal binding](https://github.com/labonsky/cloud-lab/blob/main/docs/01-openstack.md#after-a-cold-start). If the VIP is present but the database port fails, check `sudo ss -lntp 'sport = :3306'` on the controller. ProxySQL's admin check can pass without its VIP listener.

### Live verification

The [29 December 2026 cycle](https://labonsky.com/infrastructure/cloud-lab/virtualization#what-the-test-proves) verified [Ironic exit-status handling](https://github.com/labonsky/lifecycle-cloud-lab/pull/10) at `9ea7c3f` with [base-image protection](https://github.com/labonsky/cloud-lab/pull/32) in `cloud-lab` at `9d9066c`. Startup and running verification passed 20 checks each. Park passed 7 and parked verification passed 6, with no warnings.

On **27 December 2026**, [PR #6](https://github.com/labonsky/lifecycle-cloud-lab/pull/6) passed a full park and start on the first attempt without manual intervention. Tested `lifecycle-cloud-lab` at `78c366b` with `cloud-lab` at `2697873`. All stages exited 0 with no warnings or failures.

| Stage | Checks passed |
|---|---:|
| Running baseline | 20 |
| Park | 7 |
| Offline verification | 6 |
| Cold start | 20 |
| Immediate and settled verification | 20 each |

- Parking took 91 seconds. Offline verification has one fewer check because Nova confirmed shutdown before the controller stopped.
- Startup took 102 seconds and produced no stderr output. Redfish discovery succeeded.
- Containers were healthy at 61 seconds. The first readiness check passed at 77.5 seconds, before bridge restoration and instance startup. Unit tests and simulations covered delayed readiness and timeouts.
- The three successful cycles on 27 December 2026 used graceful shutdown. Recovery after power loss and guest login remain untested.

## Final verification

`start` and `park` finish with a PASS/WARN/FAIL summary. After the initial ownership and lock checks, even a failed transition produces a report. A failed operation stays failed. Run the corresponding read-only check again without changing power state.

```fish
bash ~/projects/lifecycle-cloud-lab/lifecycle.sh verify start
```

```fish
bash ~/projects/lifecycle-cloud-lab/lifecycle.sh verify park
```

- **Start** checks guest power, both networks, the restricted Redfish listener and controller discovery, Kolla, Keystone, Nova, Glance, Neutron, Ironic, Placement and K3s. It checks system pods separately.
- **Dependencies** include HAProxy, Keepalived, ProxySQL, MariaDB and RabbitMQ. A failed database port, discovery or token check counts as a failure. The report skips dependent OpenStack API checks and continues independent checks.
- **Park** checks all three guests are off. Remaining lab QEMU or emulator processes fail verification. A listener on the management address or wildcard port warns because it may belong to another application. Nova SHUTOFF is reported only when observed before shutdown.
- **Resources** show available host RAM and visible lab QEMU count, RSS and lifetime CPU. Memory changes include other workloads. A parked lab should show zero lab QEMU processes. Restricted process visibility is a warning.
- **Exit codes** — 0 includes warnings. Inspect them. A failed report exits 1. Invalid arguments exit 2. Setup failures can exit early. In Fish, use `echo $status` immediately after the command.
- **Recovery** — Check the [Wiki.js troubleshooting table](https://labonsky.com/infrastructure/cloud-lab/virtualization#verify-the-lab-state). Allow services to settle and repeat the read-only check before retrying a transition. A failed report never triggers a rebuild, force-off or automatic rollback.
- **Tests** — Run `python3 -m unittest` in this repo. These tests use sample responses.

## What changes

- **park** stops `first-vm` through Nova, waits for SHUTOFF, requests graceful shutdown of `cloud01` and `k8s01`, then stops the matching Sushy process. Save work first. Open sessions end and memory contents are lost.
- **start** brings up the lab networks if needed, starts Redfish and both guests, restores the temporary provisioning bridge address from Neutron, starts `first-vm` and checks K3s readiness. Nova ACTIVE does not verify guest login.
- **status** shows libvirt power states, the local emulator state (`running`, `stopped` or `unknown`) and the Nova instance state when the controller is running. It exits non-zero when state or emulator process lookups fail.
- Disks, installed software, configuration files, host services, networking and autostart settings are preserved. Lab networks stay up when parked. The Horizon forward has no backend until restart.

## Boundaries and recovery

- The script reuses the ownership and disk checks in [host/lab.sh](https://github.com/labonsky/cloud-lab/blob/main/host/lab.sh). Ironic owns `bm01`, which must be off and available. Only `first-vm` is expected in Nova. Failed or timed-out libvirt, Ironic, allowlist, remote hostname/bridge or emulator process queries block transitions even if partial output matches. Resolve the error before retrying.
- The [Redfish emulator](https://github.com/labonsky/cloud-lab/blob/main/docs/03-ironic.md#restrict-redfish-to-the-test-guest) has no authentication. Use only a trusted management network. Transitions require reliable emulator lookup before any network or power change. Start launches Sushy only when absent, rejects duplicates, checks the single-guest allowlist and requires exactly one matching PID to own the management listener before starting guests. Inspect `private/sushy.log` if discovery fails.
- Check `ss -ltnp 'sport = :8000'` if startup rejects the listener. Exactly one matching emulator PID must own the management address, with no wildcard listener (other non-wildcard users of port 8000 are left untouched). Before restoring the temporary address, startup checks the workload, Neutron gateway and `prov0` membership in `br-ex`.
- Do not recreate `bm01` in place (`host/lab.sh` refuses `rebuild bm01` and blocks `create`/`delete` while `private/sushy.conf` is present). Follow the [retirement steps](https://github.com/labonsky/cloud-lab/blob/main/docs/03-ironic.md#release-the-test-instance) from the canonical checkout if `bm01` must be retired.
- A failed transition stops further changes. Final checks continue collecting findings. Run `status`, resolve the issue and repeat the same command. A timeout can leave a shutdown or boot in progress. No forced shutdown or automatic rebuild.
- Use `start` to return to the standard running lab or `park` to release resources again. These commands do not restore an arbitrary previous mix of running guests.

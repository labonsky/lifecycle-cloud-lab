# lifecycle-cloud-lab

Park and restart the existing [cloud lab](https://github.com/labonsky/cloud-lab) without rebuilding anything.

## Run on the physical host

- Use the regular libvirt user, without sudo. Keep both repos under `~/projects`.
- Requires the completed lab, its two virtual environments, SSH access and the existing files in `cloud-lab/private/`. No activation needed.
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

## What changes

- **park** stops `first-vm` through Nova, waits for SHUTOFF, requests graceful shutdown of `cloud01` and `k8s01`, then stops the matching Sushy process. Save work first. Open sessions end and memory contents are lost.
- **start** brings up the lab networks if needed, starts Redfish and both guests, restores the temporary provisioning bridge address from Neutron, starts `first-vm` and checks K3s readiness. Nova ACTIVE does not verify guest login.
- **status** shows libvirt power states, the local emulator process and the Nova instance state when the controller is running.
- Disks, installed software, configuration files, host services, networking and autostart settings are preserved. Lab networks stay up when parked. The Horizon forward has no backend until restart.

## Boundaries and recovery

- The script reuses the ownership and disk checks in [host/lab.sh](https://github.com/labonsky/cloud-lab/blob/main/host/lab.sh). Ironic owns `bm01`, which must be off and available. Only `first-vm` is expected in Nova.
- The [Redfish emulator](https://github.com/labonsky/cloud-lab/blob/main/docs/03-ironic.md#restrict-redfish-to-the-test-guest) has no authentication. Use only a trusted management network. Start checks the single-guest allowlist and binds to the lab bridge. Inspect `private/sushy.log` if discovery fails.
- A failed check stops the command. Run `status`, resolve the issue and repeat the same command. A timeout can leave a shutdown or boot in progress. No forced shutdown or automatic rebuild.
- Use `start` to return to the standard running lab or `park` to release resources again. These commands do not restore an arbitrary previous mix of running guests.

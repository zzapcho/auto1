# AUTO1
Minimal bootstrap for a dedicated Ubuntu amd64 development host. The installer prepares an isolated guest and stops before model authentication, gateway startup or any agent task.

## Install
Run on the Ubuntu host, not on your Windows PC or inside the guest:
```bash
curl -fL https://raw.githubusercontent.com/zzapcho/auto1/e8940c778baf4aa9a6782c1e93e34637d158733c/bootstrap.sh -o bootstrap.sh
bash -n bootstrap.sh
less bootstrap.sh
sudo bash bootstrap.sh
```
The download is pinned to a Git commit. Review before executing as root. No credentials belong in this repository.

## Defaults
- Ubuntu 24.04 LTS guest, 8 vCPU, 8 GiB RAM, 80 GiB sparse qcow2 disk.
- OpenClaw 2026.12.10, Chrome, Python, Git, basic build tools.
- Guest-only passwordless sudo; private host SSH key stays outside the guest.
- Dedicated NAT network and host nftables rules block common private ranges, host services other than DHCP/DNS and IPv6 forwarding. Public IPv4 is allowed via the detected uplink. No VM autostart, no agent autostart.
- Local improvement rules and initial Git checkpoint; no automatic improvement loop, scheduler, model calls or external posting enabled.
- Offline baseline disk copy and host installation log.

## Operator
After READY TO LAUNCH:
```bash
sudo auto1-ssh
```
In the guest, when ready to configure the model manually:
```bash
export PATH="$HOME/.openclaw/bin:$PATH"
openclaw onboard --workspace "$HOME/.openclaw/workspace"
```
Onboarding may start the gateway depending on choices. Use a dedicated account and configure provider-side spending limits before enabling autonomous tasks. Do not import personal profiles, credentials or host files. Keep financial actions and public deployment approvals human-controlled.

Host commands:
```bash
sudo virsh -c qemu:///system dominfo auto1
sudo nft list table inet auto1_guard
sudo virsh -c qemu:///system shutdown auto1
# Emergency power-off (may lose unsaved guest data)
sudo virsh -c qemu:///system destroy auto1
# Restart intentionally, only after checking the firewall
sudo systemctl restart auto1-firewall.service
sudo virsh -c qemu:///system start auto1
```
Baseline: /var/lib/libvirt/images/auto1/baseline.qcow2. Restore only with the VM stopped; preserve the current root.qcow2 separately before replacing it. Installation log: /var/log/auto1/bootstrap.log.

## Limitations
This is an initial bootstrap, not a production security boundary audit. A root guest can modify its own OS. Host firewall reloads, public addresses that route back into a private network, external proxies/tunnels, hypervisor vulnerabilities and information uploaded to external providers are not fully addressed. Verify isolation and spending limits before starting the agent. No graphical desktop is installed inside the guest; Chrome is available for headless use and browser configuration is deferred until onboarding. The bootstrap has not been executed end-to-end on the target Ubuntu host.

# WireGuard import and recovery

See the [README](../README.md#protonvpn-wireguard-importer) for prerequisites and the Tools form. Back up the OPNsense configuration before importing.

## What changes and what is preserved

qbop updates Proton WireGuard credentials, tunnel addresses within the adopted tunnel's existing address-family policy, and the peer endpoint/AllowedIPs. OPNsense-local DNS, gateway, routing behavior, firewall rules, NAT, and interface assignments are preserved, as is the peer's existing instance association.

The **rename peer to match new proton server** option derives a validated name from Proton's server identifier comment. For example, `# US-IL#661` becomes `Proton_US-IL661`. Leave the option unchecked to preserve the existing peer name exactly.

## Import sequence and rollback

The import waits for each OPNsense apply and reports the result. qbop coordinates imports and rollback with background alias synchronization and OPNsense settings changes. A lock in the data volume also prevents overlapping imports. A competing import receives `409`. If a settings change or migration reports that OPNsense is busy, retry after the current operation finishes.

qbop applies the changes in this order.

1. Disables the instance and applies that state.
2. Verifies that its interface is absent from OPNsense's WireGuard runtime state.
3. Updates the peer first and the instance second.
4. Applies the new configuration while the instance remains disabled.
5. Re-enables the instance and applies again.
6. Verifies that the runtime instance and peer use the imported public keys, without requiring a fresh handshake.

qbop checks the original configuration and keys needed for rollback before disabling the instance. If an import fails after changes begin, qbop tries to restore the peer and instance configuration while the instance is disabled. It reapplies the original enabled state, verifies the previous runtime keys, and reports any incomplete rollback. The rollback snapshot lives in request memory. If Puma forces shutdown, the process is killed, or several slow OPNsense calls exhaust the grace period, the instance may be disabled or the saved and runtime configurations may differ. If an import or rollback is interrupted, use the OPNsense backup to check or restore the instance, peer, enabled state, and runtime. Concurrent edits on OPNsense can also require manual recovery.

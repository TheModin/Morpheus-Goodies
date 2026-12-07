# Change HVM VM MAC Address

`Set-HvmMac.ps1` updates the MAC address of a selected network interface on an
HVM VM by submitting a resize request to the Morpheus API.

## Requirements

- PowerShell 5.1 or later.
- Network access to the Morpheus appliance over HTTPS with a valid TLS certificate.
- A Morpheus API token with permission to read the target instance and submit its resize request.

## Usage

```powershell
.\Set-HvmMac.ps1 -Server 'morpheus.example.com' -VmName 'RDS-Jumphost-01' -MacAddress '02:00:00:12:34:56'
```

`-Server` is required. Pass a hostname with an optional port, or an HTTPS origin.
Do not include credentials, a path, a query, or a fragment. The script displays
the endpoint and requires confirmation before asking for the API token.

`-VmName` and `-MacAddress` can be omitted to enter them interactively. The
script accepts hyphens or colons in the MAC address, then normalizes it to
lowercase colon-separated form.

Use `-WhatIf` to select and inspect a target without submitting the resize
request. Before a real change, the script warns about possible restart and
service interruption, uses PowerShell's `ShouldProcess` support (`-Confirm` is
available), and requires typing `YES`.

The script searches instances by exact instance name first, then searches VM
names and hostnames if there is no direct instance-name match. If multiple
matches, VMs, or NICs are found, it prompts for a selection. After the request,
it polls Morpheus for up to 60 seconds to verify the resulting MAC address.

## Operational and security notes

- Changing a MAC address may restart the VM and disrupt guest networking.
- Only use an endpoint you trust; the bearer token is sent to that endpoint.
- The token is entered using a secure prompt, but PowerShell must convert it to
  a regular string for the HTTP authorization header. The script clears its
  header references when it exits, but managed strings cannot be reliably
  erased from process memory.
- The script uses a 20-second timeout for each API request.

## License

This script is licensed under the MIT License. See [LICENSE](./LICENSE).

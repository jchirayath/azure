# CreateAxa — legacy AXA VM builder

`CreateVM.sh` builds the Ubuntu `axa` VM in `rg-axa` with `az vm create`, then runs the
`scripts/*.sh` host setup through CustomScript extensions (switches in `variables.sh`). It is
the predecessor of `../CreateAzaAzure`, which builds the current AXA box.

```bash
az login
GUAC_SQL_PASS=… ./CreateVM.sh
```

## RemoteHound enrolment

After `SetUpHost.sh` and the reboot that follows it (so the VM reports its final hostname),
`CreateVM.sh` runs `./remotehound-enrol.sh rg-axa axa kv-axa-westus3`. It enrols the VM in
RemoteHound (`https://rh.aspl.net`, group **Lab**, built-in device tasks allowed) with a
reusable **provisioning code**:

- The code is read from Key Vault **`kv-axa-westus3` / `rhProvisionCodeAxa`** (`variables.sh`:
  `RH_SECRET_NAME`, `RH_SERVER_URL`; `SCRIPT_REMOTEHOUND_ENROL="FALSE"` turns the step off).
  If the secret is absent, the step is skipped with a message. A failed enrolment prints a
  warning; it never stops the build.
- It reaches the VM as the **protected parameter** `RH_PROVISION_CODE` of a **managed run
  command** `rh-enrol` (on Linux it arrives as an environment variable), which runs
  `scripts/RemoteHound_Enrol.sh` as root, sent inline. The run command is deleted afterwards.
  The code is never echoed, never on a command line (`ps`) or in a URL, and never in a plain
  `az vm run-command invoke` script. Needs `jq` on the machine that runs `CreateVM.sh`.
- Re-run by hand: `./remotehound-enrol.sh rg-axa axa kv-axa-westus3`.

**Create the code** in RemoteHound: **Enroll → Connection type → Provisioning: reusable, for
build scripts**. Label `AXA server`, group **Lab**, machine type **Linux**, enrolments allowed
**20**, valid for **365** days, device tasks allowed **Catalog**, **Replace the old entry of a
rebuilt machine** on. The code (`rhp_…`) is shown once. Store it without echoing it:

```bash
read -rs -p 'Provisioning code: ' RH_CODE; echo
az keyvault secret set --vault-name kv-axa-westus3 --name rhProvisionCodeAxa \
  --file <(printf '%s' "$RH_CODE") --query name -o tsv
unset RH_CODE
```

**Rotate:** create a new code with the same settings, store it (a new secret version), then
**revoke** the old code on Enroll → Provisioning codes. Replace still finds machines the old,
revoked code enrolled. **If the code leaks:** revoke it at once and check Devices for machines
you did not expect. To stop builds trying, `az keyvault secret delete` the secret.

**Notes:**
- Replace works here: the VM keeps the hostname `axa.westus3.cloudapp.azure.com`, so each
  rebuild deletes the previous entry (if it is offline and was enrolled with this code or a
  revoked one).
- **First rebuild after this change:** an `axa` entry enrolled earlier with a one-time code is
  never replaced. Delete it in RemoteHound → Devices by hand once.
- `kv-axa-westus3` belongs to `../CreateAzaAzure`, whose `destroy.sh` refuses to delete the vault
  while it holds secrets that project does not own. `rhProvisionCodeAxa` is one of them: move it
  first, or add it to `AXA_OWNED_SECRETS` there if losing it with rg-axa is fine (it is cheap to
  re-create).
- Portal deploys of `axa` (`../OnDemandPortal`) clone a golden image and do not run this script.

# Host credentials

Host-specific values live in `fnox.toml` as fnox profiles. Every value in a
host profile is deployed as a systemd credential with the same name. Use
`UPPER_CASE` names so they are valid both as fnox secrets and systemd
credentials.

Every value in `fnox.toml` is age-encrypted, including the domain and record
IDs. Servers receive plaintext only over SSH and encrypt it locally into
`/etc/credstore.encrypted` with `systemd-creds`.

A value shared by every host, such as the Linode API token, lives in a shared
profile. Each host profile inherits it with `inherits` and adds its own
values.

## Initial setup

Install `fnox`, `age`, and `jq`. Keep the operator age identity at fnox's
default location, outside Git:

```sh
age-keygen -o ~/.config/fnox/age.txt
age-keygen -y ~/.config/fnox/age.txt
```

Put the public recipient in `[providers.age].recipients` in `fnox.toml` and
back up the private identity file.

Define the shared profile once, then each host's own values:

```sh
fnox --config ./fnox.toml -P linode set \
  LINODE_DNS_UPDATER_TOKEN --provider age

fnox --config ./fnox.toml -P elm set \
  LINODE_DNS_UPDATER_DOMAIN_ID --provider age
fnox --config ./fnox.toml -P elm set \
  LINODE_DNS_UPDATER_A_RECORD_ID --provider age
fnox --config ./fnox.toml -P elm set \
  LINODE_DNS_UPDATER_AAAA_RECORD_ID --provider age
```

```toml
[profiles.linode.secrets]
LINODE_DNS_UPDATER_TOKEN = { provider = "age", value = "…" }

[profiles.elm]
inherits = ["linode"]

[profiles.elm.secrets]
LINODE_DNS_UPDATER_DOMAIN_ID = { provider = "age", value = "…" }
```

Omit `LINODE_DNS_UPDATER_A_RECORD_ID` or `LINODE_DNS_UPDATER_AAAA_RECORD_ID` when the host does not
use that record type. There is no per-secret logic in the deploy script.

`credstore/hosts` maps each fnox profile to its SSH target. SSH key
authentication is required. Deployment first tries passwordless sudo; if that
fails, it prompts locally for the sudo password. The password is sent only over
SSH stdin and is never placed in command arguments or files.

## Check and deploy

```sh
just credstore check elm
just credstore deploy elm
```

The check prints credential names but not values. Deployment resolves the
profile in a clean environment, streams each value over SSH stdin to
`systemd-creds encrypt`, verifies every staged credential, and then replaces
the old files. With password-based sudo, each remote command uses `sudo -kS`
so cached authentication cannot mix the password into credential data.

Files beginning with `LINODE_DNS_UPDATER_` are reconciled with the profile;
managed credentials removed from the profile are removed from the host. Other
credential files are left alone. The oneshot updater reads new values on its
next invocation.

## Token rotation

Update the age-encrypted token in its shared profile, deploy to every host,
confirm the updater succeeds, and then revoke the old token:

```sh
fnox --config ./fnox.toml -P linode set LINODE_DNS_UPDATER_TOKEN --provider age
just credstore deploy elm
```

After changing age recipients, run `fnox reencrypt -p age` for every affected
profile and commit the result. Removing a recipient does not protect old
ciphertext in Git history; rotate the underlying token after compromised
access as well.

## Tests

```sh
just credstore test
```

The test uses fake fnox, SSH, and systemd-creds commands. It covers arbitrary
credential names, ambient-environment isolation, file modes, pruning, and
empty profiles.

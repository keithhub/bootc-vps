# CI testing suggestions

This document captures practical CI improvements for the bootc images in this
repository. It is a handoff for future implementation, not a description of
checks already implemented.

## Current coverage

The existing GitHub Actions workflow already:

- Builds the shared `headless` image and the per-host image matrix.
- Uses BuildKit/GitHub Actions caching.
- Runs `bootc container lint --fatal-warnings` in the Containerfile stages.
- Publishes commit-SHA and `latest` image tags.

The highest-value additions are validation of the fully assembled host
configuration, shell/unit checks, one credential-free boot smoke test, and
post-deployment HTTPS monitoring.

## Recommended implementation order

1. Run `httpd -t` against every final per-host image.
2. Run `bash -n` and ShellCheck against the repository's shell scripts.
3. Run `systemd-analyze verify` against custom systemd units inside the image.
4. Add one credential-free ephemeral VM smoke test.
5. Add scheduled external HTTPS, certificate-expiry, and service-health checks.

Start with the first two. They are inexpensive and do not require a new test
framework.

## 1. Validate the complete Apache configuration

`httpd -t` parses the same configuration and includes Apache uses at startup,
then exits without starting the daemon. It returns zero on success and nonzero
on a configuration error, so it works naturally as an image-build gate.

Run it **after all host-specific configuration has been installed**, alongside
the existing final lint check in each host stage:

```dockerfile
RUN httpd -t && bootc container lint --fatal-warnings
```

For `elm`, the check must come after both Kanidm copies:

```dockerfile
COPY kanidm/etc/ /etc/
COPY kanidm/usr/ /usr/

RUN httpd -t && bootc container lint --fatal-warnings
```

Do not put the only check in `httpd/configure-for-host`: that script runs before
Elm's Kanidm vhost is copied, so it would not validate the final Elm
configuration. Running the check in each final host stage also verifies the
host-specific `ServerName` and `BasicMDomain` expansion.

### What this catches

- Invalid Apache syntax and directives.
- Missing include files and required modules.
- Malformed `VirtualHost`, `ProxyPass`, TLS, and rewrite configuration.
- `BasicMDomain` macro expansion problems.
- Many duplicate or conflicting vhost definitions.

### What it does not prove

- Public DNS is correct.
- Let's Encrypt issuance or renewal will succeed.
- Firewall and routing permit access on ports 80 and 443.
- SELinux permits every required runtime operation.
- A reverse-proxy backend is running and healthy.
- Apache starts successfully under systemd.

For interactive diagnosis of vhost routing, use:

```bash
httpd -S
```

This parses the configuration and prints the resulting virtual-host map. Keep
it as a diagnostic initially rather than adding brittle output assertions to
CI.

## 2. Check shell scripts

A zero-dependency syntax pass can cover the existing entry points:

```bash
bash -n \
  httpd/configure-for-host \
  credstore/deploy \
  credstore/test \
  linode-dns-updater/usr/libexec/update-linode-dns \
  linode-dns-updater/usr/lib/NetworkManager/dispatcher.d/99-update-linode-dns
```

Add ShellCheck in a small standalone CI job. It catches quoting,
word-splitting, error-handling, and portability problems that `bash -n` cannot.
Pin the ShellCheck version or action/container used by CI so results do not
change unexpectedly.

## 3. Verify custom systemd units

Use the image's own `systemd-analyze`, so the checker and installed userspace
come from the same AlmaLinux version:

```dockerfile
RUN systemd-analyze verify \
    /usr/lib/systemd/system/update-linode-dns.service \
    /usr/lib/systemd/system/update-linode-dns.timer
```

Start with only repository-owned units. Verifying every vendor unit can produce
unrelated warnings caused by the container build environment.

This can catch unknown settings, malformed dependencies, missing `ExecStart`,
and some ordering problems. It does not prove that commands succeed at runtime.

Do **not** pass `kanidm.container` directly to `systemd-analyze`: it is Quadlet
input, not a generated systemd unit. The boot smoke test below should exercise
the actual Quadlet generator instead.

## 4. Add one boot smoke test

Static checks cannot establish that the image boots, systemd reaches a healthy
state, Quadlet generation works, tmpfiles directories are created, or Apache
starts under systemd.

`bcvk` provides a basic boot check:

```bash
bcvk ephemeral test-basic localhost/bootc-vps-ci
```

A slightly broader smoke test can additionally assert:

```bash
systemctl is-active httpd.service
curl --fail --silent http://127.0.0.1/
podman version
```

### Important isolation requirement

Use a dedicated CI image or test fixture. Do **not** boot production host images
unchanged in CI:

- The Linode DNS updater can modify real DNS records.
- `mod_md` can initiate real ACME activity.
- Automatic bootc/Podman updates are enabled.
- Production network configuration may be inappropriate for the test VM.

The CI image should contain no production credentials, use non-production host
and domain data, and disable units/timers that perform external side effects.
Keep one generic boot smoke test rather than creating a full VM for every host.

If nested virtualization is awkward on the CI runner, run this test locally,
before promotion, or on a schedule instead of forcing it into every PR.

## 5. Add post-deployment behavioral monitoring

These are scheduled operational checks rather than image-build steps. They
cover the real DNS, certificate, firewall, Apache, and backend combination:

- HTTPS health checks for every public vhost.
- HTTP-to-HTTPS redirect checks.
- Backend or application health endpoints.
- Certificate expiration alerts with a comfortable warning window.
- Alerts for repeated ACME issuance/renewal failures.
- `systemctl is-system-running` and failed-unit monitoring.

These checks provide more practical value than emulating Let's Encrypt in CI,
and they continue detecting failures after deployment.

## Suggested acceptance criteria

For the initial implementation:

- Every per-host image build fails on invalid final Apache configuration.
- Every repository shell script passes `bash -n` and ShellCheck.
- Repository-owned systemd units pass verification inside the built image.
- One isolated image boots to a non-degraded systemd state without production
  credentials or external side effects.
- Public vhosts have scheduled HTTPS and certificate-expiry checks.

## Deliberately deferred

Avoid adding these until a concrete problem justifies them:

- A full VM matrix for every host.
- Full Let’s Encrypt/ACME emulation in CI.
- Hadolint or style-only Containerfile checks.
- Vulnerability scanning without a triage/remediation policy.
- Snapshot assertions against `httpd -S` output.
- A new general-purpose testing framework for a handful of scripts and units.

## Validation note

These suggestions were derived from the repository configuration but were not
executed against the built images when this document was written. Introduce
`httpd -t` on one host first in case the container build environment exposes
runtime-directory assumptions, then apply it to the remaining host stages.

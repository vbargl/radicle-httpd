# radicle-httpd

Experimental read-only Git and Explorer API access to private Radicle repositories.
The HTTP daemon is built from the pinned [radicle-gui](radicle-gui) submodule.
The initial base is the [upstream HTTP daemon release 0.31.0](https://files.radicle.dev/releases/radicle-httpd/0.31.0/),
commit [11cf896b](https://github.com/radicle-dev/radicle-gui/commit/11cf896b903fafc8ff860f8547394d98664ecd99).

## Patch sequence

Nix applies files named `NN_<name>.patch` from [patches/](patches/)
in filename order while building in the Nix store. Paths in each patch are relative
to the submodule root. [01_oidc.patch](patches/01_oidc.patch) carries the existing
OIDC, trusted proxy and shared credential support from the previous fork.

For an upgrade, check out the next upstream HTTP release commit in
`radicle-gui`, refresh the patches in filename order, and update the
`nixpkgs` pin to a revision packaging the same HTTP daemon version.
Commit the gitlink and patch updates together. If a patch introduces a crate
absent from the upstream workspace vendor tree, update the Nix dependency
packaging as well.

## Trust model

Use a dedicated peer authorized to replicate the private repositories it
serves. Each process runs one authentication mode. Every route requires
authentication, including public repository reads. Credentials grant read access
to entire repositories, including issues, patches, raw files and object history.
Hidden Git refs do not isolate objects. Push through native Radicle.

Keep the gateway on a trusted network behind TLS. Use a dedicated origin for
untrusted repository content. There is no browser session management or external
search. The gateway has not had a security audit. It does not fix
[upstream network security limitations](https://radicle.dev/faq).
Keep private peers isolated.

## Authentication

Set `FORGE_AUTH_MODE` to one of the values below. The default is `shared`
for compatibility with the 0.1.0 prerelease. Choose the mode explicitly in
new deployments. Restart after rotating credentials or keys.

### oidc

Send a signed JWT access token as `Authorization: Bearer <token>`. The gateway
validates RS256 using a locally provisioned JWKS. It requires a signing key
ID, token type `at+jwt` or `application/at+jwt`, a nonempty subject, expiration,
issuer and audience. It checks the not-before time when present.

| Setting | Meaning |
| --- | --- |
| FORGE_ISSUER | Exact HTTPS issuer URL |
| FORGE_AUDIENCE | Audience dedicated to the gateway |
| FORGE_JWKS_FILE | Read-only file of trusted public signing keys from that issuer |
| FORGE_DID_CLAIM | Top-level claim containing one full Radicle DID |

Only the identity administrator may control the DID claim. A user-editable
claim would allow impersonation. Provision keys through a trusted channel.
Include both keys during rollover. There is no automatic discovery, JWKS
refresh, login redirect, token renewal or introspection. Readers must obtain
fresh tokens from the issuer. Use short lifetimes to bound revocation delay.

### proxy

A trusted reverse proxy authenticates the client and sends exactly one
`X-Radicle-Did` header and `Authorization: Bearer <proxy-secret>`.
Set `FORGE_PROXY_TOKEN_FILE` to the mounted file holding that random secret.
Use at least 32 printable ASCII characters without spaces. Keep it exclusive
to the proxy and gateway. Restrict ingress to the proxy and strip all incoming
identity and authorization headers before inserting trusted values.

In both DID modes, the current repository identity document controls reads.
A private repository allows its delegates and explicitly allowed DIDs.
The server trusts the issuer or proxy to bind the caller to that DID.
HTTP readers do not sign requests with Radicle keys. The shared repository
list does not apply to DID modes.

### shared

All clients use the same Basic credential and see the same selected private
repositories. Keep this mode for single-trust-domain deployments. The run
command below demonstrates it.

## Build and test

Initialize the checkout with `git submodule update --init`.

On x86_64 Linux with Nix flakes, Docker, jq, OpenSSL and Python 3 with cryptography, run the following from the checkout.

```sh
nix build "git+file://$PWD?submodules=1#image"
docker load < result
tests/image.sh
```

The test downloads a checksum-pinned Radicle CLI, creates disposable local
identities and repositories, then checks the HTTP API and Git clone. It never
starts a Radicle node. Set RAD_ARCHIVE to an absolute path to the same CLI
archive for an offline test. The default flake output is the server binary.

## Run in shared mode

Mount a dedicated initialized Radicle home at /data, writable by the container
user (UID and GID 1000 by default). Protect its identity and databases.
Mount a separate read-only secret file containing a random token with at
least 32 printable ASCII characters without spaces. The server reads it once
at startup. Restart to rotate. Missing configuration prevents startup.

```sh
docker run --rm -p 127.0.0.1:8080:8080 \
  -v "$RAD_HOME:/data" -v "$TOKEN_FILE:/run/forge-token:ro" \
  -e FORGE_AUTH_MODE=shared -e FORGE_TOKEN_FILE=/run/forge-token -e FORGE_RIDS="$RID" \
  radicle-httpd:local --listen 0.0.0.0:8080 --alias project "$RID"
```

FORGE_RIDS accepts comma-separated full IDs including the rad: prefix. An alias
only names a repository. It cannot grant access. Use username `forge` and the
token as the password through a Git credential helper or client secret store.

- Git clients can fetch `/project.git` or `/<rid>.git`.
- Explorer clients can query `/api/v1/repos?show=all` and `/api/v1/repos/<rid>`.
- The image contains the HTTP server only. It does not include Explorer's frontend.

## Publishing

[Release CI](.github/workflows/release.yml) builds and tests the image on
pushes to main, pull requests and release tags. Push `v<version>` to publish
a versioned image. The workflow compares the tag with the daemon version
in the pinned upstream changelog before building. Upstream injects this
release version through `RADICLE_HTTPD_VERSION` when building the daemon.

Images are published to `ghcr.io/vbargl/radicle-httpd` under the exact version
tag and a `sha-<commit>` tag. The workflow reports the registry digest.

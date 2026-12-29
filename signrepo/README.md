# NetBird artifact signing metadata

These files are public verification metadata for LegionGames NetBird updates.
They contain no private keys.

Publish them under the URL configured by
`client/internal/updater/installer/repourl_prod.go`:

```text
https://pkgs.legiongames.ru/netbird/artifact-signatures/keys/artifact-key-pub.pem
https://pkgs.legiongames.ru/netbird/artifact-signatures/keys/artifact-key-pub.pem.sig
https://pkgs.legiongames.ru/netbird/artifact-signatures/keys/revocation-list.json
https://pkgs.legiongames.ru/netbird/artifact-signatures/keys/revocation-list.json.sig
```

For each release artifact, publish the detached signature next to the versioned
artifact path:

```text
https://pkgs.legiongames.ru/netbird/artifact-signatures/tag/v<version>/<artifact>.sig
```

The root public key is embedded in the client at
`client/internal/updater/reposign/certs/root-pub.pem`. The root private key and
artifact private key must never be committed. The root private key belongs in
offline/HSM custody; the artifact private key is provided to CI as
`NETBIRD_ARTIFACT_SIGNING_KEY`.

All update artifacts and signing metadata are downloaded from
`pkgs.legiongames.ru`. GitHub is used only as the public source-code reference.

## Key rotation (2026-12-29)

`artifact-key-pub.pem` is a signed bundle containing the previous artifact
key `05322744c24b35ea` and the new artifact key `7a606a4e62b1412f`.
Keep both until all clients have rotated; the artifact private keys are held
in OpenBao (`prod/netbird` / `stg/netbird`) and CI uses
`NETBIRD_ARTIFACT_SIGNING_KEY`.

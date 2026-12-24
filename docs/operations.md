# Operations

The protected publisher accepts only allowlisted package identities from public `timmo001` repositories at exact commit SHAs. Build jobs do not receive signing or Cloudflare credentials. Removing a package from `config/packages.json` drops it from the database; its stored files stay as inactive recovery material.

To delete those files too, wait for a publication to drop the Arch package from the database, then run `Remove package files` with its name. It only lists the selected objects until `delete` is ticked. Run `Purge package cache` for each deleted package filename. The recovery manifests stop listing the files at the following publication.

Publication validates the candidate, signs packages, reconstructs the database, uploads immutable package objects first, publishes `timmo.db` last, purges mutable URLs, and verifies the result through `packages.timmo.dev`. After successful public verification, package objects absent from the prepared current-plus-previous publication tree are pruned. A failure before that point leaves extra package objects available for recovery.

The central workflow serialises publication by waiting for every lower run ID. A concurrency group alone is insufficient because GitHub retains only one pending run.

Each publication is also recorded as a deployment on the source repository at the published commit through the `arch-source-deployment` action in `timmo001/workflows`, linking back to the publish run and, on success, to the package file. Each package gets its own environment, `arch-git/<package>` for `-git` packages and `arch-bin/<package>` for everything else, so a new publish only supersedes earlier deployments of the same package. This uses `SOURCE_ARTIFACT_TOKEN`, which needs Deployments read and write access alongside Actions read on every allowlisted source repository. Deployment recording is best effort and never blocks publication. RPM and APT publications use `deb/<package>` and `rpm/<package>` environments.

## RPM and APT

A package's `formats` in `config/packages.json` lists where it is published: `arch`, `deb` and `rpm`. A package without `formats` is Arch only. The candidate's `provenance.json` names its `format`, defaulting to `arch`, and the publisher rejects a file whose extension doesn't match it or a format the package isn't allowlisted for. `config/repository.json` holds each format's path.

The same `publish.yml` publishes all three formats, in the same queue, with the same signing key:

- RPM (`rpm/`) is prepared by `scripts/publish-rpm.sh` in a Fedora container. It signs each new package with `rpmsign`, rebuilds `x86_64/repodata` with `createrepo_c`, signs `repomd.xml` as `repomd.xml.asc` and writes the client's `timmo.repo`.
- APT (`apt/`) is prepared by `scripts/publish-deb.sh` in a Debian container. It places packages under `pool/main/<prefix>/<package>/`, writes `dists/stable/main/binary-amd64/Packages`, signs `Release` as `InRelease` and `Release.gpg`, and writes the client's `timmo.sources`.

Both keep the two latest versions of each package listed, so DNF and APT can install the earlier one. Each script writes the upload plan the workflow follows into `output/.publish`: new immutable objects, recovery manifests, package indexes, then the signed index last. Objects the new tree no longer has are pruned after `scripts/health-check-packages.sh` passes. Each format has its own signed `recovery/current.json` and `recovery/previous.json`, listing every package file by its path in the tree.

A format needs no bootstrap: the first publication of a package in it creates the repository. The daily health workflow checks a format once a package is allowlisted for it.

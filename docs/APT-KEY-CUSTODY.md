# Mori OS APT signing key custody

Mori OS authenticates its package archive with one OpenPGP key. The keyring package
(`debian/mori-archive-keyring`) ships the public half, and every installed system
decides whether an update is genuine by checking the archive's `InRelease` against
that key. Whoever holds the secret half can therefore install code on every Mori OS
system that trusts it, which is the highest-value secret in the project. This
document is the procedure for holding it.

The commands are in `debian/ci/apt-key.sh`. That script can create a key, print what
it made and export the public half; it refuses to export the secret half and refuses
to run with `GNUPGHOME` inside the repository. Anything not expressible as a command
— who holds it, on what machine, what to do when it leaks — is here.

## 1. The key

    uid        Mori OS Archive Signing Key (2026) (Mori OS APT archive) <devel@morii-os.invalid>
    algorithm  ed25519, with a separate ed25519 signing subkey
    primary    7B5704606FCE451848A2787197CAE3EB68F8D844  (key id 97CAE3EB68F8D844)
    subkey     7C0B8F5FF26DC3C84C3CC6294C3F3EC1E23C384F  (used to sign the archive)
    created    1798390156 = 2026-12-27T16:49:16Z
    expires    1829908800 = 2027-12-27T12:00:00Z
    keyring    mori-os-archive-keyring.asc  sha256 939abec1ffd1679e064abc9f2275c74b160aa8ffe8a736355aa1016e0d5436e4
               mori-os-archive-keyring.gpg  sha256 0b32c6f6e8fa3d9cab6df3d3e28c1baf2b680456eda39956e770388d336d51ef
    revoked by /root/.mori-keys/gnupg/openpgp-revocs.d/7B5704606FCE451848A2787197CAE3EB68F8D844.rev
               sha256 d752ad25c66073b9e490ad5c42f855f0ae2bb77260c20a18d54976c0fd5508dd

The primary key only certifies; it is not what signs an index. `debian/publish.sh
--sign` signs with the subkey, so the secret that has to be reachable from a publish
job is the subkey, and rotating the subkey does not require re-trusting the keyring —
see §5. The key expires on purpose: an updater that stops working on a known date is
a visible problem that ends in a new keyring package, while a key that never expires
and is copied somewhere unknown stays trusted forever. `mori-update` refuses an index
signed by an expired key and says so, rather than reporting "no updates".

## 2. Where the secret is, and where it must never be

Held in `GNUPGHOME=/root/.mori-keys/gnupg`, mode 0700, on the build host, by the
project owner. Nothing else.

Never any of the following, in any combination:

  - a git repository, a branch, a tag, or a git bundle — including a private one;
  - a build log, a workflow artifact, or a job summary;
  - a package, including a documentation or keyring package;
  - an ISO, a live image, or an installed system;
  - a client-side file in the website (the website reads only public release metadata);
  - a chat message, an issue comment, or a screenshot.

The corresponding mechanical checks are the reason `mori-update` ships a keyring
package instead of a key pasted into a source file, and the reason
`debian/ci/secret-scan.sh` fails a build on a secret key block — it opens every
key-shaped file in the tree with `gpg --list-packets` and refuses one that carries a
secret key packet, so the public keyring this repository ships is *proven* public on
every push. `debian/publish.sh` exports only the public half (`mori.asc`) next to the
archive.

## 3. Signing procedure

Daily signing is deliberately boring and needs no human:

  1. the publish job builds the packages and lays out the suite with
     `debian/publish.sh --sign $SUITE repo/`;
  2. `gpg --clearsign` writes `dists/$SUITE/InRelease` and `Release.gpg` writes
     beside it;
  3. the indexes inside `InRelease` bind the `Packages` files by SHA-256, and each
     `.deb` is bound by the `Packages` file, so one signature authenticates the whole
     suite;
  4. the tree is uploaded; `mori.asc` is published next to it so a new system can be
     told about the key out of band.

In CI the secret half arrives as the `APT_SIGNING_KEY` repository secret, which is
imported into a throwaway `GNUPGHOME` inside the runner and disappears with it. A
runner is somebody else's machine, so this is only acceptable while the key is
short-lived, single-purpose, and reproducible from the custody copy. Where the archive
is published from a host Mori controls, sign there instead and keep the secret out of
any third-party runner — that is the intended steady state, and §7 records what is
outstanding.

`--sign` is not the default. A publish that is asked not to sign produces an archive
`mori-update` will refuse to install from, which is the correct outcome for an
unsigned archive rather than a silently unauthenticated one.

## 4. Custody, backup and access

  - The key exists on one host and on backup media held by the project owner.
  - The backup is the exported secret key (`gpg --export-secret-keys`, symmetrically
    encrypted) plus the revocation certificate, on two physical copies, stored apart.
  - The revocation certificate is copied out of `GNUPGHOME` at generation time. It is
    not secret in the same way the key is — it lets anybody revoke, not sign — but
    losing it means a leaked key cannot be retired.
  - The public half is not sensitive: it is in this repository, in the keyring
    package, and published next to the archive. Three independent places holding the
    same fingerprint is what makes a replaced keyring detectable.
  - Access is one person. Adding a second custodian means a signed note naming both,
    and the ceremony in §5 if either leaves.

## 5. Rotation

Rotate before the expiry date, not after: 2027-12-27 is the deadline, and a system
that updates monthly needs the new keyring published well before it. Two cases.

Subkey rotation (normal, cheap):

  1. generate a new signing subkey against the same primary key;
  2. export the public half and publish a new `mori-archive-keyring`;
  3. sign new indexes with the new subkey. `mori-update` accepts any subkey named by
     the installed keyring's `subkey-fingerprint`, so a system on either keyring
     version verifies the archive.
  4. retire the old subkey with an expiration or a revocation signature once every
     supported image has moved.

Primary rotation (after compromise, or if the primary itself is lost):

  1. generate a new key in a fresh `GNUPGHOME` with `--generate`;
  2. record its fingerprint and revocation certificate here before publishing
     anything;
  3. publish `mori-archive-keyring` with the new key, signed by the **old** key, so
     existing systems accept the update that introduces the new trust anchor;
  4. only then re-sign the archive with the new key, and revoke the old one.

Step 3 is why the keyring is a package in the archive: an image whose key is
compromised or expired can only be re-anchored by an update it still believes.

## 6. If the key is compromised

  1. revoke immediately: import the revocation certificate and publish the revoked
     public key to the archive and to a keyserver;
  2. publish the new keyring package signed by the old key while the old key is still
     trusted by installed systems, and say plainly in the release notes that this was
     a rotation under suspicion;
  3. re-sign nothing with the compromised key again, ever;
  4. treat every index it signed as untrusted from the moment of the report, not from
     the moment of revocation;
  5. write down what happened here: what was lost, when it was known, when it was
     revoked.

Step 1 has a detail that is invisible until you need it. GnuPG writes the certificate to
`openpgp-revocs.d/<fingerprint>.rev` with a colon deliberately inserted in front of the armor
header — the prose above the block says so — and importing that file as it stands reports
`no valid OpenPGP data found`, which reads like a lost certificate. The strip is part of the
procedure:

```shell
sed -n '/-----BEGIN PGP PUBLIC KEY BLOCK-----/,/-----END PGP PUBLIC KEY BLOCK-----/p' \
  /root/.mori-keys/gnupg/openpgp-revocs.d/7B5704606FCE451848A2787197CAE3EB68F8D844.rev \
  | sed '1s/^://' > /tmp/mori-revoke.asc
gpg --homedir /tmp/scratch-home --import /tmp/mori-revoke.asc   # never into the signing home
```

What revocation then does, measured on gnupg 2.2.27 against the published archive rather than
assumed, and this is the part an incident plan has to get right:

  - `apt-get update` refuses. It reads gpgv's status lines, reports
    `The following signatures were invalid: REVKEYSIG …` and `E: The repository … is not
    signed`, and installs nothing further from it.
  - `mori-update` refuses, from version 2 onward, because it parses `REVKEYSIG` and
    `EXPKEYSIG` for the same reason apt does.
  - `gpgv` **does not** refuse. Its exit code is 0 and its prose says `Good signature`; the
    revocation appears only as a `[GNUPG:] REVKEYSIG` status line. Anything written against
    the exit code — a shell one-liner, a check script, a mirror's verification hook — is
    therefore not a revocation check. `debian/ci/test-publish.sh` and
    `debian/ci/key-custody-check.sh` assert the status line instead, and
    `key-custody-check.sh` proves the refusal end to end against the live archive.
  - Revoking the primary does not mark the signing subkey revoked in a client's listing, which
    is why the clients above look at the primary's revocation through the status line rather
    than at the subkey's own state. A subkey rotation (§5) is the cheaper operation and needs
    its own certificate; this one is for the whole key.

An attacker with this key can push a package to every Mori OS system that updates, with
root, silently. There is no per-device key and no transparency log, so the mitigation
is the record `mori-update` keeps — `/var/lib/mori-update/history.jsonl` names the key
that signed what was installed, which is the only local evidence of where an installed
package came from.

## 7. Status of this key today

Recorded honestly, because the procedure above is not fully met yet, and because what it
has been used for changed on 2026-12-28.

  - The key was generated on 2026-12-27 in the cloud build sandbox this work is being
    done in, with **no passphrase**, and its revocation certificate is on the same
    filesystem. That is a working key, not a custody arrangement.
  - It is now in production use. The published suite is
    `https://raw.githubusercontent.com/Morii-OS/mori-os/archive/debian`, `trixie-nightly`,
    34 packages, signed by the subkey in §1; the last publish is branch commit
    `566917ce63ce71b5c2cb100626f23862af72484a` over an `InRelease` whose SHA-256 begins
    `b6d33d58417a10dd`. `debian/ci/key-custody-check.sh` (41 controls) runs the record in §1
    against the committed keyring, the built package, the served `mori.asc` and the served
    signature, then revokes a scratch copy of that keyring and asks real `apt` and real
    `mori-update` whether they notice. So the cost of regenerating this key is no longer
    nothing: it is the §5 primary rotation, with the keyring update having to reach every
    system before the old key stops being believed.
  - What is still outstanding, in the order that matters: generate the production key on the
    owner's own media with a passphrase, or decide deliberately to keep this one; copy the
    secret export and the revocation certificate to two physical copies stored apart; write
    down who the custodian is. Until that is done, §4 describes an intention rather than a
    state, and every republish depends on this one sandbox staying readable.
  - If the owner chooses to replace this key rather than adopt it, that is §5's primary
    rotation and must be written here as a transition — the old fingerprint, the reason, the
    deadline, and the keyring package that introduces the new one — not a silent regeneration.
    Every image and installed system pins `7B5704606FCE451848A2787197CAE3EB68F8D844`.
  - `APT_SIGNING_KEY` is not configured as a CI secret, and the available token cannot read
    the secrets list to check (403), so publishing happens on this host through
    `debian/ci/publish-archive-job.sh`, which imports the key into a throwaway `GNUPGHOME`,
    asserts it is the key the shipped keyring names, and refuses to push otherwise. Moving
    signing into CI is the option that makes a nightly publish possible; keeping it on one
    host is the option that keeps the secret off somebody else's runner. That is the owner's
    call, and §3 says the second is the intended steady state.
  - Where each check runs, and why. `debian/ci/test-mori-update.sh` reads its key
    identifiers out of the installed keyring package and needs no secret half, so it
    runs in CI on every push to the archive. `debian/ci/test-iso-archive.sh` needs
    neither key nor network — fixture trees and a stubbed live-build — so it runs in CI
    too, in the identity job. `debian/ci/test-publish.sh` is different: it proves that
    the key which signed an index is the key the shipped `mori-archive-keyring` carries,
    and that needs a secret half present. Running it against a throwaway CI key would
    assert a relationship that does not exist in the published archive, and running it
    with the real one would put the secret on a third-party runner for the sake of a
    test. It is therefore a gate on the signing host, run before `--sign` publishes, and
    the publish job does not claim to have covered it. So is
    `debian/ci/key-custody-check.sh`, which additionally needs the revocation certificate —
    neither one is run by a workflow, and neither one should be.

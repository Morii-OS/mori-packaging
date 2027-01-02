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
    revoked by /home/cosmire/.mori-keys/gnupg/openpgp-revocs.d/7B5704606FCE451848A2787197CAE3EB68F8D844.rev
               sha256 2e61d662f6a7d8eb61283ea253c754821a4dd3da0ab0f6340ba2e3fed39f57c6

The fingerprint above is unchanged since 2026-12-27: this key was **adopted**, not replaced.
Rotating it would have meant §5's primary rotation and a new trust anchor on every machine that
already updates, so the recovery in §7 moved the same secret half rather than making a new one.
The revocation certificate's path and hash did change, because the certificate lives in the
`GNUPGHOME` that made it; a fresh one was issued on the host that holds the key now.

The primary key only certifies; it is not what signs an index. `debian/publish.sh
--sign` signs with the subkey, so the secret that has to be reachable from a publish
job is the subkey, and rotating the subkey does not require re-trusting the keyring —
see §5. The key expires on purpose: an updater that stops working on a known date is
a visible problem that ends in a new keyring package, while a key that never expires
and is copied somewhere unknown stays trusted forever. `mori-update` refuses an index
signed by an expired key and says so, rather than reporting "no updates".

## 2. Where the secret is, and where it must never be

Held in `GNUPGHOME=/home/cosmire/.mori-keys/gnupg`, mode 0700, on the owner's own laptop, by the
project owner. The secret subkey there is protected by a passphrase whose only copy is
`morios/secrets/archive-key-passphrase.txt`, mode 0600, outside every repository. Besides the
live home, the same key exists as the two wrapped custody copies in §4. Nothing else.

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

That last bullet was broken on 2027-01-02, while the key was being handed from the retired cloud
sandbox to this laptop: the passphrase of the wrapped export appeared in a chat message. The
wrapped blob (`mori-apt-key-backup.asc.gpg`, sha256 `3c209845…`) together with that phrase *is*
the secret key, to anybody holding both. The response, in order: restore the key on the owner's
host, rotate the passphrase with `apt-key.sh --set-passphrase` so the exposed phrase opens
nothing — the standard that rotation has to meet is that the old phrase fails and the new one signs
against the keyring this repository ships — write new custody copies under the new
phrase, and shred the downloaded blob once this host has signed with the key, which is the moment
it becomes provably redundant. All four steps happened on 2027-01-02: the key signs from this host,
`archive-key-passphrase.txt` is the phrase that unlocks it now, §4 records the three custody
copies made under it, and `3c209845…` was shredded after the copies existed and after two signed
publishes proved this host could do the job. One claim is deliberately *not* re-measured here: that
the exposed phrase now fails to sign. Testing that means typing the exposed phrase into a command
on this host again, which this section forbids in a transcript, so the evidence is indirect — the
rotation was run, the new phrase is the only one present, and the blob the old phrase opened is
destroyed. Clients never have to notice any of this, because the
fingerprint they pin did not change and no index was ever signed from a host that held the key
unprotected. What §2 does not close is custody: the copies and the passphrase share a disk with the
key, which is §4's outstanding errand rather than this paragraph's.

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
imported into a throwaway `GNUPGHOME` inside the runner and disappears with it. That path exists as
a script and is not wired to a trigger; §7 records which one that is. A runner is somebody else's
machine, so this is only acceptable while the key is
short-lived, single-purpose, and reproducible from the custody copy. Where the archive
is published from a host Mori controls, sign there instead and keep the secret out of
any third-party runner — that is the intended steady state, and §7 records what is
outstanding.

`--sign` is not the default. A publish that is asked not to sign produces an archive
`mori-update` will refuse to install from, which is the correct outcome for an
unsigned archive rather than a silently unauthenticated one.

## 4. Custody, backup and access

  - The key exists on one host — the owner's laptop, §2 — and on the backup media below.
  - The backup is what `debian/ci/apt-key.sh --backup DEST` writes: the exported secret key
    (`gpg --export-secret-keys`, symmetrically encrypted with the passphrase file), the armored
    public half, the revocation certificate with GnuPG's leading colon stripped, and a
    `CUSTODY.txt` naming them, into a directory it creates at mode 0700 with every file at 0600.
    It prints each SHA-256 for this document, refuses a destination inside the repository, and
    refuses a passphrase file anybody but the owner can read.
  - Three copies exist as of 2027-01-02, all made with the passphrase now on this host:

        /home/cosmire/Desktop/Mori OS/morios/secrets/custody/   secret blob 1895281c4561c16bda957896c4a06dc41e53079c87344a9da0f4520c16652462
        /home/cosmire/Mori-Key-Custody-20270102/                secret blob 4698f625f766efa91c0282ea5f2f326ac7e330bd488b91dbd77d5ffb5424a263
        /home/cosmire/Desktop/Mori-Key-Custody-Copy-20270102/   secret blob 79c7410cc9da4127b24e051c5c746292b22d07664ba7fe0e0ee95db921789974

    The blobs differ byte for byte because the symmetric wrap is salted, so a restore is matched by
    fingerprint and never by blob hash. The public and revocation halves are identical in all three
    (`939abec1…` and `2e61d662…`, matching §1). The newest copy is the one an owner without this
    repository's history would reach for, and it is the one that was tested twice on 2027-01-02: a
    wrong passphrase was refused with nothing imported and no keygrip left behind, and the right one
    restored `7B5704606FCE451848A2787197CAE3EB68F8D844` into a scratch `GNUPGHOME` and signed a probe
    that verified against the keyring in `debian/mori-archive-keyring`. A restore is demonstrated
    rather than described.
    **What is still not true: all three are on the same physical disk, the passphrase file
    (`morios/secrets/archive-key-passphrase.txt`) is on that disk with them, and the third copy sits
    on the Desktop of the machine it is supposed to survive.** Two copies stored apart is the owner's
    errand, not something this repository can do; until it is done, one laptop failure is one key
    failure, and a stolen laptop is a signing key. That is what §6's revocation certificate is for.
  - The cloud-era wrapped export (`mori-apt-key-backup.asc.gpg`, sha256 `3c209845…`) — the blob
    §2 records as having been handed over with its passphrase in a chat message, and the only copy
    wrapped before the rotation — was shredded on 2027-01-02 once this host had signed with the key
    and the three copies above existed. Destroying it is what closed §2's exposure; keeping it would
    have kept a second, older passphrase alive against a key whose current lock is different.
  - The revocation certificate is copied out of `GNUPGHOME` at generation time. It is
    not secret in the same way the key is — it lets anybody revoke, not sign — but
    losing it means a leaked key cannot be retired.
  - The public half is not sensitive: it is in this repository, in the keyring
    package, and published next to the archive. Three independent places holding the
    same fingerprint is what makes a replaced keyring detectable.
  - Access is one person. Adding a second custodian means a signed note naming both,
    and the ceremony in §5 if either leaves.

Moving the key to a new machine — a reinstalled laptop, a different host, a lost disk — is one
command, and it is the reason the key does not have to be regenerated every time the hardware
changes:

```shell
mkdir -m 700 -p /home/cosmire/.mori-keys/gnupg
GNUPGHOME=/home/cosmire/.mori-keys/gnupg \
  APT_KEY_PASSPHRASE_FILE=/path/to/archive-key-passphrase.txt \
  ./debian/ci/apt-key.sh --restore /path/to/mori-archive-keyring-secret-97CAE3EB68F8D844.gpg
```

`--restore` opens the wrapper in a scratch file, reads the primary fingerprint, and compares it
against the keyring committed in `debian/mori-archive-keyring` *before* importing anything, so a
custody copy of some other key is refused while the scratch directory is still the only place it
was ever plain. Then it imports and signs a probe with the subkey, which is the only test that
distinguishes a usable key from one that imports and will not unlock. It refuses a home that
already holds a key, so a restore is never two archive keys in one ring.

An installed Mori OS needs none of this. `mori-update` depends on `mori-archive-keyring`, which
puts the public half at `/usr/share/keyrings/mori-os-archive-keyring.gpg` and the deb822 source at
`/etc/apt/sources.list.d/mori-os.sources` with `Signed-By:` and no `trusted=yes`, so a fresh
install — this laptop or another — verifies the archive from the day it boots and asks for no
secret. The secret half is a publisher's problem, and it is deliberately the only thing that does
not travel with an image.

None of the above is a code review. `debian/ci/test-apt-key.sh` runs on every push, in the clone
tier, and it makes a throwaway ed25519 key for real: wraps it, opens it again, refuses a copy whose
primary does not match the keyring in the tree (checking first that nothing was imported), restores
onto a clean home and signs with it, rotates a leaked passphrase and proves the old one is dead,
tries an empty passphrase and an export of the secret half, and finishes by scanning the tree for a
secret key packet. A branch in that script that reads correctly and fails quietly is how a release
ends up with an archive no client accepts, so it is measured instead.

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
  /home/cosmire/.mori-keys/gnupg/openpgp-revocs.d/7B5704606FCE451848A2787197CAE3EB68F8D844.rev \
  | sed '1s/^://' > /tmp/mori-revoke.asc
gpg --homedir /tmp/scratch-home --import /tmp/mori-revoke.asc   # never into the signing home
```

What revocation then does, measured rather than assumed — `gpgv` on gnupg 2.2.27 for the cloud-era
measurement, and apt 3.0.4 with `/usr/bin/sqv` on the owner's laptop on 2027-01-02 — and this is the
part an incident plan has to get right:

  - `apt-get update` refuses, but the sentence it uses depends on which verifier that apt calls.
    Against gpgv it surfaces the status token: `The following signatures were invalid: REVKEYSIG …`
    followed by `E: The repository … is not signed`. Against `sqv`, which is what trixie's apt 3.0
    runs, it names the key instead: `Sub-process /usr/bin/sqv returned an error code (1), error
    message is: Signing key on 7B5704606FCE451848A2787197CAE3EB68F8D844 is bad: Invalid key:
    "certificate is revoked"`. Both install nothing further. The practical consequence for an
    incident: searching a trixie machine's `apt` output for `REVKEYSIG` finds nothing, so
    `debian/ci/key-custody-check.sh` accepts either wording and attributes the refusal to the
    revocation by running the same apt twice — once with the revoked fixture, once with the shipped
    keyring, which has to succeed.
  - `mori-update` refuses, and does not care which wording apt uses: it verifies the `InRelease` it
    fetched with its own `gpgv --status-fd 1` run and raises on the `REVKEYSIG` and `EXPKEYSIG`
    statuses, which `debian/mori-update/usr/sbin/mori-update` documents as the reason the exit code is
    not the question. The status line below is what that check reads.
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

  - The key was generated on 2026-12-27 in the cloud build sandbox this work started in, with **no
    passphrase** and its revocation certificate on the same filesystem. That was a working key, not
    a custody arrangement. On 2027-01-02 the sandbox was retired, and its copy went with it. The
    secret half had been exported, wrapped, and handed to the owner; it now lives on the owner's
    laptop, passphrase-protected, with the custody copies in §4, and it is the same key —
    `7B5704606FCE451848A2787197CAE3EB68F8D844`, the fingerprint every installed system pins.
    Adoption rather than rotation is what kept 1.4.1 through 1.4.3 working without re-anchoring.
    §2 records the exposure on the way over and what closed it.
  - It is now in production use, on both suites. The published archive is
    `https://raw.githubusercontent.com/Morii-OS/mori-os/archive/debian`: `trixie-stable` carries
    34 packages at `Mori-Version: 1.4.4` from branch commit
    `474dfcd8a4498c8f676043c3480591e6de5f02c1` over an `InRelease` whose SHA-256 begins
    `30b4f7085102`, published 2027-01-02T17:22:32Z, and `trixie-nightly` was carried forward byte
    for byte by that same push — its `InRelease` (`c1176f03b3cbc4`) and `Packages`
    (`c9a2a878df3924`) are identical at the previous commit `cfcebb78cfcf6ab5` and at the new one.
    `debian/ci/key-custody-check.sh` (42 controls) runs the record in §1
    against the committed keyring, the built package, the served `mori.asc` and the served
    signature, then revokes a scratch copy of that keyring and asks real `apt` and real
    `mori-update` whether they notice. So the cost of regenerating this key is no longer
    nothing: it is the §5 primary rotation, with the keyring update having to reach every
    system before the old key stops being believed.
  - What is still outstanding, in the order that matters: move one of the three custody copies onto
    media that is not this laptop's disk — §4 explains why three copies on one disk count as one, and
    why the copy sitting on this machine's Desktop is a convenience rather than a backup —
    and repeat that whenever the passphrase rotates. The expiry is a date, not a maybe: run §5's
    subkey rotation before 2027-12-27, while there is still an archive signed by the old subkey for
    systems to update through. Access is still one person — the owner, on the host named in §2 — so
    the two-custodian note in §4 has never been needed.
  - If the owner chooses to replace this key rather than adopt it, that is §5's primary
    rotation and must be written here as a transition — the old fingerprint, the reason, the
    deadline, and the keyring package that introduces the new one — not a silent regeneration.
    Every image and installed system pins `7B5704606FCE451848A2787197CAE3EB68F8D844`.
  - `APT_SIGNING_KEY` and `ARCHIVE_PUSH_TOKEN` are configured as secrets on
    `Morii-OS/mori-packaging` (both set 2027-01-02), and **no workflow uses them**: `build.yml`
    triggers on pushes to `main`, a nightly schedule, and `workflow_dispatch`, its `publish` job
    points at Cloudflare R2 credentials that do not exist, and nothing calls
    `debian/ci/publish-archive-job.sh`. So publishing happens on this host — `debian/publish.sh
    --sign` for the suite, `debian/ci/publish-archive.sh` for the branch — which is §3's intended
    steady state rather than a stopgap. Two things follow. The `APT_SIGNING_KEY` in Actions is a
    copy of the secret half on somebody else's infrastructure that no job reads, and its value
    predates the passphrase rotation in §2; §3 tolerates that only while the key is short-lived,
    single-purpose and reproducible from the custody copy, and deleting it costs nothing while CI
    publishing does not exist. That is the owner's call, so it is recorded rather than made here.
    And if CI publishing is ever taken up, `publish-archive-job.sh` is the entry point: it imports
    the key into a throwaway `GNUPGHOME`, asserts it is the key the shipped keyring names, and
    refuses to push otherwise.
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

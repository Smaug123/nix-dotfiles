# Collect DMARC mail for local review on macOS

The Darwin Home Manager profile installs `dmarc-collect`. It runs on demand
as the logged-in user. It never runs at login or during activation. It makes
no network requests and leaves the existing mail sync jobs alone.

## Collect and review

Use a dedicated local Maildir for aggregate reports. The command copies
**every** non-hidden message in `new` and `cur` and ignores `tmp`. Delivery
must publish complete files atomically and preserve the unique part of
the filename across flag changes. The collector opens mail read-only and
leaves names, flags and contents alone.

Run the following from a checkout of
[the DMARC scanner](https://github.com/Smaug123/dmarc-fsharp).
Substitute the dedicated folder, policy domain and report address.
Keep the review output private.

```sh
dmarc-collect "/path/to/dedicated/Maildir"
archive="$HOME/Library/Application Support/DMARC Collection"
cat "$archive/current/collection.json"
nix run . -- "$archive/current/messages" example.org reports@example.org
```

The first successful run binds this archive to the resolved source path.
`sourceSha256` is a digest of that path to catch accidental changes of
mailbox. `lastSuccess` records completion of the **local copy**, even for
an empty Maildir. Upstream sync can be stale or broken independently.

The copies preserve the original bytes. All reports remain unverified,
including ones with apparently successful `Authentication-Results` headers.
The status file contains no delivery attestations. Keep review offline
until the receiver can bind trusted authentication results, recipient and
receipt time to each delivery.

## Retention and recovery

The collector publishes messages and status together by replacing the
`current` symlink. Finish a review or backup before starting another run.
A failure before publication leaves the previous snapshot available.
Correct the problem and rerun the command. An interrupted copy is cleaned
up on retry. A warning after publication means cleanup needs another run.

Copies survive deletion from the Maildir. Only copies less than 90 days
old by original file modification time are kept at each successful run.
This timestamp is an unverified retention hint. The archive allows 512 MiB
of message bytes. Allow space for filesystem overhead and a second snapshot
while collecting. Exceeding the limit or finding different bytes under an
existing key fails the run.

Back up the entire private archive while idle, including hidden files,
permissions, timestamps and symlinks. Restore into an empty location with
the same ownership and mode `0700`. Check the status and replay the restored
messages before collecting again. To switch Maildirs, move the whole archive
aside first and let the command create a fresh one.

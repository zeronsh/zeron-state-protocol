# Zeron State Protocol, version 1

ZSP keeps ordered lists of rows the same on many devices, live, with or without a server, when the server may be
trusted with nothing. This document is enough to write a client, a relay or a full replica.
`vectors/vectors.json` pins its keys and varints, cells and their seals, list tags, texts, the handshake, link frames and
packets, and call frames.

**Contents.** [1 Model](#1-model) · [2 Encoding](#2-encoding) · [3 Keys and the roster](#3-keys-and-the-roster) ·
[4 Cells](#4-cells) · [5 Text](#5-text) · [6 Fingerprints](#6-fingerprints) · [7 Channels](#7-channels) ·
[8 Sessions](#8-sessions) · [9 Watching](#9-watching) · [10 Reconciling](#10-reconciling) · [11 Live](#11-live) ·
[12 Calls](#12-calls) · [13 Relays](#13-relays) · [14 Links](#14-links) · [15 Questions](#15-questions) ·
[16 Who handles what](#16-who-handles-what)

## 1 Model

A **space** holds **scopes**; a scope holds **lists** and **rows**; a row is a set of **cells**.

A cell is one immutable write: `(row, slot, kind, stamp, body)`. Merging two replicas is uniting their cells and
applying one rule:

> **A cell kills every other cell in its reach.** A `Grave` reaches its whole row. A `Place` or `Value` reaches
> everything in its slot with a lesser stamp, and every `Piece` or `Bundle` there with its own. A `Bundle` reaches exactly the stamps it names, in its slot. A `Piece`
> reaches nothing. What has been killed is discarded, and refused if offered again.

The rule is commutative, associative and idempotent, and needs no key: a replica that cannot read merges as well as one
that can. Once a `Grave` is present, only a `Grave` with a greater stamp is accepted for that row. A local client holds one cell to a stamp in a slot, so of
a `Bundle` and a `Piece` there with one stamp, which only a writer that reuses a stamp can make, it keeps the `Bundle`: clients that hear the same
cells in any order hold the same.

A row is *shelved* in a list by a `Place` cell naming the list and a 64-bit order. There are fifteen place slots, so a
row may be in fifteen lists at once; moving it is one write. Entries of all lists form one ordered index:

```
key = list (16 bytes) ‖ order (8) ‖ row (16)          40 bytes, compared bytewise
```

Everything else is a range of that index. A list is a range. A page is a range. A scope is a range. What a device is
subscribed to is a set of ranges, and bringing two replicas level is comparing ranges.

| identifier | layout |
|---|---|
| scope | 32 bits, 1 … 2³²−2 |
| row | scope (4) ‖ its maker's clock at creation, in seconds (4) ‖ random (8) |
| list | scope (4) ‖ tag (12), where tag = SHA-256(list key ‖ name)[0..12]. Tag zero is the scope's graveyard |
| stamp | time (8) ‖ salt (8). time = milliseconds since 1970 × 2¹⁶ + counter; salt is random |

A row may be shelved only in lists of its own scope, and a `Place` naming a graveyard is invalid. A row with a `Grave` is shelved in its scope's graveyard at
order = the grave's stamp time, and nowhere else. A row with no `Place` and no `Grave` is nowhere, and invisible, until
it has one.

**Stamps.** A writer's clock is `max(clock + 1, now)`: nothing it hears moves it, nor any roster. A scope's **floor** is, in a signed scope
with a `numbered` (§3), that; in a signed scope numbered from never, one past the latest `until` of its grants that have ended; in a scope
that is not signed, one past the latest of its `closed`. A cell written in a row is stamped, besides, after every cell its writer holds in
that row, no earlier than the row's creation, and no earlier than its scope's floor, if that is no more than eleven minutes ahead; and a
row is made, if its scope's floor is no more than eleven minutes ahead, in a second later than the floor's. So what is written there still
comes after what was seen there, and after what has ended there: what was stamped ahead leads its own row, and no other, and a roster
signed by a clock ahead moves no stamp but in the scopes it ended something in, and those by no more than a writer may go ahead. Every
cell gets its own time and fresh salt. A stamp is at once a cell's version, its tie-break and its AEAD nonce, so it must never
be reused; because the salt is drawn anew from the operating system, even a forked virtual machine does not. Times at or
above 2⁶³ are invalid. A stamp more than fifteen minutes ahead of the receiver's clock ends the session with *clock*: one of the two is wrong by
more than can be allowed for, and dialling again will do once they agree. One more than eleven minutes ahead from its own writer, a local
client or, in a signed scope, the peer whose device is its author, unless it is no more than a millisecond later than the latest cell of
its row the receiver holds, or than one before it in the same Cells, is early: the receiver takes nothing of that Cells, sets it aside
whole and reads on, and looks at it again only once its own clock has reached the latest such stamp in it less eleven minutes, when it
takes it whole, those it set aside in the order sent; it says taken (§8) nothing sent at or after the first it holds aside, and ends nothing
for it. What it sets aside has come, for Took; it sets aside at most 12 MiB a session, and an early Cells past that it leaves where
it is, reading no further and saying it has not come, until its clock lets it take it; what it has set aside of a session and what it holds of it
unread come together to at most 16 MiB, and past that it ends the session *failed*: a peer whose clock is so far ahead that more than
that would wait is cut off, again on each session, until the receiver's clock is within eleven minutes of what it sends. An
honest writer goes further ahead than its clock only to follow a row, or its scope's floor, and one whose clock is ahead waits, up to that, rather than
lose its session. The four minutes between are for whoever carries it on: a peer whose clock is up to four minutes behind, or a node of the
first version (§3), takes whatever its writer's peer took. A node holds what it writes itself to the same. **Nothing is older than its row**: a cell whose time is before the first
moment of its row's creation second is invalid, whatever its kind. So whoever may no longer write, and can only pretend to have written earlier,
cannot touch any row made since by one who had heard. A row with a well-known id has creation time zero.

**Slots.** 0 grave, 1–15 places, 16–255 data. Slots are the application's columns.

| kind | | slot | clear prefix of body |
|---|---|---|---|
| 1 | Grave | 0 | none |
| 2 | Place | 1–15 | list (16) ‖ order (8) |
| 3 | Value | 16–255 | none |
| 4 | Piece | 16–255 | none |
| 5 | Bundle | 16–255 | n (4, ≥ 1) ‖ n stamps (16 each), strictly ascending |

Every stamp a bundle names is less than its own, and none is older than its row. A bundle kills and refuses every piece whose stamp it names, and every earlier bundle in the same slot whose named stamps are a subset of its own; it kills and refuses pieces and bundles only, and in a signed scope only those of its own author. A sealed body is at most 2²⁰ bytes; before sealing, clear prefix included, at most 2²⁰ − 192.

## 2 Encoding

Integers are big-endian unless said otherwise. `varint` is unsigned LEB128, at most ten bytes, the tenth at most 1 (values up to 2⁶⁴ − 1; anything past it is malformed, never wrapped); redundant padding is legal. Every varint a local client decodes — including every varint in a cell body (piece and bundle operations, bounded at 2³⁰ by §5; lengths, bounded by cell size) and every frame field a node sends a local client (including Answer counts passed on from a remote peer, §15) — is bounded at 2⁵³ − 1, so IEEE 754 doubles represent it exactly without big integers.
`bytes` is a varint length and that many bytes.

`key` is one byte *n* ≤ 40 and the first *n* bytes of the key, the rest being zero; *n* = 255 means 40 bytes of 0xff, an upper
bound past everything. `delta key` is one byte *n* ≤ 40, the count of leading bytes shared with the previous key (initially
zeroes), and the remaining 40 − *n*.

```
cell  = tag (1) ‖ [row (16)] ‖ slot (1) ‖ stamp (16) ‖ body (bytes)
        tag = kind, plus 0x80 and no row if the row is the previous cell's
frame = length (varint) ‖ type (1) ‖ payload          length counts type and payload, ≤ 2²²
```

A pipe carries frames as a byte stream in any fragmentation. Unknown frame types are ignored, but as §8 says. The cells of one frame, each
counted as 48 bytes and its sealed body, come with 9 more to at most 2²³.

## 3 Keys and the roster

HKDF is RFC 5869 with SHA-256 and one 32-byte block; `derive(k, info)` = HKDF(salt = none, k, info).

A **device** is an X25519 key pair, from which: Ed25519 seed = derive(secret, "zsp-sign").
A **space** is an Ed25519 key pair; its public key is its name, 32 bytes. Whoever holds the private one **owns** the space, and nothing can take
that back. Its owners name **admins**, who govern it day to day, and can be unmade.

The **charter** says who owns and who administers, and is signed by the space:

```
term varint ≥ 1 ‖ ephemeral (32)
n varint, n × owner   { device (32), signer (32), wrap (48) }      the space's signing seed, wrapped as below with nonce 0
n varint, n × admin   { signer (32) }
signature (64, Ed25519 over "zsp-charter" ‖ space ‖ everything before it)
```

The **roster** says who may do what. It is a document signed by the space or by an admin the charter in it names:

```
"zsp-r2" ‖ space (32) ‖ charter bytes ‖ serial varint ‖ base varint
n varint, n × basis   { member varint, scope varint, rights (1) }        ascending by member, then scope
n varint, n × scope   { id varint, flags (1), numbered varint, epoch varint ≥ 1,
                        (epoch − 1) × closed varint,                         ascending ids, times never descending
                        epoch × commitment (32) }                            commitment = derive(key, "zsp-commit")
n varint, n × member  { device (32), signer (32), subject bytes,
                        n varint, n × grant { scope varint, rights (1), until varint,
                                              n varint, n × held { run (8), n varint ≥ 1,
                                                                   n × { skip varint, count varint ≥ 1 } } } }
n varint, n × relay   { key (32), url bytes }
ephemeral (32)
wraps (48 each)   history (48 each)
by varint              0 the space, else the charter's admin of that number, from 1
signature (64, Ed25519 over everything before it)
```

A serial is term × 2⁴⁴ + 2⁴³ + count × 2¹⁶ + 16 random bits, its term being the charter's and its count from 1 to 2²⁷ − 1; `base` is the count of the
newest roster of the first version (below) whose changes it holds, so at most 2²³ − 1, the most a count of the first version can be:
one with more is invalid. Under the same term, one drafted from a roster of this version counts one
more and keeps that one's base; one drafted from a roster of the first version counts 1 and has that one's count as its base; under a new term
it counts 1 and its base is 0; and a merge (below) raises the base to that of what it merges. `basis` is what was in force at that
base: for each member of the roster of the first version whose changes it holds, and each scope where that member had a grant in force
there, the rights of that grant; a member with none there has no entry. Each names a member of the roster, a scope other than 0 and
rights that include Read and no bit beyond Vouch, in ascending order of member and then scope, with no two alike; one with a basis
otherwise is invalid. One drafted from a roster of this version keeps that one's basis, under a new term too; one drafted from a roster
of the first version takes that one's grants in force; and a merge takes the basis of what it merges. An owner whose count would run out begins a new
term, signing the charter afresh; an admin's would fail, which, at one roster a second, takes over four years. Nothing shows which roster
of the first version a signer had seen, so an admin can claim a base it never saw: no roster of the first version of that term counted
no higher is taken or merged after it, as an admin can already spend the count, until an owner begins a new term. Of two valid rosters the higher
serial wins, but as below for the first version: a new charter outranks whatever was signed under an old one, however high it counts, and whichever version either is; and of two rosters drawn up at once, all agree which it is, and the other's
change is to be made again. An admin carries the charter over untouched, and must hold every scope's keys: one who may no longer read a scope is an admin no longer, which only an owner can say. With all but the charter an admin is
trusted: who is who, who may do what, and when that ended.

But no admin can shut an owner out. A roster is invalid unless every owner in its charter is a member, with the charter's signer, and Read and Write in force
in every scope. No two members share a device or a signer. Every grant names a scope of the roster, and no two of a scope's commitments
begin with the same 4 bytes. No key that a secret is shared with, the charter's ephemeral key, the roster's, or a
device, is one of small order (0, 1, −1, p, p + 1 or either point of order 8, whatever its top bit), with which nothing can be wrapped: a roster with
one is invalid. A key that does not match its commitment is as good as none; a device keeps, sealed for itself, the keys it
has learnt, so that nothing garbled later takes them away; and an owner signs although a key was kept from it, declaring that epoch **void** by
closing it no later than the one before (the first, at 0), with 32 zero bytes for its key in `history`. Nothing sealed under a void epoch is acceptable; what honest
members sealed under it they seal again.

Rights are bits: 1 Read, 2 Write, 4 Call, 8 Vouch: to be believed about for whom one writes and calls (§4, §12); a grant with any other is invalid. Every grant includes Read. Scope flag 1 is **signed**; a grant without Write is
invalid in a scope that is not signed. `until` is zero for a grant in force, and otherwise the stamp time at which it ended;
a member has at most one in force per scope. Taking Write away ends the grant and adds another, so that what it allowed stays allowed; and so does taking Vouch away in a signed scope. Anything else is
taken away in place, nothing written hanging on it. `closed`
says when each earlier epoch ended. Both are the signer's own clock as it signs, `max(clock + 1, now)` (§1), never a stamp it has seen
ahead of that: every writer's floor (§1) follows them, so one ahead would move every writer's stamps in the scope with it. No device
appears twice.
`subject` is the consumer's name for whomever the device belongs to, otherwise opaque here: writers MUST produce valid UTF-8 and nodes refuse to sign a roster with anything else, while readers MUST accept legacy non-UTF-8 bytes in already-signed rosters (clients display them with U+FFFD replacement characters). A roster that begins `"zsp-r1"` is of the first version: its serial is term × 2⁴⁴ + count × 2²⁰ + 20 random bits, 2⁴³ being clear in it, as
it is set in one beginning `"zsp-r2"`; it has neither `numbered` nor `held`, its scopes being numbered from never and its grants holding nothing. One that holds
a roster of this version takes none of the first again, whatever its serial, so a charter's signer cannot take the bounds of this version
back by signing in the first. One that holds a roster of the first version takes one of this version under the same term only if its base
is no less than the held one's count: one drafted from an older roster than it holds would undo what was done since, a revocation
included, and is refused quietly, ending no session; under a later term, it takes it as any.

**Merging.** A roster is of a **newer lineage** than the one a node holds when the node may not take it and yet it carries changes the held
one lacks: under the same term, its base is greater (one of the first version, or of this version but lower in serial); or it is of the first
version, under a later term, and the held one is of this version. The two are **apart** when the node holds one of the first version and is
given one of this version under the same term with a lower base, which it may not take: each lacks what the other changed. A node keeps the
newest roster it is given that is of a newer lineage or apart, and so too the one it held when it takes one of a lower base. It passes it on,
once a session: one of a newer lineage to a peer that holds a roster of this version, as it does what it holds of the first version, and one
apart to a peer that holds one of the first version under that term, counted above its base. It lets it go once what it holds is of its lineage
or newer. A node that is an admin under the charter in force after the merge, with every key it needs and, if the merge ends a writer, a full
store, merges at once. It drafts from the one of the two of this version, what it holds or, if they are apart, what it keeps, with the other's
base as the least base and, if the other is of a later term, its charter, owners and admins. It weighs each side against the draft's basis,
what was in force when the two parted, member by member, a member of the basis being the one at its index in both. For each member of the
other, found by device in the draft and not an owner: if the basis has it active and the other leaves it active nowhere, it ends all its
grants; if the basis has it active and the draft leaves it active nowhere, it stays so; otherwise, in each scope of the draft where the basis or
the other gives it rights, its rights become the draft's, less those the other took away since the basis, with those the other gave since:
(draft − (basis − other)) ∪ (other − basis), ending its grant there if that leaves it without Read, or without Write in a scope that is not
signed. A member of the other the draft lacks, active there, joins with the other's grants in force in the draft's scopes. The draft then
takes the other's basis, its grants in force if it is of the first version. It signs and takes what it signed. The merge outranks the rosters
before it in either lineage, and every node holding either takes it. So what either side gave since the two parted stays given, members
included, and what either took away stays taken away, a right with the Read it rests on; a first version that goes on being signed is merged
again each time, against what the last merge took from it, and takes nothing from this version but what it changed. What the merge cannot
carry: a scope only the other has is not added; and a member that joins takes the next index of the draft, so when this version added one
too it has not the index it had in the other, and cells it signed there under its old index are its no longer and are refused. Nor is
anything weighed between two rosters of this version: one drafted from a roster of the first version by a node that has heard of none apart
from it begins a line of its own, and where it outranks one apart by serial, a node holding that one takes it, and what that one changed
since the two parted is lost, as between two rosters of one count of the first version. A roster that begins otherwise is none. A roster is at most 2²² − 64 bytes, held numbers and all. Members are never removed, only their grants
ended, so that a member's index is for ever.

**Bounds.** `numbered` is zero in a scope that is not signed. In a signed one it is the stamp time from which cells there are numbered
(§4): whoever first signs the scope into a roster of this version writes its own clock as it drafts, as for `until`, and it never
changes after. The node of whoever signed the roster of the first version it holds, the charter's admin of its `by`, or, if the space signed
it, the device of the charter's first owner, signs one of this version from it, changing nothing else, once a session of its with a peer is
ready, that is once the two have compared rosters: so its scopes are numbered from then, by its own clock, rather than whenever someone next
governs, and from the newest roster it could hear of. No other node does so unasked, so that admins upgraded together do not each number
the scopes from a time of their own; but any admin's governing, and any merge, signs one of this version too. `held` is empty but in a grant that included Write, has ended, and is of a signed scope; there it is the grant's **bound**, the
numbers of its member's cells in the scope that the signer held when it ended it: runs, each nonzero and greater than the one before, each with
its ranges of k, the first from 1 + skip, each later one from the end of the one before plus 2 + skip, each `count` long, none ending past
2³² − 1. A roster with `held` anywhere else, or with a `numbered` other than zero in a scope that is not signed, is invalid. A signer that
ends a grant there, leaving its member no Write in the scope, fills in its bound from every cell of the member's there that it holds,
stamped from `numbered` to the grant's `until`, whatever grant it was written under; if it holds none, the bound holds nothing. The newest
bound replaces the older: as it fills one in, it takes to nothing the bound of every earlier ended grant of that member's there that
included Write and ended no later, so that a member granted and ended again and again leaves one bound and not a pile of them. The new
one holds what the signer holds then, and no more: a number an older bound held whose cell the signer keeps aside as killed (§4) is spent,
and nothing numbered with it is taken again; a replica that holds its cell lets it go as it takes the roster, looking again at
every cell of the member's in the scope from `numbered`, whatever grant it came under. So a signer takes an older bound to nothing only when
it can say of every number in it that it holds its cell, keeps it aside as killed, or noted it spent as let go: otherwise it lacks a cell that others hold lawfully, which
the new bound would take from every replica, and refuses to sign (*behind*) until it has caught up. A bound is a list of what was held, never a span: no number
between two ranges is in it, so nothing can be fitted into a gap, and its size grows only with the runs and gaps of what its member got
taken while it might write, never with how large its numbers are. A signer writes a new bound in 64 KiB at most: of one that needs more it
keeps the longest ranges that fit, the least runs first among equals, and what that leaves out is refused like anything else beyond a bound,
never taken; should the roster still not fit, every bound it writes anew is cut to a quarter of that, and again, to nothing if need be, so
that ending a grant never fails for the size of what its member wrote. Only a **full** replica, which keeps every cell of the scope it has
had and is not on its way to partial, fills in a bound: a partial one, or one with no store at hand, does not end a writer in a signed scope
at all, as by revoking it or taking its Write, for the bound would leave out what it never held and so drop it everywhere. One that governs
without the cells to hand gives the roster to its own running node, which, holding the same signing key and being full, completes it,
ending the grant again at its own time, and signs it; a node that cannot, being partial or unable to sign again under the charter, takes
nothing, and the governing fails. §4 says what a bound allows.

**Scope keys.** Each scope has a 32-byte sealing key per epoch. For each member in order, for each grant in force in order,
`wraps` holds 48 bytes: ChaCha20-Poly1305 under

```
wrap key = HKDF(salt = SHA-256(ephemeral ‖ device), X25519(ephemeral, device), "zsp-wrap")
nonce    = 0 (4) ‖ scope (8)
```

of the scope's current sealing key. For each scope in order, `history` holds its earlier epochs' keys in order, each
ChaCha20-Poly1305 under derive(current key, "zsp-history") with nonce 0 (4) ‖ epoch − 1 (8). A scope's **list key** is
derive(first epoch's key, "zsp-list").

Ending a grant must raise the scope's epoch, but for one in a signed scope that only loses Write or Vouch. Admitting a device need not.

## 4 Cells

A cell at rest and in transit between devices is **sealed**. Its body is

```
clear prefix ‖ [author varint ‖ [run (8) ‖ k varint]] ‖ key id (4) ‖ ciphertext ‖ tag (16) ‖ [signature (64)]
```

XChaCha20-Poly1305 under one of the scope's keys, the id being the first 4 bytes of its commitment, with nonce = stamp (16) ‖ slot ‖ kind ‖ 0 (6), and associated data =
row ‖ slot ‖ kind ‖ clear prefix. The bracketed parts exist in signed scopes: author is an index into the roster's members,
the number, run and k, is there if the stamp time is no less than the scope's `numbered`, run never zero and k from 1 to 2³² − 1 (a cell
with a number of any other shape is not acceptable), and
the signature, by that member's signer, covers row ‖ slot ‖ kind ‖ stamp ‖ body short of the signature, the number with it. In a signed scope the plaintext is
`as` (bytes, at most 64) ‖ what was written: for whom its author wrote it, if for another than its device belongs to, and otherwise nothing; a seal
whose plaintext does not so begin does not open. Writers MUST produce valid UTF-8 for `as` and nodes refuse to accept or write anything else, while readers MUST accept legacy non-UTF-8 bytes in already-sealed cells (clients display them with U+FFFD replacement characters).

**Whose a cell is**, in a signed scope: that of whom `as` names, if the author's current grant there (`until` zero) includes Vouch and `as` is not empty; otherwise its author's `subject`. Every reader re-checks this against its current roster on read (and renews authors when a roster changes Vouch), so attribution never depends on local arrival order and a member whose Vouch was revoked cannot impersonate another subject by backdating new rows. Nothing is refused over whom `as` names on ingestion, and a keyless relay sees none of it, so all replicas converge to the same cells. In an unsigned scope a cell is nobody's. A host says for whom a local client is as it accepts it, and a node writes nothing there for
anybody else without Vouch: that is *denied*. What is sealed again keeps its `as`.

A replica accepts a cell from a peer only if

- its scope is in the roster, and its key is one of the scope's and not void; and
- in a signed scope, some grant of the author's there includes Write, with `until` zero, or with `until` no less than the cell's stamp
  time and, if the cell is numbered, its number within the grant's bound; and the signature verifies; in an unsigned one, the *sending session* has Write there (a relay one dialled counts as having it), and the key is the
  current one, or the stamp time no greater than its epoch's `closed`; and
- the sealed remainder after the clear prefix (and author and number, if signed) is at least 4 + 16 bytes (plus 64 in a signed scope), and if the cell is a `Bundle` naming *n* stamps, at least 4 + 16 + 25*n* bytes (plus 1 + 64 in a signed scope), enough for *n* piece entries; and
- at a replica that holds keys (any but a keyless relay), the seal opens under a key it holds, and if the cell is a `Bundle`, its opened body contains one well-formed entry `stamp ‖ id ‖ operations` for each stamp named in its clear prefix, in the same strictly ascending order, with no missing, extra, or trailing bytes. Otherwise garbage could win by claiming a late stamp, or an empty or mismatched bundle could erase pieces it does not contain. A keyless relay cannot open the ciphertext: it enforces the stamp-time bound, grants' bounds and forgeries (below), which need no key, signature, minimum sealed length, and (in a signed scope) same-author bundle kills and refusals, so a writer cannot use a forged bundle to erase or refuse another author's pieces or bundles on the relay. Every key-holding replica deterministically refuses a forged bundle on open before applying clear-prefix kills (naming the row in `Ack` so the relay does not re-offer it). A writer can still pad a self-authored forged bundle stamped within its grant to erase or refuse its own pre-revocation pieces on a keyless relay, so replicas syncing only through that relay can still diverge for that author's own pre-revocation pieces, though never for another author's.

A cell was **written** at its stamp time, bundles included: in a signed scope, a bundle's author must hold Write at the bundle's own stamp time (which also bounds every stamp it names, since each is less than its own). Whoever opens a bundle in a signed scope whose author may no longer write there passes over each entry its author had no right to write at
that entry's stamp time.

In a signed scope authority travels with the cell, so anyone may carry it. In an unsigned scope, to hold the key is to be a writer, and
nobody can say who wrote a cell: nothing there is numbered, bounded or void.

**Numbers.** In a signed scope an author numbers what it seals there from `numbered` on, and never uses a number twice there: so a grant's
bound says exactly what its member wrote. A number is a run and k, k counting from 1 in each scope; a node draws its run at random, 64 bits
of the operating system's, each time it starts, again whenever the process it runs in is another than the one that drew it, as a fork
is, and again before k would pass 2³² − 1, and keeps none across starts, so that a crash, a virtual machine's disk snapshot, a backup
restored, a store cloned or a process forked, started however often and at whatever time, numbers afresh. What is resumed from a snapshot
of a running memory, a virtual machine's or a process checkpointed whole, is the same process to itself, and goes on with the run and
counts it had: such a copy, run beside another or beside what it was copied from, is to numbers what a fork that numbered on would be,
and what either then writes in a signed scope may share a number with what the other does: none of it is ever taken beyond its bound, but
once their author is bounded, two of its cells under one number are void both, so what the two wrote under shared numbers is lost. A cell sealed again keeps its number, or, if it had none and now needs one, is given
one. A writer asked to write what it already holds as its own, as a local client's Cells said again, keeps what it holds rather than seal
it anew; one that lost what it had written and writes it again gives it another number, and the two are not twins.

**Forgeries.** In a signed scope, an author whose every grant there with Write has ended is **bounded**. Two cells of a bounded author with
one number, or two numbered bodies under one identity by one bounded author, whatever their numbers, or, in any signed scope, two bodies
under one identity with one author and one number, each acceptable, are proof that their author signed twice: both are **void**, whichever
came first, and are kept and passed on as below, as any void. A void cell is no cell: it is in no print and shown to nobody, it kills nothing, nothing
kills it, and it is not taken in again as a cell; a replica keeps it to pass on, with the cells that share its number, as it would a
change and to whoever asks for its row (§10), so that every replica comes to the same. Two kept for a number, or for an identity, are proof
enough: of more, a replica keeps, for each number and for each identity apart, the two whose keys, then bodies, are least (an identity is
a key and a kind: a `Value` and a `Bundle`, which share a key, are two, neither kin nor twin of the other, each with its own two), and refuses or
lets go any cell beyond those of either, so that every replica keeps the same whatever came first, noting as spent the number of each it lets go; and it looks again at every cell that
one let go clashed with, which comes back, as though it came then, if nothing else is left for it to clash with. A replica keeps aside likewise each acceptable cell of a bounded author that something killed, so that its number stays spent, and so too
each that an ended grant's bound holds, though its author may write again, so that a signer that ends that author once more knows what of the
bound died; it comes back if what killed it, or what it clashed with, goes, and nothing else would refuse it. A replica notes as spent, too, the
number of every numbered cell it kills, or refuses as already overwritten or buried, without keeping it aside, whether or not a bound holds it yet,
since a roster it has not yet heard of may bound that number; it keeps what is spent as ranges of each author's run, merging a number into the
ranges either side, so what it notes grows with the gaps between live cells and not with how often they were overwritten. When an author is no longer bounded, its numbers no
longer clash: what of it is void, but twins by the rules that now hold for it, and not in the place of an acceptable cell it would not kill, is taken in again as though it came then (so a `Value` takes
the place of a `Bundle` of its stamp), two bodies under one identity in the order the replica first had them. Two numbered bodies under one
identity by one author whose numbers are both in its ended grants' bounds, at that stamp time, are twins whether it is bounded or not, and
void wherever both are held, so that lifting a bound parts no replica that met them before from one that meets them after. A void cell that is no longer
acceptable, under a roster that replaced the one that accepted it, is let go, and every cell it clashed with, by number or by
identity, is looked at again as above. In a scope that has a `numbered`, a bounded author's Grave without a number is not acceptable: stamped before
`numbered`, it would still reach its whole row, writing of every time since included.

On adopting a roster, and on starting with one it has not yet held its cells against, a replica looks again at cells later than any epoch or grant
it ends, and, in a signed scope whose `numbered` it sets or where whether an author is bounded changes, at cells from `numbered` on and at
every Grave. In an unsigned scope, one that is no longer acceptable is sealed again, with the same stamp, under the key in force at that stamp's
time, by a replica that can open it, since someone may merely not have heard; in a signed scope, by its author alone, for a void key; or, for a
bundle stamped after its author's Write ended that still contains earlier pieces its author had the right to write, the author drops the bundle
and unpacks those surviving pieces under their own stamps and epochs, but those stamped from `numbered` on, whose numbers the bundle does not
keep; otherwise it is dropped.
A roster that does not extend the one held (a prefix of whose members, grants, keys and times it keeps, the grants with all their rights but Call, and
Vouch where a scope is not signed, each scope's `numbered` once it has one, and each ended grant's bound, but that a bound may go to
nothing where a later ended grant of the same member and scope that included Write and ended no earlier holds one) won over it: then everything held is looked at, and so it is by one that starts with its cells held against a roster it no longer has to compare with. A partial replica that may have written there offers again
all it holds in that scope, for who took it may be gone. Then, whatever the roster changed, each device watches afresh, partial ones under new ids. No device's clock moves for what
has ended: what it writes is stamped from its scope's floor (§1) instead. Where a cell is
held already, another body for the same identity is ignored, but as forgeries are.

So: a revoked device can open nothing sealed afterwards; nobody who has heard accepts what it writes later; and no row made later can be touched by it,
whatever time it pretends and whoever carries it. In a signed scope nothing of it is accepted beyond its bound, by anyone who has heard, keyless
relays included, whatever time it pretends: what it wrote that its revoker had not received is refused too, though written while it might, as on a
device offline then, for nobody can tell that from what it backdates now. Only to rows older than the scope's `numbered`, before which nothing has
a number, can it still put new writing stamped earlier than that, and no Grave: nothing stamped from `numbered` on is in its reach, and every
writer that has the roster setting `numbered` stamps from it on. That is the whole of what it can do in a signed scope; when the roster that
ends it is the first of this version, `numbered` is its `until`, and all it wrote is older, so all of it has that reach, as under the first
version, Graves apart; a scope numbered long before its writers are ended leaves them only what they wrote before. In an unsigned scope there is nothing to bound: to rows older than its revocation
it can still put new writing with an earlier time, deletions included, for no clock here is trusted: it could as well have done so while it might; and
what it gave to someone who had *not* heard stands, since nobody can tell it from anyone else's. In a signed one what is beyond its bound is dropped
when they hear, though not what it had meanwhile killed on every replica there is. Revocation ends access and bounds damage; it does not undo the past. List tags do not change on rotation, so a revoked device can still
recognise them.

A relay sees: scopes, list tags, orders, stamps, sizes. It can order and page; it cannot read, name, move, alter or forge.
Orders are public to it, so derive them from time or rank rather than content.

## 5 Text

A slot holding text is at most one `Value` (a whole text) and `Piece`s and `Bundle`s with later stamps. The text is a function of
that set alone. Elements are UTF-8 bytes; applications edit at character boundaries.

A piece's open body is id (8, random, nonzero) ‖ operations; one shorter than an id, or of id zero, is no piece of the text. A bundle's, after its clear
prefix, is stamp (16) ‖ id (8) ‖ operations (bytes) for each stamp it names, in that order (§4). A `Value` acts as a piece whose id is its salt, or 1 if
that is zero, and whose one operation inserts its body into an empty text.

```
1 Insert   left ref, right ref, bytes       new elements of this piece, numbered on from its last
2 Extend   bytes                            as Insert, with left = this piece's last element, right = as its last insertion's
3 Delete   first ref, count varint          count elements of one piece, consecutive
ref = 0 (the edge) | 1 offset varint (this piece) | 2 piece (8) offset varint
```

`left` and `right` are the neighbours, deleted ones included, at the moment of typing. Every element hangs in a tree whose root is the start
of the document, by what its own operation says and nothing else (Fugue). The first element of an insertion hangs on the left of `right` if `right` is an
element, other than `left`, that hangs beneath `left`, however far down (everything hangs beneath the start); and otherwise on the right of `left`.
Each further element hangs on the right of the one before it. The text is the tree read in order: for each element, what hangs on its left, then itself,
then what hangs on its right; what hangs on one side, each with all beneath it, in order of piece id and then of number. Whatever anyone says of
neighbours, then, the text is a function of the set of pieces alone, and where they were honest the insertion is where it was typed. Operations apply in
order within a piece; one that refers to what is not yet present waits, with the rest of its piece, until it is. Reference offsets and delete counts are at most 2³⁰; a ref naming piece zero, or a Delete whose first ref is the edge, is no operation. What is no operation, or refers to what its own
piece has yet to make, never will be, and nor will the rest of its piece. (Two open pieces may refer to each
other, so pieces are never applied all-or-nothing.)

Nobody need walk the tree: siblings, each with all beneath it, lie one stretch after another, so a place is found by halving; and an ancestor at any
depth is a few steps away by jump pointers (Myers). So here an insertion costs a few logarithms of the text's length, however its writers shaped it.

A long text need not be a great many cells: whoever may write a piece may bundle it, at any time and however often, and nothing about the text is changed by it. (Here a node that has just written a piece, one time in sixteen by its salt, bundles those
that are loose once there are 128, and bundles of about a size once there are 16; in a signed scope its own, and those of one `as`, so that whose they are stands; with a stamp just after the last of them.)

If two stamps claim one piece id — two writers that were once one virtual machine — the lesser keeps it and the other piece's id
becomes its salt.

A piece being written may be streamed (§11) and integrated as it arrives; when its cell arrives, what was already applied is
skipped, provided it is the same bytes.

## 6 Fingerprints

```
print(cell)  = first 16 bytes of SHA-256(row ‖ slot ‖ kind ‖ stamp), as two 64-bit integers
print(row)   = the sum over its cells, each half modulo 2⁶⁴
print(range) = the sum over entries of the index in it
```

An implementation with a counting tree answers any range in logarithmic time, and the same tree finds the *n*th entry before a key.
A void cell (§4) is in no print; and a print is of a cell's identity, not its body, so two bodies under one identity are found by what §10
sends besides.

## 7 Channels

Between devices, and between devices and relays, a pipe is wrapped in `Noise_IK_25519_ChaChaPoly_SHA256` with prologue
"zsp-1" ‖ space. The first message's payload is 8 bytes, zero but over links (§14); the second's is empty. The dialler knows the other's key: from the roster, or from whoever told it of the relay.

Over WebSocket, each binary message is one Noise message: 104 bytes, 48 bytes, then transport messages of at most 65535 bytes, whose
plaintexts concatenate into the pipe. The path is `/` and the space in hex. A message may come in several frames. A text message `ping` is
answered with `pong`, and nothing else is said in text: an idle connection must be heard from, and a browser cannot send a WebSocket's own
ping. TLS, where used, is for traversal. A client need not verify the server's Certificate or CertificateVerify, and zspd's does not: the
other end is authenticated by its Noise key, end to end, so nothing rests on TLS. No credential may be put where TLS alone protects it.
zspd's client speaks TLS 1.3 alone. It offers TLS_CHACHA20_POLY1305_SHA256 and TLS_AES_128_GCM_SHA256, and x25519 and secp256r1
with a share for x25519, and takes one HelloRetryRequest (RFC 8446 §4.1.4). It never resumes, so it offers no psk_key_exchange_modes
and invites no tickets. On what it refuses, it sends the alert RFC 8446 §6 names, in the clear before the ServerHello and sealed under
the keys in use after it, and closes. It answers a server's KeyUpdate. Whatever the suite, it sends one with update_requested before sealing past
2^24 records under one key, under RFC 8446 §5.5's AES-GCM limit, and with its next record once it has opened 2^24 under the server's.

A **local client** speaks to its own device's node in the open, over a pipe the host trusts (loopback, a socket pair, shared memory):
over WebSocket, at path `/`, without Noise. A node must refuse such a request that carries an `Origin` header unless told otherwise.

## 8 Sessions

A session is between **peers** (sealed cells, over a channel) or between a node and a local client (**open** cells, whose bodies are the
clear prefix and then plaintext; the node seals and opens on its client's behalf, and draws no stamps for it).

Each side first sends

```
1 Hello    version = 1 (1) ‖ flags (1: 1 full replica, believed only of a peer, 2 relay: which only confirms what the dialler knows, and without which a relay it dialled is denied; 4, of a local client, that it is told whose cells are; 8 calls; 16 says what it took; 32, of a local client, that it is for its device's local space, and of a node, that it is that space; 64 echoes Marks) ‖ space (32) ‖ roster serial varint ‖ credential bytes
```

A device's **local space** is one of its own, beside the space it is of, whose roster names this device alone and no relay: it is never in a
session but a local client's, and what is in it never leaves the device. A local client asks for it with flag 32 in its first message, which
begins with its Hello, and the node's Hello says 32 when that is what the session is of; a node with none ends it. Over WebSocket, a local
client's Hello must arrive whole in its first message, whether or not it asks for the local space, for that is when the node binds the
session to one space or the other: a node may close the connection otherwise. A client asking for it
reads the node's Hello before it says anything else, and goes no further should it lack 32: a node that predates it would have bound the
client to the space it is of. A node whose 32 is not its local client's ends the session *denied*, and a client whose node's 32 is not
its own goes no further; and any session of a peer, a relay or a call
with a node of a local space is ended *denied*. A relay that bounds what it hands a device by Marks ends with *version* the session of
a device that does not say 64, as a node built before Marks does (§13). A device says 64, and 16, to every peer.

A session between peers with flag 8, a **calls session**, carries Hello, Roster, Call, Flow and Error and nothing else: it is begun over a link a relay
carries (§13), which carries everything else already. Both ends say 8, or the session ends *denied*.

A Hello, credential and all, is at most 8 KiB. The accepting host decides from the credential and the proven key whether to serve the
connection (§16); until it has, later frames wait. Until a session is ready, any frame but Hello, Roster and Error ends it *denied*. Then, between peers, whichever has the higher serial sends its roster (one no older than it said, or the session ends); the other takes
it if it may (§3), and one it may not take, as a roster of the first version from one of this version, or one of this version drafted from
an older one than it holds, it refuses without ending anything, and goes on with its own; it keeps one of a newer lineage (§3). Once the
session is ready, either may also send, once, a roster of a newer lineage than the other may hold, or apart from it: its own of the first
version to a peer whose serial is of this version, or one it keeps (§3); the other takes, keeps or passes over each roster it is sent, as above.
A roster sent with a lower serial than one sent to the sender says that it holds that one, not the other: what was sent is sent again, as the
sender may take it now. Only a roster that verifies says so, and only one of a higher serial than any the sender sent before: a node takes a
roster's header as no word of what its peer holds, and one sent again, or an older one, moves nothing, so that a peer gets back no more than
one roster for each of its own it sends; one that does not verify is the sender's session's fault. Each verifies that the other is a member with a grant in
force, or is a relay it chose to dial. An end that knows no roster yet, a relay or a device that has only joined, can verify nobody, and turns nobody away for that: the session
waits, saying nothing, until a roster comes, from its peer or from anyone, and is verified then:

```
2 Roster   the document                                                       between peers
           clock (8) ‖ n × { scope varint, rights (1, and 128 in a signed scope, 64 if a floor follows), list key (32), [floor (8)] }
                                                                              to a local client: what it may do, and what it needs to;
                                                                              Write and Call only where whom its host says it is for is believed
17 Author  number varint ‖ device (32) ‖ subject bytes                        to a local client that asked: whom a number is for from now on
18 Took    bytes varint                                                         how many more bytes have come, but those of Took
19 Mark    token (8)                                                            from a relay: echo this. To it: this came
20 Part    a piece of a frame                                                   from a relay: a piece of a frame longer than 32 KiB
```

**Took.** A peer that says in its Hello that it says what it took (16) says, with what it next sends once it has taken in what came,
how many more bytes of the session's
stream have come to it, whole frames or not, but those of Took frames, and those of what has come and is not yet taken in that is,
or may yet prove to be, of one. To such a peer, what is made is held to a window: what is made and not yet said to have come is
kept to two and a half times the most delivered lately per millisecond, times the least round trip timed on the session, or 20 ms
if that is less (a peer says what came once it has taken it in, a message at a time, and a round trip shorter than that is none of
the way's: two ends a millisecond apart would take turns, each waiting while the other worked) (64 KiB at least, 64 MiB at most,
256 KiB until timed); a round trip is timed from when the first byte of what the host takes is taken to when it is said
to have come. So whatever lies between, a socket's buffers, a proxy's, a network's, holds no more than that, and what goes first
(a window of limited size newly asked for, and what it is owed, which may go 64 KiB beyond it) is taken within about a round trip
or two, rather than after all that was handed over before it. Cells, whether changes or rows owed or asked for, and Synced, are held
to it; Watch, Unwatch, Recon, Want, Ack and Took are not, nor is Live, and what is held may go past the window by as much Live as was
just sent, by the rest of a commit begun within it, or of the largest of commits sent together (below, *Commits*), and by a row such a commit brings into view. Neither end does this over a link, which carries a session on streams of its own. A window of limited size
is asked for whole, not compared: compared, it would be had only a round trip later for each step of comparing. A peer
may say it took more than it did, so a relay counts as come no more than it has handed its connection; and only a window of its own
(§13) holds what a relay makes, whatever a device says.

**Mark.** A device that says 64 echoes each Mark from a relay, its token unchanged, as soon as it takes it in, ahead of whatever it
has yet to send, between two frames. A Mark to a relay whose token is not of one it sent and has not yet heard back is passed over; one that is not 8 bytes is
*malformed*.

**Part.** A relay that marks hands a frame longer than 32 KiB as Parts of at most 32 KiB, each followed by a Mark; their pieces, joined,
are the frame, its length included. A device joins them and takes in the frame once it is whole, as if it had come so; a Cells frame
so handed is still the one frame its commits go in (*Commits*, below), none of it taken in before all of it. Between the
Parts of one frame only Mark and Error may come; anything else, a Part from any but a relay, or pieces that join to more than one
frame, is *malformed*.

Whose a cell is follows it, to a local client that asked: 0x40 in its tag, and after its body the number (varint) of an Author said before. Number 0 is the client itself, said ahead of all else and again
whenever the roster changes. When the roster changes whose anything is, all that is watched is sent again, under new numbers.

A roster that arrives later is adopted likewise, at any time, from anyone; its signature is its authority. Sessions it no longer allows end, and a
device it no longer allows gives up its keys.

```
7 Cells    sequence varint ‖ cells       applied atomically, in order
8 Ack      sequence varint ‖ rows (16 each)   everything up to here is durable, but that something of these rows was not accepted;
                                              to a local client, sequence varint ‖ sequences (varint each): but these Cells
13 Error   code (1): 1 malformed, 2 denied, 3 version, 4 failed, 5 clock.  The sender closes.
```

**Commits.** What a replica takes in as one, a local client's Cells, a peer's Cells, a bundle it makes of pieces typed (§5), is a
**commit**: it is kept as one record of its store's log, all of it or none (but for cells it already held or refused), and it is at
most 4 MiB less 64 bytes, counted as kept: 9 bytes, and for each cell 48 bytes and its body sealed, which is 20 bytes longer than
the body written, and in a signed scope at most 154 longer. A local client counts what it writes so before it sends it; a node refuses
a local client's Cells that come to more, naming them in the Ack, and a peer's ends the session *malformed*.

Whatever way a commit goes on from there, to a peer or a local client, directly, over a link, or through a relay of any kind, it goes
in one Cells frame. A sender cuts its Cells frames, and stops for a pipe or a window that is full, only between commits; a frame may
carry several, and its size counts as a record would, so that what a receiver keeps of it is never more than a commit may be. So every
replica keeps each commit it is sent as one record, wherever it came from, and passes it on in one frame in turn; and a client is handed
each commit whole, and applies a Cells frame whole before it tells its application anything of it, so that no window of a client is
ever shown part of one, but where the paragraphs below say so. An Author it must say first (above) it says before the frame, not within it.

A sender keeps of each cell only what is newest, so one behind by more than one commit may find that a later commit has overwritten
a cell an earlier one wrote that it would send, or has written in a row the earlier one brings into view. It then sends the earlier
commit in one frame together with the commits after it up to the furthest of these, taking them in order: for each cell it would send
that it no longer holds, the first commit after those taken in so far that wrote a value or a place in that cell's slot with a later
stamp, or a grave in its row, or, for a piece or a bundle (which a bundle may take in), if none did, the last that wrote in its row;
and for each row it brings into view, the last commit that wrote in that row. Each commit so taken in may in the same way take in
more, and its receiver passes from one state the writer held to a later one. A cell sealed again since (§4) is still the commit's that
wrote it, and goes with that commit; sealing it again takes in nothing more. A sender counts each commit, here and when it sends one
alone, at no less than what of it it will send, as it now keeps it, which may be longer than it was written. Only a commit that sealing again has
made longer than a commit may be (on a roster that does not extend the one held, its author's place in it may take a longer number)
can come to more than one frame holds, and it is then cut. Before it sends them it needs room, in the window and in 64 KiB of what the host has yet to take,
for all of them but the largest, which may go past as one commit may; a sender without that room waits for it, and sends no row owed
(below) meanwhile, so that changes still go ahead of rows owed. Should they come to more than one frame holds, or to more than that
room with nothing unsent or in flight, it sends the earlier commit alone instead, whole: what of it it still holds, and each row it
brings into view as it stood after that commit, less what later commits have overwritten, with what the commit wrote in it sent with
the commit and the rest ahead of it, cut as a row owed is. If later commits have since written a place in such a row, the places they
wrote that still stand go with the commit too; but should those places and what of the commit it still holds come to more than one
frame holds, they go ahead of it instead, so that its receiver may hold a later commit's place before the commit. It may send so
each commit it looked through to find this. Until it has sent the later commits, then, its receiver may hold an earlier commit without
what they overwrote, or part of one of them. A node sends each commit it made itself, by its own write or a local client's, in a frame
of its own, with none of another writer's; where a later commit is taken in with it as above, what that takes in goes in that frame too.
Its own cells in a signed scope sent apart from a commit, rows sent whole or answers to a Want, go a row to a frame, with no other
writer's. A frame set aside as early (§1) so holds back only its writer's own commit or row; commits carried from other writers may
share a frame.

What this does not cover is said where it is not so. A row a watch is owed, to bring it level, is sent as it stands, not as committed:
what fills a watch before its Synced, what a restart sends again, and what comparing finds one side lacks (§9, §10), so that a replica
brought level after being away, or at first, may hold some of a commit's rows, or some of one row's cells, before the rest. So may one
that falls further behind than its sender keeps changes for: a sender keeps the cells it has yet to send to a peer or local client
behind it, as many as 32 times its usual record of changes (8192, as this implementation runs), or more while that peer or client
waits for a commit still being taken in, and one further behind is brought level
by comparing, as one away is. A row that comes into a watched range is sent its cells written before the commit that brought it ahead
of that commit's frame (§9). And a sender far enough behind may send a commit alone, as above.

**Durable** is said of what a replica's own store keeps, and a store is one writer's: two processes writing one store at once each
overwrite what the other wrote and acknowledge what is lost. An implementation therefore holds its store against every other process,
and every other part of its own, for as long as it runs a node on it, and one that finds it held refuses it rather than open it. A
lock taken on a file system shared with other machines may not be seen by them, or may be lost while held, so a store is kept on a
disk of the machine's own, and an implementation refuses a store it can tell is not.

What is durable survives a loss of power, as far as the machine can be made to promise it: before an Ack, every file written to is
synced, and on Linux, the BSDs and macOS so is every directory a name was made in or removed from; and every directory made, with each
one above it made with it and the one they were made in, is synced as it is made, before anything is kept in it. A sync is the same whether zspd makes it at once or on the thread it
makes a store's syncs on, and a directory's is made only once the names it keeps were made or removed. What is not yet
acknowledged is kept by nothing before its sync: zspd hands what it writes to a store's log to a thread of its own, which
writes it in the order written, and makes each file of the log ahead of need; the log may go on in one still being made, what is
written to it waiting until it is, and one that thread could not make zspd makes as it needs it. A file of the log with
nothing in it holds nothing of it, and says nothing of where it ends, so one may be made, and kept, before what comes
before it is; nothing is written to it before the log goes on in it, and the first file's contents and name are durable
before anything is written to the second. So a process killed may lose some of what it had written since its last sync, but only
a stretch from the end; a machine that loses power may lose any of it, the disk writing out what it holds in no order;
and neither loses anything that was acknowledged. zspd syncs with
fsync on Linux and the BSDs, which writes through the drive's cache; on macOS with F_FULLFSYNC, for fsync there leaves what it wrote in
the drive's cache, to be lost or written out of order; and on Windows with FlushFileBuffers of each file, which writes out its
data and what the system holds of it, its name among that; a file put in another's place is flushed before it is renamed and again
after, as MoveFileEx's MOVEFILE_WRITE_THROUGH makes a rename durable. A directory made on Windows is a change NTFS writes to its
journal before any change made in it, and a file's flush writes the journal out through that file's own changes, and so through every
change before them: a directory made is kept by the flush of the first file made in it, which comes before anything there is
acknowledged. This rests on how NTFS keeps its journal, which no document promises to applications, as nothing documents what keeps a
rename beyond MOVEFILE_WRITE_THROUGH. A file removed is not kept removed so, for no file's flush need come after its removal in the
journal: the segment a log was cut in may not have changed, or may not be there. So whenever a log's segments were removed, as they are
once a checkpoint no longer needs them or when a log is cut back to its last whole record, and after a store opens, for whatever opened it
before may have removed some, the next sync of the log flushes their directory too, through a handle of its own, which on NTFS keeps the directory as it is ([MS-FSA] 2.1.5.7). FAT and exFAT journal nothing: there a name, made by a rename or otherwise, is kept no surer than the
system's cached copy of its directory is written out, whenever that is, and a store on them may lose a file that was acknowledged.
On macOS
a file system without F_FULLFSYNC (some network and FAT ones) is synced with fsync, and keeps what was acknowledged through a crash of
the system, not a loss of power; and a drive that ignores being told to write out its cache, as some do, loses what it holds, which
nothing can tell. A node in a browser keeps its store in the origin's private file system, synced with
FileSystemSyncAccessHandle.flush(), which the File System standard asks only to pass what was written to the file system, and which no
browser follows with a sync of a directory. Chrome flushes with fdatasync on Linux and Android and FlushFileBuffers on Windows, but on
macOS with F_BARRIERFSYNC, which orders writes and makes none durable, and in an Incognito window keeps the store in memory; Firefox and
Safari flush with fsync, which on macOS stops short of the drive, and Firefox in a private window holds back the end of what was
written, encrypted a block at a time. So an Ack from a browser says, outside a private window, that what it acknowledges survives
the page and a crash of the browser, and does not say that it survives a loss of power, nor in a private window anything more than
that the page has it; and a browser may clear the whole store when short of room, unless the page
was granted `navigator.storage.persist()`.

A peer that is a full replica is sent everything its dialler commits, and everything a partial replica, or one becoming
partial, commits, whoever dialled: what such a one owes is what it has not yet said. Otherwise a session is sent what it watches. A partial replica keeps owing a row
named in an Ack.

A local client keeps every Cells it sent until an Ack covers it, and sends it again, in order, on its next session, should one end first. So one that
ends lets its session go only once all it sent is acknowledged: ended while it has no session, it opens one to finish, and does nothing else on it;
and it says that what it sent will never be durable, rather than nothing, only once that is so, as with no node to open a session with, a node that
refuses it with Error 2 or 3, or a scope it may no longer write in, or its application giving up on it. But Cells it said on a session that ended
before an Ack covered them, the node may have taken and made durable: should it then never send them again, for one of those (but its application
giving up on them, which it says as such), it says they are Uncertain, that they may or may not be durable, never that they will not be. Only an Ack
naming them, or never having said them, makes them plainly never durable. A text it has open is sealed as it ends, whether or not a
session is up. It tells its application that something it wrote is durable only once an Ack covers it.

A right to write is a scope's, and so is its refusal. A node takes none of a local client's Cells with a cell in a scope where the client, or its
device, may not write, or where the device may not vouch for whom the client writes, as when the roster changed as they came: it names the frame
in the Ack, by its sequence, and the session goes on, and so does all the client writes elsewhere. Error 2 is for a client that may do nothing at
all. Not by its rows: a frame taken before the roster changed, under the same Ack, may have written them, and is durable. A local client lets go of
what an Ack names, never to be durable, and the rest of what it covers is durable; and as it hears that it may no longer write in a scope, it lets
go at once of what it has yet to say there, and says none of it. What it said there already it holds until an Ack, which says whether the node
took it before the roster changed: no roster can say so. Whatever it showed of what failed, it shows no more: it takes it back, and has again what
it wrote over, or the row it killed, as the node holds them, as it does for what it says is Uncertain, which the node may or may not hold.

A session's Cells are numbered from 1, each higher than the one before: a Cells numbered otherwise is malformed, so that an Ack, which says all up
to its number, says no less than was taken, and names each it refused once. A local client numbers them once for its life, and says again what was
never acknowledged in order, so that each session's are so. More than 4096 refused before an Ack can say them end the session with Error 4, to be
dialled again: by then the client has heard where it may write. Of a peer's, more than 4096 rows refused before an Ack can name them end
the session *denied*.

The roster a node sends a local client says it may write, or call, in a scope only where whom its host says it is for would be believed: always
where that is its device's own subject; otherwise only where its device's grant there includes Vouch, for a write in a signed scope (in an unsigned
one nobody is told for whom a write is) and for a call in any. What it says is what the node takes: a client told it may not write there writes
nothing there, rather than have it refused. With each scope that has a floor (§1) it says the floor, the stamp time, which the client
stamps and makes rows from as a node does, once it is no more than eleven minutes ahead of the client's own clock.

If an offered cell was refused because something had killed it, the receiver sends back the row as it has it: the sender held something
old and would not otherwise hear.

## 9 Watching

```
3 Watch    id varint ‖ flags (1) ‖ lo key ‖ hi key ‖ limit varint ‖ [count varint ‖ print (16)]
           flags: 1 data, 2 live, 4 back, 8 adopt, 16 known, 32 counts
4 Unwatch  id varint
10 Synced  id varint ‖ flags (1: 1 settled, 2 restart, 4 denied) ‖ lo key ‖ hi key ‖ before varint ‖ after varint
```

A watch subscribes to `lo ≤ key < hi`, within one scope; another with the same id replaces it. With a nonzero limit the owner moves `lo` up
(if *back*) or `hi` down so that at most that many entries lie within. The watcher learns the result, and how many entries of the list lay
before and after it at that moment, from Synced, which follows everything the watch was owed. A page before this one is a watch whose `hi` is this one's `lo`. A local client may have 1024
watches standing, and a peer 16384; one asked for again in place of another with its id is not one more, and one more is malformed. What a node asks its own
peers for on its sessions' behalf, as a relay does of each device's live watches, comes to at most 16384 in all, and at most 4096
for any one peer: beyond that, what a peer watches is not asked for upstream.

With **data**, the owner brings the watcher level and then sends changes as they commit. *known* gives the watcher's own count and
fingerprint of the range: equal, and there is nothing to send; a count of zero, and the owner sends everything; otherwise they reconcile. A
local client may omit it and be sent everything. With *adopt* the watcher is already level, as when it splits one range into two.

A row that comes into a watched range is sent whole. So is one that moves while any watch on it has yet to sync, for it may have
slipped from a part not yet compared to one already passed. Whole is all of a row's cells, not all at once: what was written in it before
the commit that brought it is sent first, as far as there is room and the rest after, and then the rest in that commit's frame (§8,
*Commits*, which says too how a sender far behind may send it), so that the row is shown with all it holds; but a row sent to bring a watch level, as filling it, comes as far as there is
room, and the rest after, so its cells may come in more than one Cells frame, and a watcher may hold a row's place before its values,
as it may of a row written a cell at a time, in commits of its own. What a watch was owed has all come once Synced says so. A row that was nowhere comes into every range at once. A row that leaves is sent the cell that moved it. Cells that arrived ahead of their
row's first place become visible with it, and the row is then sent whole to everyone, its sender included; a partial replica
keeps such a row on record too, where it may offer it, as it does what it wrote, for whoever gave it those cells may no longer hold them
(and so again after a crash, as its log is replayed). Where it may not, in a scope that is not signed and that it may not write (and so, a grant without Write being
invalid there, may no longer read, as where the placement was sent before its grant ended), no peer would take them from it: it lets go of those cells, as though they had never come, but for any the placement came with, which its sender holds, and
wants the row of its sender, a full replica, as holding the rest, so that what of them the sender holds comes again. Replaying its log it
cannot tell which came with the placement: it lets go of them all, and wants the row of the first full replica it reaches.

An owner that cannot keep up may drop what it owes a watch and instead reconcile it afresh; to a local client it says Synced with *restart*, resends
the range, and says Synced again: rows not mentioned between are gone. *settled* says that a full replica has confirmed the range, and that none
has gone since: a partial replica that can reach none says Synced without it, of what it holds, and with it once one has confirmed the range; and when
the last that had goes, it says Synced without it again. A full replica, which may be short of all there is while it is brought level, asks a full
replica it reaches for its local clients' windows of limited size as a partial one does, and is settled, and bounds them, by what that one says; one that
reaches none for the scope is all there is, and says settled at once, and not settled once it asks one, until that one answers. Until one it asked has answered, what it holds may be growing fast, as while it is
brought level, and would carry the window far past its size: so, once per burst of changes, a replica bounds such a window again, as when it was asked
for, if it has come to span more than twice its limit, and says Synced of it. A window is never cut short, by this or by what a full replica says, on
a side its client has gone on from with another of its own that ends, or begins, where it does: what lay between would be in neither; an answer of less
than such a window is not taken for it, and it is asked for again, whole, as a range. A relay hushed is as one gone: what it said of windows stands for
nothing, and what it owed them it never will say. An owner answers a
watch of data limited to at most 1024, newly asked for while fewer than 64 such wait, before whatever else it has yet to send, such as all of a scope to one it is bringing level, and after what is
under way: it is small, and someone is waiting for it; and what it is owed, rows it is found to lack and rows asked for meanwhile, goes before what says it
is level. Before honouring Unwatch, an owner sends what it committed while the watch stood. When a grant
ends, its watches end with Synced *denied*; to a local client, a new Roster comes first.

A **full replica** watches, on each session it dials, every scope it can read, whole. A **partial replica** watches what its local clients watch, and
keeps what it wrote on record until a full replica acknowledges it, offering it again on every session with one. A full replica's acknowledgement is
counted on, and what it acknowledged forgotten: so a store that last served as a full one is a full replica, though asked to be partial, until a full
replica it brought level, in every scope it holds keys for, has said it holds all it was sent, with nothing refused; meanwhile it keeps on record what its
clients write, says in its Hello that it is not a full replica, so that nobody counts on it nor is brought level with it, and watches whole whichever end
dialled; and it is partial from its next start. So a device may be either, from one start to the next, and lose nothing. A peer's
Synced for an interest is believed only from a full replica asked for it, settled or denied, of a range within its scope that meets what was asked; a
whole-scope watch counts as level only when settled; an Ack of more than was sent ends the session
as *malformed*. When all a dialler's whole-scope watches are level, and it has sent all the other
lacked and every change it has taken in since they were asked for (not merely as much as its pipe or window let it), it says so: Synced with id 0, settled, empty keys and zero counts (and so does one becoming partial that watches whole, though dialled). The other heeds it from a full replica that has such a watch here. When the
roster changes, all of these are asked for afresh: either end may have dropped one under a roster the other never heard.

With *counts* the owner says Synced again whenever, after a burst of changes, how much lies before or after differs from what it last said. A
replica that asked relays to its client the bounds and counts a full replica gives it, closing the window to those bounds, for what it holds
beyond them may have gaps. A watch asked without a limit is never narrowed below what was asked; a limited watch accepts a non-relay peer's
narrowing only once confirmed by at least the asked number of local rows, taking a relay's bound over any other peer's and otherwise the widest
confirmed bound as each peer answers (widening again if a later peer confirms a wider span). Beyond-window counts come from a relay when one has
answered, and otherwise only from peers holding *Write* in the scope (combined by maximum, with read-only peers' counts ignored and local rows as a
floor, clamped to zero at the ends of a list). A client whose window so closes on what it showed asks for what lay beyond again.

**Keeping.** A partial replica may let go of what it holds, as though it had never come, but not of what it has yet to see acknowledged, of a row any
watch or question of its own covers, nor of one being typed in; what it lets go of it has again by watching it. Here it keeps, by list, when each
was last watched or written in, and lets go of a list nobody has watched for an age (30 days unless told otherwise); and when it holds more than a
size (256 MiB for the web package, 1 GiB for zspd, unless told otherwise), of lists, those watched least lately first, until it holds three quarters of it,
and of what lies outside watched ranges last of all.

## 10 Reconciling

```
5 Recon    id varint × 2 + (1 if sent by the owner) ‖ lo key ‖ parts
           part = hi key ‖ 0                                   level, or being dealt with
                | hi key ‖ 1 ‖ count varint ‖ print (16)       what I have here comes to this
                | hi key ‖ 2 ‖ count varint ‖ count × { delta key, first half of the row's print (8) }
6 Want     final (1) ‖ n varint ‖ n × { row (16), n varint, n × { kind (1), slot (1), stamp (16) } }
```

The id is the owner's name for the comparison, and the watcher's replies give it again. The owner names each comparison afresh,
not by the watch it compares, so that a reply still on its way to one begun again since, as the watch is asked for again, or to one of a
watch let go of, is known for what it is, and passed over.
Parts are consecutive ranges from `lo`, within one scope; keys in a list ascend strictly within their part; the unmentioned remainder is level. A
reply is kept short, about 128 KiB: what it has no room for it returns as one part of type 1, to be gone into next time. So, too, the rest of what it is asked to
compare while much is already queued for the other side. A watcher answers a comparison of what it did not ask that owner for, as of a
watch let go of, with no parts, and goes into no part that reaches beyond it. The owner begins; the sides alternate; the watcher
always replies; the owner, on a reply with no parts, says Synced. A receiver answers each part of type

- **1** that equals its own with 0; that counts zero with 0, after sending all it has there; otherwise with a list if it has no more
  than 32 entries, the same type 1 if the other has that few, or type 1 for each sixteenth of its own entries;
- **2** with 0, after sending each row the other lacks (if the other would keep it), and wanting each row that differs, and each it lacks
  that it would keep.

Want means: here is what I hold of these rows; send the rest. (A row of very many cells may be given as holding none, as may any while much
is waiting to be sent. A row given twice in one Want is answered once.) If the sender of Want holds what the receiver would accept, the receiver
wants the row in turn, with *final* set, which is not answered so. Wants are sent before the Recon they arise from.

In a signed scope a Want is answered more widely, since prints do not see bodies or void cells. A bounded author's cells (§4) are sent even
where the other holds them, for it may hold another body. Two replicas that each hold another body under one identity, and nothing else
apart, have the same prints and do not compare; those twins meet where both come, as at a replica either is pushed to. A row of which the other holds just what the receiver does is sent whole, and
need not be again on that session until what the receiver holds void, or its roster, or what the other's Want lists of the row, changes. A
row of which the other holds or sends a cell the receiver holds void is sent whole likewise, and again whenever the other's Want lists
another set of that row; for a cell taken in, then killed by what later turned void, is gone, and a second body under its identity may
then stand alone. To a peer, a row sent whole brings whatever is void in it, and the cells sharing their numbers, but not a void cell of
an author not bounded that the row's own cells refuse, which the other refuses too and would answer with its row. What a replica comes to
hold void, and what that voids, it sends as it would a change, with the cells sharing their numbers, and the row whole to whoever sent it; and having voided anything, or let a row go, it
wants again the rows that touched, of every peer, for what was killed by what is now void may be had again. When a roster makes an author
bounded no longer, each session compares again what it had compared, for what was refused may now be taken.

## 11 Live

```
9 Live     row (16) ‖ slot (1) ‖ piece id (8) ‖ offset varint ‖ stamp (16) ‖ body
```

Operations of a piece still being written, from a byte offset in its operation stream, always whole. They are hints: never
stored, never acknowledged, droppable at any point. A gap is ignored; the piece itself will follow. Between peers the body is
[author varint] ‖ key id ‖ ciphertext ‖ tag ‖ [signature], the brackets in signed scopes, sealed as in §4 under a fresh stamp with kind 0x40 and associated
data *a* = row ‖ slot ‖ piece ‖ offset (8); the signature covers *a* ‖ 0x40 ‖ stamp ‖ the body short of it. Outgoing frames are stamped from the sender's own wall clock, never from cells it has received. Only the current key is accepted, only an author whose right to write is in force (in an unsigned scope, a sending session that may write there), and freshness is judged against the receiver's own wall clock: no stamp more than fifteen minutes ahead of it, nor sixteen behind. `offset` is at most 2²⁰ − 192. From a local client the stamp is zero, and the body at most 2¹⁶ − 128 bytes; between peers it is at most 2¹⁶.

Live frames go only to watches with **live** that cover the row. A node forwards its clients' live watches to its peers, and a relay
forwards each device's to the others, so a frame nobody will see is never sent: each only to a peer that may read its scope, and
its Unwatch only where its Watch went; and a watch asked for again just as it stands is not forwarded again. A node does not forward between peers unless it is a relay. A
writer seals a piece within about a second of beginning it, or once it is 4 KiB; a reader drops live text unconfirmed for ten. Since frames from the middle of a
piece are of no use to a reader that missed its start, a node that is not a relay keeps each open piece it sees from its start,
as far as it goes on unbroken: its own clients' typing, and, piece by piece whatever road it came by, what peers send it. It
forgets one when the piece is sealed, alone or bundled, a value is written over its slot, its row is deleted, or ten seconds pass without more (none
longer than 16 KiB, and at most 64 pieces, the one typed in least lately going first). A session is sent what it watches of them, or what is in a row its client is shown, whole
from offset 0: once it has been sent the rows it was owed, as when a new live watch, a client's answer, a row it did not hold, or
a row moved to where it watches brings it the row; and once its pipe has room, as after a frame it was due was dropped for want of it. Its own clients' typing
goes to peers under a fresh stamp; what peers sent goes only to its own clients. So whoever begins to look, or whose watch is
slow to arrive, or whose pipe was full, sees the rest as it is typed.

## 12 Calls

```
14 Serve   scope varint ‖ 1 or 0 ‖ method bytes                             a local client offers a method, or ceases to
15 Call    id varint ‖ device (32) ‖ scope varint ‖ method bytes ‖ for whom bytes ‖ [urgency (1)] ‖ first message
                                                                            urgency from a local client only, 0 to 7
16 Flow    id varint × 2 + (1 if sent by the callee) ‖ kind (1) ‖ payload
           0 Data (message) · 1 End · 2 Fault (code (1)) · 3 Cancel · 4 Credit (varint bytes)
12 Presence   to a local client: n × { device (32), subject bytes }, this device first, then all it can reach
```

A call is a stream of messages each way. `device` is the callee's on the way out and the caller's on arrival. For whom is valid UTF-8, at most 64 bytes: what a client says of that is disregarded, and its node says whom its host accepted it for, or nothing; the
last node tells its own client the same if the calling device has Vouch in that scope and names someone, and otherwise the device's `subject` (which in a legacy roster may carry non-UTF-8 bytes, shown by clients with U+FFFD). Who may not vouch may not call for another: *denied*. Ids belong to whoever sent
Call on that session; one used again before its call is over is the sender's session's fault. A call ends when both sides have sent End, or on Fault or Cancel. Each side may have 256 KiB of messages outstanding beyond what the
other has credited, and may be credited ahead of what it has sent up to 4 MiB, a node passing on of a credit what it comes to within that; the first message counts. A Flow
whose payload is not what its kind says, as a credit that is not one varint, or a fault that is not one byte, is the sender's session's fault, and so is a scope beyond 2^32 − 1 in Serve or Call; a one-byte fault whose code is not one of those below is taken and passed on as *lost*, and a node's own end sends Cancel rather than fault 0 and *lost* for any other fault not of one code below. A Flow other than Data of more than 1024 bytes is the sender's session's fault too, and one of another kind is passed over. What says nothing is not passed on: a message of no bytes, an End again or one with more, a credit that comes to nothing. A node passes on at most 1024 calls begun by way of one session at once, and 4096 in all, refusing more *busy*, and refuses one *busy* too when what waits to be sent on the session it would go by is already 4 MiB, so that calls begun and cancelled again and again grow nothing without bound. One message is at most 256 KiB, and a method's name is valid UTF-8, from 1 to 255 bytes (§15 has the use of none): a Call whose first message or name is longer faults *overrun*.
What answers a call at a device is the device's affair: a local client that serves the method, or the host itself in its stead; to the caller
they are alike. (Here a local client serves at most 256 methods at once, and whether it may answer is asked as a call comes: of those that serve
a method, one that may not call in the scope is passed over.) A node takes a client's Serve in order with the client's other frames: what the
client writes or asks after it, the node has after the offer, so a device that calls once it has seen what was written after finds the method
served. A call that nothing orders after the offer, from another device, may come first, and fault *unserved*.

What a node committed before a call it sends on its way before it, and so does a relay: whoever is called has what the call is about, unless so much was committed at once that one of them has to
compare afresh (§9). Both devices need the Call right in the scope, and both check. A call takes a direct session with the device if there is one, one that
replicates before a calls session, else a calls session over a link through a relay both are present at (§13), begun for it. It
stays on the session it began on: if that fails the call faults *lost*, and may or may not have happened. Faults: 1 denied, 2 unreachable, 3 unserved,
4 lost, 5 overrun, 6 busy.

**Lanes.** Over a link (§14) each call has a stream of its own, its **lane**, where one may be opened (at most 1024 at once, and as the
peer's Limit allows; else the call goes on stream 0), opened by whoever sends Call on it, which carries that call's Call and Flow
frames and nothing else, each way. A lane's first bytes each way say how many bytes of the session's own stream (stream 0) its sender had produced
before them, so that what was committed before a call is still had before it. Frames on a lane are taken only once the session is ready. Nor is
anything of a call said, on a lane or on stream 0, before the session is ready at the end that says it, as with anything but Hello and Roster: calls
begun on a session not yet ready, as on one a host has only just begun for them, wait there, and a lane's first bytes then count all the session
said by then, its Roster among it, so that the other end is ready to take them as they come. A lane is
finished by each side once its call is over for it; one given up (Reset) loses its call. Lanes are opened with an urgency, 0 most urgent to 7 least:
what a local client said in its Call, or a host for a call of its own, and 4 for the nodes' own (§15). The link serves the most urgent first (§14):
what someone types into wants 1, a bulk copy 6, and what may be either 3, where what has lately said little goes first. An urgency above 7
in a client's Call is malformed; in a stream's header it is taken as 7.
No urgency holds the session's own stream back past its share (§14).

**Building on calls.** Whatever a device offers others beyond the store (files, commands, terminals, its ports) is a method, each use of it a
call. Whoever answers reads only as much as it has credit to send, and credits only what it has written on, to a socket, a process or a disk:
so a slow end slows the other, and nothing piles up between them. End is a half-close; Fault or Cancel, a reset. The roster says only who may
call in a scope: what each caller may then do, by its device and for whom it calls, is the service's to say, and to refuse with *denied*.

## 13 Relays

A relay is a full replica without keys. It verifies rosters, enforces rights and bounds, finds forgeries (§4: none of it needs a key),
merges, pages, reconciles and forwards; it serves each space separately. Which peer
is a relay is never the peer's to say: it is one whose key was dialled as a relay's. A relay's key names one store: a device reaching it two ways
at once sends nothing it was sent by one back by the other, so two relays under one key with stores of their own (a space moving from one
deployment to another, or staging and production sharing a secret) would hear of each other's changes through such a device only when it next
compares with them. A space that moves to another relay takes a new key for it, or stops the old one first. A relay may send a device's live
text back to its other session, as one twin of a key may be another; the device takes it as live text that came by two roads. A relay should keep nothing for a space until someone its host accepts has something to store, and let go of whatever it made for a
space nobody gave anything.
Where it keeps what it holds is its own: no peer can tell, provided that what it has acknowledged survives it, and that it answers as a full
replica would, if later. (relay/src keeps each space in object storage, with its log's tail, its roster and a cache in its Durable
Object's own SQLite; relay/rivet keeps each space whole in its actor's SQLite.)

```
12 Presence   n × device (32)                    from a relay: who else is here
11 Signal     device (32) ‖ kind (1) ‖ blob      to a relay: to whom. From it: from whom
```

| kind | blob |
|---|---|
| 0 | stamp (16) ‖ XChaCha20-Poly1305 under derive(X25519 of the two devices, "zsp-signal"), nonce stamp ‖ 0 ‖ 0x41 ‖ 0 (6), associated data from ‖ to |
| 7 | a link's packet (§14), as over UDP |

Others are passed over, as is a signal of any kind from a device that is not a member, or that comes other than through a relay the receiver
dialled. And a signal passes only between members who share a scope in which both hold what its kind needs: for kind 7, whose links carry
calls, Call of both in one scope; for kind 0, which asks for a direct link, any right of both in one scope. A relay passes on no other, nor any
kind it does not know, and a device takes no other, whichever relay passed it on. Devices with no direct link reach each other by a **link through a relay**: the same link as over UDP, its packets in signals
of kind 7. Whoever has a call to make and no session for it dials; the other
answers. Over it runs a calls session (§8). Its packets are at most 8192 bytes; it needs no probing of its path's size, and no NAT keeps it. A
packet that comes newest yet by another relay both are present at moves the link there, and an end whose relay has gone, or whose peer has gone
from it, sends by another: a link outlives a relay, and its calls with it. A link with no call under way, on which nothing has been sent
or heard for 30 seconds, is closed.

A relay keeps nothing for a signal and may drop any, as a router does a packet; it must drop them rather than hold more than 256 KiB for a
device, beyond which they would only wait. What it holds is what its connection to the device would not yet take, so packets that came
together, as a window's worth does, are not dropped for that alone. A link sends them again and slows, and candidates are swapped again.
Nothing else that it carries may it drop.

A relay whose connection to a device says nothing of what is yet to be delivered (relay/src's WebSocket: a Worker's says nothing of
what it buffers; relay/rivet's, which the engine carries) cannot take a device's word for what came: Took is a count anyone can
claim. So it says where it is in the session's stream by Marks: once 32 KiB or more have been made since its last Mark, and after
each Part, it makes a Mark with a token drawn at random. A Mark echoed proves that all before it was taken in, for only what came
holds the token; its echo stands for every Mark before it too. A frame longer than 32 KiB it hands as Parts (§8), so no frame is
handed past what is allowed: a roster, at most 4 MiB, is made into Parts as it is handed, from the one copy the relay keeps for all
its sessions, and a newer roster takes the place of one not yet begun.

The relay hands its connection no more than its **allowance** beyond the end of the last Mark echoed; the rest waits in the session,
where the 256 KiB for signals, and what holds Live and calls, see it. An allowance begins at 64 KiB and doubles, to at most 8 MiB,
when a whole allowance is echoed within two round trips of the last time it was (the round trip being the least timed from a Mark
handed to its echo), so a device far off is soon sent what the way carries; it halves, to no less than 64 KiB, when the oldest Mark
not echoed is later than four round trips, or a second if that is more, and is 64 KiB again after two seconds with nothing echoed. A session whose
oldest Mark handed has gone 20 seconds without its echo is ended, which lets go of what the platform buffers for it. A device echoes
a Mark, and says Took to a relay that has its Roster, ahead of what it has yet to send, between two frames and after its Roster, so
an echo never waits behind what the device uploads. What a session costs the relay is what it is handed and has waiting, what it
holds of frames the device has sent and it has yet to act on, begun or whole, the Cells it has set aside as early (§1), and its share
of each roster it keeps a copy of, the copy's size over the sessions keeping it. What a session is allowed or costs beyond 96 KiB is drawn from a **budget** the relay keeps
for all its sessions, 16 MiB unless HAND_BUDGET says otherwise: an allowance grows only by what is left of it, and by no more than
leaves the sessions of one device drawing a quarter of it, for a device chooses how late it echoes and so how long a round trip it is
timed at. The relay looks after each message it takes in and each it hands; while the sessions draw more than the budget, the one that would take longest to give back what it costs is ended without a
word: its cost over what it has echoed per second, counted from when it last had nothing handed and not echoed, or over the last one
to two seconds of echoes if it has been busy longer, and no less than how late its oldest Mark not echoed is. One with nothing handed
and not echoed is counted as echoing 64 KiB in 100 ms; one that has echoed nothing since, at that and how late its oldest Mark is. So a
device that has stopped reading, reads slowly or echoes late goes before one that echoes what it is handed, whatever it has waiting.
What a session ended so held of frames begun is let go of at once, and it is no longer counted while it closes.
A session is ended too once, between one message the relay takes in and the next, more than 2 MiB beyond its allowance waits for it,
one frame waiting as Parts not counted. A session ended with an Error is handed the Error ahead of what of it waits, between two
frames, so that one ended midway through a roster hears why.
The relay's window for the device's cells is its allowance and 64 KiB at most, whatever the device's Took.

It ends with *version* the session of a device whose Hello does not say 64. A node built before Marks, as zspd and the web node of
v0.1.0 were (their Hello says 16, not 64), is thus turned away by such a relay, and tries again later, as after *denied*, saying in
its log that the session ended for its version; a node since warns of it once. Nothing else is changed: local clients, sessions
direct between devices and calls sessions have no Marks, and the version stays 1, for a new one would end them too. A relay keeps
at most four sessions of one device at once, ending the oldest *denied* for a fifth. Presence is a state, not a log: to a device for
which more than 16 KiB waits, the relay sends it once less does, as it then is.

So whatever its members say, a relay holds for all a space's sessions at most its budget and 96 KiB a session (64 KiB handed,
32 KiB waiting), what it holds of frames begun counted in that, with what any one message it takes in adds and one long frame a
session waiting as Parts: 16 MiB + 96 KiB ×
sessions, 40 MiB for the 256 connections it keeps at most a space. Beside it is its record of changes, which grows while a session is
behind it (§8, *Commits*), as a device that does not read is until it is let go of: at most 8192 changes of 136 bytes, about 1 MiB, but
for those of one commit still being taken in. That holds for each Durable Object, whose isolate other
spaces' Durable Objects may share, and for each relay/rivet actor. relay/rivet's front, the only part that sees a device's TCP
connection, keeps reading from the engine for each and lets a device go once more waits there for it than the greatest allowance
and 192 KiB (8.19 MiB); while what it holds for the devices of one space passes 64 MiB, it lets go of that space's device for which
it holds most, so long as that is more than the least allowance and 64 KiB (128 KiB), until it holds no more. Each space is held to
its own 64 MiB, one actor's 40 MiB with room, so devices reading what their actor hands are never let go of for their space's budget,
whatever the devices of other spaces hold, and a device holding no more than 128 KiB never is. Spaces cost nothing to make, so the
front also counts the memory each connection keeps, the room of its queue, the 64 KiB piece it is sending if any, and 68 KiB and three
of the machine's pages more (80 KiB with Linux's 4 KiB pages, 116 KiB with macOS's 16 KiB), and holds it for all connections to a quarter of the memory it may use: the least of its cgroup's limit, v1 or v2, up the tree from
its own, and the machine's, or 256 MiB if it cannot tell. A connection waits for bytes with no buffer of its own, reads them into its
queue's room, takes a piece only to send it and a 16 KiB buffer only to pass on what the device sends, and lets go of its handshake's
memory once done with and of its queue's room and its piece a second after it has nothing left to send, so a device read message
by message does not take and free them for each. An idle one keeps under what is counted for it less 16 KiB (24 to 48 KiB measured
on Linux and 52 KiB on macOS through the whole front; the test that measures it holds it to that), so what is counted holds it and
that buffer. The front takes no more
connections than that many fit: all 4096 (FRONT_MOST) in a 2 GiB container, whose cap is 512 MiB, and 3276 in the 256 MiB it caps
itself to when it cannot tell (with 16 KiB pages, 4519 and 2259). One address may hold a 32nd of them and one IPv6 /48 a quarter (128 and 1024 of 4096, 102 and 819
of 3276, unless FRONT_PER_CLIENT sets the first), so no one network can take the rest. Past the cap it lets go of a device that holds over 128 KiB, or that holds anything
and has taken nothing for three seconds, longer than the four round trips and a second after which a device is late to zsp, so a
device that pauses is not taken for one that has stopped. Of those it lets go of the one that would take longest to read what it
holds, at the rate it has read over about ten seconds and never less than how late it is, until it holds no more: a device that
reads in bursts is weighed by what it reads over seconds, not by its last burst, and keeps its rate while it has nothing to read. A
client, an IPv4 address or an IPv6 /48, whose connections holding over 128 KiB hold more each, on average, than all such connections
do has that time weighed up by as much, to at most twice, so devices that each hold much gain nothing by spreading over addresses,
many devices that read behind one address count against it no more than one, connections idle or holding little weigh nothing either
way, and no weight can more than double a device's time. It looks while one it may let go of holds over 128 KiB, lets go of one each time it looks, and while only devices holding
less are left looks again no sooner than a device among them could have been silent three seconds and at most ten times a second. A
connection it may not let go of holds no more than 128 KiB and reads, in at most 384 KiB of room, so the cap is passed only by such
connections, by at most 448 KiB each with the piece it is sending, and by what reads under way add before it lets go, and the
connections it has let go of until their tasks end. It leaves the kernel to size the socket's buffers, and shuts a socket's sending side alone
where shutting both fails, as macOS's does once the other side has shut its own, so that side still learns it is done. So neither the engine nor the
actor's envoy queues for a device that does not read, and the front holds at most 8.19 MiB a device and 64 MiB a space. Some 15 MiB synced through a relay on one busy machine, 100 ms from the device, at 3.3 to 10.2 MiB/s
by a Durable Object and 4.0 to 10.8 by an actor, against 0.5 to 0.6 and 0.4 to 0.6 with the allowance held to 64 KiB; 300 ms away, at 2.8 to 3.1
and 2.9 against 0.2; and with no delay added, at 6.1 to 6.4 and 3.9 to 5.2, what the machine allowed.

While every other device present at a relay is a full replica with a settled direct session, a device may end its watches there (it goes on sending), and must
watch afresh when that ceases to be so. Meanwhile it hears only what those replicas send it directly: what one of them gives the relay alone, such as
one body of twins (§4) to each of two relays, it meets only once it watches there afresh, or compares with a replica that has it.

## 14 Links

A link is ordered byte streams and datagrams (live frames) over UDP, or byte streams alone through a relay (§13). First byte: 0x40 punch (ignored), 0x41 first (sender's id (4, little-endian) ‖ Noise 1),
0x42 second (sender's id ‖ receiver's id ‖ Noise 2), 0x43 data (receiver's id ‖ counter (8, little-endian) ‖ ciphertext, the 13 bytes before it being
associated data), 0x44 beacon. Anything lower is STUN (below). The source of a genuine data packet newer than any before it is thenceforth the
peer's address; a packet seen before, or too old to tell, is dropped. A live link gives way to a new knock only when that proves itself with data.
The payload of Noise 1 is a stamp time drawn by the dialler, and a knock no later than the last from that device is ignored: anyone may have kept an old one.

Data frames:

```
0 Pad       to the end
1 Ping
2 Ack       largest varint ‖ delay varint (µs since the largest came) ‖ run varint ‖ n × { gap varint ‖ run varint } ‖ 0
3 Stream    id varint ‖ offset varint ‖ bytes
4 Datagram  bytes
5 Close
6 Fin       id varint ‖ offset varint ‖ bytes                   as Stream, and its last bytes
7 Reset     id varint ‖ final size varint                       its sender gives it up
8 Stop      id varint                                           its receiver wants no more of it: the sender resets it
9 Window    id varint ‖ highest offset permitted varint
10 Limit    highest sum of offsets permitted varint ‖ streams the peer may have opened varint
13 Path_Check   nonce (8)                                       random: is the peer where this went?
14 Path_Answer  nonce (8)                                       a Path_Check's nonce, said back at once; not acknowledgement-eliciting
```

Runs count downward from the largest. Loss recovery is RFC 9002's, less the delay a peer says it held an acknowledgement for, up to 25 ms; congestion
control is the sender's affair. A packet that is not wholly understood, or that there is no room for, goes unacknowledged. A link with nothing in
flight sends nothing, but to learn its path's size: packets are at most 1200 bytes until a Ping padded to 1452, sent at most three times, once
something has been acknowledged and while nothing is in flight, is acknowledged, and at most 1452 from then on. Frames 11 and 12 are reserved. A sender gives a link up when what it has in flight goes unacknowledged through six probes and its give-up time: 10 seconds,
which a busy machine, or a relay's, may be silent for without being gone, or on a path whose round trip is longer than 2 seconds that round trip and
8 seconds, and never more than 14 seconds; on a path never yet measured, 14 seconds. It is timed from when the peer was last heard (or what is in
flight was sent, if nothing was in flight before it). The peer is heard only by an acknowledgement of a packet sent since it was last heard, whether
that packet is in flight or was given up for lost: that alone ends a silence and restarts the timeout. An acknowledgement of older packets settles
them and measures the round trip but says nothing of the peer now, as it may have been held up on the way; so someone on the path who holds
acknowledgements back gains at most one more 14 seconds. So what can answer in time is what is sent in the give-up time less the round trip after
the peer was heard. While nothing is heard, the first probe waits the path's probe timeout, as long as what is left of that room still holds 15
more 0.25 seconds apart, and else goes as late as leaves them room; each of the 15 waits the probe timeout, doubled for each probe before it,
but no longer than their spread through what is left (never closer than 0.25 seconds, nor further than 2), and after them they go at most
2 seconds apart. So a path that loses nothing is asked after only once an answer is due, where its round trip
leaves room (up to some 4 seconds), and a path of round trip R that loses p of what goes each way is given up on, alive, only if all of some 16 round
trips fail, (1 − (1 − p)²)^16 of its silences: at R = 9 s and p = 20%, some 10^-7; and a path whose round trip is 14 seconds or more is never kept.
A handshake of which one message was sent, and said when, measures the round trip before anything else does: the dialler's by the second message,
the other's by the first data after its own; one answered 14 seconds or more after measures nothing. A dialler knocks again every 0.2 seconds (0.5
through a relay), so this measures mostly fast paths, and a slower one is measured by its first acknowledgement. A timeout gives the oldest packet up for
lost only once it has waited the path's own probe timeout, doubled for each given up since the peer was last heard: until then a probe only asks
after it. An acknowledgement measures the round trip by its largest, once, if that was in flight or among the last eight given up for lost. When the peer is heard and nothing is in
flight but Pings, they are waited for no more, so an idle link falls quiet however slow its path.

**Where a link's packets go.** A link opens at the address its handshake was answered from, proven only if that is the one address this side sent
its own handshake to, as a dialler knocking at a single address: a handshake sent to several (each candidate, or a knock answered by another door)
proves none of them, whichever answered, and a knock's source, which anyone on the path may rewrite, proves nothing; nor does where another handshake
went. Its peer may later be heard from elsewhere (a NAT on the way mapping it anew), and so may anyone on the path make it seem, by rewriting where a
genuine packet came from. So a sender goes on to an address not proven, as a link opened unproven, only once it is proven: once a check sent there,
a packet of a Path_Check alone with 8 bytes drawn at random, is said back in a Path_Answer that comes from there. An acknowledgement proves nothing
of where: a peer may say it had any packet, and packet numbers are sequential, so one sent to someone else is known in advance. Until then it sends
there, first, the check, and in all no more than three times what came from there, dropping the rest as lost on the way. It goes back to an address proven before at once when heard from there, or once when a check goes
unanswered for the path's probe timeout or a second, whichever is longer; heard from the new address again, it checks again, waiting twice as long
each time, up to 14 seconds, and the last check sent, answered however late, proves where it went. So rewriting where packets come from sends a third party at most three times what
was rewritten, a link opening included.

Streams are numbered: 0 is open from the start, and the dialler opens 2, 4, 6 … and the other 1, 3, 5 …, each the next of its own, implicitly by its
first frame. Each other stream's first bytes, each way, are a header: urgency (1) ‖ after varint: it is delivered no earlier than `after` bytes of
stream 0 have been, from the same sender. Offsets count the header. Only the opener's urgency stands; one above 7 is taken as 7. A stream is over for its sender once all it sent,
its Fin included, is acknowledged, or its Reset is, and for
its receiver once all before its end is delivered or a Reset came; when both, it is let go of, and frames for it later are acknowledged and passed over.
A peer may have opened 256 streams at first, and as many more as are let go of, by Limit.

Flow control is per stream and for the link: what a stream may send beyond what its receiver has delivered of it, at first 256 KiB, and what all
of them may together, at first 1 MiB, the highest offset ever sent of each counted, a Reset's final size included. A receiver raises each when half
of it is used and may double it, to 16 MiB and 32 MiB, while raising it again within two round trips. A receiver raises the link's window only as it
delivers, and delivers nothing of a stream until stream 0 has reached its `after`; so a sender keeps for stream 0, of the link's window, whatever is
more urgent, what stream 0 has yet to send of the most that a stream whose bytes the receiver may still hold says it comes after. It may hold them
from the stream's first byte sent until its Reset is acknowledged, whether or not the stream has since been let go of both ways, for a Fin
acknowledged says nothing of their having been delivered; and a stream's own `after` counts so as it sends its first byte. A stream sends nothing,
its header neither, until stream 0 has been written as far as its `after`, so that what is kept is only what stream 0 has to send anyway. Beyond
that, 64 KiB is kept from streams of urgency above 3, for those of 3 or below. Else a window taken whole by what waits for stream 0 would never be
raised again. A sender should serve streams most urgent first, and within an urgency give a turn of a packet to each, first to those that
had lately nothing to send. But stream 0 is the session's own (sync, roster, acknowledgements of cells), and no urgency said of
another stream may hold it back, for a session's liveness cannot hang on its applications behaving: while it has something
it may send, a sender gives it, of each round trip's sending (a congestion window), one packet or an eighth of the stream data
sent, whichever is more, however urgent the rest, counting every byte however few are sent at a time. It goes first in a
packet, with all it then may send, what it lost first, once it is owed a packet, or at the head of a burst (the first packet
after one comes in) once it owes nothing, what it then takes beyond its due owed back from what follows; and a packet of its
found lost has it go first in the next: so that a path that drops what comes last of each burst, as a short queue does,
cannot keep taking its turn. What it is owed, or owes, is kept while it has anything unacknowledged, whatever holds it back
meanwhile, its window, the link's, or a loss, and is never more than a packet either way; once all it sent is acknowledged,
it is nothing. Its turn leaves room, a quarter of the packet at most, for what streams of urgency 3 or below that had lately
nothing to send have now, so that keystrokes wait behind no turn. Nor is it kept from that share by what the sender will hold: of that, stream 0 may
always have an eighth, and 16 KiB at the least, whatever was handed the rest first.
The other streams keep strict priority among themselves. Out-of-order data, held, is bounded by these windows.

The device with the lesser key dials. Devices that share a relay swap candidate addresses, 18 bytes each (IPv6 or mapped IPv4, then port, big-endian), in signals of kind 0, and
both send to all of the other's at once. A device sends nothing to, and answers nothing from, an address that is not one peer's: port 0, 0/8, 224/4 and
above, IPv6's groups (ff00::/8), its link- and site-local addresses (fe80::/10, fec0::/10), whose link or site 18 bytes cannot name, and ::/96 but ::1; and
its link socket may not broadcast, so that no address a member names, as its network's own broadcast address, reaches everyone on it. Of its own IPv6
addresses a device sends as candidates none whose interface identifier is made from a network card's hardware address (modified EUI-64:
ff:fe as the address's bytes 11 and 12, counting from 0, whatever its universal/local bit says, or a card's own 8 bytes, its universal/local bit turned
or not), nor any its system says is deprecated, tentative (or optimistic) or duplicate, nor any its system says nothing of; and of a
/64 that has a temporary address (RFC 4941) it may send, it sends only those, else its stable ones (as RFC 7217's). And it sends by IPv6 only from
those, each by a socket bound to it, never by one bound to every address (::), whose source its system would pick, and could pick a
hardware address (by interface, before temporary ones), or to ::1 by one bound to ::1; nor from one it has stopped telling of, while
the system still has it, but to answer what came to it there, or where none it tells of is bound. It reads its addresses afresh before it tells them, or knocks, and as
its system says they changed, where its system says so. So one with only hardware addresses sends no IPv6 candidates and nothing by
IPv6 but to itself, and reaches others by IPv4 or through a relay. A relay, which tells of no address of its own, is held to none of
this. On a local network a
device broadcasts by a socket of its own instead, at start and a few times soon after, to UDP port 9083, and a device that hears it and should be dialled
answers with the same at the link port the beacon names, at the address it came from: 0x44 ‖ salt (8) ‖
XChaCha20-Poly1305 under derive(space, "zsp-beacon"), nonce 0 (8) ‖ salt ‖ 0 ‖ 0x42 ‖ 0 (6), of device (32) ‖ link port (2, big-endian), no associated data. A beacon is bound to no time, so anyone may say an old one
again: a device that hears one from a device it has a link to asks after the link, and only if nothing comes back on it for a
few seconds (3, here) does it act as though it had no link, the dialler knocking where the beacon says and the other answering it in kind;
the new link takes the old one's place only once it is proven. So a device that starts again is found again soon, and a beacon said again moves nothing.

Devices and relays answer a STUN Binding request (RFC 8489) on their link port with the address it came from, as XOR-MAPPED-ADDRESS,
and only one at least as large as the answer (32 bytes to an IPv4 sender, 44 to an IPv6 one), so that nobody can have more sent in
another's name than they sent. Each sender, an IPv4 address or an IPv6 /64, is answered at most 32 times at once and then 32 times
a second, by a table of fixed size: a sender's place in it is chosen by a hash keyed with a secret of the answerer's, so that asking
from more addresses grows nothing and nobody can choose senders that share another's place, and senders share one only where every
place their hash may have is held by another answered within the last second. A device's own request is 44 bytes: the header,
and a SOFTWARE attribute (0x8022) of 20 spaces, which every server must let pass.

A link over UDP to an address that is not private, link-local or loopback, as one a NAT may be in front of, is closed after 25 seconds with
nothing sent or heard on it, before a NAT forgets it, and dialled again when there is something to say. While a call is under way on a link,
an end that has neither said nor heard anything on it for 15 seconds pings; and so does one whose relay says that the device has gone.

## 15 Questions

A local client asks its node for rows by what is in them. Nothing is written or replicated for it and no relay takes part: what answers is an index a
node makes for itself of what it holds, and may throw away. A node need not answer questions; one that does not ignores them.

```
32 Ask      id varint ‖ question             stays asked; another with the same id replaces it
33 Unask    id varint
35 Fetch    id varint ‖ question             answered once
34 Answer   id varint ‖ flags (1)
            flags 1 settled, or 0:   total varint ‖ first varint ‖ n varint ‖ n × row (16) ‖
                                     m varint ‖ m × { some (1) ‖ number (8) ‖ k varint ‖ k × { count varint ‖ value bytes } }
            flags 2 denied, 4 faulty:   nothing follows, and it is asked no longer
            flags 8 waiting:            hundredths (1), of an index being made
            flags 16 ended:             to Unask
            flags 32 or 33:             as 0 or 1, to Fetch, and the last; only *waiting* comes before it
```

An Answer follows whenever it differs from the last. `total` is how many rows there are, `first` how many of them come before those shown. Rows not shown
before in any answer are sent whole, in Cells, directly ahead of it, with no other Answer between; what changes in a row shown, and live text in it, is sent as for a watch. A client therefore
keeps a row while any answer shows it, those of a question it replaces until that is answered, and those of one it ends until that is said to be *ended*, for
an answer on its way may count on them. A question replaced under its id is not sent again what was shown under it, nor is a row any other question
still asked shows: a client that would have rows whole again, as when it has taken back what it wrote that failed, first ends every question that shows
them, and only then asks each again, under another id.
A Fetch is answered as an Ask is, once, when the index has been made and what the node had committed by then is in it, and is over: the rows it shows are not
kept up. *settled* says that a full replica gave the answer; otherwise it is true of what is held here. A client may ask about scopes it may read, in every part of a
question; one that asks about others is *denied*, as is one whose right ends.

```
question    scope varint ‖ where ‖ n varint ‖ n × order ‖ from end (1) ‖ offset varint ‖ limit varint ‖ m varint ‖ m × total
order       0 ‖ descending (1) ‖ column        by a value. Rows with none come last either way
            1 ‖ descending (1)                 by how well they answer, best first
            2 ‖ descending (1)                 by when they were made, and within a second by the rest of their ids, so that nothing after it matters
total       function (1: 1 sum, 2 min, 3 max, 4 count, 5 facet) ‖ column ‖ top varint
column      kind (1) ‖ slot (1) ‖ path bytes   kinds 1 to 6
            7 created, or 8 modified           in seconds
            9 ‖ list (16)                      the row's order there
            10 ‖ slot (1)                      whose what is in the slot is
```

| kind | a value is | and is written |
|---|---|---|
| 1 bytes | what the slot holds, its Value or its text as it stands, compared bytewise | as it is |
| 2 fold | the same as text, without case or the marks over letters | as it is |
| 3 number | eight bytes of it, as a float, or a number in JSON | f64, big-endian |
| 4 bool | one byte, or a boolean in JSON | 0 or 1 |
| 5 id | sixteen bytes of it: another row | 16 bytes |
| 6 words | the words of the slot's text or Value | – |
| 7, 8 | when the row was made, by its id; its latest stamp | f64 |
| 9 order | its order in a list | u64, big-endian |
| 10 author | whose each cell in the slot is (§4), compared bytewise; none for those that are nobody's | as it is |

With a path, the slot holds JSON and the path, names with dots between, says where in it; an array on the way stands for all it holds. A row may thus have many
values, and a condition holds for it if it does for one of them. A row of many values is ordered by its least, or with *descending* its greatest; ties in the order are settled by row id, the least first. An order by column kind 7 is order 2. A column of a slot below 16, or a path with a zero byte in it, is *faulty*. A row that is nowhere (§1) is not there to be asked about. With *from end* the offset and limit count back
from the last row. A number is meaningful where `some` is 1: for count, how many rows have a value; for facet, how many different values there are, the `top`
commonest of which follow with how many rows have each; for min and max, the value itself follows too, the number being it only of kinds 3, 7 and 8.

| where | | |
|---|---|---|
| 0 | | every row |
| 1, 2 | n varint ‖ n × where | all of them, one of them |
| 3 | where | not |
| 4 | column ‖ flags (1: 1 lo, 2 hi, 4 lo itself, 8 hi itself) ‖ [lo bytes] ‖ [hi bytes] | from lo to hi; not kind 6 |
| 5 | column ‖ n varint ‖ n × bytes | one of these; not kind 6 |
| 6, 7 | column ‖ bytes | begins with, contains; kinds 1, 2 and 10 |
| 8 | column | has a value; not kind 6 |
| 9 | list (16) | is in a list |
| 10 | column ‖ mode (1: 0 every word, 1 any, 2 a phrase) ‖ flags (1) ‖ text bytes | matches; kind 6 |
| 11 | n varint ‖ n × row (16) | is one of these rows |
| 12 | column ‖ scope varint ‖ where | refers, by a column of kind 5, to a row of a scope that … |
| 13 | column ‖ scope varint ‖ min varint ‖ max varint ‖ where | is referred to, by a column of kind 5 of a scope, by so many rows that … |

The flags of a match: 1, the last word may be only begun; 2, words may be parts of words; bits 2 and 3, how many letters of a word may be wrong: none of one
under three bytes, at most one of one of three to five, a byte counting as a letter. A word is a run of letters and digits, without case or marks, the first
64 bytes of which count; an apostrophe (' or ’) within a word, before a letter or digit, is passed over; a match of no words holds for every row; scripts that write no spaces are taken in overlapping pairs. How well a row answers is Okapi BM25 (k₁ 1.2, b 0.75), its sole use being an order.

A question has at most 8 orders, 64 totals, none of kind 6, sums only of kind 3, 4096 conditions 32 deep (each value of a 5 counting as one), 4096 bytes of text to match in all,
and 32 parts that go over everything there is: a word to be matched with a letter wrong or as parts of words, a 7 of any bytes, or a 6 of more than 16 bytes
or whose sixteenth or last is zero; or it is *faulty*. A limit or a `top` above 1000 is taken for 1000. An answer, its id included, is at most 256 KiB less
16 bytes: a question whose answer is longer is *faulty*, and is asked no longer. A session has at most 1024 questions: one more is malformed.

**Passing on.** A partial replica has a full one answer. It calls (§12) the device by the method with no name, which is for nodes themselves: no client may call or
serve it, and it needs Read where others need Call, in every scope the question is about. The first message is the question. Each message back is an Answer without its id, and with
each row's key, as in a Watch, in place of its id, any key of it. The partial replica watches those
places, data and live, and answers its client once it holds the rows. It believes nothing else that would not be an answer to what it asked, including any `total`, `first` or facet `count` beyond 2⁵³ − 1. A device that will not answer faults *unserved*, and another is asked; one already answering 1024 from that device faults *busy*; until one
does, and when none can be reached, the answer is of what is held. A Fetch waits for the other, if one can be reached, and for its rows to be confirmed: an answer
that names a row where a full replica confirms there is none is no answer to it, and another is asked. A question that stays waits for the next answer.

With none to ask that can read, but a full replica that may be sent the scope and holds what it cannot, as a relay, a partial replica watches, data and
live, a list the question's rows must all be in, if it names one at its top and joins no others, and answers as it would were it full; the answer is
*settled* while that replica has confirmed the list and it has all been found. Once one that can read answers, the list is watched no longer. A question
that names no list, or joins others, is answered of what is held.

## 16 Who handles what

| | protocol | consumer |
|---|---|---|
| **Identity** | proves possession of a device key; carries `subject` in the signed roster; carries whom a host vouches for with what is written and called | decides which person a key is, and puts their name in `subject`; and, where one device serves several people, says for whom each connection is |
| **Scope** | what one key opens; bounds every watch, cell and call | decides what to share |
| **Permission** | Read, Write, Call, Vouch per scope, in the roster; enforced by every replica, relays included | decides whom to grant |
| **Keys** | wraps, rotates, seals, signs | keeps the device's secret |
| **Authentication** | carries an opaque credential, inside the channel, to the accepting host, and waits for its verdict | is the verdict: accounts, tokens, quotas, billing |
| **Services** | carries calls: a stream of messages each way, with credit, each on a lane of its own where there is room, at the urgency its caller says, between devices that may call in the scope | builds what it offers on them (files, commands, terminals, ports, names) and decides who may use which |

For a peer, the verdict says whether to serve the connection; what it may then do is the roster's. For a local client, the verdict *is* the grants, and for whom it is.

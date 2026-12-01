# Backlog

Work found and set aside, with what is known of it. Each item says where it stands.

## TLS client (pipe/tls.odin), from Claude reviewer 3's TLS hunt: no security findings

Done on branch `tls-cert-request` (03c56e3, rebased onto main of 2026-11-30, `./x test` passing there), not yet
reviewed or merged. It changes wire behaviour, so it needs a pre-merge review.

- **LOW, interop:** a server that sends a CertificateRequest cannot be reached. RFC 8446 4.4.2: the client answers
  with a Certificate, empty if it has none, before its Finished. nginx `ssl_verify_client optional`, or an edge with
  optional mutual TLS, aborts with ERR_SSL_UNEXPECTED_MESSAGE. The branch answers with an empty certificate_list in the
  request's context. `tests/tls_client.mjs` dials Node's TLS server with `requestCert` through zspd, and fails without it.
- **Nit, conformance (RFC 8446 5.1):** handshake messages may not span a key change. The branch refuses what comes
  after a ServerHello, or after the server's Finished, in the same record.
  `pipe.tls_nothing_after_the_keys_change_in_their_record` fails without it.
- **Hardening:** `relay/src/worker.js` compared ACCESS_TOKEN with `===`. The branch compares bytes in constant time
  (`crypto.subtle.timingSafeEqual` on Workers, a loop with no early exit elsewhere), and compares a token of another
  length with the secret itself. `tests/relay_token.mjs` pins it.

## Giving a link up by when the peer last had something, not when it was last heard (branch `link-heard-by-send`)

Closed, on the coordinator's rule: SPEC §14's bound stays as it is, 14 s after the peer was last heard. The branch
(9fff000, WIP, no PR) is kept for its tests and harness.

- **The question:** whether a link should be given up within 14 s of the last packet the peer could have had (i), rather
  than 14 s after it was last heard, as SPEC says (ii). Main closes up to about 18 s after the peer's last possible
  receipt at a 9 s round trip.
- **What is known:**
  - (i) doubles the cost of a lossless exchange at 6 and 9 s round trips (about 50 and 74 packets a write, against
    main's 23 and 35). On a slow path it must probe while anything is in flight, since what was sent in the 14 s less
    a round trip after each packet is all that can answer in time.
  - Given up, of 300 runs a cell, with outages averaging 1 s (before Neon's four fixes, so the counts are not final),
    against main:
    - (i) fewer at 3 and 6 s round trips;
    - (i) far more at 9 s (195, 276 and 300 at 5, 10 and 20% loss, against 77, 115 and 209);
    - every variant the same as main at 600 ms.
  - (ii), once Neon's fixes made it give up by word that hears the peer alone, costs what main does and has main's
    bound. It did not finish a rerun of the grid to show it clearly better on give-ups no probing could have avoided.
- **Kept on the branch:**
  - `pipe/heard_test.odin`, five tests: the bound from the peer's last receipt, trickle traffic, a steady stream that
    asks nothing, and an idle after a lost datagram;
  - `pipe/burst_experiment_test.odin`, three loss models (independent loss, packet bursts, outages in time) with each
    give-up judged against a window SPEC allows, run a cell at a time by EXP_RTT and EXP_LOSS.

## Keeping the send window open for a peer that says what it took in lumps (branch `window-reland`)

Parked at close-out: the code is done and its tests pass, but the loaded-macOS measurement against main could not be
run, because home-laptop went offline mid-run. Branch `window-reland` (76ed34e, on main of 2026-12-01), no PR. It is
Tier 2: merge once the measurement shows no regression, and a pool reviewer audits it after.

- **The problem:** the send window from #19 falls to its 64 KiB floor, and stays there, against a peer that says what it
  took in lumps, as a busy machine's does. On loaded macOS (#54's recipe, 24 test_mirror at once under
  `taskpolicy -b`), test_mirror failed on main. #61 fixed this, BBR-style, with lumps held and doubling.
- **#61's history:** merged as d34ecfd, then reverted (1b30d39, #99). Neon's audit found urgent answers 4–48× slower
  than main for CPU-bound peers (P61R3-2, P61R3-3), and a browser's Took per 60 KiB message taken for a busy peer
  (P61R3-1). On loaded macOS, #61 brought every run to the end in each of 3 rounds, with median 5,976 / 6,212 /
  6,267 ms against main's 7,179 / 7,384 / 7,040.
- **The rework on the branch:** growth is judged by what is delivered, reckoned 2 s at a time.
  - **Growth:** a lump all the window let come doubles it, up to 4× what was held, until a later period shows a
    quarter more delivered. Otherwise it goes back, and the pipe counts as full.
  - **Once full:** it probes for less (hold no lump; kept unless half as much is delivered) and for more (double;
    kept only for a quarter more), each backing off from 10 s to 80 s as it brings nothing.
  - **Rate falls:** half as much delivered, two periods in a row, cuts what is held by as much.
  - **Cap:** what is held is never more than a period delivers.
- **What is known (sims):**
  - **The P61R3 tests:** Neon's three harnesses are pinned as tests that fail on d34ecfd and pass here.
    `window_grows_for_a_browser_that_says_each_message` takes 852 rounds (d34ecfd 1,838, main 11,236).
    `window_lets_go_of_a_lump_once_a_peer_is_busy` answers in 19–37 rounds (main 19–33, d34ecfd 353 to never).
    `window_doubles_not_for_a_peer_that_takes_in_all_at_once` matches main at 1 MB/s, 500 KB/s and 200 KB/s.
  - **CPU-bound and prompt peers:** hurried waits match main, averaged over 24 asks.
  - **Lumpy sleepers:** far faster than main. Prompt-then-lumpy seeds take 939–1,175 rounds (main ~12,000); a
    peer slowed to the 64 KiB floor takes 4,252 (main 7,090); the way four times faster takes 4,035 (main: never).
    These are a little slower than #61 was.
  - **Locally:** zsp (314), `./x check` and `./x sim 300` pass. `./x test` fails only the load-sensitive host timer
    tests, which pass alone.
- **Left to do:**
  - re-run #54's loaded-macOS recipe, main against the branch (3 rounds × 24 runs; the patched measure_mirror.py
    drops its now-unneeded temp-dir patch);
  - repeat `./x bench partial` on good and poor networks;
  - then open the PR.

## Refusal reason from `node_call_method` (from #183 review)

Not started. `node_call_method` returns `0` on any refusal, so a caller whose burst hits `CALL_BACKLOG` cannot tell
`.Busy` from `.Denied` or `.Unreachable`. Returning `(u64, Call_Fault)` (and propagating it from `host_call`) would let
callers distinguish transient backpressure from permanent refusal.


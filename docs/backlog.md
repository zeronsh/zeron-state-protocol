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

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

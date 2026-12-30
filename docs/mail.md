# Typed mail and scoped capture

`Framework_mail` composes opaque messages from validated mailbox values, a checked UTC origination date, a UTF-8 subject, plain text and optional typed HTML. The HTML constructor accepts escaped View blocks and uses an asset-free page layout. Subjects use folded UTF-8 encoded words. Attachments take bounded in-memory bytes, a checked ASCII basename and a declared media type.

The API accepts a strict ASCII mailbox subset, a single From, at most 32 visible To recipients and an optional Reply-To. The same address with different domain case is a duplicate. The message builder bounds text and HTML to 64 KiB each, at most four attachments to 128 KiB each and 256 KiB combined, and the complete MIME message to 560 KiB. It uses base64 for message bodies and attachments and emits CRLF framing. [MIME body format](https://www.rfc-editor.org/rfc/rfc2045) · [Encoded headers](https://www.rfc-editor.org/rfc/rfc2047) · [Internet Message Format](https://www.rfc-editor.org/rfc/rfc5322)

Ordinary application code hands an opaque message to `Framework_mail.send` with an injected sender. `framework-mail.testing` provides an explicit in-memory recording scope for test composition. It returns up to eight complete captured messages, closes the sender when the scope exits and exposes the raw bytes only to the scope's caller. Treat snapshots like the original message data. To check a captured message without printing it, use `Mail_testing.expect_subject`, `expect_recipient` and `expect_link_path`. Each parses the framework's MIME form, including folded encoded subjects, nested alternative and mixed parts and base64 bodies. It returns `Malformed`, `Subject_mismatch`, `Recipient_mismatch` or `Link_mismatch` and never the message bytes. Recipients compare after the facade's mailbox normalization. A link path matches an absolute `http` or `https` URL in a text body or an `href` in an HTML body, ignoring its query and fragment, so a reset token in the query is never compared or returned. Attachments are not searched. [Public interface](../lib/mail/framework_mail.mli) · [Independent MIME fixture](../test/mail/test_composition.py) · [Assertion tests](../test/mail/test_assertions.ml)

## Localized templates

Use `Framework_mail.compose_localized` with an explicit locale and one
registered typed message for each of the subject and body. Pass each message
with the arguments declared in its `Framework_core.Translation` schema.
The subject and body must share an authored translation. The composer tries
the requested language tag, then its closest shared parent, then the
catalog fallback. Rendering or subject admission failure returns
`Invalid_text` without constructing a message.

The same translated body is used for text/plain and an escaped paragraph in
the HTML alternative. The translated subject supplies the escaped HTML
title. This adapter uses the catalog's single-line message declarations
and validates the rendered subject's 256-byte bound. Ordinary `compose`
continues to accept multiline text and separately created View blocks.
Neither composer acquires sender authority.

The local capture fixture independently parses the MIME subject and both
body alternatives. To exercise an application using the staged packages
with native and bytecode executables, run
`opam exec --root .opam-root --switch . -- python3 -B test/mail/check_installed.py --profile release`.
[Localized MIME fixture](../test/mail/test_localized.py)

## Local handoff

The optional `framework-mail.bootstrap` role authorizes one configured sendmail-compatible executable. Use an operator-owned absolute executable and working directory with trusted parent directories. The adapter executes that exact path directly with `-oi -t`. It sends the complete message on stdin and supplies only `LANG=C`, `LC_ALL=C` and `TZ=UTC` in the child environment. It discards both output streams under an aggregate 8 KiB budget, and the Eio process switch kills and reaps the direct child on timeout, cancellation or budget failure.

Explicit bootstrap is available when `FRAMEWORK_ENV` is `development` or `test`. Production, unset and unrecognized environments fail closed before a process is started. Use a disposable local capture executable in these environments. The framework currently offers no network mail transport or production MTA configuration. Success records only exit-zero local handoff. A started attempt with timeout, I/O failure, excessive output or nonzero exit has an unknown delivery outcome. Submission callers must reconcile before retrying.

The independently compiled capture executable tests exact arguments, received MIME and a child environment without inherited credentials. It also exercises start failure, nonzero exit, output overflow and a child that stops reading stdin, with no network delivery. [Bootstrap interface](../lib/mail/bootstrap/mail_bootstrap.mli) · [Transport fixture](../test/mail/test_transport.py) · [Mail authority checks](../test/mail/test_policy.py)

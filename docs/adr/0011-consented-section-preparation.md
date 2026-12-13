# 0011. Consented current-section preparation

- Status: Proposed
- Date: 2026-12-13
- Issue: #818

## Context

ADR 0010 admits historical metadata under the originating account/book lifetime;
it does not prove renderer safety. Rejection-only inspections still deny every
use, including `unverified`. Generated follow-along fixtures are not trusted
production extractors or evidence of arbitrary library/narration support.

## Decision drivers

Require explicit local consent, retain original source intent across awaits,
keep ordinary/offline reading and progress independent, bound additional work,
and preserve exact Unicode and reversible original text-node CFIs.

## Options considered

### Reopen on consent

Rejected: epub.js schedules location reports without awaiting their rAF callback.
Suppressing reports during a preparation reopen can swallow an ordinary swipe's
progress or admit a delayed preparation report. No vendor queue rewrite is made.

### Metadata-only provenance, processing after consent

Selected for this bounded slice. At bootstrap/per-open setup, before first section
display, record the bundled factory, manager/View/load/onLoad/destroy and hook
objects. The owned actual view-load boundary retains at most one existing payload
string reference, with constant-time type/65,536-UTF-16-length admission, plus
view/frame/document/section identities. There is no extra lexical parse, traversal,
text copy/hash, snapshot, CFI construction or serialization before consent.
Oversized/replaced/destroyed/closed bindings clear references. Multiple/preloaded
views are explicitly ambiguous rather than silently selecting a section.

## Decision

“Prepare this section locally” explains temporary on-device processing and asks
for confirmation. It never reopens the book or changes ordinary renderer queues,
settings, sandbox, offline loading or progress. Missing account proof denies only
preparation, with an explicit source-denied status. Busy/cancelled/unavailable
are distinct from unsupported content and offer a brief retry explanation.

Only a strict attribute-free XHTML prose subset is supported, with reader-owned
pagination/theme CSS. At consent, lexically reject authored CSS/resources,
active/custom/built-in controls and declarative shadow before inert parsing.
Require bounded source/live correspondence, audited CSSOM/computed styles, native
foreground rAF, visible documents, loaded fonts, and the sole current attached
script-disabled srcdoc frame with the exact current contentDocument. Native
window occlusion is allowed; no per-pixel compositor or arbitrary-layout claim
is made. Reject uncertainty, rather than removing author styles to accept it.

Preserve original text-node text/UTF-16 boundaries and verify each generated CFI
by restoring the identical nodes and offsets. Bound DOM, text, paths, CFIs and
worst-case serialized output before construction. No full-book index is added.

Capture the original model source and CFI once at user intent. A random native
request nonce is returned with the JS book/render epoch and checked against the
current JS receipt before serialization. Navigation, settings, source retirement,
frame/document replacement, mutation, resize, visibility change and cancellation
invalidate derived work, not ordinary reading. Receipt observers retain no text
snapshot and are cleared on invalidation/new preparation/close. Cancellation
settles the native waiter but keeps its single shared invocation slot until JS
actually ends or the reader closes. Old cancellation cannot invalidate a different
request nonce. Completion never mints/reacquires a new source.

The real session admits immutable historical text only through its original
source. Its ephemeral local preview rechecks that source; close/replacement and
ordinary navigation/settings clear it. No export/persistence, pairing, narration,
Speech, audio timeline, highlight or seek permission is produced. Historical
copies/pixels are not recalled instantaneously after revocation.

## Consequences

Trust is limited to the fixed bundled reader/epub.js/jszip, scheme handler/native
configuration and fixed bridge calls. Production injects no WKUserScript. Debug
Inspector, privileged test scripts and native compromise are outside that claim;
light-DOM comparison cannot detect arbitrary privileged closed-shadow writers.
Unreviewed reachable book-input writers remain unsupported, not trusted by a
matching marker or style ID. Existing diagnostic APIs remain independent denial.
Many ordinary books, including short adjacent preloaded sections, may not qualify.

## Validation

Implementation and generated tests are under review; this ADR asserts no passing
build/runtime gate. Require production-theme/margins/fractional/spread/font
positives; exact unsupported, independent render/frame/layout and cancellation
controls; actual session/original-source lifetime tests; pre-consent no-processing
checks; ordinary progress preservation; and exact-head independent review, full
local gates and actual hosted macOS execution. No user books are test inputs.

## References

- [ADR 0010](0010-reader-derived-content-admission.md)
- [Source inspection and writer boundary](../testing/epub-source-inspection.md)
- #803, #818, #890, #891; generated fixture evidence does not complete this slice.

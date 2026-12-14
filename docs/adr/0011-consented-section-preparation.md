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
objects. The owned actual view-load boundary retains a map of at most three
view/payload references, with BOTH per-payload and aggregate 65,536-UTF-16-unit
caps and constant-time type/length admission, plus frame/document/section identities. There is no extra lexical parse, traversal,
text copy/hash, snapshot, CFI construction or serialization before consent.
Replaced/destroyed/closed bindings clear references independently; neighbour load
or trim does not evict a surviving view. Rejected loads retain no view/payload in
a second map: only a scalar flag in the existing view wrapper and a scalar count.
At limits, return `limitExceeded`, not permanent `unavailable`; a rejected payload
needs a subsequent ordinary load after capacity frees. More than one attached
frame is ambiguous; destroyed manager placeholders do not count as documents.
The manager-window check itself examines at most three entries.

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
DOCTYPE, author styles and resource-bearing markup remain unsupported.

Preserve original text-node text/UTF-16 boundaries and verify each generated CFI
by restoring the identical nodes and offsets. Bound DOM, text, paths, CFIs and
worst-case serialized output before construction. No full-book index is added.

Capture the original model source and CFI once at user intent. A random native
request nonce is returned with the JS book/render epoch and checked against the
current JS receipt before serialization. Navigation, settings, source retirement,
frame/document replacement, mutation, resize, visibility change and cancellation
invalidate derived work, not ordinary reading. Native progress-only relocation
with the captured start CFI (including locationsReady/coarse completion) updates
ordinary progress without dismissing preparation. Actual renderer relocations
still invalidate JS work; changed native start CFI cancels derived intent. In-flight
navigation/settings cancellation shows a typed status; explicit dismissal, close
and source revocation clear it. Receipt observers retain no text
snapshot and are cleared on invalidation/new preparation/close. Cancellation
settles the native waiter but keeps its single shared invocation slot until JS
actually ends or the reader closes. Old cancellation cannot invalidate a different
request nonce. Native delivery owns its nonce before releasing the invocation
slot/resuming the task; every submitted throwing path retires that exact nonce,
including cancellation/decode failure in the delivery gap. Completion never
mints/reacquires a new source.

The real session admits immutable historical text only through its original
source. Its ephemeral local preview rechecks that source; close/replacement and
ordinary navigation/settings clear it. Paragraph grouping supplies presentation spacing only: the admitted text and
CFI UTF-16 offsets contain no inserted separators or Unicode normalization.
No export/persistence, pairing, narration,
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

Implementation remains under review. Focused native-foreground iOS 27.2 validation
passed 21 methods / 68 case runs, with zero failures or skips. This does not replace
full local or actual hosted macOS gates or independent review. Coverage includes
production-theme/margins/fractional/spread/font positives; exact unsupported, independent render/frame/layout and cancellation
controls; actual session/original-source lifetime tests; pre-consent no-processing
checks; ordinary progress preservation; and exact-head independent review, full
local gates and actual hosted macOS execution. No user books are test inputs.

### Runtime finding

The actual native-rAF uncached-locations diagnostic found an unchanged generated
viewport `content` setter invalidating a held receipt (before valid, after stale).
Only after strict source/head/CSSOM/frame checks seal that exact generated node,
a shared <=256-record predicate accepts an existing canonical bounded viewport
content value written identically. Other attributes/body styles/text/structure,
real changes including change+revert, and overflow still invalidate. Source meta
viewport names (including case/entity forms) reject before HTML parsing. Callback
and synchronous takeRecords apply the same rule; this is not general DOM equality.

## References

- [ADR 0010](0010-reader-derived-content-admission.md)
- [Source inspection and writer boundary](../testing/epub-source-inspection.md)
- #803, #818, #890, #891; generated fixture evidence does not complete this slice.

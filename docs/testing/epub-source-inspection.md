# EPUB source inspection control

`EPUBReaderController.inspectCurrentSource` is an opt-in, local, rejection-only
diagnostic. It inspects at most one candidate source already held by epub.js;
it never loads a section, retains a document, returns text or CFIs, or posts a
message. All results, **including `unverified`**, deny extraction and are
transient observations, not capabilities or authorization. In particular,
`unverified` does not mean safe, visible, complete or bound to the displayed
document. Do not cache a result as authority across account, book, frame,
navigation, content, style or layout changes.

The inspection requires one displayed, attached, script-disabled frame with a
matching live view and a still-loaded candidate Section document. It rejects
ambiguous or unavailable views, known unsupported markup and exhausted or
invalid limits. It walks no more than 4,096 nodes and attributes and charges
no more than 65,536 UTF-16 units of node and attribute content. It does not
re-serialize the source. These limits apply to the inspection, not epub.js's
earlier archive parsing, and a single DOM attribute value is accessed before
its length can be charged.

epub.js may independently unload or reload the Section while its rendered
iframe survives. Its hooks also insert nodes indistinguishable from authored
nodes. Thus the diagnostic is not proof of source-to-frame integrity, style or
visibility, and it does not attempt to validate later changes to the frame.
No result proves narration identity, timing, same-edition pairing or permission
to expose data. These diagnostic APIs enable no extraction or follow-along.
The independent consent-only preparation path below is not a reinterpretation of
any diagnostic status.

The Section serialization hook is not a view-load boundary. In the vendored
epub.js, `Section.render` calls the hooks with its output and later resolves
`this.output`; a resource hook can replace that output in between. The generated
`serializationHookDoesNotIdentifyTheRenderedPayload` control observes the
original image URL in a hook while the attached frame's `srcdoc` has its blob
replacement. The hook receives a Section, not the view or frame that will load
it. Nor does reading `srcdoc` later establish which document was loaded.

A possible narrower boundary is to instrument each actual view's `load(payload)`
call before its `srcdoc` assignment, associating a bounded payload with that
specific view and iframe. A generated control wraps `manager.createView` after
the rendition starts and observes the first view's `srcdoc` load and document.
This confirms that interception is possible in that control, not that a binding
is valid after the load or that other writers are covered.

The same control injects an unknown privileged writer which attaches a closed
shadow root to the section body and puts its text in a clipped slot. The frame,
document, `srcdoc` and light-DOM markup remain unchanged, and a document
MutationObserver reports no records. Neither `body.shadowRoot` nor
`paragraph.assignedSlot` exposes the closed tree. This is not a book script:
the book remains script-disabled. The test does not assert layout or visibility
with its timer shim.

## Opt-in view-load observation

The bridge also accepts `armSourceBinding` before an `open`. Only that next open
records a view-load candidate. `inspectCurrentViewBinding` returns the existing
rejection-only `SourceInspection` cases: **`unverified` still denies extraction
and display**, and is not a visibility or CFI claim. No source text or DOM object
is returned. Ordinary, unarmed opens do not install the capture wrapper.

The armed path records the bounded argument actually passed to one view's
`load`, checks the script-disabled `srcdoc` writer, and compares its initial
document to an inert parse of that argument. A later bounded light-DOM baseline
must preserve the authored body and head through epub.js's initial formatting.
The observation rejects other frame writers, ambiguous views, detachment,
navigation, book replacement and changed live markup. It does not depend on
the reloadable `Section.document`. One record is retained at most; its payload,
parsed and baseline DOM references, and document-observer callback are released
on mismatch, view destruction, detachment or book close. A rejected record may
still reference its view and attached frame for the rejection result. A supported
observation is limited to 65,536 UTF-16 payload units,
4,096 DOM nodes and attributes, and depth 128; smaller caller limits also
reject. This is separate from epub.js's earlier archive parsing.

The allowed source is intentionally narrow: simple XHTML text elements without
attributes, plus specific base, canonical link and metadata forms. Before either
inert parse, a bounded lexical check rejects all other tags and active
attributes, including scripts, event handlers, template/declarative shadow,
custom and customized built-ins, form controls, iframes, SVG, authored styles
and resource-bearing markup. The empty theme and exact `ReaderTheme` settings
for light, dark, black and sepia are recognized, along with their expected
generated style nodes. Unsupported content is rejected rather than partially
accepted; ordinary reader rendering is unchanged.

The opt-in observation also performs **rejection checks**, not a visibility
validation. It reads only the known epub.js layout and ReaderTheme CSSOM rules,
rejecting extra, missing, nested or inaccessible rules, adopted stylesheets and
declarations outside their expected forms. The layout rules' `max-width` and
`max-height` accept bounded positive pixel values up to 100,000 with
`!important`; changing a value within that range can still return `unverified`
and never authorizes extraction. At most two sheets, 16 rules and 12
declarations per rule are examined, after the bounded DOM check. It checks
computed styles on the HTML root, body and bounded body descendants, rejects
unexpected display, opacity, visibility, clip, mask, filter, transform, CSS
animation/transition, position, overflow and zero/unknown font size, and
requires loaded document fonts and nonzero frame/document dimensions. Missing
platform APIs/properties reject.
These checks do not bound WebKit's internal style/layout work or prove glyph
rendering, font metrics or visibility.

For epub.js pagination the body is allowed only its observed `auto`/`hidden`
overflow and positive column width. This is not evidence that every column is
on the currently visible page, or that text is unclipped within a column.
The checks are synchronous observations; a CSSOM change that is later restored
can again report `unverified`. That does not confer authority, and an
unsupported inspection result is not a monotonic revision or invalidation.

### Writer trust and remaining limits

The reader page loads only bundled `jszip.min.js`, `epub.min.js` and `reader.js`;
the scheme handler serves only those files and `reader.html` from the app
origin. The native bridge sends fixed `absReader.handle`/inspection calls and
gesture calls with arguments in the page content world. The message handler
only receives events; production installs no `WKUserScript` or other content
world. DEBUG Web Inspector and test-injected JavaScript are privileged writers,
not EPUB content.

The iframe's `allow-same-origin`-only sandbox blocks the book's scripts and
inline handlers; the reader CSP also disallows inline scripts and `unsafe-eval`.
Declarative shadow can be
created by an HTML parser without a book script, so the pre-parse whitelist
rejects it; it also rejects custom tags, `is` attributes and built-in controls
with WebKit-owned shadow trees. The bundled epub.js formats the body, writes
viewport and theme markup, and modifies CSSOM; it has optional script-injection
facilities, but this reader does not configure them. The vendored bundles also
contain `Function` fallbacks/shims; the CSP does not allow `unsafe-eval`. The
audited production paths do not call a shadow constructor. This is a scoped
trust boundary, not a guarantee against privileged test code or Web Inspector.

The closed-shadow control above deliberately uses such privileged test code.
It shows why light-DOM comparison and MutationObserver cannot prove visibility
or detect arbitrary privileged writers. A generated control inserts a
CSSOM opacity rule with no DOM mutation; the new CSSOM check rejects it.
However, a privileged writer can start a Web Animations API animation without
changing CSSOM or its current computed properties; a generated control shows
the result can remain `unverified`. The production sandbox and audited reader
writers do not provide book scripts that do this. The diagnostic does not call
`getAnimations()`, which can allocate an array of unbounded size, and cannot
prove that no privileged writer created an animation.

The observation cannot authorize historical text capture, navigation or
highlights: document visibility, native account/book authority, and atomic use
and presentation lifecycle remain unproved. It says nothing about native window
occlusion, narration identity, timing or edition matching.

## Controls

`EPUBWebHostTests` exercises the diagnostic with generated in-memory EPUBs and
the actual reader scripts. Its existing offscreen fixture substitutes timers for
animation frames; it is not a visibility, layout or CFI round-trip test.
The themed-section rejection control instruments the actual document observer
and its binding property. It checks the observer disconnects, its reference is
cleared, and it receives no subsequent callback. That does not force garbage
collection or prove when WebKit releases the still-live frame.
The CSSOM tests use generated books and privileged fixture mutations; computed
style, font and viewport substitutions exercise rejection branches rather than
proving real layout or visibility.

Before that integration, the standalone macOS control at commit `6f9b402f9`
passed with the same timer substitution, including frame navigation returning
`unverified`, which is still a rejection. Earlier harness runs failed on a
non-serializable JavaScript result and an incorrect navigation comparison;
those harness errors were corrected. This was not a hosted or iOS test.

## Independent consent-only preparation (under review)

[ADR 0011](../adr/0011-consented-section-preparation.md) records the separate
contract. Its new API is not an approval mode of either diagnostic. Ordinary
unarmed opens retain only bounded existing-payload/object provenance at the actual
load boundary; they do not run preparation parsing, traversal, snapshots, CFIs or
serialization. Armed diagnostic opens continue their existing observation path
and are not preparation-capable. Reference retention is at most three per-view
entries, each AND in aggregate at most 65,536 UTF-16 units, with per-view cleanup
on invalid writer/replacement/destroy and all-entry cleanup on close. No rejected
view/string graveyard exists: existing wrappers hold scalar limit flags only.
A capped load returns `limitExceeded` until an ordinary reload can admit it;
neighbour load/trim preserves other entries. At most three manager entries are
examined; destroyed placeholders do not count as attached documents.

On explicit explained consent, preparation validates that exact current view,
iframe, contentDocument and supported source/render path, using the rejection
helpers only as necessary checks. It accepts only horizontal reflowable LTR
paginated simple prose; authored CSS/resources, shadow/custom/built-in controls,
multiple attached frames and unknown layouts are unsupported. Body text is limited to
128 nonempty nodes/16,384 UTF-16 units, with depth/CFI projections before CFI
construction and a 256 KiB worst-case serialized-result bound. Original node text
and offsets must round-trip exactly through real epub.js CFIs. No normalization,
matching, narration, persistent index, highlight or seek permission is added.

Writer inventory: View.create/render/load(srcdoc)/onLoad/Contents;
Section.load/content/serialize hooks and guarded resource substitution;
Rendition render/content hooks, layout sizing, viewport/CSSOM/theme injection and
overrides; reader font restoration/settings/margins; native commands, gestures,
resize and snapper scroll/touch. The bootstrap factory and per-open manager/View
load/onLoad/destroy and complete hook-group/key/function identities are checked.
A matching author-controlled style ID or primitive string alone is not authority.
No audited configured writer creates shadow roots. This is a fixed-bundle trust
boundary, not protection from arbitrary privileged native JavaScript injection.

A native request nonce, JS open/render epochs and current receipt bind delivery.
The ResizeObserver compares fractional content boxes consistently and checks the
same border box at intent/delivery; padding-box integers are never compared with
contentRect. Mutation/resize receipt observers continue until cancellation/new
preparation/close to reject a delayed completion. Original source admission is
separate; no completion upgrades itself to a newer account/source. Slot busy,
source denial, unavailability and cancellation are not content-unsupported.

Generated tests target the actual session/model/controller as well as the real
native-rAF JS path, production themes/fonts/margins/spreads/fractional sizes,
pre-consent zero additional preparation work, strict denial statuses, real
cancellation/receipt revocation, source retirement and ordinary progress. Tests
which mutate CSSOM, visibility properties, frame/document or view methods are
explicit privileged branch controls, not EPUB attacks or proof against native
compromise. No passing gate is asserted by this documentation: exact-head runtime,
full local and hosted macOS validation/review remain required.

Progress-only native postCurrentLocation after uncached locations generation is
not a renderer relocation: same captured start CFI preserves preparation/preview
while updating the model percentage without an opening edit. Real JS rendition
relocation/resize and changed native start CFI still invalidate derived work;
in-flight navigation/settings show typed cancellation rather than silent hiding.
Delivered nonce ownership precedes native slot release; cancellation or decode
failure retires exactly that nonce, never a newer one. A DEBUG-only delivery seam
exercises that gap using the real extractor and observer-disconnect controls.
Paragraph IDs affect preview layout only; joining groups exactly reproduces the
admitted UTF-16 snapshot and inserts no unmapped characters into CFI coordinates.
The focused native-foreground iOS 27.2 gate passed 21 methods / 68 case runs,
with no failures or skips. Full local/project/package/tools, hosted macOS and
independent review gates remain required.

The uncached-locations diagnostic established that currentLocation/layout rewrites
the generated viewport content identically. After strict source/head/CSSOM/frame
validation seals that exact node, only existing bounded canonical `content`
writes with identical old/current values are ignored. A shared <=256-record
predicate covers observer callbacks and takeRecords; pre-seal, unknown/style,
text/structure, real change+revert and overflow records still invalidate. This
narrow exception does not trust author viewport metadata or arbitrary writers.

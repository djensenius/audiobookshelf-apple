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
to expose data. Extraction and user-visible follow-along remain disabled.

## Controls

`EPUBWebHostTests` exercises the diagnostic with generated in-memory EPUBs and
the actual reader scripts. Its existing offscreen fixture substitutes timers for
animation frames; it is not a visibility, layout or CFI round-trip test.

Before that integration, the standalone macOS control at commit `6f9b402f9`
passed with the same timer substitution, including frame navigation returning
`unverified`, which is still a rejection. Earlier harness runs failed on a
non-serializable JavaScript result and an incorrect navigation comparison;
those harness errors were corrected. This was not a hosted or iOS test.

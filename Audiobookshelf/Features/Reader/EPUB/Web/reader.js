// The bridge between the native reader and epub.js (see the EPUB bridge contract, ADR 0008).
//
// Swift calls `window.absReader.handle(command)` through `callAsyncJavaScript` and awaits the
// promise; failures also post an `error` event. Events go to Swift through the `absReader`
// message handler as plain JSON objects with a string `type`.
'use strict'
;(function () {
  const BOOK_URL_PREFIX = 'absreader://book/'
  // App-bundle identity, captured before any book is opened (not a book-supplied marker).
  const bundledEPUB = window.ePub
  const preparationRAF = window.requestAnimationFrame
  const nativePreparationRAF = Function.prototype.toString.call(preparationRAF).includes('[native code]')
  const MIN_SPREAD_WIDTH = 800
  // What a book may inflate to (a zip bomb guard), per entry and in total. Every entry is inflated
  // once and its actual output counted, since a ZIP's size fields can lie.
  const MAX_ENTRY_BYTES = 64 * 1024 * 1024
  const MAX_BOOK_BYTES = 512 * 1024 * 1024
  // What the archive's directory may list, checked before JSZip reads it: entries, and the bytes of
  // names, extra fields and comments it decodes (a local name counts once per entry using it).
  const MAX_ENTRIES = 10000
  const MAX_METADATA_BYTES = 8 * 1024 * 1024
  // How many characters swapping asset URLs for blob URLs may add to one section or style sheet,
  // and to all a book's style sheets (which it keeps until it closes); past it the resource is left
  // unrewritten (a section) or emptied (a style sheet).
  const MAX_REWRITE_GROWTH = 16 * 1024 * 1024
  // epub.js's locations take time and memory in proportion to the spine. A longer spine, or
  // generation running past the deadline, gets progress by section instead.
  const MAX_LOCATION_SECTIONS = 2000
  const LOCATIONS_TIMEOUT_MS = 5 * 60 * 1000
  // Each location repeats its section's CFI base (with the spine item's id), so a long base, or
  // more location text in all than this, also gets progress by section.
  const MAX_LOCATION_BASE = 512
  const MAX_LOCATIONS_CHARACTERS = 16 * 1024 * 1024
  // How long the table of contents may take once the book is open; it comes from the archive
  // already in memory, so only a missing navigation document takes this long.
  const NAVIGATION_TIMEOUT_MS = 10000
  // The largest table of contents posted, in UTF-8 bytes of its JSON. Swift drops a message over
  // 4 MiB (EPUBBridgeEvent.maxMessageBytes), and its JSON can be up to twice this (`/` becomes
  // `\/`); a larger one is reported as failing, so the contents sheet doesn't wait for good.
  const MAX_TOC_BYTES = 2 * 1024 * 1024
  // It's counted as the entries are made, so a crafted one is refused before it's built: each
  // UTF-16 unit as up to 3 UTF-8 bytes, plus an entry's keys and punctuation. More entries than
  // this are refused too; the sheet lists at most 5,000 (EPUBTableOfContents.maxEntries).
  const TOC_ENTRY_OVERHEAD_BYTES = 48
  const MAX_TOC_ENTRIES = 10000
  // Each level is two levels of JSON, and Swift's JSONSerialization can't hold much past 500; the
  // sheet indents at most 5 (EPUBTableOfContents.maxLevel).
  const MAX_TOC_DEPTH = 64
  // The fonts the reader can override the book's with (ReaderSettings.FontFamily's raw values).
  const FONT_FAMILIES = ['serif', 'sans-serif']
  // Where a section's own inline font is kept, since epub.js clears it with the reader's override.
  const BOOK_FONT = 'data-abs-book-font'

  /** @type {any} */ let book = null
  /** @type {any} */ let rendition = null
  /** @type {any} */ let settings = null
  // Bumped by every `open`, so a superseded book's late callbacks post nothing.
  let generation = 0
  // Until the first display lands, relocations are epub.js settling on the start, not the reader.
  let displaying = false
  let lastRelocation = null
  // The page margin applied to the viewer (see `pageMargin`).
  let appliedMargin = 0
  // The open book's own state: the displays a command is awaiting (their failures reach that
  // command, not the `displayerror` post), whether the reader's font is applied, and `closed`,
  // which rejects when the book is replaced so nothing awaiting it is stranded.
  /** @type {any} */ let session = null
  // Only an explicit request for the next open records a bounded view-load candidate.
  let armSourceBinding = false

  function newSession() {
    let close
    const closed = new Promise(function (resolve, reject) {
      close = function () {
        reject(new Error('The book was closed'))
      }
    })
    closed.catch(function () {})
    return {
      pendingDisplays: 0,
      lastDisplay: Promise.resolve(),
      commandRevision: 0,
      viewEpoch: 0,
      openContext: null,
      fontApplied: false,
      themeRulesKey: null,
      coarse: false,
      closed: closed,
      close: close
    }
  }

  function post(event) {
    const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.absReader
    if (handler) handler.postMessage(event)
  }

  function postError(phase, error, context) {
    const message = (error && (error.message || String(error))) || 'Unknown error'
    post({ type: 'error', message: message, phase: phase,
      correlation: context && context.metadata ? {
        context: context.metadata, openGeneration: context.metadata.openGeneration, cause: 'commandResult'
      } : null })
  }

  // Operation identity is an immutable native echo, NEVER authority authored in the web page.
  function commandMetadata(value) {
    const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
    if (!value || !uuid.test(value.commandID) || !uuid.test(value.openID) ||
      !Number.isSafeInteger(value.openGeneration) || value.openGeneration < 1 ||
      !['open', 'restore', 'follow', 'settings', 'userNavigation', 'bookNavigation'].includes(value.purpose)) return null
    return Object.freeze({ commandID: value.commandID, openID: value.openID,
      openGeneration: value.openGeneration, purpose: value.purpose })
  }

  function interruptCommandResult() {
    if (session) session.viewEpoch++
  }

  // Bounded current-frame DOM-order and viewport containment check for a native-owned node-start
  // target whose containing page begins at an earlier CFI. Never proves exact-CFI settlement.
  function commandTargetContainedOnCurrentPage(view, location, target) {
    try {
      const doc = view.document, body = doc && doc.body, contents = view.contents
      const viewer = document.getElementById('viewer')
      if (!body || !contents || !viewer || typeof location.start.cfi !== 'string' ||
        typeof location.end.cfi !== 'string' || target.length > 2048) return false
      const startRange = contents.range(location.start.cfi), endRange = contents.range(location.end.cfi)
      const targetRange = contents.range(target)
      if (!startRange || !endRange || !targetRange || !targetRange.collapsed ||
        targetRange.startContainer.nodeType !== Node.TEXT_NODE || targetRange.startOffset !== 0 ||
        targetRange.startContainer.length === 0 || !body.contains(startRange.startContainer) ||
        !body.contains(endRange.endContainer) || !body.contains(targetRange.startContainer) ||
        startRange.compareBoundaryPoints(Range.START_TO_START, targetRange) > 0 ||
        targetRange.compareBoundaryPoints(Range.END_TO_END, endRange) > 0) return false
      const viewerRect = viewer.getBoundingClientRect(), frameRect = view.iframe.getBoundingClientRect()
      if (!(viewerRect.width > 0 && viewerRect.height > 0 && frameRect.width > 0 && frameRect.height > 0)) return false
      const probe = doc.createRange()
      probe.setStart(targetRange.startContainer, 0); probe.setEnd(targetRange.startContainer, targetRange.startContainer.length)
      const rects = probe.getClientRects()
      if (!rects || rects.length === 0 || rects.length > 256) return false
      for (const rect of rects) {
        if (!(Number.isFinite(rect.left) && Number.isFinite(rect.top) && rect.width > 0 && rect.height > 0)) continue
        const left = frameRect.left + rect.left, top = frameRect.top + rect.top
        if (left + rect.width > viewerRect.left && left < viewerRect.right &&
          top + rect.height > viewerRect.top && top < viewerRect.bottom) return true
      }
      return false
    } catch (_) { return false }
  }

  // A direct explicit-target snapshot, NOT settled-scroll/reading proof. In particular epub.js's
  // promises finish before reportLocation's rAF; we never label that later generic event as owned.
  // next/prev, hrefs and gestures have no positive target evidence and remain unqualified.
  function postCommandLocation(command, context) {
    const state = context.state, metadata = context.metadata, shown = rendition
    if (!state || state !== session || context.generation !== generation || !metadata ||
      !state.openContext || state.openContext.openID !== metadata.openID ||
      metadata.openGeneration !== state.openContext.openGeneration || context.revision !== state.commandRevision ||
      !shown) return
    const location = shown.currentLocation()
    if (!location || !location.start || !location.end || typeof location.then === 'function') return
    // Native open ordinal and renderer generation are independent (a rejected open need not render).
    const correlation = { context: metadata, openGeneration: metadata.openGeneration, cause: 'commandResult' }
    const selected = preparationView(shown), view = selected.view
    if (context.viewEpoch === state.viewEpoch && !displaying && !state.pendingDisplays &&
      metadata.purpose === 'userNavigation' && command.type === 'display' &&
      typeof command.target === 'string' && command.target.startsWith('epubcfi(') &&
      view && view.displayed && view.iframe && view.iframe.isConnected &&
      view.document && view.iframe.contentDocument === view.document && view.contents &&
      view.contents.document === view.document && book.spine.get(command.target) === view.section) {
      if (location.start.cfi === command.target) {
        correlation.cause = 'explicitTarget'
        correlation.target = command.target
      } else if (commandTargetContainedOnCurrentPage(view, location, command.target)) {
        correlation.cause = 'containingPageTarget'
        correlation.target = command.target
      }
    }
    // currentLocation can itself update layout. Never promote interrupted evidence to target intent.
    if (state !== session || context.generation !== generation || context.revision !== state.commandRevision) return
    if (context.viewEpoch !== state.viewEpoch) { correlation.cause = 'commandResult'; delete correlation.target }
    // No await between SAME actual frame/document/target checks and the emitted snapshot. A later
    // map must independently revalidate its endpoints, frame and live source before any use.
    const event = relocationEvent(location)
    event.type = 'commandLocationResult'
    event.correlation = correlation
    post(event) // Separate channel: NEVER changes ordinary renderer dedup or saved reading place.
  }

  // A navigation document's links are relative to it, but epub.js's spine (and `relocated`'s href)
  // to the package; this makes `href` relative to the package's `directory` in the archive, given
  // the document's `navPath` (relative to the package, and possibly above it). A file in the spine
  // keeps the spine's own href (`./c1.xhtml`, say), since epub.js finds sections by it literally.
  function packageHref(href, navPath, directory, spineHrefs) {
    if (!navPath) return href
    try {
      const root = new URL(directory || '/', 'http://archive')
      const url = new URL(href, new URL(navPath, root))
      if (url.origin !== 'http://archive') return href
      const listed = spineHrefs && spineHrefs.get(decodeURI(url.pathname))
      if (listed) return listed + url.hash
      const from = decodeURI(root.pathname).split('/').slice(1, -1)
      const to = decodeURI(url.pathname).split('/').slice(1)
      let shared = 0
      while (shared < from.length && shared < to.length - 1 && from[shared] === to[shared]) shared++
      return '../'.repeat(from.length - shared) + to.slice(shared).join('/') + url.hash
    } catch (error) {
      return href
    }
  }

  // Each spine item's href, by the archive path it resolves to.
  function spineHrefs(opened, directory) {
    const hrefs = new Map()
    const root = new URL(directory || '/', 'http://archive')
    ;((opened.spine && opened.spine.spineItems) || []).forEach(function (item) {
      try {
        const path = decodeURI(new URL(item.href, root).pathname)
        if (item.href && !hrefs.has(path)) hrefs.set(path, item.href)
      } catch (error) {}
    })
    return hrefs
  }

  // The table of contents as the bridge posts it, charging each entry to `budget` (`bytes` and
  // `entries` left); throws once it's spent, or `items` are nested over MAX_TOC_DEPTH (`depth` is
  // theirs, from 0), before the rest is made.
  function tocItems(items, navPath, directory, spine, budget, depth) {
    if (depth >= MAX_TOC_DEPTH && items && items.length) throw new Error('The table of contents is nested too deeply')
    return (items || []).map(function (item) {
      const href = String(item.href || '').trim()
      const entry = {
        id: String(item.id || ''),
        label: String(item.label || '').trim(),
        // An unlinked heading (a group of chapters) stays unlinked: resolved, it'd be the
        // navigation document itself.
        href: href ? packageHref(href, navPath, directory, spine) : '',
        subitems: []
      }
      budget.entries -= 1
      budget.bytes -= 3 * (entry.id.length + entry.label.length + entry.href.length) + TOC_ENTRY_OVERHEAD_BYTES
      if (budget.entries < 0 || budget.bytes < 0) throw new Error('The table of contents is too large')
      entry.subitems = tocItems(item.subitems, navPath, directory, spine, budget, depth + 1)
      return entry
    })
  }

  function relocationEvent(location) {
    return {
      type: 'relocated',
      startCfi: location.start.cfi,
      endCfi: location.end.cfi,
      progress: session && session.coarse ? sectionProgress(location.end) : Number(location.end.percentage) || 0,
      href: location.start.href || null,
      atStart: Boolean(location.atStart),
      atEnd: Boolean(location.atEnd),
      // The book's page-progression-direction, which epub.js lays the pages out by; the app turns
      // pages toward the matching edge.
      rightToLeft: Boolean(rendition && rendition.settings && rendition.settings.direction === 'rtl'),
      // Generic renderer/resize/font/reflow/scroll events NEVER borrow an active/latest command ID.
      correlation: null,
      rendererGeneration: generation
    }
  }

  function postRelocated(location) {
    if (!location || !location.start || !location.end) return
    const event = relocationEvent(location)
    const same = function (key) { return lastRelocation[key] === event[key] }
    if (lastRelocation && Object.keys(event).every(same)) return
    lastRelocation = event
    post(event)
  }

  // Progress by section, and by page within it, for a book without locations.
  function sectionProgress(end) {
    const sections = Number(book && book.spine && book.spine.length) || 0
    if (!sections || typeof end.index !== 'number') return 0
    const shown = end.displayed || {}
    const within = shown.total > 0 ? Math.min(1, (Number(shown.page) || 0) / shown.total) : 0
    return Math.min(1, (end.index + within) / sections)
  }

  function postCurrentLocation() {
    if (!rendition || displaying) return
    const location = rendition.currentLocation()
    // A promise while the view isn't laid out yet; a later `relocated` reports it.
    if (location && typeof location.then !== 'function') postRelocated(location)
  }

  function validSettings(next) {
    if (!next || typeof next !== 'object' || !next.themeRules || typeof next.themeRules !== 'object') {
      throw new Error('Invalid settings')
    }
    if (next.fontFamily !== undefined && FONT_FAMILIES.indexOf(next.fontFamily) === -1) {
      throw new Error('Invalid settings: fontFamily')
    }
    return next
  }

  // The column gap in CSS pixels (the Duo hinge), or `undefined` for epub.js's own (a twelfth of
  // the width): epub.js lays out with no gap at all for `0`.
  function columnGap(next) {
    const gap = Number(next.gap)
    return gap > 0 ? gap : undefined
  }

  // The extra margin on each side, percent of the reader's width (ReaderSettings.margins). It's
  // padding on the viewer, which epub.js takes off the width it lays pages out in, so epub.js's own
  // margins and column gap (the Duo hinge, which stays centred) are kept; `0` adds nothing.
  function pageMargin(next) {
    const margin = Number(next.margins)
    return margin > 0 && margin < 50 ? margin : 0
  }

  // epub.js shows a spread from `minSpreadWidth` of its own width, which the margins narrow. The
  // threshold is scaled by the same margin, so epub.js's choice agrees with the spread native decided
  // (ReaderSpreadPolicy, which sends `none` for a single page) exactly as it did without margins.
  function minSpreadWidth() {
    return Math.floor((MIN_SPREAD_WIDTH * (100 - 2 * pageMargin(settings))) / 100)
  }

  function applyMargins(shown) {
    const margin = pageMargin(settings)
    if (margin === appliedMargin) return
    appliedMargin = margin
    const viewer = document.getElementById('viewer')
    viewer.style.paddingLeft = viewer.style.paddingRight = margin ? margin + '%' : ''
    // Lays the pages out again in the new width, as a window resize does (once epub.js is showing).
    if (shown.manager && shown.manager.stage) shown.resize()
  }

  function applySettings(next) {
    settings = validSettings(next)
    if (!rendition) return
    // An immutable projection of exact validated ReaderTheme keys/string values; only key order
    // is canonicalized. Unknown rule shapes never reuse an installation.
    const key = bindingReaderTheme() ? JSON.stringify(Object.keys(settings.themeRules).sort().map(selector => [
      selector, Object.keys(settings.themeRules[selector]).sort().map(name => [name, settings.themeRules[selector][name]])
    ])) : null
    if (key === null || session.themeRulesKey !== key) {
      session.themeRulesKey = null
      rendition.themes.register('abs', settings.themeRules)
      rendition.themes.select('abs')
      session.themeRulesKey = key
    }
    rendition.themes.fontSize((Number(settings.fontScale) || 100) + '%')
    // As the legacy reader does: the font overrides the book's own (`!important`).
    if (settings.fontFamily) {
      rendition.themes.font(settings.fontFamily)
      session.fontApplied = true
    } else if (session.fontApplied) {
      rendition.themes.removeOverride('font-family')
      restoreBookFonts(rendition)
      session.fontApplied = false
    }
    const gap = columnGap(settings)
    rendition.settings.gap = gap
    if (rendition.manager) rendition.manager.settings.gap = gap
    applySpread(rendition)
    applyMargins(rendition)
  }

  function applySpread(shown) {
    shown.spread(settings.spread === 'none' ? 'none' : 'auto', minSpreadWidth())
  }

  // Keeps a section's inline font (a spine content hook, before epub.js applies any override).
  function keepBookFont(section) {
    const body = section.querySelector('body')
    const value = body && body.style && body.style.getPropertyValue('font-family')
    if (value) body.setAttribute(BOOK_FONT, value + '|' + body.style.getPropertyPriority('font-family'))
  }

  // epub.js's `removeOverride` deletes each section's inline font, its own included; put it back.
  function restoreBookFonts(shown) {
    shown.getContents().forEach(function (contents) {
      const kept = contents.content && contents.content.getAttribute(BOOK_FONT)
      if (!kept) return
      const split = kept.lastIndexOf('|')
      contents.content.style.setProperty('font-family', kept.slice(0, split), kept.slice(split + 1))
    })
  }

  function closeBook() {
    // Settle what's awaiting the old book first: epub.js's destroy can leave its displays pending.
    if (session) {
      session.themeRulesKey = null
      clearViewBinding(session)
      clearPreparationBinding(session)
      session.close()
    }
    session = null
    if (book) {
      if (book.releaseBlobs) book.releaseBlobs()
      book.destroy()
    }
    book = null
    rendition = null
    lastRelocation = null
    displaying = false
  }

  // epub.js shows each section in a frame sandboxed without scripts (`allowScriptedContent: false`),
  // and WebKit runs no event listener for an event in such a frame, this page's included. So taps,
  // clicks and swipes on the book's text never reach epub.js or this page: the app recognizes them
  // natively and hands them in (`tap`, `swipe`), with `touchBegan` as each touch or click starts.
  // Points are in the reader's viewport, in CSS pixels.

  // Whether text was selected as the latest touch began: a tap or swipe that ends a selection (iOS
  // clears it as the tap lands) is the selection's, not a page turn.
  let selectedAtTouch = false

  // Whether text is selected on the page or in a section's frame.
  function hasSelection() {
    const views = [window]
    document.querySelectorAll('.epub-container iframe').forEach(function (frame) {
      if (frame.contentWindow) views.push(frame.contentWindow)
    })
    return views.some(function (view) {
      const selection = view.getSelection && view.getSelection()
      return Boolean(selection && !selection.isCollapsed)
    })
  }

  // The section frame at a point in the reader, if a section is there.
  function sectionAt(x, y) {
    const hit = document.elementFromPoint(x, y)
    return hit && hit.tagName === 'IFRAME' && hit.closest('.epub-container') ? hit : null
  }

  // The element at a point in the reader, inside a section's frame if that's where it is.
  function elementAt(x, y) {
    const hit = document.elementFromPoint(x, y)
    const frame = hit && hit.tagName === 'IFRAME' ? hit : null
    if (!frame || !frame.contentDocument) return hit
    const bounds = frame.getBoundingClientRect()
    return frame.contentDocument.elementFromPoint(x - bounds.left, y - bounds.top) || hit
  }

  // A tap or click at a point in the reader, on a section or in the margins. One on a link or that
  // ends a selection is the book's, not a page turn or a toolbar toggle.
  function onTap(x, y) {
    interruptCommandResult()
    cancelPreparation()
    const selected = selectedAtTouch || hasSelection()
    selectedAtTouch = false
    if (!rendition || selected) return
    const target = elementAt(x, y)
    if (target && typeof target.closest === 'function' && target.closest('a, area, [role="link"]')) return
    postTap(x, y)
  }

  // A tap at a point in the page, as a fraction of its width and height.
  function postTap(x, y) {
    const clamp = function (value) {
      return Math.min(1, Math.max(0, value))
    }
    post({ type: 'tap', x: clamp(x / window.innerWidth), y: clamp(y / window.innerHeight) })
  }

  // A swipe on a section, handed to epub.js's snapper (`snap: true`) as the touches it would have
  // heard, so it turns the page with its own distance, speed and direction rules. Only one starting
  // on a section's frame, and not one that starts with text selected (dragging the selection);
  // elsewhere, the touches reach this page itself (`onMarginTouch`) or the snapper's scroller.
  let swiping = false
  function onSwipe(phase, x, y) {
    interruptCommandResult()
    cancelPreparation()
    const snapper = rendition && rendition.manager && rendition.manager.snapper
    if (phase === 'start') {
      const selected = selectedAtTouch || hasSelection()
      selectedAtTouch = false
      swiping = Boolean(snapper && snapper._onTouchStart && !selected && sectionAt(x, y))
    }
    if (!swiping || !snapper) return
    const touches = phase === 'start' || phase === 'move' ? [{ screenX: x, screenY: y, clientX: x, clientY: y }] : []
    const type = { start: 'touchstart', move: 'touchmove', end: 'touchend', cancel: 'touchcancel' }[phase]
    if (phase === 'end' || phase === 'cancel') swiping = false
    if (type) toSnapper(snapper, type, { type: type, touches: touches })
  }

  // A swipe that starts in the margins, outside epub.js's container and its sections' frames. It's
  // handed to the snapper, so it turns the page with the same rules as a swipe on the page. A
  // touch's later events target the element it started on, so a swipe from the page isn't handled
  // twice. Only once the snapper listens itself (paginated, with touch), so the margins swipe
  // exactly when the page does.
  function onMarginTouch(event) {
    interruptCommandResult()
    cancelPreparation()
    if (!rendition) return
    const target = event.target
    if (target && typeof target.closest === 'function' && target.closest('.epub-container')) return
    const snapper = rendition.manager && rendition.manager.snapper
    if (!snapper || !snapper._onTouchStart) return
    toSnapper(snapper, event.type, event)
  }

  // Hands a touch to the snapper. A cancelled touch (the system took it, as near the screen's edges)
  // goes back to the page it started on. The snapper's moves scroll the pages with the finger, and
  // its snap goes to the page nearest where they are, so past halfway it would turn; the start's
  // page is put back instead, and the touch forgotten, which the snapper otherwise keeps for the
  // next swipe.
  let touchStartOffset
  // How far a touch can move, in CSS pixels, and still be a tap (UIKit's tap allows about as much).
  // CSS pixels are UIKit points only because the reader can't be zoomed.
  const tapSlop = 10
  function toSnapper(snapper, type, event) {
    if (type === 'touchstart') {
      if (snapper.startTouchX === undefined) touchStartOffset = snapperPageOffset(snapper)
      snapper.onTouchStart(event)
    } else if (type === 'touchmove') snapper.onTouchMove(event)
    else if (type === 'touchend') {
      // A tap, not a swipe: the snapper's snap would animate back to the start's page over the
      // turn the tap asks for (`tap`), so the touch is just put back and forgotten.
      if (Math.abs(snapper.endTouchX - snapper.startTouchX) < tapSlop) return cancelTouch(snapper)
      touchStartOffset = undefined
      snapper.onTouchEnd(event)
    } else if (type === 'touchcancel') cancelTouch(snapper)
  }

  // The offset of the page the snapper's scroller shows, or is nearest to while it moves.
  function snapperPageOffset(snapper) {
    const width = snapper.layout.pageWidth * snapper.layout.divisor
    const left = snapper.fullsize ? window.scrollX : snapper.scroller.scrollLeft
    return width > 0 ? Math.round(left / width) * width : left
  }

  // Puts the scroller back on the cancelled touch's starting page, as the snapper's own end does
  // without its snap, and clears the touch.
  function cancelTouch(snapper) {
    const start = touchStartOffset
    touchStartOffset = undefined
    if (snapper.startTouchX === undefined) return
    if (start !== undefined) {
      snapper.scrollTo(start, 0)
      snapper.scrollLeft = start
    }
    if (snapper.fullsize) snapper.disableScroll()
    snapper.touchCanceler = false
    snapper.startTouchX = snapper.startTouchY = snapper.startTime = undefined
    snapper.endTouchX = snapper.endTouchY = snapper.endTime = undefined
  }

  // How many bytes `entry` inflates to, failing once that passes `limit`.
  function inflatedSize(entry, limit) {
    return new Promise(function (resolve, reject) {
      let size = 0
      let settled = false
      const stream = entry.internalStream('uint8array')
      stream
        .on('data', function (chunk) {
          if (settled) return
          size += chunk.length
          if (size <= limit) return
          settled = true
          stream.pause()
          reject(new Error('The book expands beyond what the reader can open'))
        })
        .on('error', function (error) {
          if (!settled) reject(error)
          settled = true
        })
        .on('end', function () {
          if (!settled) resolve(size)
          settled = true
        })
        .resume()
    })
  }

  // JSZip 3.10.1 trusts the archive's directory: a ZIP64 record with a negative length loops it
  // forever, and many entries can share one long local name. This walks the directory first,
  // bounded, and fails on anything out of bounds. Lengths read unsigned and every step moves on.
  function checkArchive(data) {
    const view = new DataView(data)
    const fail = function () {
      throw new Error('The book is not an archive the reader can open')
    }
    const u16 = function (at) {
      return view.getUint16(at, true)
    }
    const u32 = function (at) {
      return view.getUint32(at, true)
    }
    // The end record: 22 bytes, then a comment of up to 65,535; JSZip takes the last one.
    let end = view.byteLength - 22
    const earliest = Math.max(0, view.byteLength - 65557)
    while (end >= earliest && u32(end) !== 0x06054b50) end--
    if (end < earliest) fail()
    // All-ones fields mean ZIP64, which a book within the expansion limits never needs.
    for (const at of [4, 6, 8, 10]) if (u16(end + at) === 0xffff) fail()
    const start = u32(end + 16)
    if (u32(end + 12) === 0xffffffff || start === 0xffffffff || start + u32(end + 12) !== end) fail()

    let entries = 0
    let metadata = 0
    for (let at = start; at < end; entries++) {
      if (entries >= MAX_ENTRIES || at + 46 > end || u32(at) !== 0x02014b50) fail()
      const compressedSize = u32(at + 20)
      const name = u16(at + 28)
      const extra = u16(at + 30)
      const comment = u16(at + 32)
      const local = u32(at + 42)
      if ([compressedSize, u32(at + 24), local].indexOf(0xffffffff) !== -1 || u16(at + 34) === 0xffff) fail()
      const next = at + 46 + name + extra + comment
      if (next > end) fail()
      // Each extra field record must fit in the extra field.
      const extraEnd = at + 46 + name + extra
      for (let field = at + 46 + name; field + 4 <= extraEnd; field += 4 + u16(field + 2)) {
        if (field + 4 + u16(field + 2) > extraEnd) fail()
      }
      // The local header, its name and extra field, and the data must lie before the directory.
      if (local + 30 > start || u32(local) !== 0x04034b50) fail()
      const localName = u16(local + 26)
      const localExtra = u16(local + 28)
      if (local + 30 + localName + localExtra + compressedSize > start) fail()
      metadata += name + extra + comment + localName + localExtra
      if (metadata > MAX_METADATA_BYTES) fail()
      at = next
    }
  }

  // Fails when the archive inflates past the limits, before epub.js inflates any of it.
  async function checkExpansion(data) {
    checkArchive(data)
    const zip = await window.JSZip.loadAsync(data)
    let total = 0
    for (const entry of Object.values(zip.files)) {
      if (entry.dir) continue
      total += await inflatedSize(entry, Math.min(MAX_ENTRY_BYTES, MAX_BOOK_BYTES - total))
    }
  }

  // A pattern matching any of `urls`, longest first.
  function alternation(urls) {
    return urls
      .slice()
      .sort(function (a, b) {
        return b.length - a.length
      })
      .map(function (url) {
        return url.replace(/[-[\]{}()*+?.,\\^$|#\s]/g, '\\$&')
      })
      .join('|')
  }

  // Every URL in `content` swapped for its replacement in one pass, longest first. epub.js swaps
  // each in turn over the whole text, so a later URL also matches inside the blob URLs an earlier
  // one put in, and the text grows exponentially with the assets a book lists. `null` once the
  // swaps would add more than the rewrite budget, or `allowance` if less.
  function substituteOnce(content, urls, replacements, allowance) {
    const swaps = new Map()
    urls.forEach(function (url, index) {
      if (url && replacements[index] && !swaps.has(url)) swaps.set(url, replacements[index])
    })
    if (swaps.size === 0) return content
    const pattern = alternation(Array.from(swaps.keys()))
    // Tests lower the budget.
    const budget = Math.min(Number(window.absReaderRewriteBudget) || MAX_REWRITE_GROWTH, allowance ?? Infinity)
    const overBudget = new Error('Over the rewrite budget')
    let growth = 0
    try {
      return content.replace(new RegExp(pattern, 'g'), function (url) {
        const swap = swaps.get(url)
        growth += swap.length - url.length
        if (growth > budget) throw overBudget
        return swap
      })
    } catch (error) {
      if (error === overBudget) return null
      throw error
    }
  }

  // Wraps the book's unpacking, which epub.js does once the package loads: refuses an asset listed
  // twice (epub.js copies each listing out of the archive at once, past the size limits), and
  // swaps epub.js's sections' and style sheets' URL substitution for `substituteOnce`. epub.js
  // drops an asset that failed to load from `replacementUrls`, shifting the later ones onto the
  // wrong URLs, so the replacements come from the archive's cache and the rewritten style sheets.
  function guardResources(opening) {
    const unpack = opening.unpack
    opening.unpack = function (packaging) {
      const assets = new Set()
      for (const item of Object.values(packaging.manifest || {})) {
        if (!item.href || item.type === 'application/xhtml+xml' || item.type === 'text/html') continue
        let path = this.resolve(item.href)
        try {
          path = decodeURIComponent(path)
        } catch (error) {}
        // epub.js reports any failure to open as "Cannot load book"; `open` says why.
        if (assets.has(path)) throw (this.refusal = new Error('The book lists a file more than once'))
        assets.add(path)
      }
      // epub.js's destroy revokes none of the blob URLs it makes for assets; the bridge revokes
      // them, and its own style sheets', when the book closes (or once made, if it has closed).
      const blobs = new Set()
      let released = false
      const keep = function (url) {
        if (typeof url !== 'string') return url
        if (released) URL.revokeObjectURL(url)
        else blobs.add(url)
        return url
      }
      this.releaseBlobs = function () {
        released = true
        blobs.forEach(function (url) {
          URL.revokeObjectURL(url)
        })
        blobs.clear()
      }
      const archive = this.archive
      const createUrl = archive.createUrl
      archive.createUrl = function (url, options) {
        return createUrl.call(this, url, options).then(keep)
      }
      const unpacked = unpack.call(this, packaging)
      const resources = this.resources
      const sheets = new Map()
      // Tests lower what the book's style sheets may grow by in all.
      let sheetsAllowance = Number(window.absReaderSheetsRewriteBudget) || MAX_REWRITE_GROWTH
      const replacements = function () {
        return resources.urls.map(function (href) {
          return sheets.get(href) || resources.settings.archive.urlCache[resources.settings.resolver(href)]
        })
      }
      resources.substitute = function (content, url) {
        const replaced = substituteOnce(content, url ? this.relativeTo(url) : this.urls, replacements())
        return replaced === null ? content : replaced
      }
      const rewrite = function (href, css) {
        const absolute = resources.settings.resolver(href)
        const replaced = substituteOnce(css, resources.relativeTo(absolute), replacements(), sheetsAllowance)
        if (replaced !== null) sheetsAllowance -= replaced.length - css.length
        // Over the budget, an empty sheet: with none, `replacements()` would use the original.
        const body = replaced === null ? '' : replaced
        sheets.set(href, keep(URL.createObjectURL(new Blob([body], { type: 'text/css' }))))
      }
      // The other style sheets `css` (at `href`) refers to. Its URLs are matched as `rewrite`
      // matches them, every asset with a replacement (`available`) or still to be rewritten
      // longest first, so a longer asset path starting with a sheet's isn't taken for that sheet.
      const referenced = function (href, css, texts, available) {
        const relative = resources.relativeTo(resources.settings.resolver(href))
        const byURL = new Map()
        resources.urls.forEach(function (other, index) {
          const url = relative[index]
          if (url && !byURL.has(url) && (available[index] || texts.has(other))) byURL.set(url, other)
        })
        if (byURL.size === 0) return []
        const found = new Set()
        for (const match of css.matchAll(new RegExp(alternation(Array.from(byURL.keys())), 'g'))) {
          const other = byURL.get(match[0])
          if (other !== href && texts.has(other)) found.add(other)
        }
        return Array.from(found)
      }
      // epub.js rewrites the style sheets all at once, so a sheet importing another could get that
      // sheet's original, whose relative URLs don't resolve from a blob. Instead they're all
      // rewritten once, each after the sheets it refers to; in a cycle, the sheet that closes it
      // gets the other's original. Iterative, so a long chain of imports can't overflow the stack.
      let rewriting
      const rewriteSheets = function () {
        if (rewriting) return rewriting
        const hrefs = (resources.cssUrls || []).filter(function (href) {
          return href.charAt(0) !== '/'
        })
        const reads = hrefs.map(function (href) {
          const text = resources.settings.archive.getText(resources.settings.resolver(href))
          return text
            ? text.then(
                function (css) {
                  return [href, css]
                },
                function () {
                  return undefined
                }
              )
            : undefined
        })
        rewriting = Promise.all(reads).then(function (read) {
          const texts = new Map(read.filter(Boolean))
          const available = replacements()
          const seen = new Set()
          texts.forEach(function (css, root) {
            if (seen.has(root)) return
            seen.add(root)
            const stack = [{ href: root, refs: referenced(root, css, texts, available) }]
            while (stack.length > 0) {
              const top = stack[stack.length - 1]
              const next = top.refs.find(function (href) {
                return !seen.has(href)
              })
              if (next === undefined) {
                stack.pop()
                rewrite(top.href, texts.get(top.href))
              } else {
                seen.add(next)
                stack.push({ href: next, refs: referenced(next, texts.get(next), texts, available) })
              }
            }
          })
        })
        return rewriting
      }
      // As epub.js's own, which `replaceCss` calls once the assets' blob URLs exist.
      resources.createCssFile = function (href) {
        return rewriteSheets().then(function () {
          return sheets.get(href)
        })
      }
      return unpacked
    }
  }

  async function fetchBook(url) {
    const response = await fetch(url)
    if (!response.ok) throw new Error('The book could not be loaded (HTTP ' + response.status + ')')
    return response.arrayBuffer()
  }

  function withDeadline(promise, milliseconds, message) {
    let timer
    const deadline = new Promise(function (resolve, reject) {
      timer = setTimeout(function () {
        reject(new Error(message))
      }, milliseconds)
    })
    return Promise.race([promise, deadline]).finally(function () {
      clearTimeout(timer)
    })
  }

  // epub.js leaves a section that failed to display holding its queue, so `next` and `prev` would
  // wait for good; settling the failed display lets the queue move on.
  function releaseQueue(shown) {
    if (shown.displaying) shown.displaying.resolve()
  }

  // Displays `target`. epub.js reports a section it can't render only as `displayerror` and leaves
  // `display`'s promise pending, so this settles on either, or on the book being closed. The event
  // doesn't say whose display failed, so a book's displays run one at a time.
  async function display(current, shown, target) {
    const previous = current.lastDisplay
    let finished
    current.lastDisplay = new Promise(function (resolve) {
      finished = resolve
    })
    let onError
    const failed = new Promise(function (resolve, reject) {
      onError = reject
    })
    current.pendingDisplays += 1
    try {
      await Promise.race([previous, current.closed])
      shown.on('displayerror', onError)
      const show = shown.unqueuedDisplay || shown.display
      return await Promise.race([show.call(shown, target), failed, current.closed])
    } catch (error) {
      releaseQueue(shown)
      throw error
    } finally {
      current.pendingDisplays -= 1
      shown.off('displayerror', onError)
      finished()
    }
  }

  // Locations cached by an earlier `locationsReady`: a JSON array of CFIs, or nothing usable.
  // epub.js's `load` keeps whatever parses, even `null`, and then can't display.
  function cachedLocations(value) {
    try {
      const parsed = JSON.parse(String(value))
      const valid = Array.isArray(parsed) && parsed.length > 0
      if (valid && parsed.every(function (cfi) { return typeof cfi === 'string' })) return parsed
    } catch (error) {
      return null
    }
    return null
  }

  async function open(command, context) {
    const bindingRequested = armSourceBinding
    armSourceBinding = false
    const url = String(command.url || '')
    if (url.indexOf(BOOK_URL_PREFIX) !== 0) throw new Error('Not a book URL')
    const opening = validSettings(command.settings)
    closeBook()
    settings = opening
    session = newSession()
    const state = session
    const current = ++generation
    context.generation = current
    context.state = state
    context.revision = ++state.commandRevision
    context.viewEpoch = state.viewEpoch
    state.openContext = context.metadata
    Object.freeze(context)
    const isCurrent = function () {
      return current === generation
    }

    let data
    try {
      data = await fetchBook(url)
      if (!isCurrent()) return
      await checkExpansion(data)
    } catch (error) {
      throw Object.assign(asError(error), { phase: 'open' })
    }
    if (!isCurrent()) return

    book = window.ePub(data, { openAs: 'binary' })
    guardResources(book)
    book.spine.hooks.content.register(keepBookFont)
    // A book that fails to load leaves `opened` pending for good; epub.js only says `openFailed`.
    const failed = new Promise(function (resolve, reject) {
      book.on('openFailed', reject)
    })
    rendition = book.renderTo('viewer', {
      width: '100%',
      height: '100%',
      spread: settings.spread === 'none' ? 'none' : 'auto',
      minSpreadWidth: minSpreadWidth(),
      allowScriptedContent: false,
      // The legacy app's and web client's layout (ADR 0008).
      flow: 'paginated',
      manager: 'continuous',
      snap: true,
      gap: columnGap(settings)
    })
    const opened = book
    const shown = rendition
    // epub.js displays on its own too (a link, a resize, a layout change). Those wait their turn
    // behind the bridge's, so a `displayerror` reaches the display it belongs to; theirs is posted.
    shown.unqueuedDisplay = shown.display
    shown.display = function (target) {
      if (isCurrent()) interruptCommandResult()
      return display(state, shown, target).catch(function (error) {
        if (isCurrent()) postError('display', error)
      })
    }
    applySettings(settings)

    shown.on('displayed', function () {
      // From the legacy reader: epub.js's snapper misreads a fractional scrollLeft as off a page.
      const snapper = shown.manager && shown.manager.snapper
      if (!snapper) return
      snapper.needsSnap = function () {
        const left = Math.round(this.scrollLeft)
        const snapWidth = this.layout.pageWidth * this.layout.divisor
        return left % snapWidth !== 0
      }
    })
    shown.on('relocated', function (location) {
      if (isCurrent() && !displaying) postRelocated(location)
    })
    shown.on('resized', function () { if (isCurrent()) interruptCommandResult() })
    shown.on('layout', function () { if (isCurrent()) interruptCommandResult() })
    shown.on('displayerror', function (error) {
      // One of epub.js's own displays (a command's display reports its failure itself).
      if (!isCurrent() || state.pendingDisplays > 0) return
      releaseQueue(shown)
      postError('display', error)
    })

    // epub.js never settles the table of contents when the book's navigation document is missing.
    // Tests shorten the deadline: WebKit throttles the timers of a page that isn't on screen.
    const navigationTimeout = Number(window.absReaderNavigationTimeoutMs) || NAVIGATION_TIMEOUT_MS
    withDeadline(opened.loaded.navigation, navigationTimeout, 'The table of contents did not load')
      .then(function (navigation) {
        const packaging = opened.packaging || {}
        const navPath = packaging.navPath || packaging.ncxPath
        const directory = opened.path && opened.path.directory
        const limit = Number(window.absReaderTOCMaxBytes) || MAX_TOC_BYTES
        const budget = { bytes: limit, entries: Number(window.absReaderTOCMaxEntries) || MAX_TOC_ENTRIES }
        const spine = spineHrefs(opened, directory)
        const event = { type: 'toc', items: tocItems(navigation && navigation.toc, navPath, directory, spine, budget, 0) }
        // Within the budget, so this is small; it catches what the estimate doesn't (a control
        // character is escaped to six bytes).
        if (new TextEncoder().encode(JSON.stringify(event)).length > limit) {
          throw new Error('The table of contents is too large')
        }
        if (isCurrent()) post(event)
      })
      .catch(function (error) {
        if (isCurrent()) postError('toc', error)
      })

    try {
      // Not `ready`: that also waits for the table of contents.
      await Promise.race([opened.opened, failed, state.closed])
      // epub.js's start takes the book's `rendition:spread` over ours; the reader's setting wins.
      await Promise.race([shown.started, failed, state.closed])
    } catch (error) {
      throw Object.assign(asError(opened.refusal || error), { phase: 'open' })
    }
    if (!isCurrent()) return
    // Metadata only: ordinary opens do not inspect, retain or extract section text.
    state.preparationOwner = preparationOwner(opened, shown)
    if (bindingRequested) installViewBinding(opened, shown, state)
    else installPreparationBinding(opened, shown, state)
    applySpread(shown)

    let target
    if (command.location) {
      try {
        if (opened.spine.get(command.location)) target = command.location
      } catch (error) {
        target = undefined
      }
    }

    let locationsLoaded = false
    const cached = command.locations ? cachedLocations(command.locations) : null
    if (cached) {
      try {
        opened.locations.load(cached)
        locationsLoaded = opened.locations.length() > 0
      } catch (error) {
        locationsLoaded = false
      }
    }

    // epub.js reads the page list on every relocation but only sets it once navigation loads, which
    // a missing navigation document never does; a later load still replaces this empty one.
    if (!opened.pageList) {
      opened.pageList = {
        pages: [],
        locations: [],
        pageFromCfi: function () {
          return -1
        },
        destroy: function () {}
      }
    }

    displaying = true
    try {
      // As the legacy reader does: the first display can land a page off, the second settles it.
      await display(state, shown, target)
      if (isCurrent()) await display(state, shown, target)
    } catch (error) {
      throw Object.assign(asError(error), { phase: 'display' })
    } finally {
      if (isCurrent()) displaying = false
    }
    if (!isCurrent()) return
    postCurrentLocation()

    if (!locationsLoaded) generateLocations(opened, state, isCurrent)
  }

  // About how many characters epub.js's locations for a section's `contents` come to, at most: one
  // range CFI per `every` characters of text, each holding the CFI base and the paths to its start
  // and end text (every ancestor's step, with its id), each no longer than the section's longest.
  // One walk of the section, as epub.js's parse.
  function projectedLocations(contents, cfiBase, every) {
    const doc = contents && contents.ownerDocument
    const body = doc && doc.getElementsByTagName('body')[0]
    if (!body || !(every > 0)) return 0
    const paths = new Map([[body, 3 + (body.id ? body.id.length + 2 : 0)]])
    const children = new Map()
    const base = String(cfiBase || '').length + 32
    const walker = doc.createTreeWalker(body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT)
    let ranges = 0
    let counter = 0
    let longest = 0
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const parent = paths.get(node.parentNode) || 0
      const index = (children.get(node.parentNode) || 0) + 1
      children.set(node.parentNode, index)
      if (node.nodeType === Node.ELEMENT_NODE) {
        paths.set(node, parent + 1 + String(index * 2).length + (node.id ? node.id.length + 2 : 0))
      } else if (node.textContent.trim().length > 0) {
        ranges += Math.floor((counter + node.length) / every)
        counter = (counter + node.length) % every
        longest = Math.max(longest, parent)
      }
    }
    // The text after the last full one ends a final range.
    return (ranges + (counter > 0 ? 1 : 0)) * (base + 2 * (longest + 16))
  }

  // Generates the book's locations within the limits, falling back to progress by section.
  function generateLocations(opened, state, isCurrent) {
    const coarse = function () {
      state.coarse = true
      postCurrentLocation()
    }
    const locations = opened.locations
    // Every location repeats its section's CFI base, which holds the spine item's id.
    const longBase = ((opened.spine && opened.spine.spineItems) || []).some(function (item) {
      return String(item.cfiBase || '').length > MAX_LOCATION_BASE
    })
    if ((Number(opened.spine.length) || 0) > MAX_LOCATION_SECTIONS || longBase) return coarse()
    let abandoned = false
    let deadline
    // Stops the sections still queued (the one in progress finishes) and keeps nothing.
    const abandon = function () {
      if (abandoned) return
      abandoned = true
      clearTimeout(deadline)
      if (locations && locations.q) locations.q.stop()
      if (isCurrent()) coarse()
    }
    // Tests shorten the deadline and lower the output limit.
    deadline = setTimeout(abandon, Number(window.absReaderLocationsTimeoutMs) || LOCATIONS_TIMEOUT_MS)
    const limit = Number(window.absReaderLocationsMaxCharacters) || MAX_LOCATIONS_CHARACTERS
    let size = 0
    const parse = locations.parse
    // epub.js builds a section's locations in one go, so what they'd come to is projected first.
    locations.parse = function (contents, cfiBase, chars) {
      if (abandoned || size + projectedLocations(contents, cfiBase, chars || this.break) > limit) {
        abandon()
        return []
      }
      const parsed = parse.apply(this, arguments)
      parsed.forEach(function (cfi) {
        size += String(cfi).length
      })
      if (size <= limit) return parsed
      abandon()
      return []
    }
    locations
      .generate()
      .then(function () {
        if (abandoned || !isCurrent()) return
        post({ type: 'locationsReady', locations: locations.save() })
        // The percentage was 0 until the locations existed.
        postCurrentLocation()
      })
      .catch(function (error) {
        if (!abandoned && isCurrent()) postError('locations', error)
      })
      .finally(function () {
        clearTimeout(deadline)
      })
  }

  function asError(error) {
    return error instanceof Error ? error : new Error(String(error))
  }

  // This is a rejection-only historical observation, not text, visibility or authorization.
  // One opt-in open may retain at most one bounded actual view-load payload and its DOM.
  function releaseViewBindingData(binding) {
    // Candidates borrow frame/onload provenance; only their document observer is owned.
    const candidate = binding.slot === 'preparationCandidate'
    if (!candidate && binding.frameObserver) binding.frameObserver.disconnect()
    if (binding.documentObserver) binding.documentObserver.disconnect()
    binding.documentObserver = null
    if (!candidate && binding.frame && binding.onload && binding.frame.onload === binding.onload) {
      binding.frame.onload = binding.originalOnload
    }
    binding.payload = binding.expected = binding.baseline = binding.document = null
    binding.onload = binding.originalOnload = null
  }

  function clearViewBinding(state) {
    const binding = state && state.viewBinding
    if (binding) {
      releaseViewBindingData(binding)
      if (binding.attachmentObserver) binding.attachmentObserver.disconnect()
    }
    if (state) state.viewBinding = null
  }

  function rejectViewBinding(binding, status) {
    releaseViewBindingData(binding)
    binding.status = status
  }

  function bindingTreeSize(root) {
    if (!root || !root.ownerDocument) return null
    const walker = root.ownerDocument.createTreeWalker(root, NodeFilter.SHOW_ALL)
    let nodes = 0
    let units = 0
    const depths = new Map([[root, 0]])
    for (let node = walker.currentNode; node; node = walker.nextNode()) {
      if (++nodes > 4096) return null
      if (node !== root) {
        const depth = (depths.get(node.parentNode) || 0) + 1
        if (depth > 128) return null
        depths.set(node, depth)
      }
      if (node.nodeType === Node.ELEMENT_NODE) {
        units += node.localName.length
        for (const attr of node.attributes) {
          if (++nodes > 4096) return null
          units += attr.name.length + attr.value.length
          if (units > 65536) return null
        }
      } else if (node.nodeType === Node.TEXT_NODE || node.nodeType === Node.COMMENT_NODE) {
        units += node.length
      } else {
        return null
      }
      if (units > 65536) return null
    }
    return { nodes: nodes, units: units }
  }

  // Refuse active elements and attributes *before* DOMParser sees the payload. Some inert
  // documents can still load resources. XMLSerializer escapes literal '<' in text and attributes;
  // this deliberately narrow syntax accepts only its simple XHTML serialization.
  function bindingSafeTags(payload) {
    const simple = new Set(['head', 'title', 'body', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
      'p', 'span', 'em', 'strong', 'b', 'i', 'br'])
    let tags = 0
    for (let at = payload.indexOf('<'); at !== -1; at = payload.indexOf('<', at)) {
      if (++tags > 8192) return 'limitExceeded'
      let end = at + 1
      let quote = ''
      for (; end < payload.length; end++) {
        const char = payload.charAt(end)
        if (quote) {
          if (char === quote) quote = ''
        } else if (char === '"' || char === "'") quote = char
        else if (char === '>') break
      }
      if (end === payload.length || quote) return false
      const tag = payload.slice(at, end + 1)
      const match = /^<(\/?)([a-z][a-z0-9]*)(?=[\s/>])/.exec(tag)
      if (!match) return false
      const closing = Boolean(match[1])
      const name = match[2]
      if (closing) {
        if (!(simple.has(name) || name === 'html') || !new RegExp('^</' + name + '\\s*>$').test(tag)) return false
      } else if (simple.has(name)) {
        if (!new RegExp('^<' + name + '\\s*/?>$').test(tag)) return false
      } else if (name === 'html') {
        if (!/^<html xmlns="http:\/\/www\.w3\.org\/1999\/xhtml"\s*>$/.test(tag)) return false
      } else if (name === 'base') {
        if (!/^<base href="[^"<>]*"\s*\/>$/.test(tag)) return false
      } else if (name === 'link') {
        if (!/^<link rel="canonical" href="[^"<>]*"\s*\/>$/.test(tag)) return false
      } else if (name === 'meta') {
        if (!/^<meta name="[^"<>]*" content="[^"<>]*"\s*\/>$/.test(tag)) return false
      } else return false
      at = end + 1
    }
    return true
  }

  // Parse only bounded XML with no declarations before making an inert HTML document. In
  // particular, no template, custom element, built-in control, active resource, inline handler,
  // SVG, script, style or shadow-root attribute is accepted. Do not fetch a section here.
  function bindingPayload(payload) {
    if (typeof payload !== 'string' || payload.length > 65536) return { status: 'limitExceeded' }
    if (payload.indexOf('<!') !== -1 || payload.indexOf('<?') !== -1) return { status: 'unsupported' }
    const safeTags = bindingSafeTags(payload)
    if (safeTags === 'limitExceeded') return { status: 'limitExceeded' }
    if (!safeTags) return { status: 'unsupported' }
    const xml = new DOMParser().parseFromString(payload, 'application/xhtml+xml')
    const root = xml.documentElement
    const size = bindingTreeSize(root)
    if (!size) return { status: 'limitExceeded' }
    const names = new Set(['html', 'head', 'title', 'body', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
      'p', 'span', 'em', 'strong', 'b', 'i', 'br', 'base', 'link', 'meta'])
    const walker = xml.createTreeWalker(root, NodeFilter.SHOW_ELEMENT)
    for (let node = walker.currentNode; node; node = walker.nextNode()) {
      const name = node.localName
      if (node.namespaceURI !== 'http://www.w3.org/1999/xhtml' || !names.has(name)) {
        return { status: 'unsupported' }
      }
      for (const attr of node.attributes) {
        const allowed = name === 'html' ? attr.name === 'xmlns'
          : name === 'base' ? attr.name === 'href'
          : name === 'link' ? ['rel', 'href'].includes(attr.name)
          : name === 'meta' ? ['name', 'content'].includes(attr.name) : false
        if (!allowed) return { status: 'unsupported' }
      }
      if (name === 'link' && node.getAttribute('rel') !== 'canonical') return { status: 'unsupported' }
      if (name === 'meta' && (node.getAttribute('name') || '').trim().toLowerCase() === 'viewport') return { status: 'unsupported' }
    }
    const parsed = new DOMParser().parseFromString(payload, 'text/html')
    if (!parsed.body || !parsed.head || !bindingTreeSize(parsed.documentElement)) return { status: 'unsupported' }
    return { status: 'candidate', document: parsed, size: size }
  }

  function bindingDetached(binding, records) {
    if (!binding.frame.isConnected) return true
    return records.some(function (record) {
      return Array.from(record.removedNodes).some(function (node) {
        return node === binding.frame || node === binding.view.element ||
          (node.contains && node.contains(binding.frame))
      })
    })
  }

  function bindingAssociated(state, opened, shown, binding) {
    const view = binding && binding.view
    const frame = binding && binding.frame
    return Boolean(
      session === state && book === opened && rendition === shown &&
      state[binding.slot || 'viewBinding'] === binding &&
      shown.manager && shown.manager.createView === binding.createView &&
      view && view.load === binding.load && view.destroy === binding.destroy && view.iframe === frame &&
      view.section === binding.section && opened.spine && opened.spine.get(binding.section.index) === binding.section &&
      frame && frame.isConnected && frame.getAttribute('sandbox') === 'allow-same-origin' &&
      view.settings.method === 'srcdoc' && view.document && view.document.URL === 'about:srcdoc' &&
      frame.contentDocument === view.document && view.contents && view.contents.document === view.document &&
      binding.frameObserver && binding.frameObserver.takeRecords().length === 0 && binding.attachmentObserver &&
      !bindingDetached(binding, binding.attachmentObserver.takeRecords())
    )
  }

  function bindingCurrent(state, opened, shown, binding) {
    return bindingAssociated(state, opened, shown, binding) && binding.frame.srcdoc === binding.payload &&
      binding.document && binding.view.document === binding.document && binding.frame.onload === binding.onload
  }

  // Recognize only the values generated by ReaderTheme; this does not validate the live CSSOM.
  function bindingReaderTheme() {
    const themes = {
      light: ['#000', 'rgb(255, 255, 255)'], dark: ['#fff', 'rgb(35 35 35)'],
      black: ['#fff', 'rgb(0 0 0)'], sepia: ['#5b4636', 'rgb(244, 236, 216)']
    }
    const theme = Object.prototype.hasOwnProperty.call(themes, settings.theme) && themes[settings.theme]
    const rules = settings.themeRules
    const spacing = settings.lineSpacing
    const stroke = settings.textStroke
    if (!theme || !Number.isInteger(spacing) || spacing < 100 || spacing > 300 || spacing % 5 ||
      !Number.isInteger(stroke) || stroke < 0 || stroke > 300 || stroke % 5 ||
      Object.keys(rules).length !== 2 || !rules['*'] || !rules.a ||
      Object.keys(rules['*']).length !== 4 || Object.keys(rules.a).length !== 1) return false
    return rules['*'].color === theme[0] + '!important' &&
      rules['*']['background-color'] === theme[1] + '!important' &&
      rules['*']['line-height'] === spacing + '%!important' &&
      rules['*']['-webkit-text-stroke'] === stroke / 100 + 'px ' + theme[0] + '!important' &&
      rules.a.color === theme[0] + '!important'
  }

  // These are rejection checks only. They neither prove that text is visible nor authorize capture.
  function bindingCSSOM(doc) {
    try {
      const themed = Object.keys(settings.themeRules).length !== 0
      if (themed && !bindingReaderTheme()) return 'unsupported'
      if (!doc.adoptedStyleSheets || doc.adoptedStyleSheets.length !== 0) return 'unsupported'
      const sheets = doc.styleSheets
      if (sheets.length > 2) return 'limitExceeded'
      if (sheets.length !== (themed ? 2 : 1)) return 'unsupported'
      const layout = doc.getElementById('epubjs-inserted-css-')
      const theme = doc.getElementById('epubjs-inserted-css-abs')
      if (!layout || !layout.sheet || (themed && (!theme || !theme.sheet))) return 'unsupported'
      const expected = doc.createElement('span').style
      const link = doc.createElement('span').style
      if (themed) {
        for (const key of ['color', 'background-color', 'line-height', '-webkit-text-stroke']) {
          expected.setProperty(key, settings.themeRules['*'][key].slice(0, -10), 'important')
        }
        link.setProperty('color', settings.themeRules.a.color.slice(0, -10), 'important')
      }
      let foundLayout = false, foundTheme = false, total = 0
      for (let i = 0; i < sheets.length; i++) {
        const sheet = sheets[i]
        if (sheet.disabled || sheet.href || sheet.media.mediaText !== '') return 'unsupported'
        const rules = sheet.cssRules
        if ((total += rules.length) > 16) return 'limitExceeded'
        if (rules.length !== 2) return 'unsupported'
        const isLayout = sheet === layout.sheet && !foundLayout
        const isTheme = themed && sheet === theme.sheet && !foundTheme
        if (!isLayout && !isTheme) return 'unsupported'
        if (isLayout) foundLayout = true
        if (isTheme) foundTheme = true
        const seen = new Set()
        for (let j = 0; j < rules.length; j++) {
          const rule = rules[j]
          if (rule.type !== 1 || !rule.style || rule.style.length > 12) return 'unsupported'
          const selector = rule.selectorText
          if (seen.has(selector)) return 'unsupported'
          seen.add(selector)
          if (isTheme) {
            const wanted = selector === '*' ? expected : selector === 'a' ? link : null
            if (!wanted || wanted.length !== rule.style.length) return 'unsupported'
            for (let k = 0; k < wanted.length; k++) {
              const property = wanted.item(k)
              if (rule.style.getPropertyValue(property) !== wanted.getPropertyValue(property) ||
                rule.style.getPropertyPriority(property) !== wanted.getPropertyPriority(property)) return 'unsupported'
            }
          } else {
            const count = selector === 'img' ? 5 : selector === 'svg' ? 3 : 0
            if (!count || rule.style.length !== count ||
              rule.style.getPropertyValue('break-inside') !== 'avoid' ||
              rule.style.getPropertyPriority('break-inside') !== '') return 'unsupported'
            if (selector === 'img' && (rule.style.getPropertyValue('object-fit') !== 'contain' ||
              rule.style.getPropertyPriority('object-fit') !== '' ||
              rule.style.getPropertyValue('box-sizing') !== 'border-box' ||
              rule.style.getPropertyPriority('box-sizing') !== '')) return 'unsupported'
            for (const property of ['max-width', 'max-height']) {
              const value = rule.style.getPropertyValue(property)
              if (value.length > 32 || !/^(?:\d+|\d*\.\d+)px$/.test(value) ||
                !(parseFloat(value) > 0) || parseFloat(value) > 100000 ||
                rule.style.getPropertyPriority(property) !== 'important') return 'unsupported'
            }
          }
        }
      }
      return foundLayout && (foundTheme === themed) ? 'unverified' : 'unsupported'
    } catch (error) {
      return 'unsupported'
    }
  }

  function bindingComputedStyles(doc, frame, limit) {
    try {
      if (!doc.fonts || doc.fonts.status !== 'loaded' ||
        !(frame.clientWidth > 0 && frame.clientHeight > 0 &&
          doc.documentElement.clientWidth > 0 && doc.documentElement.clientHeight > 0)) return 'unsupported'
      const display = {
        html: 'block', body: 'block', p: 'block', h1: 'block', h2: 'block', h3: 'block',
        h4: 'block', h5: 'block', h6: 'block', span: 'inline', em: 'inline',
        strong: 'inline', b: 'inline', i: 'inline', br: 'inline'
      }
      let visited = 0
      function allowed(element) {
        if (++visited > limit) return false
        const style = doc.defaultView.getComputedStyle(element)
        const prop = function (name) { return style.getPropertyValue(name) }
        const font = prop('font-size')
        if (prop('display') !== display[element.localName] || prop('visibility') !== 'visible' ||
          prop('opacity') !== '1' || prop('content-visibility') !== 'visible' ||
          prop('clip') !== 'auto' || prop('clip-path') !== 'none' ||
          prop('mask-image') !== 'none' || prop('-webkit-mask-image') !== 'none' ||
          prop('filter') !== 'none' || prop('backdrop-filter') !== 'none' ||
          prop('transform') !== 'none' || prop('rotate') !== 'none' ||
          prop('translate') !== 'none' || prop('scale') !== 'none' ||
          prop('perspective') !== 'none' || prop('animation-name') !== 'none' ||
          prop('animation-duration') !== '0s' ||
          prop('transition-duration') !== '0s' || prop('position') !== 'static' ||
          font.length > 32 || !/^(?:\d+|\d*\.\d+)px$/.test(font) || !(parseFloat(font) > 0) ||
          parseFloat(font) > 4096 || !prop('font-family')) return false
        // epub.js's root body uses auto/hidden for columns; this says nothing about off-page text.
        if (element === doc.body) {
          const width = prop('column-width')
          if (prop('overflow-x') !== 'auto' || prop('overflow-y') !== 'hidden' ||
            width.length > 32 || !/^(?:\d+|\d*\.\d+)px$/.test(width) || !(parseFloat(width) > 0)) return false
        } else if (prop('overflow-x') !== 'visible' || prop('overflow-y') !== 'visible') return false
        return true
      }
      if (!allowed(doc.documentElement)) return 'unsupported'
      const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_ELEMENT)
      for (let node = walker.currentNode; node; node = walker.nextNode()) {
        if (!allowed(node)) return visited > limit ? 'limitExceeded' : 'unsupported'
      }
      return 'unverified'
    } catch (error) {
      return 'unsupported'
    }
  }

  // Reader/epub.js may add pagination and theme markup after the frame loads. Before taking a
  // bounded baseline, require the authored body and head to remain exact and allow only the
  // generated viewport and style nodes in the narrow empty or reader-theme configurations.
  function bindingRendered(state, opened, shown, section, view, candidate) {
    const binding = candidate || state.viewBinding
    if (!binding || binding.view !== view || binding.section !== section || binding.status !== 'candidate') return
    if (!bindingCurrent(state, opened, shown, binding)) return clearViewBinding(state)
    const readerTheme = Object.keys(settings.themeRules).length !== 0
    if (readerTheme && !bindingReaderTheme()) { rejectViewBinding(binding, 'unsupported'); return }
    const doc = binding.document
    const expected = binding.expected
    const liveSize = bindingTreeSize(doc.documentElement)
    if (!liveSize) { rejectViewBinding(binding, 'limitExceeded'); return }
    if (!doc.body || !expected.body || doc.body.childNodes.length !== expected.body.childNodes.length) {
      rejectViewBinding(binding, 'unsupported'); return
    }
    for (let i = 0; i < doc.body.childNodes.length; i++) {
      if (!doc.body.childNodes[i].isEqualNode(expected.body.childNodes[i])) {
        rejectViewBinding(binding, 'unsupported'); return
      }
    }
    if (!doc.head || !expected.head ||
      doc.head.childNodes.length !== expected.head.childNodes.length + (readerTheme ? 3 : 2)) {
      rejectViewBinding(binding, 'unsupported'); return
    }
    for (let i = 0; i < expected.head.childNodes.length; i++) {
      if (!doc.head.childNodes[i].isEqualNode(expected.head.childNodes[i])) {
        rejectViewBinding(binding, 'unsupported'); return
      }
    }
    const viewport = doc.head.childNodes[expected.head.childNodes.length]
    const style = viewport && viewport.nextSibling
    const theme = style && style.nextSibling
    if (!viewport || viewport.localName !== 'meta' || viewport.getAttribute('name') !== 'viewport' ||
      viewport.attributes.length !== 2 || !viewport.hasAttribute('content') ||
      !style || style.localName !== 'style' || style.getAttribute('id') !== 'epubjs-inserted-css-' ||
      style.attributes.length !== 1 || style.childNodes.length !== 0 ||
      (readerTheme && (!theme || theme.localName !== 'style' ||
        theme.getAttribute('id') !== 'epubjs-inserted-css-abs' ||
        theme.attributes.length !== 1 || theme.childNodes.length !== 0)) ||
      doc.body.getAttribute('class') !== 'abs' ||
      Array.from(doc.body.attributes).some(function (attr) { return !['class', 'style'].includes(attr.name) })) {
      rejectViewBinding(binding, 'unsupported'); return
    }
    binding.baseline = doc.documentElement.cloneNode(true)
    binding.expected = null
    binding.documentObserver.takeRecords()
    binding.status = 'unverified'
    binding.sealed = true
  }

  // Intercept the *view's* resolved argument, not Section.output or a serialization hook. The
  // wrapper is installed only for an armed open and does not change the writer or sandbox.
  function installViewBinding(opened, shown, state) {
    const manager = shown.manager
    if (!manager || typeof manager.createView !== 'function' || !manager.View || !manager.View.prototype) return
    const create = manager.createView
    const knownLoad = manager.View.prototype.load
    const knownDestroy = manager.View.prototype.destroy
    if (typeof knownLoad !== 'function' || typeof knownDestroy !== 'function') return
    function createView() {
      const view = create.apply(this, arguments)
      if (!view || view.load !== knownLoad || view.destroy !== knownDestroy) return view
      function destroy() {
        if (state.viewBinding && state.viewBinding.view === view) clearViewBinding(state)
        return knownDestroy.apply(this, arguments)
      }
      function load(payload) {
        clearViewBinding(state)
        const frame = view.iframe
        let input
        try { input = bindingPayload(payload) } catch (error) { input = { status: 'unsupported' } }
        const binding = state.viewBinding = {
          view: view, frame: frame, section: view.section, createView: createView, load: load,
          destroy: destroy, status: input.status
        }
        if (!frame || view.settings.method !== 'srcdoc' || frame.getAttribute('sandbox') !== 'allow-same-origin') {
          clearViewBinding(state)
          return knownLoad.apply(this, arguments)
        }
        if (input.status !== 'candidate') {
          let result
          try { result = knownLoad.apply(this, arguments) } catch (error) {
            clearViewBinding(state)
            throw error
          }
          binding.frameObserver = new MutationObserver(function () {
            if (state.viewBinding === binding) clearViewBinding(state)
          })
          binding.frameObserver.observe(frame, { attributes: true, attributeFilter: ['src', 'srcdoc', 'sandbox'] })
          binding.attachmentObserver = new MutationObserver(function (records) {
            if (state.viewBinding === binding && bindingDetached(binding, records)) clearViewBinding(state)
          })
          binding.attachmentObserver.observe(document.getElementById('viewer'), { childList: true, subtree: true })
          arguments[0] = null
          payload = null
          return result
        }
        binding.payload = payload
        binding.expected = input.document
        input.document = null
        binding.sourceSize = input.size
        binding.frameObserver = new MutationObserver(function () {
          if (state.viewBinding === binding) clearViewBinding(state)
        })
        binding.frameObserver.observe(frame, { attributes: true, attributeFilter: ['src', 'srcdoc', 'sandbox'] })
        let result
        try { result = knownLoad.apply(this, arguments) } catch (error) {
          clearViewBinding(state)
          throw error
        }
        binding.frameObserver.takeRecords() // the writer's own srcdoc assignment
        const onload = frame.onload
        if (typeof onload !== 'function' || frame.srcdoc !== payload) {
          clearViewBinding(state)
          return result
        }
        binding.originalOnload = onload
        binding.attachmentObserver = new MutationObserver(function (records) {
          if (state.viewBinding === binding && bindingDetached(binding, records)) clearViewBinding(state)
        })
        binding.attachmentObserver.observe(document.getElementById('viewer'), { childList: true, subtree: true })
        binding.onload = function (event) {
          if (state.viewBinding === binding) {
            const doc = frame.contentDocument
            const size = doc && bindingTreeSize(doc.documentElement)
            if (binding.document || !size || !frame.isConnected || doc.URL !== 'about:srcdoc' ||
              frame.getAttribute('sandbox') !== 'allow-same-origin' ||
              frame.srcdoc !== binding.payload || binding.frameObserver.takeRecords().length ||
              !doc.documentElement.isEqualNode(binding.expected.documentElement)) {
              clearViewBinding(state)
            } else {
              binding.document = doc
              binding.documentObserver = new MutationObserver(function () {
                if (state.viewBinding === binding && binding.sealed &&
                  (!bindingTreeSize(doc.documentElement) || !doc.documentElement.isEqualNode(binding.baseline))) {
                  clearViewBinding(state)
                }
              })
              binding.documentObserver.observe(doc, { subtree: true, childList: true, attributes: true, characterData: true })
            }
          }
          return onload.call(this, event)
        }
        frame.onload = binding.onload
        arguments[0] = null
        payload = null
        return result
      }
      view.load = load
      view.destroy = destroy
      return view
    }
    manager.createView = createView
    function rendered(section, view) {
      try { bindingRendered(state, opened, shown, section, view) } catch (error) { clearViewBinding(state) }
    }
    shown.on('rendered', rendered)
  }

  function inspectViewBinding(limits) {
    if (!limits || !Number.isSafeInteger(limits.nodes) || limits.nodes < 1 || limits.nodes > 4096 ||
      !Number.isSafeInteger(limits.units) || limits.units < 1 || limits.units > 65536) return 'invalidLimits'
    if (!book || !rendition || !session || displaying || session.pendingDisplays) return 'unavailable'
    const views = rendition.manager && rendition.manager.views && rendition.manager.views._views
    if (!Array.isArray(views) || views.length === 0) return 'unavailable'
    if (views.length !== 1) return 'ambiguous'
    const binding = session.viewBinding
    if (!binding || binding.view !== views[0]) return 'unavailable'
    if (!bindingAssociated(session, book, rendition, binding) || !binding.view.displayed) {
      clearViewBinding(session)
      return 'unavailable'
    }
    if (binding.status !== 'unverified') return binding.status === 'candidate' ? 'unavailable' : binding.status
    if (!bindingCurrent(session, book, rendition, binding)) {
      clearViewBinding(session)
      return 'unavailable'
    }
    binding.documentObserver.takeRecords()
    const liveSize = bindingTreeSize(binding.document.documentElement)
    if (!liveSize || liveSize.nodes > limits.nodes || liveSize.units > limits.units ||
      binding.sourceSize.nodes > limits.nodes || binding.sourceSize.units > limits.units ||
      binding.payload.length > limits.units) return 'limitExceeded'
    if (!binding.document.documentElement.isEqualNode(binding.baseline)) {
      clearViewBinding(session)
      return 'unavailable'
    }
    const css = bindingCSSOM(binding.document)
    if (css !== 'unverified') return css
    const computed = bindingComputedStyles(binding.document, binding.frame, limits.nodes)
    if (computed !== 'unverified') return computed
    return 'unverified'
  }

  // Closed-world writer ownership, not protection against privileged Web Inspector/test injection.
  // Record actual bundle-owned objects BEFORE the first section display, without processing text.
  function preparationOwner(opened, shown) {
    const manager = shown.manager
    if (window.ePub !== bundledEPUB || !manager || !manager.View) return null
    const prototype = manager.View.prototype, hooks = []
    const groups = [opened.spine.hooks, shown.hooks]
    const keys = groups.map(function (group) { return Object.keys(group) })
    for (const group of groups) {
      for (const key of Object.keys(group)) {
        const hook = group[key]
        if (!hook || !Array.isArray(hook.hooks) || hook.hooks.length > 16) return null
        hooks.push({ group: group, key: key, hook: hook, functions: hook.hooks.slice() })
      }
    }
    return { manager: manager, View: manager.View, createView: manager.createView,
      load: prototype.load, onLoad: prototype.onLoad, destroy: prototype.destroy,
      opened: opened, groups: groups, keys: keys, hooks: hooks }
  }

  function preparationOwned(shown, owner) {
    if (!owner || window.ePub !== bundledEPUB || shown.manager !== owner.manager ||
      owner.manager.View !== owner.View || owner.manager.createView !== owner.wrapper ||
      owner.View.prototype.load !== owner.load || owner.View.prototype.onLoad !== owner.onLoad ||
      owner.View.prototype.destroy !== owner.destroy) return false
    if (owner.opened.spine.hooks !== owner.groups[0] || shown.hooks !== owner.groups[1] ||
      !owner.groups.every(function (group, index) {
        const keys = Object.keys(group)
        return keys.length === owner.keys[index].length && keys.every(function (key, at) { return key === owner.keys[index][at] })
      })) return false
    return owner.hooks.every(function (entry) {
      const hook = entry.group[entry.key]
      return hook === entry.hook && Array.isArray(hook.hooks) && hook.hooks.length === entry.functions.length &&
        hook.hooks.every(function (fn, index) { return fn === entry.functions[index] })
    })
  }

  let preparationEpoch = 0
  let activePreparation = null
  let preparedReceipt = null
  function cancelPreparation(requestID) {
    if (typeof requestID === 'string' && (!activePreparation || activePreparation.requestID !== requestID) &&
      (!preparedReceipt || preparedReceipt.requestID !== requestID)) return
    preparationEpoch++
    if (preparedReceipt) {
      preparedReceipt.mutations.disconnect()
      preparedReceipt.resize.disconnect()
      preparedReceipt = null
    }
  }

  function preparationView(shown) {
    const views = shown && shown.manager && shown.manager.views && shown.manager.views._views
    if (!Array.isArray(views)) return { status: 'unavailable' }
    if (views.length > 3) return { status: 'limitExceeded' }
    let current = null
    for (const view of views) {
      // Continuous-manager trim can leave destroyed placeholders in _views. They are not
      // attached documents, and must not hide a surviving view's original provenance.
      if (!view.iframe || !view.iframe.isConnected) continue
      if (current) return { status: 'ambiguous' }
      current = view
    }
    return current ? { view: current } : { status: 'unavailable' }
  }

  // Only a sealed, reader-generated viewport may receive redundant content setters. Keep
  // record history: change+revert has an old value different from the sealed/current value.
  function preparationMutationsChanged(records, viewport) {
    if (!records.length) return false
    if (!viewport || records.length > 256) return true
    for (const record of records) {
      if (record.type !== 'attributes' || record.target !== viewport.node ||
        record.attributeName !== 'content' || record.attributeNamespace !== null ||
        record.oldValue !== viewport.content || viewport.node.getAttribute('content') !== viewport.content) return true
    }
    return false
  }

  function preparationCurrent(requestID, epoch, openGeneration) {
    const receipt = preparedReceipt, metadata = receipt && receipt.metadata
    if (!receipt || receipt.requestID !== requestID || receipt.epoch !== epoch || preparationEpoch !== epoch ||
      receipt.generation !== openGeneration || generation !== openGeneration || session !== receipt.state ||
      session.preparationBindings.get(metadata.view) !== metadata ||
      preparationView(rendition).view !== metadata.view || !metadata.frame || !metadata.frame.isConnected ||
      metadata.frame.contentDocument !== metadata.document || metadata.view.document !== metadata.document ||
      metadata.view.load !== metadata.load || metadata.view.destroy !== metadata.destroy ||
      metadata.view.onLoad !== metadata.knownOnLoad ||
      metadata.frame.srcdoc !== metadata.payload || metadata.frame.getAttribute('sandbox') !== 'allow-same-origin' ||
      !preparationForeground(metadata.document)) return false
    const box = document.getElementById('viewer').getBoundingClientRect()
    if (box.width !== receipt.box.width || box.height !== receipt.box.height ||
      preparationMutationsChanged(receipt.mutations.takeRecords(), receipt.viewport)) {
      cancelPreparation()
      return false
    }
    return true
  }

  // At most three entries and 65,536 aggregate retained payload units. Never retain a rejected
  // view/payload in a second map; only its existing view wrapper owns a scalar limit flag.
  function clearPreparationBinding(state, view) {
    const bindings = state && state.preparationBindings
    if (!bindings) return
    const all = arguments.length === 1
    for (const [key, binding] of bindings) {
      if (!all && key !== view) continue
      bindings.delete(key)
      state.preparationUnits -= binding.payload.length
      if ((activePreparation && activePreparation.metadata === binding) ||
        (preparedReceipt && preparedReceipt.metadata === binding)) cancelPreparation()
      binding.frameObserver.disconnect()
      binding.attachmentObserver.disconnect()
      if (binding.frame.onload === binding.onload) binding.frame.onload = binding.originalOnload
      binding.payload = binding.document = binding.section = null
      binding.view = binding.frame = binding.onload = binding.originalOnload = null
    }
  }

  // Before consent: only original string reference/type/length and object provenance; no parse,
  // traversal, copy/hash, snapshot or CFI. Neighbour load/trim must not discard the current view.
  function installPreparationBinding(opened, shown, state) {
    const owner = state.preparationOwner
    if (!owner) return
    state.preparationBindings = new Map()
    state.preparationUnits = state.preparationLimited = 0
    function createView() {
      const view = owner.createView.apply(this, arguments)
      if (!view || view.load !== owner.load || view.onLoad !== owner.onLoad || view.destroy !== owner.destroy) return view
      let limited = false
      function forget() {
        clearPreparationBinding(state, view)
        if (limited) { state.preparationLimited--; limited = false }
      }
      function destroy() {
        forget()
        return owner.destroy.apply(this, arguments)
      }
      function load(payload) {
        forget()
        const frame = view.iframe
        let binding = null
        if (typeof payload === 'string' && (payload.length > 65536 ||
          state.preparationBindings.size >= 3 || payload.length > 65536 - state.preparationUnits)) {
          limited = true
          state.preparationLimited++
        } else if (typeof payload === 'string' && frame && view.settings.method === 'srcdoc' &&
          frame.getAttribute('sandbox') === 'allow-same-origin') {
          binding = { view: view, frame: frame, section: view.section, payload: payload,
            load: load, destroy: destroy, knownOnLoad: owner.onLoad }
        }
        let result
        try { result = owner.load.apply(this, arguments) } catch (error) { forget(); throw error }
        if (!binding) return result
        const onload = frame.onload
        if (typeof onload !== 'function') return result
        binding.originalOnload = onload
        binding.onload = function (event) {
          if (state.preparationBindings.get(view) === binding) {
            if (binding.document || !frame.isConnected || frame.getAttribute('sandbox') !== 'allow-same-origin') {
              clearPreparationBinding(state, view)
            } else binding.document = frame.contentDocument
          }
          return onload.call(this, event)
        }
        frame.onload = binding.onload
        binding.frameObserver = new MutationObserver(function () {
          if (state.preparationBindings.get(view) === binding) clearPreparationBinding(state, view)
        })
        binding.frameObserver.observe(frame, { attributes: true, attributeFilter: ['src', 'srcdoc', 'sandbox'] })
        binding.attachmentObserver = new MutationObserver(function (records) {
          if (state.preparationBindings.get(view) === binding && bindingDetached(binding, records)) {
            clearPreparationBinding(state, view)
          }
        })
        binding.attachmentObserver.observe(document.getElementById('viewer'), { childList: true, subtree: true })
        state.preparationBindings.set(view, binding)
        state.preparationUnits += payload.length
        return result
      }
      view.load = load
      view.destroy = destroy
      return view
    }
    owner.wrapper = createView
    owner.manager.createView = createView
    shown.on('resized', cancelPreparation)
    // Actual rendition relocation invalidates renderer work, unlike a progress-only native
    // postCurrentLocation refresh after locationsReady, which does not emit this event.
    shown.on('relocated', cancelPreparation)
  }

  function preparationForeground(doc) {
    return nativePreparationRAF && window.requestAnimationFrame === preparationRAF &&
      document.hidden === false && document.visibilityState === 'visible' &&
      doc && doc.hidden === false && doc.visibilityState === 'visible'
  }

  async function preparationFrames() {
    // Deadline rejects; it NEVER substitutes timers for browser animation scheduling.
    await withDeadline(new Promise(function (resolve) {
      preparationRAF(function () { preparationRAF(resolve) })
    }), 3000, 'No foreground animation frames')
  }

  // Explicit consent only; ordinary reader writers/queues/progress are NEVER changed here.
  async function prepareSection(target, requestID) {
    if (activePreparation) return { status: 'busy' }
    const state = session, opened = book, shown = rendition
    const owner = state && state.preparationOwner
    if (typeof target !== 'string' || target.length > 2048 || !target.startsWith('epubcfi(') ||
      typeof requestID !== 'string' || requestID.length < 1 || requestID.length > 64) {
      return { status: 'unavailable' }
    }
    const selected = preparationView(shown)
    if (selected.status) return { status: selected.status }
    const metadata = state && state.preparationBindings && state.preparationBindings.get(selected.view)
    if (!metadata && state && state.preparationLimited) return { status: 'limitExceeded' }
    if (!metadata || !metadata.document || displaying || state.pendingDisplays ||
      !lastRelocation || lastRelocation.startCfi !== target || !preparationForeground(metadata.document) ||
      !preparationOwned(shown, owner)) return { status: 'unavailable' }
    if (!shown._layout || shown._layout.name !== 'reflowable' || shown.settings.direction !== 'ltr' ||
      shown.settings.flow !== 'paginated') return { status: 'contentUnsupported' }
    cancelPreparation()
    const epoch = preparationEpoch, openGeneration = generation
    const intent = activePreparation = { requestID: requestID, metadata: metadata }
    const current = function () {
      return epoch === preparationEpoch && session === state && book === opened && rendition === shown &&
        state.preparationBindings.get(metadata.view) === metadata && metadata.document && metadata.view.onLoad === owner.onLoad &&
        preparationOwned(shown, owner)
    }
    let binding, mutations, resize, viewport = null, completed = false
    try {
      mutations = new MutationObserver(function (records) {
        if (preparationMutationsChanged(records, viewport)) cancelPreparation(requestID)
      })
      mutations.observe(metadata.document, {
        subtree: true, childList: true, attributes: true, characterData: true, attributeOldValue: true
      })
      const viewer = document.getElementById('viewer')
      // Compare the SAME fractional border box at intent and delivery; never compare clientWidth
      // (integer padding box) with contentRect (fractional content box). ResizeObserver still
      // invalidates size round trips by its consistent content-box entries.
      const initialBox = viewer.getBoundingClientRect()
      let contentBox = null
      resize = new ResizeObserver(function (entries) {
        for (const entry of entries) {
          const next = entry.contentRect
          const box = viewer.getBoundingClientRect()
          if (box.width !== initialBox.width || box.height !== initialBox.height ||
            (contentBox && (next.width !== contentBox.width || next.height !== contentBox.height))) cancelPreparation()
          contentBox = { width: next.width, height: next.height }
        }
      })
      resize.observe(viewer)
      await preparationFrames()
      if (!current() || preparationMutationsChanged(mutations.takeRecords(), viewport) ||
        !preparationForeground(metadata.document)) {
        return { status: 'stale' }
      }
      const selected = preparationView(shown)
      if (selected.status) return { status: selected.status }
      if (selected.view !== metadata.view) return { status: 'stale' }
      // Lexical safety and bounds BEFORE either inert parse; never an authored marker as proof.
      const input = bindingPayload(metadata.payload)
      if (input.status !== 'candidate') return { status: input.status === 'limitExceeded' ? 'limitExceeded' : 'contentUnsupported' }
      binding = state.preparationCandidate = Object.assign({}, metadata, {
        slot: 'preparationCandidate', createView: owner.wrapper, expected: input.document,
        sourceSize: input.size, status: 'candidate', documentObserver: mutations
      })
      if (!bindingCurrent(state, opened, shown, binding)) {
        clearPreparationBinding(state, metadata.view)
        return { status: 'stale' }
      }
      bindingRendered(state, opened, shown, binding.section, binding.view, binding)
      const doc = binding.document
      // These shared checks are NECESSARY, never approval via the existing diagnostic.
      if (binding.status === 'limitExceeded') return { status: 'limitExceeded' }
      if (binding.status !== 'unverified' || !binding.baseline ||
        bindingCSSOM(doc) !== 'unverified' || bindingComputedStyles(doc, binding.frame, 4096) !== 'unverified') {
        return { status: 'contentUnsupported' }
      }
      // Source forbids authored viewport metadata. bindingRendered verified this exact head
      // position and shape; CSSOM/frame checks above must succeed before the node is sealed.
      const node = doc.head.childNodes[input.document.head.childNodes.length]
      const content = node.getAttribute('content')
      if (typeof content !== 'string' || content.length > 192) return { status: 'contentUnsupported' }
      const canonical = /^width=(\d+(?:\.\d+)?), height=(\d+(?:\.\d+)?), initial-scale=1, minimum-scale=1, maximum-scale=1, user-scalable=no$/.exec(content)
      if (!canonical || !(+canonical[1] > 0 && +canonical[1] <= 100000 &&
        +canonical[2] > 0 && +canonical[2] <= 100000)) return { status: 'contentUnsupported' }
      viewport = { node: node, content: content }
      const nodes = [], walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_TEXT)
      let units = 0
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        if (nodes.length >= 128 || node.length > 16384 - units) return { status: 'limitExceeded' }
        units += node.length
        if (doc.defaultView.getComputedStyle(node.parentElement).writingMode !== 'horizontal-tb') return { status: 'contentUnsupported' }
        if (node.length) nodes.push(node)
      }
      if (!units || !nodes.some(function (node) { return node.data.trim() }) || typeof binding.section.cfiBase !== 'string' || binding.section.cfiBase.length > 512) {
        return { status: 'contentUnsupported' }
      }
      const segments = [], contents = binding.view.contents
      let offset = 0, cfiUnits = 0, paragraph = -1, previousBlock = null
      const blocks = new Set(['p', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6'])
      for (const node of nodes) {
        // Attribute-free source body paths: bound CFI construction BEFORE epub.js allocates it.
        let depth = 0
        for (let parent = node.parentNode; parent && parent !== doc; parent = parent.parentNode) depth++
        const projected = 2 * (binding.section.cfiBase.length + depth * 12 + 64)
        if (depth > 64 || projected > 2048 || cfiUnits + projected > 32768 ||
          6 * (units + cfiUnits + projected) + 128 * (segments.length + 1) + 256 > 256 * 1024) {
          return { status: 'limitExceeded' }
        }
        const range = doc.createRange()
        range.setStart(node, 0); range.setEnd(node, node.length)
        const rects = range.getClientRects()
        if (rects.length > 256) return { status: 'limitExceeded' }
        let rendered = false
        for (const rect of rects) {
          if (Number.isFinite(rect.x) && Number.isFinite(rect.y) && rect.width > 0 && rect.height > 0) rendered = true
        }
        if (node.data.trim() && !rendered) return { status: 'contentUnsupported' }
        const cfi = contents.cfiFromRange(range), restored = contents.range(cfi)
        if (typeof cfi !== 'string' || cfi.length > 2048 || !restored ||
          restored.startContainer !== node || restored.endContainer !== node ||
          restored.startOffset !== 0 || restored.endOffset !== node.length ||
          restored.toString() !== node.data) return { status: 'contentUnsupported' }
        cfiUnits += cfi.length
        if (cfiUnits > 32768) return { status: 'limitExceeded' }
        let block = node.parentElement
        while (block !== doc.body && !blocks.has(block.localName)) block = block.parentElement
        // Keep every physical whitespace node/offset, but attach body separators to the
        // adjacent paragraph instead of creating blank presentation rows.
        if (block === doc.body && !node.data.trim()) paragraph = Math.max(0, paragraph)
        else if (block !== previousBlock) {
          paragraph = previousBlock ? paragraph + 1 : Math.max(0, paragraph)
          previousBlock = block
        }
        segments.push({ text: node.data, start: offset, end: offset + node.length, cfi: cfi, paragraph: paragraph })
        offset += node.length
      }
      // No await between final actual frame/document/generation checks and bounded serialization.
      if (!current() || !bindingCurrent(state, opened, shown, binding) || !preparationForeground(doc) ||
        preparationMutationsChanged(mutations.takeRecords(), viewport) || !bindingTreeSize(doc.documentElement) ||
        !doc.documentElement.isEqualNode(binding.baseline)) return { status: 'stale' }
      completed = true
      preparedReceipt = { requestID: requestID, epoch: epoch, generation: openGeneration,
        state: state, metadata: metadata, mutations: mutations, resize: resize, box: initialBox, viewport: viewport,
        segmentCFIs: new Set(segments.map(function (segment) { return segment.cfi })),
        consumedSeekNonces: new Set() }
      return { status: 'prepared', segments: segments, rendererEpoch: epoch,
        openGeneration: openGeneration, requestID: requestID }
    } catch (error) {
      return { status: 'unavailable' }
    } finally {
      if (!completed && mutations) mutations.disconnect()
      if (!completed && resize) resize.disconnect()
      if (binding) binding.payload = binding.expected = binding.baseline = binding.document = null
      state.preparationCandidate = null
      if (activePreparation === intent) activePreparation = null
    }
  }

  function resolveLiveNodeStartCFI(doc, contents, segmentCFI) {
    try {
      const restored = contents.range(segmentCFI)
      if (!restored || restored.startContainer !== restored.endContainer ||
        restored.startContainer.nodeType !== Node.TEXT_NODE || restored.startOffset !== 0 ||
        restored.endOffset !== restored.startContainer.length || !doc.body.contains(restored.startContainer)) {
        return { status: 'stale' }
      }
      const startRange = doc.createRange()
      startRange.setStart(restored.startContainer, 0); startRange.collapse(true)
      const startCfi = contents.cfiFromRange(startRange)
      const roundtrip = typeof startCfi === 'string' && startCfi.length > 0 && startCfi.length <= 2048 &&
        startCfi.startsWith('epubcfi(') ? contents.range(startCfi) : null
      if (!roundtrip || roundtrip.startContainer !== restored.startContainer ||
        roundtrip.endContainer !== restored.startContainer ||
        roundtrip.startOffset !== 0 || roundtrip.endOffset !== 0) return { status: 'unavailable' }
      return { status: 'ok', cfi: startCfi }
    } catch (_) { return { status: 'unavailable' } }
  }

  // Bounded live-frame conversion from one recorded full-node segment range CFI to its collapsed
  // node-start point CFI. Revalidates preparationCurrent before and after; zero CFI string edits.
  function preparedNodeStartCFI(requestID, epoch, openGeneration, segmentCFI) {
    if (typeof segmentCFI !== 'string' || segmentCFI.length === 0 || segmentCFI.length > 2048 ||
      !segmentCFI.startsWith('epubcfi(')) return { status: 'unavailable' }
    if (!preparationCurrent(requestID, epoch, openGeneration)) return { status: 'stale' }
    const receipt = preparedReceipt, metadata = receipt && receipt.metadata
    if (!receipt || !metadata || !receipt.segmentCFIs || !receipt.segmentCFIs.has(segmentCFI)) {
      return { status: 'unavailable' }
    }
    const doc = metadata.document, contents = metadata.view && metadata.view.contents
    if (!doc || !doc.body || !contents) return { status: 'stale' }
    const resolved = resolveLiveNodeStartCFI(doc, contents, segmentCFI)
    if (resolved.status !== 'ok') return resolved
    return preparationCurrent(requestID, epoch, openGeneration) ? resolved : { status: 'stale' }
  }

  const maxSeekGrantsPerReceipt = 16
  const uuidNoncePattern = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/

  // One-use return-value-only admission grant for explicit matched EPUB passage -> audio seek.
  // Never posts a script message, never auto-reprepares, and does not claim atomic DOM/native handoff.
  function issueMatchedPassageSeekGrant(requestID, epoch, openGeneration, segmentCFI, nonce) {
    if (typeof requestID !== 'string' || requestID.length < 1 || requestID.length > 64 ||
      !Number.isSafeInteger(epoch) || epoch < 0 ||
      !Number.isSafeInteger(openGeneration) || openGeneration < 1 ||
      typeof segmentCFI !== 'string' || segmentCFI.length === 0 || segmentCFI.length > 2048 ||
      !segmentCFI.startsWith('epubcfi(') ||
      typeof nonce !== 'string' || !uuidNoncePattern.test(nonce)) return { status: 'unavailable' }
    if (!preparationCurrent(requestID, epoch, openGeneration)) return { status: 'stale' }
    const receipt = preparedReceipt, metadata = receipt && receipt.metadata
    if (!receipt || !metadata || !receipt.segmentCFIs || !receipt.segmentCFIs.has(segmentCFI) ||
      !receipt.consumedSeekNonces) return { status: 'unavailable' }
    if (receipt.consumedSeekNonces.has(nonce)) return { status: 'replayed' }
    if (receipt.consumedSeekNonces.size >= maxSeekGrantsPerReceipt) return { status: 'exhausted' }
    const doc = metadata.document, contents = metadata.view && metadata.view.contents
    if (!doc || !doc.body || !contents) return { status: 'stale' }
    receipt.consumedSeekNonces.add(nonce)
    const resolved = resolveLiveNodeStartCFI(doc, contents, segmentCFI)
    if (resolved.status !== 'ok') return { status: resolved.status }
    if (!preparationCurrent(requestID, epoch, openGeneration)) return { status: 'stale' }
    return {
      status: 'granted',
      nonce: nonce,
      requestID: receipt.requestID,
      rendererEpoch: receipt.epoch,
      openGeneration: receipt.generation,
      segmentCFI: segmentCFI
    }
  }

  function requireRendition() {
    if (!rendition) throw new Error('No book is open')
    return rendition
  }

  // Rejection-only source inspection. This is not a source-to-frame binding: epub.js can unload
  // and reload a Section independently of its displayed view. Even "unverified" rejects use of
  // the source as rendered text. No text, DOM reference, CFI or authorization leaves this call.
  // The caller must not cache the result as authority across *any* reader or account change.
  function inspectSource(limits) {
    if (
      !limits || typeof limits !== 'object' ||
      !Number.isSafeInteger(limits.nodes) || limits.nodes < 1 || limits.nodes > 4096 ||
      !Number.isSafeInteger(limits.units) || limits.units < 1 || limits.units > 65536
    ) return 'invalidLimits'
    if (!book || !rendition || !session || displaying || session.pendingDisplays) return 'unavailable'
    const views = rendition.manager && rendition.manager.views && rendition.manager.views._views
    if (!Array.isArray(views) || views.length === 0) return 'unavailable'
    if (views.length !== 1) return 'ambiguous'
    const view = views[0]
    const frame = view && view.iframe
    const section = view && view.section
    const source = section && section.document
    if (
      !frame || !frame.isConnected || !view.displayed || !view.document ||
      !view.contents || view.contents.document !== view.document || frame.contentDocument !== view.document ||
      !frame.sandbox || frame.getAttribute('sandbox') !== 'allow-same-origin' ||
      !source || section.contents !== source.documentElement ||
      !book.spine || book.spine.get(section.index) !== section
    ) return 'unavailable'

    // Whitelist only simple markup. epub.js injects base/canonical/identifier nodes before this
    // call; accepting them here is NOT a trust decision, since an author can supply them too.
    // Attributes on body content, stylesheets, processing instructions and unknown nodes fail.
    const elements = new Set(['html', 'head', 'title', 'body', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
      'p', 'span', 'em', 'strong', 'b', 'i', 'br', 'base', 'link', 'meta'])
    let nodes = 0
    let units = 0
    const charge = function (amount) {
      units += amount
      return units <= limits.units
    }
    const walker = source.createTreeWalker(source, NodeFilter.SHOW_ALL)
    for (let node = walker.currentNode; node; node = walker.nextNode()) {
      if (++nodes > limits.nodes) return 'limitExceeded'
      if (node.nodeType === Node.ELEMENT_NODE) {
        const name = node.localName
        if (!charge(name.length)) return 'limitExceeded'
        if (node.namespaceURI !== 'http://www.w3.org/1999/xhtml' || !elements.has(name)) return 'unsupported'
        let rel
        for (const attr of node.attributes) {
          if (++nodes > limits.nodes || !charge(attr.name.length + attr.value.length)) return 'limitExceeded'
          if (attr.name === 'style' || attr.name === 'hidden') return 'unsupported'
          if (!['html', 'base', 'link', 'meta'].includes(name)) return 'unsupported'
          if (attr.name === 'rel') rel = attr.value
        }
        if (name === 'link' && rel !== 'canonical') return 'unsupported'
      } else if (node.nodeType === Node.TEXT_NODE || node.nodeType === Node.COMMENT_NODE) {
        if (!charge(node.length)) return 'limitExceeded'
      } else if (node.nodeType !== Node.DOCUMENT_NODE && node.nodeType !== Node.DOCUMENT_TYPE_NODE) {
        return 'unsupported'
      }
    }
    return 'unverified'
  }

  async function run(command, context) {
    cancelPreparation()
    switch (command.type) {
      case 'armSourceBinding':
        armSourceBinding = true
        return
      case 'open':
        return open(command, context)
      case 'display':
        return display(session, requireRendition(), String(command.target || ''))
      case 'next':
        return Promise.race([requireRendition().next(), session.closed])
      case 'prev':
        return Promise.race([requireRendition().prev(), session.closed])
      case 'applySettings':
        return applySettings(command.settings)
      default:
        throw new Error('Unknown command: ' + String(command.type))
    }
  }

  window.absReader = {
    /** Runs one command; resolves with nothing once it's done. */
    handle: async function (command) {
      if (!command || typeof command !== 'object') throw new Error('Invalid command')
      command = Object.freeze(Object.assign({}, command))
      // The book this command belongs to; `open` moves it to the new one. A failure a later `open`
      // has superseded still rejects its command but posts nothing into the new book's events.
      // Capture BEFORE enqueue. No delayed callback reads a global latest command ID.
      const context = { generation: generation, metadata: commandMetadata(command.context), state: session }
      if (command.type !== 'open' && session) {
        context.revision = ++session.commandRevision
        context.viewEpoch = session.viewEpoch
      }
      if (command.type !== 'open') Object.freeze(context)
      try {
        await run(command, context)
        // Unavailable snapshot/CFI evidence must not fail successful ordinary navigation.
        try { postCommandLocation(command, context) } catch (_) { /* No correlated result. */ }
      } catch (error) {
        const failure = asError(error)
        if (context.generation === generation) postError(failure.phase || String(command.type), failure, context)
        throw failure
      }
    },
    /** Reports only rejections or an unverified candidate; never authorizes or returns book text. */
    inspectSource: inspectSource,
    /** Rejection-only view-load observation for an explicitly armed open; never returns text. */
    inspectViewBinding: inspectViewBinding,
    prepareSection: prepareSection,
    cancelPreparation: cancelPreparation,
    preparationCurrent: preparationCurrent,
    preparedNodeStartCFI: preparedNodeStartCFI,
    issueMatchedPassageSeekGrant: issueMatchedPassageSeekGrant,
    /** A touch or click on the reader began (before WebKit acts on it). */
    touchBegan: function () {
      interruptCommandResult()
      cancelPreparation()
      selectedAtTouch = hasSelection()
    },
    /** A tap or click at `x`, `y` in the reader's viewport. */
    tap: function (x, y) {
      onTap(Number(x), Number(y))
    },
    /** A swipe's `phase` (`start`, `move`, `end` or `cancel`) at `x`, `y` in the reader's viewport. */
    swipe: function (phase, x, y) {
      onSwipe(String(phase), Number(x), Number(y))
    }
  }

  window.addEventListener('resize', function () { interruptCommandResult(); cancelPreparation() })
  document.addEventListener('visibilitychange', function () { interruptCommandResult(); cancelPreparation() })

  for (const type of ['touchstart', 'touchmove', 'touchend', 'touchcancel']) {
    document.addEventListener(type, onMarginTouch, { passive: true })
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', function () {
      post({ type: 'ready' })
    })
  } else {
    post({ type: 'ready' })
  }
})()

# Decision register

Every ADR reference in the source code points here. Each entry records what was decided,
the failure it prevents, and where it lives.

These came out of a pre-implementation architecture review of the original spec, conducted
before any code was written. The review found 25 issues; three did not survive scrutiny and
are recorded below as **Rejected** with the reasoning, because a rejected decision is worth
as much as an accepted one when the question comes back.

**Status key** — `Accepted`: implemented. `Planned`: decided, not yet built.
`Deferred`: deliberately not now, additive later. `Rejected`: considered and declined.

---

## Accepted — durability and correctness

### ADR-001 · Saves are explicit, never left to autosave
**Status:** Accepted · [`DraftStore`](../../Core/Sources/CodenamePromiseCore/Persistence/DraftStore.swift)

SwiftData's autosave is not a per-mutation durability guarantee — it commits at opportune
moments, chiefly around scene-phase changes. During an eight-minute foreground dictation no
such moment arrives, so a jetsam takes everything since the last opportunistic save.

**Decided:** every mutating method on `DraftStore` calls `flush()` before returning; views
debounce keystrokes (~300ms) into the model and flush again on `scenePhase` change. Autosave
stays enabled as a backstop only.

### ADR-002 · Dictation audio is a durable, first-class artifact
**Status:** Accepted · [`AudioCapture`](../../Core/Sources/CodenamePromiseCore/Models/AudioCapture.swift)

The original spec's `/stt` took audio and returned a transcript, with the audio living only
in a buffer. Record ten minutes, lose the connection, lose the reflection — the exact bug
the project was founded to eliminate.

**Decided:** audio is written to the container and committed *before* transcription is
attempted, modelled as `AudioCapture` with its own lifecycle and lease. It is released only
once `mergedIntoDraftAt` is set, meaning the transcript is durably part of the draft.
Long dictations chunk via `chunkIndex` so a failure costs one chunk.

**Why not `MediaType.audio`:** photos are attached and kept forever; dictation audio is
scaffolding torn down once its words are safe. Different lifecycle, different model.

### ADR-003 · Every mutating destination call carries an idempotency key
**Status:** Accepted, both sides · [`SyncCoordinator`](../../Core/Sources/CodenamePromiseCore/Coordination/SyncCoordinator.swift) and [`backend/app/idempotency.py`](../../backend/app/idempotency.py) · [`SyncState`](../../Core/Sources/CodenamePromiseCore/Models/SyncState.swift), [`IdempotencyKey`](../../Core/Sources/CodenamePromiseCore/Services/ServiceContracts.swift)

`POST /notion/insert-content` is not idempotent. A successful insert whose `200` is lost,
followed by a retry, writes the entry into Notion twice and leaves the user hand-deleting
blocks.

**Decided:** `SyncState.attemptId` is generated once per logical attempt and reused across
retries of the same content; the backend caches results by key and replays instead of
re-writing. The key rotates when content changes, because that is genuinely a different
write.

### ADR-004 · In-flight states are leases, not flags
**Status:** Accepted · `DraftStore.reconcileAbandonedOperations()`

`.syncing` documented as "don't retry yet" plus a process death equals a permanently
unsyncable draft with no user-visible way out. Same for `.uploading` and `.transcribing`.

**Decided:** each carries a `startedAt`; launch reconciliation demotes anything older than
`staleOperationTimeout` (default 5 min). Sync and upload go to `.failed` keeping phase,
`externalId` and attempt count so the retry resumes. Transcription goes back to `.pending` —
the audio never left the disk, so calling it a failure would be a lie.

### ADR-005 · Multi-step sync records its progress
**Status:** Accepted · `SyncState.phase`, `uploadedFileIds`, `insertedBlockIds`, driven by [`SyncCoordinator`](../../Core/Sources/CodenamePromiseCore/Coordination/SyncCoordinator.swift)

One `status` field cannot represent "page created, files uploaded, content insert failed",
so a retry either restarts (duplicating) or gives up.

**Decided:** `SyncPhase` advances monotonically and is persisted with each successful step,
alongside the destination IDs already obtained. Retries skip covered steps.

**Correction found while building the coordinator.** `beginAttempt` originally cleared
`insertedBlockIds` and `uploadedFileIds` whenever content changed, on the reasoning that a new
attempt starts clean. That was a category error: those IDs describe what exists *in the
destination*, not what the attempt has done. Clearing them meant editing a synced entry and
re-syncing would append a second copy beside the first — the same duplication ADR-003 guards
against, reached by editing rather than retrying. Attempt state (`attemptId`, `phase`) rotates
on content change; destination state persists. Covered by
`editingRotatesTheAttempt`.

### ADR-006 · `entryDate` is domain data, distinct from `createdAt`
**Status:** Accepted · [`CalendarDay`](../../Core/Sources/CodenamePromiseCore/Domain/CalendarDay.swift)

A daily journal with only an instant misfiles the 00:30-about-yesterday case, breaks
grouping across timezones, and leaves the destination page's identity undefined.

**Decided:** `CalendarDay`, stored as `yyyy-MM-dd` so lexicographic order is chronological
order and range predicates work without date arithmetic. Defaulted from `createdAt` in the
user's timezone, always user-editable.

**Page identity — revised, and this correction matters.** The original rule was "one
destination page per `entryDate`", with `ensurePage` searching the database for a page
carrying that date and reusing it. That was wrong in two ways:

1. It merged separate entries written on the same day into one page. A person who journals
   twice in a day gets one page, silently.
2. Far worse, it adopted pages this app never created. A user with an existing hand-written
   entry for that date had it claimed and written into — the app overwriting the user's own
   journal, which is the precise failure the entire project exists to prevent. Observed in
   practice, not hypothetically.

**Now:** page identity is the **draft**. Each `EntryDraft` gets its own page and `entryDate`
is a property on it. `ensurePage` only ever reuses a page id the client previously recorded;
it never goes looking for a page to adopt.

Retries are covered by the recorded `externalId` (ADR-005) and the idempotency key (ADR-003).
The residual risk is a duplicate page when a response is lost *and* the idempotency cache has
been dropped. That trade is deliberate: a visible duplicate is vastly preferable to silently
overwriting something the user wrote. Covered by
`test_a_page_the_app_never_created_is_never_adopted`.

### ADR-007 · Media bytes are owned and referenced relatively
**Status:** Accepted · [`MediaFileStore`](../../Core/Sources/CodenamePromiseCore/Persistence/MediaFileStore.swift)

Two guaranteed data-loss paths: a stored `PhotosPicker` temp URL gets purged, and absolute
container paths dangle after restore-from-backup because the container UUID changes.

**Decided:** bytes are copied into the app container on attach, before the model row exists,
and referenced by a path relative to the media root. Ordering is bytes-first so the worst
case is an orphan file, never a row pointing at nothing.

### ADR-008a · The schema is versioned from v1
**Status:** Accepted · [`Schema.swift`](../../Core/Sources/CodenamePromiseCore/Persistence/Schema.swift)

Without a named baseline you cannot later express a migration from the schema you already
shipped — leaving a hand-rolled fixup or a wiped store, in an app holding years of entries.

**Decided:** `SchemaV1: VersionedSchema` plus a `SchemaMigrationPlan` exist before there is
anything to migrate. House rules: never edit a shipped `VersionedSchema`; every new
attribute gets a default; add a stage even when it is lightweight.

**Amended** after both halves of this were got wrong in one release, on a device holding real
entries:

1. Attributes were added to the models three times without a version bump. `SchemaV1` still
   claimed to describe them, so a store written by the older build no longer matched the
   schema the new build declared and SwiftData refused to open it — *"Couldn't open your
   journal"*.
2. The fix — adding `SchemaV2` — pointed it at the **same four model classes** as `SchemaV1`.
   Two versions describing an identical shape hash identically, and Core Data rejects the
   plan with `NSInvalidArgumentException: Duplicate version checksums detected`. That is an
   Objective-C exception thrown during store load, so the app does not show an error, it
   terminates. The store was still unopenable; the failure had only moved.

3. The frozen `SchemaV1` was then written from *this document* rather than read from a store.
   It was wrong in both directions — it omitted three attributes the shipped store already
   had, and it modelled a fourth the store didn't. SwiftData matches a store to a version by
   **checksum**, so a plausible shape that is off by one attribute fails exactly as loudly as
   no shape at all, with the same opaque `SwiftDataError error 1`.
4. With the shape finally correct, the migration ran and failed on its last step:

   ```
   entity=EntryDraft, attribute=formattedTextEditedByUser,
   reason=Validation error missing attribute values on mandatory destination attribute
   ```

   `EntryContent` is a `Codable` value stored as a *single attribute* (ADR-010), which reads
   like it should be opaque to the schema. It is not: SwiftData flattens it into one column
   per property — `ZTITLE`, `ZRAWTEXT`, `ZFORMATTEDTEXT`, `ZFORMATTERVERSION`. **Adding a
   field to `EntryContent` is a schema change**, and a Swift default written on a property of
   a composite attribute never reaches the entity description, so Core Data sees a mandatory
   column it cannot fill. `EntryContent.init(from:)` being tolerant does not help; validation
   happens before any decoding.

So, two more rules:

**A `VersionedSchema` owns frozen copies of its models, never the live classes.** Only the
newest version may point at the types the app uses. Adding a v3 means copying today's models
into `SchemaV2Models.swift` *first*, then changing them. Frozen copies live in
`SchemaV1Models.swift`, nested inside the version's namespace so the entity names still match.

**Write a frozen version from the store, not from memory.** The shape in `SchemaV1Models.swift`
was read out of a real store — columns from `PRAGMA table_info`, version and checksum from
`Z_METADATA`. That is the only source of truth about what shipped.

And a corollary for `EntryContent`: **a property that needs a non-nil default belongs on
`EntryDraft` as a `@Model` attribute**, where the default is part of the entity description
and a lightweight migration can fill it. `formattedTextEditedByUser` moved there for exactly
this reason. Optional fields on `EntryContent` remain fine.

A version bump with no shape behind it is not a migration, it is a rename.

**Tested by** `MigrationTests`, which writes a store from `SchemaV1`'s own models and opens it
through the real `ModelContainerFactory` — see ADR-025.

### ADR-008b · No unique constraints; CloudKit stays possible
**Status:** Accepted

`@Attribute(.unique)` on a client-generated UUID buys nothing — the UUID is already
unique — while making the store CloudKit-incompatible and quietly foreclosing multi-device
sync.

**Decided:** no unique constraints, child relationships optional, every attribute defaulted.
Costs nothing today; keeps iCloud a configuration change rather than a migration.

### ADR-009a · All model mutation happens on the main actor
**Status:** Accepted · `DraftStore` is `@MainActor`

`@Model` types are not `Sendable` and `ModelContext` is not thread-safe. A service holding
an `EntryDraft`, awaiting the network, then mutating it on resume is a data race that
reproduces only on slow connections.

**Decided:** one `DraftStore` on the main actor owns all writes. Service boundaries take and
return `Sendable` DTOs, never models; callers re-fetch by `UUID`. Swift 6 language mode is
on, so the unsafe shape fails to compile rather than failing in the field. Journal-sized
data does not need a background context — `@ModelActor` is available if that changes.

**Extended to the view layer**, after a crash on deleting an entry:

```
Fatal error: This backing data was detached from a context without resolving
attribute faults ... \EntryDraft.content
```

A deleted `@Model` is detached from its context and traps on any attribute read. SwiftUI
keeps a deleted row's view alive to animate it away and re-evaluates its body while doing so,
so `DraftRow`, holding `let draft: EntryDraft`, read `content` on a model that no longer had
one. Removing the row from the array first only narrows that window — the retained view
still points at the model.

Two things were wrong, and the second was hiding under the first:

1. `NavigationLink { CaptureView(...) }` stores its destination as a *stored property*, so
   building a row built a whole `CaptureView`, and `CaptureController.init` reads
   `draft.content` four times. Opening the list constructed 21 controllers across 10 drafts
   without navigating anywhere. Rows now push a `Hashable` value and
   `.navigationDestination(for:)` resolves it by `UUID`, so the editor is built once, when it
   is actually opened.
2. The row itself held the model. It now takes `DraftSummary` — a value snapshot taken in
   `reload()` while the models are known-good.

**The rule:** the view layer renders from snapshots and acts on `UUID`s. A SwiftUI view may
outlive the model it was built from, so holding one is the same category of mistake as
holding one across an `await`. `ThumbnailCache` grew a value-based entry point for the same
reason — a thumbnail request must not be what drags a model back into a view.

### ADR-010 · `EntryContent` is a value, not an entity
**Status:** Accepted · [`EntryContent`](../../Core/Sources/CodenamePromiseCore/Domain/EntryContent.swift)

As a `@Model` it was an implicit to-one relationship with no delete rule, so deleting a
draft orphaned its content row forever.

**Decided:** a `Codable` struct stored as a single attribute. Matches how the domain docs
always described it, removes a table, and simplifies the save story. Trade-off accepted:
no `#Predicate` into its fields — full-text search will filter in memory, which is fine at
journal scale.

### ADR-011 · Explicit ordering for to-many relationships
**Status:** Accepted · `MediaItem.sortIndex`, `EntryDraft.orderedMedia`

SwiftData to-many relationships are set-backed; array order is incidental and can differ
between launches. Photo order in a journal entry is user-visible.

**Decided:** explicit `sortIndex`, explicit inverses on every relationship, and reads go
through `orderedMedia` / `orderedAudioCaptures`. Never trust the raw array's order.

### ADR-012 · Enums are persisted as raw strings
**Status:** Accepted · [`Enums.swift`](../../Core/Sources/CodenamePromiseCore/Domain/Enums.swift)

Enum-typed SwiftData properties have been unreliable inside `#Predicate`, and the retry
queues (`pendingTranscriptions`, reconciliation) are exactly those predicates.

**Decided:** `public private(set) var xRaw: String` storage with a bridged enum accessor —
publicly readable so predicates work, privately writable so the enum is the only way to
mutate. Accessors fall back to a safe default rather than trapping: an unknown value from a
future schema must never make an entry unreadable.

### ADR-013 · Compression and upload are tracked separately
**Status:** Accepted · `MediaItem.compressionStatus` + `uploadStatus`

The original lifecycle mapped "compressing", "compressed" and "uploading" all onto
`UPLOADING`, so no retry pass could tell what work remained.

**Decided:** two independent status fields, each with its own terminal states.

### ADR-015a · A failed media upload never fails the entry
**Status:** Accepted · `SyncCoordinator.uploadPendingMedia`

"Upload failures causing the entire entry to fail" is on the founding list of problems in the
README, so the sync path treats media as best-effort: a photo that won't upload is marked
failed and the walk continues, and the entry syncs with whatever media did make it. Losing a
photo is annoying; losing the reflection because of a photo is the bug the project exists to
fix. Covered by `mediaFailureDoesNotFailTheEntry`.

### ADR-026 · A bulk import is a job on disk, not a screen
**Status:** Accepted · `ImportSession`, `ImportSessionStore`, `ImportApplier`, `ImportCoordinator`

Importing five hundred photos failed two ways, and they were the same bug. The import lived
entirely in its sheet's `@State`, with its staged files in `temporaryDirectory`. A long import
outlasts auto-lock, a locked phone is a backgrounded app, and a backgrounded app holding five
hundred decoded thumbnails is the first thing iOS reclaims. Reopening it landed on the entry
list with no import and no trace of one.

**Decided:** the import is a job, written down as it happens.

- **`ImportSession` is the whole plan**, saved to Application Support after every photo is
  read and every choice is made. The sheet is a view onto it, owned by `ImportCoordinator` for
  the life of the app and hosted above the tabs, so it comes back over whichever one the app
  relaunches on — it first lived on Entries while the app opens on Record, and a restored
  import nobody could see was indistinguishable from a lost one.
- **The plan is frozen when Import is pressed.** A day's default destination depends on how
  many entries it has, and a half-finished import may have made one, so re-deriving the plan
  on resume could send photos somewhere other than where the person was shown.
- **Applying is idempotent.** Every staged photo carries its id into the journal as its
  `MediaItem` id, and the applier asks whether that id exists before attaching. A resume after
  any interruption — before a save, after it, or between — attaches each photo once. An entry
  the import creates is recorded before anything goes into it, so a resume adds to that
  Tuesday instead of starting a second.
- **The screen stays on while work is in flight**, and only then. Auto-lock was what ended
  nearly every large import. A background task covers leaving the app anyway.
- **Nothing is decoded.** Photos arrive as files rather than `Data`, dates come from metadata,
  and thumbnails are downsampled on demand rather than held — the old path decoded every
  12-megapixel photo in full to draw 56 points of it. Four are read at a time rather than one,
  and applying yields after each photo so the progress bar moves instead of freezing.

**The limit that remains:** a photo the picker handed over but the app had not yet read when
it was killed cannot be fetched again. The picker's handles do not outlive the process, and
getting round that needs full photo-library access, which this app deliberately does not ask
for. What was read is kept, and the review says how many were not, with Add more photos one
tap away.

### ADR-002c · Name corrections are the one thing allowed to rewrite a transcript
**Status:** Accepted · `NameCorrections`, `NameCorrectionStore`, `TranscriptionCoordinator`

Speech-to-text cannot learn that your Lizzy is a Lizzy. It picks whichever spelling is
commoner in its training data and produces that one in every entry, forever, so the name of
someone you love is permanently wrong in your journal and the only remedy is retyping it each
time.

This is the single code path allowed to change `rawText`, which tenet 3 otherwise forbids
outright. It is allowed because it runs the other way: the person *said* "Lizzy" and the
machine wrote "Lizzie", so correcting it makes the transcript more faithful to the recording,
not less. The audio remains the record of what was actually said, and the corrections are the
user's own, typed by them, not a model's opinion.

**Decided:** pairs of (heard, meant), applied to a transcript in `TranscriptionCoordinator`
before it is merged into a draft.

- **Whole words only.** A plain replace of "Aiden" with "Aidan" also rewrites "Aidenfield".
  `\b` is the obvious way to say that and is wrong at either end of a name that does not
  begin or end with a letter — in "J.R. arrived" there is no boundary between the full stop
  and the space — so the boundary is asserted as "the neighbouring character is not part of a
  word" instead.
- **One pass, not one per rule.** Rules run in sequence would turn "Ann" into "Anna" and then,
  given a rule about Anna, into "Annabel": a name nobody typed, from two rules that were each
  right alone.
- **Longest match first**, so a rule for "Sam Osa" beats one for "Sam".
- **Replacement is literal.** Matching ignores case; what you typed is what you get. Guessing
  capitalisation from context is a cleverness that would eventually be wrong about someone's
  name, which is the problem this exists to end.

**Stored on the device**, in `UserDefaults`, never sent anywhere. A list of the people in
somebody's life is exactly what this app promises not to put on a server — and a hosted free
tier that wipes its disk when it sleeps would lose it by Tuesday regardless. Local also means
corrections work with no backend at all, which is how the app ships.

Applying them to entries already written is an explicit action that reports what it did,
because it edits words already in the journal and nothing else does that unasked.

### ADR-020b · The organiser's budget scales with the transcript, and rate limits are waited out
**Status:** Accepted · `GroqOrganiser`, `OrganisingCoordinator`

Arranging a ten-minute recording failed, intermittently, with either "the server had a
problem" or "server is busy". Three separate causes, all of them length-dependent, all
reproduced against the real provider on a 129-line transcript:

**A flat completion budget.** `max_completion_tokens` was 6,000 for every transcript. Reasoning
counts against it and reasoning grows with the input: at 129 lines the assignment pass needed
about 4,000 tokens, so it fitted on a good run and returned an empty string on a bad one.
Groq reports that as `400 json_validate_failed`, which reads exactly like a broken prompt.

**Decided:** the budget scales with the line count (`assign_budget`, `write_budget`). Unused
tokens are neither billed nor counted, so over-asking costs nothing and under-asking costs the
entry.

**The provider's error was thrown away.** Every 4xx became `Groq organising failed (400).`
The cause was in the response body the whole time. It is now surfaced, and
`json_validate_failed` with an empty generation is recognised as its own condition with its
own recovery: retry with more room and less reasoning, since repeating the identical request
is by definition pointless.

**Tokens per minute.** The free tier allows 8,000 and one seven-minute entry costs about 7,200
across six calls, so meeting the limit partway through is the normal path rather than an edge
case. Waiting was already the right answer and was not being done: a 429 became a failure.
Calls now honour the provider's `Retry-After` until `ORGANISE_DEADLINE_SECONDS` — one clock
for the whole operation, held in a `ContextVar` because the organiser is a startup singleton
shared by every request. Six calls each allowed their own deadline is not a bound on anything.

**Rejected: lowering `reasoning_effort` on long transcripts.** It looked like the obvious
saving and it was a quality regression. On the same transcript `dropguard` had to rescue 23
lines the model had called filler at "low", against 5 at "medium". The flat budget was the
bug; the reasoning was not. The writing pass does use "low", where it measurably changes
nothing — those calls spend 20 to 60 tokens reasoning either way.

**And the app never retried.** `OrganisingCoordinator` showed "Server is busy. Will try again
shortly." and nothing ever did — sync retries because a person presses Send again, and
organising has no queue behind it. It now tries once more after twenty seconds, and once it
has stopped trying it stops saying it hasn't.

Measured after: a 129-line transcript organises in 45 to 50 seconds end to end, six sections,
every line accounted for.

**The remaining ceiling is the free tier itself.** One seven-minute entry is 90% of a minute's
entire token budget. Arranging two entries back to back will still wait, and a transcript long
enough that one call exceeds 8,000 tokens cannot be served at all. That is a plan limit, not a
bug to fix in this repository.

### ADR-002b · Recording survives leaving the app, and pausing closes the chunk
**Status:** Accepted · `AudioRecorder`, `RecordingActivity`, `Config/Info.plist`

Two things were true and shouldn't have been. Leaving the app stopped the recording, because
iOS suspends a process with no background mode and the chunk in progress died with it. And
there was no pause — the only way to stop talking for a moment was to stop, which is the one
move that cannot be taken back into the same recording.

**Decided:** `UIBackgroundModes: audio` keeps the process alive while the session is active,
so the session is deactivated only on stop and on pause, never on backgrounding.

**Pause closes the chunk rather than calling `AVAudioRecorder.pause()`.** Leaving the file
open would be less code and would make a paused recording — the state someone leaves the app
in *precisely because they mean to come back* — the one state where a force-quit loses
everything since the last rotation. Closing it makes every paused recording fully durable,
which is the only reason to offer a pause in a journal that promises not to lose things.
Verified by pausing, force-quitting, and relaunching: the words were in the entry.

An interruption (a call, Siri, another app taking the microphone) is handled as a pause for
the same reason, and resumed automatically when the system says `shouldResume`. Before this,
a call stopped the recording dead while the timer kept counting something that no longer
existed.

**The Lock Screen timer is a Live Activity** in the `DumpNotesWidgets` extension. Without it
the only evidence of a background recording is the microphone dot in the status bar, which
says something is listening and not what, for how long, or whether it is paused. The widget
runs its own clock from a start date rather than being pushed a number every second, because
activity updates are rate limited and cost power; the app only updates it on pause and
resume. A paused activity shows a frozen total, since `Text(timerInterval:)` cannot stop and
a counter climbing while nothing is recorded would be a lie told on a lock screen.

A Live Activity outlives the process that started it, so `RecordingActivity.endStale()` runs
at launch beside the lease reconciliation — same principle, that a dead process's claims are
cleared before anything reads them. Without it a force-quit left a frozen timer in the
Dynamic Island with nothing behind it, which is how this bug was found.

### ADR-015b · A video too big for the destination is split, not dropped
**Status:** Accepted · `VideoPlanner`, `MediaCompressor`, `SyncCoordinator.uploadPendingMedia`

Notion's free plan caps individual files at 5 MiB. The first implementation read that as a
budget for the whole video: re-encode to fit one file, and when the arithmetic said that was
impossible, give up. Past about three and a half minutes every clip was silently abandoned —
and worse, the fallback then uploaded the untouched original anyway, so a 200 MB file went up
a phone connection for the sole purpose of being rejected.

The cap is per *file*, and an entry can hold several. So a long clip is cut into parts that
each fit, and splitting buys quality back rather than only making things fit: bits available
is `parts x budget`.

**Decided:** `VideoPlanner` (Core, no AVFoundation, unit-tested) chooses **the fewest parts
that keeps the picture at or above a 350 kbps floor**, then spends the entire budget of those
parts. Fewest parts first, because a page with three video blocks is watchable and a page with
eleven is something you scroll past; quality is what gets spent to stay whole. Roughly: a
30-second clip stays one file, two minutes becomes two parts, ten minutes becomes seven.

Past twelve parts — about eighteen minutes — even the floor is unreachable, and the video is
marked `tooLargeToSend`: kept in the entry and on the phone, never uploaded, and **said out
loud in the UI** rather than failing quietly. `MediaItem.isTooLargeToSend` stops the upload
path wasting bandwidth on a file that will be refused, which is what ADR-015 was about in the
first place.

Parts upload individually with per-part idempotency keys, and resume per part — but attach
all-or-nothing, because half a video on a page with nothing saying the rest is missing is
worse than one that is visibly still coming. `SyncState.uploadedFileIds` keys part 0 by the
bare media UUID exactly as before, so ids recorded by an earlier build are still found and a
resumed sync does not upload a second copy of everything.

ADR-015a is unchanged: none of this may fail the entry. What changed is how hard the app tries
before it reports that something did not travel.

### ADR-016 · Sync dirtiness is a content hash, never a timestamp
**Status:** Accepted · `EntryContent.contentHash`, `SyncState.syncedContentHash`

Invariant 2 bumps `updatedAt` on every mutation. If dirtiness were
`updatedAt > lastSyncedAt`, a sync recording its own completion would immediately re-dirty
itself — an infinite re-sync which, combined with a non-idempotent insert, duplicates the
entry on every pass.

**Decided:** compare SHA-256 content hashes, stored per destination. Invariant 2 is formally
amended: sync bookkeeping is not a content mutation. Regression-tested in
`syncBookkeepingDoesNotLoop`.

### ADR-017 · Formatting output is versioned; block conversion is server-side
**Status:** Accepted (client contract) / Planned (backend conversion) · `EntryContent.formatterVersion`

**Decided:** `formatterVersion` records which prompt produced `formattedText`, so output
stays reproducible when the prompt changes. Markdown→Notion-block conversion lives on the
backend so the client never learns Notion's block schema, and so chunking for Notion's
limits (2000 chars per rich-text object, 100 children per request) lives in one place. A
long entry hitting those limits is a real failure mode for exactly the thoughtful entries
this app is for.

### ADR-018a · Deleting a record deletes its bytes
**Status:** Accepted · `DraftStore.delete`, `removeMedia`

`deleteRule: .cascade` removes rows, not files. A draft with four videos reclaimed nothing.

**Decided:** `DraftStore` collects owned relative paths before deleting and hands them to
`MediaFileStore.delete`.

### ADR-019a · Offline degradation is specified per capability
**Status:** Accepted · [flows.md](flows.md#offline-behaviour)

"Local-first" branding with two network-only features and no stated behaviour leaves the
user unable to tell whether their words are safe — the precise anxiety the product exists to
remove.

**Decided:** capture and editing never touch the network. Transcription, formatting and sync
queue with visible "will do this when online" state. Not everything works offline; nothing
is ever lost offline, and the user can always tell which.

### ADR-022 · API key in Keychain; no server-side retention
**Status:** Accepted (client) / Planned (backend policy)

A key committed to source is irreversible without a history rewrite, and the most sensitive
text the user owns would otherwise sit in server logs by default.

**Decided:** key in Keychain, never in source or `Info.plist`; `Secrets.xcconfig` is
gitignored. Backend disables prompt and audio retention. The Notion token lives server-side.
Rate limiting server-side, since a shipped key is extractable.

### ADR-025 · Adversarial tests come before features
**Status:** Accepted · [`DurabilityTests.swift`](../../Core/Tests/CodenamePromiseCoreTests/DurabilityTests.swift)

"Never lose work" is the thesis and the hardest claim to verify by hand.

**Decided:** the core ships as a package with an in-memory container and protocol-shaped
services so the failures can be simulated headlessly: process death mid-dictation, a moved
container standing in for restore-from-backup, a lost response after a successful insert,
interrupted uploads and transcriptions. If this suite is green the promise is real.

**Amended:** an in-memory container is always empty and always at the current schema — a
*fresh install*, the one state a real user is never in. Every launch after the first opens a
store some older build wrote. The suite was therefore structurally unable to fail on a broken
migration, and didn't: 140 tests were green while the build on the phone couldn't open the
journal at all.

`MigrationTests` closes that hole. It writes a store from `SchemaV1`'s frozen models and opens
it through the real `ModelContainerFactory` and migration plan, asserting the entries, their
attachments, un-merged audio and destination page IDs all come through — plus one test that
simply refuses to let two schema versions describe the same shape (ADR-008a rule 4).

**When you add a schema version, add its fixture case here.** A migration is untested until
something has actually been through it, and this is the only suite that can be.

### ADR-027 · Videos are kept at 1080p and 5 Mbps, and an import's source folder is cleaned up
**Status:** Accepted · [`VideoShrink.swift`](../../Core/Sources/CodenamePromiseCore/Storage/VideoShrink.swift), [`ImportCopies.swift`](../../Core/Sources/CodenamePromiseCore/Storage/ImportCopies.swift), [`StorageTests.swift`](../../Core/Tests/CodenamePromiseCoreTests/StorageTests.swift)

On the first real journal the app took 90 GB of a phone. Two causes, both ours:

1. **Videos were stored exactly as the camera wrote them.** Invariant 5 kept every original
   untouched, which for photos costs little (28,000 of them were 19 GB) and for 4K video costs
   everything: 1,259 videos were 63 GB, up to 2 GB each.
2. **A journal copied in over the cable stayed behind.** Documents was opened to Files and
   Finder so an export could be copied straight onto the phone and imported without iCloud.
   The import copies every file into the media store, and nothing removed the folder it came
   from: 26.6 GB of the same photos and videos, twice.

**Decided:**

- A video is re-saved as HEVC at no more than 1080p and 5 Mbps when it's over 1080p or over
  6.5 Mbps and at least 8 MB. It was first the `AVAssetExportPresetHEVC1920x1080` preset, but
  that picks its own bitrate: on the real journal it shrank 112 of 1,260 videos, because most
  were already 1080p at about 8 Mbps, and it made one sample 69 MB video 75 MB. A side-by-side
  of that sample settled the target: 5 Mbps looked the same as the original at normal size
  and freed 46%; 720p freed 59% but faces and fabric were visibly softer. The encode is
  `AVAssetReader` into `AVAssetWriter`, sound copied without re-encoding, orientation and
  colour carried over, HDR kept as 10-bit. It isn't optimized for streaming: that extra pass
  stalled on the simulator and left a full-size temporary file each time, and leftovers
  (`shrink-*` in tmp) are swept before every pass. The ledger moved to a new key with the
  target, so every video is looked at again under the new rule.
- A run can't start while the import folder still holds copies the journal shares bytes with
  (APFS clones): shrinking a video then adds a file without freeing the old one, which is how
  the first run filled the phone. Files a cleanup proved unmatched don't count. Each video also
  needs free space for its copy plus 2 GB, or the run pauses and says so. The copy
  replaces the original at the same path, so no record changes and sync isn't dirtied
  (`contentHash` covers media ids only). It replaces it only if it has a picture, kept its
  sound, is within 1% (or half a second) of the original's length, and is at most 80% of its
  size; otherwise the original stays. The swap is `FileManager.replaceItemAt`, so a crash
  leaves one file or the other. The recording date is carried over explicitly, since an
  export stamps the new file's header with the export time.
- The first pass over a journal is asked for, on the Storage page, because it's long and best
  done plugged in. After it, new videos are re-saved as they arrive, when the app becomes
  active. A failed export isn't recorded, so it's tried again; a settled answer (not worth it,
  or not good enough) is, in `VideoShrinkLedger`, so each video is worked on at most once.
- Photos are untouched. They were never the problem, and re-encoding them would cost quality
  for little room.
- The import's source folder is cleaned up only on request, and only file by file: a photo or
  video in Documents goes if the media store holds a byte-identical copy (same size, then the
  same SHA-256). Text files always stay, as does anything without a proven copy.

**Consequence:** "the original is never replaced" no longer holds for video. The full-size
original is gone once its copy is swapped in. Videos that came from the Photos library are
still there at full size; videos that came from anywhere else exist from then on at 1080p.
That is the trade the user asked for, and it's made visibly, behind a confirmation that says so.

---

## Planned — decided, not yet built

### ADR-015 · Compress media on device
**Status:** Planned (before media ships)

Server-side compression means uploading an 800MB original to get 80MB back — backwards for
the bandwidth-constrained case that motivated it, and it ships private journal media to a
server with no other reason to see it.

**Decided:** `ImageIO` for photos, `AVAssetExportSession` for video, on device. Keep
`/compress/*` as a fallback for formats iOS handles poorly.

---

## Deferred — additive later, nothing at risk now

| ADR | Decision | Why deferring is safe |
|---|---|---|
| **009b** | Background `URLSession` for large uploads | Only bites when video ships; foreground-only uploads are fine for photos. Note it conflicts with the blanket async/await plan, so revisit deliberately. |
| **013b** | Per-destination media upload state | Only meaningful with a second destination live. Additive optional fields. |
| **014** | Durable outbox / automatic background retry | Partially landed: `TranscriptionCoordinator` is a real queue with persisted backoff (`nextTranscriptionAttemptAt`) that drains on launch, on becoming active, and after a recording. What's still deferred is *background* execution — it only runs while the app is in the foreground. Sync remains user-initiated with a visible Retry, which loses nothing given ADR-004. |
| **018b** | Orphan-file reaper on a schedule | `reapOrphans` is implemented; wiring it to launch is a one-liner whenever it matters. Slow harm. |
| **019b** | On-device STT fallback (`SFSpeechRecognizer`) | ADR-002 already prevents the data loss. This is a convenience upgrade. |
| **021** | `.gitignore` | Done, but noting it was over-weighted in review: `DerivedData` lives outside the project directory by default, so there was no history-bloat time bomb. |
| **022b** | Biometric lock | Deferrable. The *storage encryption* choice is not, and is settled under ADR-022. |
| **024** | Archive / retention / pruning UI | Additive, no migration. One caveat: "multiple drafts per day" was *not* deferrable and is settled in ADR-006. `TranscriptionCoordinator.releaseTranscribedAudio(olderThan:)` exists but is **deliberately never called automatically** — deleting original recordings is irreversible, and a user unhappy with a transcript may want to hear the audio again. That belongs in settings as an explicit choice, not in a silent launch task. |

---

## Notes on evolving this

**Editing `SchemaV1` is still permitted** — nothing has shipped, so there is no installed base
to migrate. `nextTranscriptionAttemptAt` was added to `AudioCapture` this way. The rule in
ADR-008a bites the moment a build reaches a device with real entries in it; from then on, new
version, new stage, no exceptions.

---

## Rejected — considered and declined

### ADR-012-alt · Raw strings everywhere as a blanket rule
**Rejected.** The review over-weighted enum-predicate fragility as though it forced a
schema decision. It does not: fetching and filtering in Swift is free at journal scale and
needs no migration. Raw storage was adopted (ADR-012) because it is cheap and the queues are
real, not because there was no escape hatch.

### ADR-014-alt · Build the outbox up front
**Rejected for v1.** A persisted job queue with backoff was presented as a must-have because
"sync whenever" is a headline promise. But user-initiated sync plus lease recovery
(ADR-004) plus a visible Retry button loses nothing. The queue is a convenience feature and
its fields are additive.

### ADR-023 · A `SyncDestination` protocol before a second destination exists
**Rejected.** The review recommended abstracting destinations before writing the Notion
implementation. That is speculative indirection for a project with exactly one destination
and no second one planned — and an abstraction designed against one implementation is
usually the wrong one.

**Instead:** a concrete `NotionAPI` protocol (for testability, not portability), and a
naming discipline — destination-neutral plumbing keeps neutral names (`SyncState`,
`SyncPhase`, `DraftStore`), so extraction stays possible when a real second destination
arrives and its shape is known. The unused `SyncTarget` cases cost nothing and stay.

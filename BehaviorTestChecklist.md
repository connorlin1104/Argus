# Tier 2 Behavior Classification — Manual Test Checklist

Work top to bottom. Steps 1–2 need the Tesla drive connected (or clips otherwise reachable). Step 7 needs it unplugged, so do it last before the final re-run. Analysis runs automatically (at launch and after an import) — there is no longer an "Analyze Behaviors" button; to force a re-scan, use the scan button on the Videos tab.

## 1. Backfill the library

- [ ] Connect the Tesla drive and launch Argus
- [ ] Analysis starts on its own at launch (no Settings button any more): watch the "Analyzing videos…" banner on the Events tab
- [ ] Wait for it to finish (expect minutes for a big library, similar to the original import analysis)
- [ ] When done, note whether any alert appeared and what it said

**Pass:** scan completes without errors. If an alert reports skipped clips while the drive IS connected, that's a bug — tell me the message.

## 2. Chips on the events list

- [ ] Go to the Events list and find an event you know had a person on camera (one tagged Approached or Touched is a good bet)
- [ ] Look under/next to the tag chip for new smaller chips: mint **Walked by**, cyan **Approached**, indigo **Inspected**, teal **Paced**, brown **Returned**
- [ ] On an event tagged **Approached**: confirm there is only ONE Approached chip, not two
- [ ] Find an old event with no person footage (or one whose clips weren't rescanned) — it should look exactly like before, no new chips

**Pass:** chips appear on person events, never duplicate the tag, and untouched events are unchanged.

## 3. Detail view + Evidence PDF

- [ ] Open an event that got behavior chips
- [ ] In the metadata card, look for a new **Also noted** row listing the behaviors (e.g. Walked by, Inspected). The tag should NOT be repeated in this row
- [ ] From the same event, export the **Evidence Package** (share menu)
- [ ] Open the PDF and check the metadata table for the same **Also noted** row with the same values

**Pass:** both surfaces show the row, values match, no tag duplication.

## 4. Behavior filter

- [ ] On the Events list, open the filter menu (toolbar)
- [ ] Confirm a new **Behavior** picker exists below the Tag picker, with options All / Walked by / Approached / Inspected / Paced / Returned
- [ ] Pick a behavior you saw chips for in step 2 — the list should narrow to only those events
- [ ] Pick a behavior you have NO events for — the list should go empty (not crash, not show everything)
- [ ] While a behavior filter is active, also type something in the search box — both filters should apply together
- [ ] Set Behavior back to **All** — full list returns

**Pass:** filter narrows correctly, combines with search, resets cleanly.

## 5. Search (keyword + AI)

- [ ] In the Events search field, type `walked by` (don't press Return) — events with the Walked by chip should match as you type
- [ ] Clear it, type `paced` — same for Paced events
- [ ] Now type a natural phrase like `someone who came up close and paused` and press **Return** to run the AI search — events with Inspected/Approached behaviors should rank in the results
- [ ] Clear the search and confirm the full list comes back

**Pass:** both typing and Return-search surface behavior events.

## 6. Summary prose

- [ ] Find an event whose summary is still a placeholder (or thin auto text), whose clips were rescanned in step 1
- [ ] Let its summary regenerate (open it, or wait for the auto-summary pass)
- [ ] Read the new summary — it should mention the movement in plain words (walked past, came close and paused, left and came back) and should NOT invent actions that aren't in the chips
- [ ] Spot-check 2–3 old events that already had good summaries — their text must be byte-for-byte unchanged

**Pass:** placeholder summaries gain movement language; good summaries untouched.

## 7. Detached drive (graceful wait)

Analysis is automatic now — there's no "Analyze Behaviors" button — so this
checks that unreachable footage degrades gracefully instead of erroring.

- [ ] **Unplug the Tesla drive**, then quit and relaunch Argus (the resume pass runs at launch)
- [ ] Watch the Events tab: events whose clips live only on the unplugged drive should stay in their pending / **Incomplete** state — Argus quietly waits for the drive
- [ ] Confirm no error alert fires and no false "no activity" summary gets written for those events

**Pass:** unreachable footage is left for later, never marked analyzed-empty, no crash or error.

## 8. Idempotence (final re-run)

- [ ] Reconnect the drive. The clips become reachable again, so either relaunch (the resume pass re-queues them) or open the **Videos** tab and use the scan button to force a re-scan
- [ ] Wait for analysis to finish
- [ ] Re-check one event from step 2: chips should be the same (no duplicates), plates unchanged, summary not rewritten

**Pass:** second run changes nothing visible.

---

**If a clip misclassifies** (e.g. someone clearly walked past but no Walked by chip): note the event, what the person actually did, and what chip you expected. The thresholds are TUNING constants in `BehaviorClassifier.swift` and easy to adjust.

**Commit message when everything passes** (no quotation marks):

```
Add tier 2 behavior classification with chips, filtering, search, summary facts, and settings backfill
```

# Exercise 8: The crash report, live — Solution

## Part 1: the example (watermark 5 s, output mode `append`)

When I ran the example, the **operations team was not served**:

- On-call engineer: p95 = 6.9 s → **served**
- Operations team: only 547 of 630 rows correct (86.8 %, needs ≥ 99 %) → **not served**
  - 49 problems were missing
  - 34 problems had a wrong count

**Why:**

- The example waits only 5 s for late records, but late records can be up to 30 s late.
- After the watermark passes, Spark writes the interval once and drops its counts.
- Crashes that arrive after that are thrown away, so some counts are too low and some problems
  are missing.
- Example from my run: `user_1096`, 17:29:30-17:29:40 → report: none, truth: 3 (one crash
  arrived 27 s late).
- All alerts of an interval came together about 6.4 s after the interval ended
  (5 s watermark + time until the next micro-batch).

## 1. My decision: architecture B — alert early, correct later

```python
def start_query():
    records = read_stream().withWatermark("event_time", "30 seconds")   # wait for late records (up to 30 s late)
    return write_alerts(crash_report(records), mode="update")           # alert as soon as count > 2, new version when it changes
```

**Why I chose B:**

- One stream can serve both teams.
- I set the watermark to **30 s** because records are at most 30 s late. So no late crash is
  lost, and the final count is correct for the operations team.
- I use output mode **`update`**. Spark writes an alert as soon as a user has more than 2
  crashes. The on-call engineer doesn't have to wait for the watermark.

**What it costs:**

- **The operations team waits for the final number.** The on-call engineer gets the alert right
  away. The final count is only fixed about 30 s after the interval ends, when no late crash can
  change it anymore.
- **Every reader of `crash_alerts` must handle more than one message per key.** The same key
  (interval + user) can come again:
  - as an **update** (a new count), or
  - as a **repeat** (the same micro-batch written again after a crash).

  So the pager keeps the **first** message per key (one page per problem), and `ops_view` keeps
  the **latest** message per key.
- **The alert and the report can show different counts, but always for the same problems.** A
  page can say 3 crashes while the final report says 5. A count can only go up, so there are no
  extra problems: everything that was paged is also in the report.
- **Spark keeps more state.** Each interval stays open for 30 s instead of 5 s (see below).

## 2. My query in Spark

**How it works:**

- Spark runs my query in **micro-batches**. Each micro-batch reads the new Kafka records, updates
  the count per (10-second interval, user) and writes the changed rows to `crash_alerts`.
- These counts are the **state**. Spark keeps them between micro-batches and saves them in the
  **checkpoint**, together with the Kafka offsets (where it stopped).
- The **watermark** = latest event time seen − 30 s. When an interval is older than the
  watermark, Spark closes it and drops its state.

### Screenshot `ui-runs.png` — the two runs

My check made two runs of `crash_alerts`:

| Status | ID | Run ID | Latest Batch |
|---|---|---|---|
| FAILED (simulated crash) | `b64322b2-e380-492e-ac0b-1a1b66217a09` | `90ef8845-…` | 79 |
| FINISHED | `b64322b2-e380-492e-ac0b-1a1b66217a09` | `3f4ecbfd-…` | 223 |

What I see:

- The **ID is the same**, only the **Run ID** is new. So it is the same query, just restarted.
- The restart **reused the checkpoint**: the Kafka offsets and the state (open counts). That's
  why the batch numbers go on (up to 223) and don't start again at 0.
- The crash happened after micro-batch 79 was written to Kafka, but before it was marked as done
  in the checkpoint. So the new run wrote this micro-batch again → **6 repeats**.

**Which architecture of Exercise 7 does the checkpoint behave like?**

- Like **A — State file**: Spark saves where it stopped in a small file *after* writing.
- If it crashes between writing and saving, the last batch is written twice (at-least-once).
- My readers then remove these repeats by key, like the view in architecture C.

### Screenshot `ui-delay.png` — why my alert delay is what it is

Numbers from the newest run (last 100 micro-batches):

- **Batch Duration:** about **0.6 s** per micro-batch (median 635 ms, max 694 ms)
- **Global Watermark Gap:** about **30.7 s** (30.3–30.8 s) = my 30 s watermark + less than one
  micro-batch

What this means:

- In output mode `update`, the watermark does **not** delay my alerts. An alert is written in the
  first micro-batch (~0.6 s) where the count reaches 3.
- That's why my **p50 is −1.3 s**: half of the problems were paged *before* their interval was
  even over.
- My **p95 of 17.7 s** comes from late records. If a user's 3rd crash arrives late (up to 30 s),
  I can only page when that late record arrives. It is still under the 20 s limit.
- For comparison: in the example (`append`), every alert waited for the watermark, so the delay
  was always about 6.4 s.

### Screenshot `ui-state.png` — what my query keeps and loses

Numbers from the last 100 micro-batches:

| | My query (B, watermark 30 s) | Example (watermark 5 s) |
|---|---|---|
| Total state rows | ~1,900–2,600 (median 2,305) | ~400–1,100 (median 683) |
| Late rows dropped by watermark | **0** | 185 |

- **What I keep:** every interval for 30 s after it ends, so about 3× more state rows than the
  example.
- **What I lose:** nothing. **0 late rows were dropped**, because no record is more than 30 s
  late.
- The example keeps less state but drops late rows, and that is exactly why its report was wrong.

## 3. The pager

In my run the pager got **865 messages** and made **665 pages**. It ignored:

- **194 updates**: a new count for a problem that was already paged. Architecture B writes a new
  version every time the count changes (output mode `update`).
- **6 repeats**: the micro-batch that was written again after the simulated crash (the checkpoint
  is at-least-once).

**Without its `if`:**

- The on-call engineer would get **865 pages for 665 problems**.
- That's **200 extra pages** for problems he already knows about: one for every new count and one
  for every repeat.

## 4. The output of `check_all`

```
THE CHECK: 260,000 log records in 130 s, 13,015 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 665 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 -1.3 s · p95 17.7 s       MET
    (negative: paged before the interval was over)
  problems paged                                        665 of 665 (100.0 %)
  messages in crash_alerts → pages                      865 → 665
    ignored: repeats (written again after the restart)  6
    ignored: updates (a new count, same problem)        194

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             665 of 665 (100.0 %)          MET
    missing: a problem not in the report                0
    wrong count                                         0
    extra: in the report, but not a problem             0
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 17.7 s, needs ≤ 20 s) · operations team served (100.0 % correct, needs ≥ 99 %)
```

**Both teams are served.**

Screenshots: `ui-runs.png`, `ui-delay.png`, `ui-state.png`.

# Exercise 9: The dashboard, on demand — Solution

## 1. My design

The two panels have different problems:

- **Crash report = finding.** The example scans 2,172,978 values to find only 10,702 rows.
- **Error rate = counting.** The example reads and counts all 2,120,000 records.

So I did not use the same feature for both. Both panels use the same table `logs`.

| Panel | When does the work happen? | Pinot features |
|---|---|---|
| crash report | at **query time** | text index on `content`, inverted index on `severity` |
| error rate | at **write time** | star-tree index on `interval_start` and `status` |

I also added the column `interval_start` (the start of the 10-second interval) with an ingestion transform, because
both queries group by it.

**Why indexes for the crash report:**

- Only a few rows are severe crashes.
- With the two indexes, Pinot reads only the rows that have the word "crash" and are High or Critical.
- Counting in advance does not help much: one interval has about 650 severe crashes from about 500 users, so one
  stored count would replace only one or two rows.

**Why a star-tree for the error rate:**

- There is nothing to search, because every record counts.
- There are only 3 statuses per interval, so many records become very few rows. The star-tree already has these counts.
- The consuming segments have no star-tree yet, so Pinot still reads them record by record (240,000 of the 240,210
  records in my check).
- This does not grow with the log: there are 4 consuming segments with at most 100,000 records each.

### The alternative I rejected: a rollup table for the error rate

I also tried a second table, `logs_rollup`, with one row per interval and status (section 8 of my notebook). It also
met all requirements:

| Error rate | Star-tree (my design) | Rollup table |
|---|---|---|
| p95 with 50 screens | 13 ms | 9 ms |
| Records touched per query | 240,210 | 384 |
| Time to read the topic | 26 s (2,240,000 records) | 50 s (2,360,000 records) |

Why I kept the star-tree:

- The rollup table was 4 ms faster, but both are far below the limit of 100 ms.
- With the rollup table, Pinot has to read the topic twice.
- I would have a second table to look after.

### What it costs

- **Storage:** `logs` stores all 2,360,000 raw records. The sealed segments need 235 MB.
- **Work when records arrive:** Pinot has to keep the two indexes up to date and build the star-tree when it seals a
  segment.
- **A new panel, crashes of any severity:** I do not have to change the table. I only remove `AND severity IN (...)`
  from the query.
- **A new panel, counts by another column** (for example `source_ip`): the query works, but it reads all records. To
  make it fast, I would have to add the column to the star-tree.

## 2. Inside Pinot

### `ui-stats.png`: how much less work

I took the crash report, because it gained more.

| Crash report | Example | My design |
|---|---|---|
| Values scanned to find the rows | 2,172,978 | **0** |
| Records read | 10,702 | 14,733 |
| Records touched in total | 2,183,680 | **14,733** (about 148 times less) |
| Time alone | 794 ms | 15 ms |

- The numbers in the table are from `check_all`.
- I took the screenshot after it, with more records in the topic, so it shows 18,764 records and 22 ms.
- The stats table was too wide for one picture, so its right part is at the bottom.

### `ui-plan.png`: which operator does it

- `FILTER_TEXT_INDEX` finds the rows with "crash". It saves most of the work, because the example has to check every
  text with a regular expression.
- `FILTER_INVERTED_INDEX` finds the rows with High or Critical.
- `FILTER_AND` keeps only the rows that are in both.

### `ui-segment.png`: where Pinot remembers how far it has read

- Pinot saves the Kafka offsets in each segment.
- The segment in my screenshot has the records of partition 0 from offset 0 to 100,000.
- This is like **architecture B of Exercise 7 (the lake is the truth)**: the position is saved together with the data,
  and there is no extra state file.

### Why late records count without a watermark

- Pinot never closes an interval.
- A late record is just one more row with an older `interval_start`, and the next query counts it.
- In Exercise 8, Spark had to delete its counts at some point, so I needed a watermark there.

What it costs compared with Exercise 8:

- Pinot computes the panels again for every refresh, even if nothing is new. Spark only updates its counts.
- Pinot has to keep all the records, and not only the open counts.
- A number is never final, because a late record can still change it.

## 3. The output of `check_all`

```
THE CHECK: Pinot read the topic (2,240,000 records before the check) into logs in 26 s;
           then 120,000 live records in 60 s, 6,019 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           134 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 13 ms · p95 24 ms             MET
    time per answer alone (one query, nothing else running) 15 ms
  error rate: time per answer, 50 screens refreshing        p50 6 ms · p95 13 ms              MET
    time per answer alone (one query, nothing else running) 3 ms

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   14,733                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           14,733
    values read to count them (aggregate)                   29,466
  error rate: records touched per query                     240,210                           MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           240,210
    values read to count them (aggregate)                   480,630

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.1 s · p95 0.1 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  134 of 134 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       4 ms                              MET
  which IP addresses caused the most vulnerability alerts?  187 ms                            MET

COST: what the tables store
  logs: rows                                                2,360,000
  logs: size of its sealed segments                         235 MB

RESULT: fast · scales · fresh · correct · new questions answered
```

**My design meets all requirements.**

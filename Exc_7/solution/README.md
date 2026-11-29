# Exercise 7: From the log to the lake

## Part 1: Why the example fails

The example job reads the topic from the beginning every time (`read_new(None)`) and writes straight into the lake. After the first run the lake has all 2,000,000 records and the checker passes. The second run copies the same 2,000,000 records again, so the lake now has 4,000,000 records and the checker fails with 2,000,000 duplicates. The job does not remember where it stopped.

## 1. My decision

I chose **architecture B: the lake is the truth.**

```python
def run_once():
    start = lake_position()             # where did the last run stop? (read from the lake)
    new = read_new(start)               # read what is new
    run = write_files(new, STAGING)     # write into STAGING first
    publish(run)                        # then move it into the lake in one step
```

Why B:

- **There is only one place that says what is loaded: the lake itself.** Every record keeps its Kafka partition and offset, so the job can always see where it stopped (highest offset + 1 per partition). There is no second copy of this information that can disagree with the lake.
- **Readers never see half a run.** The job writes into STAGING, which readers never look at. Only when all files are written, `publish()` moves the folder into the lake with one rename. A rename is a single step: either the whole run is in the lake, or none of it.
- **A run that stops is harmless.** If a run stops while writing or after writing, nothing has reached the lake yet. The next run reads the same position from the lake, deletes the leftovers in STAGING and simply does the work again.

Why not the others:

- **A (state file):** writing the files and saving the state are two separate steps. If the job stops between them (situation 5), the files are already in the lake but the state file still has the old position, so the next run copies the same records again and creates duplicates. If it stops while writing (situation 4), half a run is already visible in the lake.
- **C (remove duplicates when reading):** the lake really contains duplicates, and every reader has to use the dedup view. That costs time on every read, and a reader who forgets the view gets wrong numbers.

The price of B: the job has to read the lake at the start of every run to find its position. For our lake this is very fast, because it only reads the max offset per partition.

## 2. My result

All five situations pass. After every finished run the lake has 0 duplicates and 0 missing records.

- **1 to 3:** the first run copies the 2,000,000 records. The second run only copies the 100,000 new ones. The third run finds nothing new and does nothing (0.1 s).
- **4 (stops while writing):** some files were written, but only into STAGING, so the lake did not change. Right after the stop the lake is just 100,000 records behind ("not loaded"), which is not an error. The next run starts from the same position and loads them.
- **5 (stops after writing):** all files were written, but `publish()` never ran, so again the lake did not change. The next run deletes the old STAGING folder, writes again and publishes. No duplicates.

## 3. Output of `check_all`

```
situation                                 in lake  duplicates  missing  not loaded    run  check
-----------------------------------------------------------------------------------------------
1 first run                             2,000,000           0        0           0   6.7s  PASS
2 new records arrive, run again         2,100,000           0        0           0   2.8s  PASS
3 nothing new, run again                2,100,000           0        0           0   0.1s  PASS
4 run stops WHILE writing: right after  2,100,000           0        0     100,000         PASS
  ... then the next run                 2,200,000           0        0           0   2.8s  PASS
5 run stops AFTER writing: right after  2,200,000           0        0     100,000         PASS
  ... then the next run                 2,300,000           0        0           0   2.9s  PASS
-----------------------------------------------------------------------------------------------
Exactly once after every run: YES
```

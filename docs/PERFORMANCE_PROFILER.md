# Performance baseline profiler

The first profiler build measures existing behavior before changing performance algorithms. Open Server → Performance Profiler to view/copy native metrics or reset the native baseline. Foreground collection is enabled by default for this baseline build; switch it off for overhead comparisons. The profiler retains bounded aggregate native statistics in memory, not individual events, URLs, file contents or credentials. Authorized ChatGPT diagnostics with the existing inspect_ui permission include performance_profile, including one bounded read of current-document scroll counters.

## Measurements
- Actual ContextPort process cumulative user/system CPU time (getrusage), interval CPU percent of one core, resident bytes, physical footprint and virtual memory (Mach task_info), peak sampled footprint and thermal/low-power state. WebKit child CPU and RAM are not included; these are not whole-device metrics.
- Display-link callback timestamp gaps and slow gap counts, one-second main-actor sampling lateness. These are responsiveness proxies, not compositor FPS or a definitive stall trace.
- Existing read-only WebKit callback latency/failures; existing command-observer wall wait (includes idle/stability time); actual command snapshot execution count, total/mean/max milliseconds measured inside JavaScript. No extra periodic DOM scan is introduced.
- Existing scroll guard evaluations, follow ticks and optimization passes: count, total/mean/max duration and whether their three timers are scheduled. Page-world counters are reported for the current document only and reset on a new document, not on native baseline reset. They run with the existing scroll routines, including when native collection is disabled; no additional timer. These page-reported measurements are not security evidence.
- Receipt ledger read/decode and encode/write duration, bytes, errors and effective throughput; this is application-level ledger throughput, not a device disk benchmark. Existing atomic storage semantics retained.
- Command claim-to-completed-result timing, including any approval delay, separate from actual WebKit and DOM timing.

The bounded native timing histograms are bucketed; the last bucket is overflow. The CPU percent metric uses the same buckets interpreted as percentages. Empty samples are not evidence of good performance. Collection adds a display-link callback, one sample per second, and lightweight counters. The optional live report formats JSON once per second only while the profiler panel is visible. Compare with collection disabled, and use repeated same-workload runs. Current implementation does not trace individual WebKit processes, measure GPU utilization or capture exact compositor FPS, and does not instrument every subsystem yet.

## Device acceptance
1. Install the profiler-enabled IPA and use a saved long conversation normally; scroll repeatedly, allow watcher idle delay to expire, stream a response, run an approved command.
2. Request ordinary diagnostics from the authorized chat with inspect_ui permitted; verify a nonzero foreground sample count and workload-relevant measured counters.
3. Compare repeated workloads with identical features and settings. Use deltas for current-document page counters and reset the native baseline between runs. Report thermal state, build commit and observation duration.
4. Check that command approvals, history scrolling, watcher countdown, agent features and result delivery remain intact. No optimization claims until device data is measured.

## Added

- **Performance Speed Mode Toggle**: Added a `Streaming | End-to-End` speed calculation toggle in the Performance tab control bar (persisted via `@AppStorage("performance.speedMode")`):
  - **Streaming**: `output_tokens / (last_ms - first_ms)` (decode speed after first token).
  - **End-to-End**: `output_tokens / (last_ms - request_ms)` (effective speed including pre-first-token wait and hidden thinking, using the same `< 300s` sanity guard as TTFT).
  - Switching updates the chart, summary card, Details table, Speed sorting, and CSV export (`e2e_speed_median_tok_s`) immediately without re-querying the database.

## Fixed

- **Dashboard Window Minimum Size & Proportion**: Adjusted the dashboard window `minimumContentSize` to `960 × 750` (and `defaultContentSize` to `1040 × 780`), preserving the ~1.28:1 landscape ratio while keeping the full 24pt bottom margin on Performance and Analysis views.
- **Strict Concurrency & Security Hardening**: Resolved strict concurrency data races, hardened WebView/database boundaries, and allowed `about:` and `blob:` subframes during DeepSeek sign-in.

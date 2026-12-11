## Added

- **ChatGPT Dual-Window Quota (5h & Weekly)**: `CodexQuotaClient` now parses both `rate_limit.primary_window` (5h) and `rate_limit.secondary_window` (Weekly) from `/backend-api/wham/usage`, falling back to `reset_after_seconds` when `reset_at` is omitted. Both windows are displayed in the menu bar popover and Dashboard Plans view, and each triggers independent low-quota and reset notifications.

## Changed

- **ChatGPT Plan Naming**: Restored the default quota row name from `Codex Plus` / `Codex <Tier>` back to `ChatGPT Plus` / `ChatGPT <Tier>` (and `ChatGPT` in Dashboard Plans).
- **Consistent Claude Model Display Names**: Restored the `Claude ` brand prefix in `ModelName.display` (e.g. `Claude Opus 5.5`, `Claude Haiku 5.5`) so all providers follow the same `Brand + Series/Version + Variant` convention.
- **Cleaner Popover Quota Headers**: Removed the orange low-quota warning triangle icon next to plan names in the menu bar popover; refresh error indicators remain unchanged.

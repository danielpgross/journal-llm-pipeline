# Journal analysis profiles

Start an interactive Pi branch using the journal analysis launcher. Paste one of these profiles as the first user message, or ask a free-form question. Keep the snapshot unchanged; the profile is not part of the system prompt.

| Profile | Use it to… |
| --- | --- |
| [Main themes](main_themes.md) | Identify dominant, secondary, and emerging themes. |
| [Blind spots](blind_spots.md) | Test assumptions, contradictions, patterns, and missing perspectives. |
| [Future direction](future_direction.md) | Identify next steps grounded in values, constraints, and goals. |
| [Intellectual expansion](intellectual_expansion.md) | Explore mental models, alternative views, and new reading. |
| [Factual audit](factual_audit.md) | Flag checkable claims for manual verification outside Pi. |
| [Longitudinal progression](longitudinal_progression.md) | Trace turning points, continuity, reversals, and recording gaps. |
| [Integrated synthesis](integrated_synthesis.md) | Paste selected findings from earlier branches and compare them against the corpus. |

## Parallel branches & prompt caching

Launch branches together to reuse the shared corpus prefix at a lower input cost on cache hits (Grok 4.7 caches identical prefixes automatically with a 75% cached-read discount and no write surcharge; when using `--backend bedrock`, keep branches within Bedrock's 5-minute cache window).

1. Launch **Branch 1** (e.g., Main themes), send the profile, and wait for its response to start streaming.
2. Immediately launch **Branches 2–4** in separate terminal tabs. Use the **exact same snapshot, backend, and model** and keep launch settings unchanged. Send a different profile in each tab so each request can reuse the warm corpus prefix.
3. Explore follow-ups independently in each tab. Use Integrated synthesis later if you want to compare selected findings.
4. Manually save worthwhile outputs to `~/Library/Application Support/JournalAnalysis/reports/`, outside iCloud Drive. The analysis sessions are not saved automatically.

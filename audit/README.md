# Audit trail

The verification work's running record, kept out of the repository root:

| File | What it is |
|---|---|
| `REPORT.md` | The full verification report: one row per step with the command and its raw output, plus the phase sections (B–G). |
| `QUESTIONS.md` | The questions raised during the work and their rulings (Q19, Q27–Q32, …), cited by ID across the decision log and the report. |
| `ram_history.md` | The append-only hourly memory history (one line per entry). New entries are appended here. |

None of these is a build input: the gates read `white_papers/final/` and `docs/`.

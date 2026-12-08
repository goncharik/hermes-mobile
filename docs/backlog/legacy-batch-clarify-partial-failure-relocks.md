---
worth: maybe
where: HermesKit/Sources/HermesKit/Features/ChatFeature.swift (`answerClarify`, legacy batch)
added: 2026-12-08
---
# a partly sent legacy batch clarify is re-raised as if nothing landed

A legacy batch clarify sends one `clarify.respond` per question, in order. If a later call throws, the
earlier locks already landed, but #204's re-raise brings the card back with every question editable, and
a retry sends every `question_id` again (possibly with different answers). A timeout on the final call
may even have completed the request before the card comes back (the retry then fails or is ignored).

Fix: track the acknowledged prefix while sending and re-raise with it as `lockedAnswers`, so the retry
re-sends those locks unchanged. Before #204 the card was simply gone, so this is still a strict
improvement. Only agents up to v2026.9.11. Surfaced by the Codex review of #204 (round 2).

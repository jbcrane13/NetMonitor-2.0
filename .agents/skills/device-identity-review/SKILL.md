---
name: device-identity-review
description: Review NetMonitor device identity, matching, and Mac-to-iPhone companion changes against ADR-022 and their downstream consumers.
---

# Device identity review

Use for changes to discovered or saved device names, makers, models, MAC matching, or the companion identity payload. Read `docs/ADR.md` (ADR-022) and `docs/Companion-Protocol-API.md` first; they define the current contract. Treat old PR comments as leads, then check the proposed code.

Trace each changed identity value and its source from discovery through `DiscoveredDevice`, the scan merge, saved `LocalDevice`, companion encoding/decoding, and the iOS and macOS consumers. Check that a lower-ranked or earlier guess cannot displace a stronger later value, and that a stale value cannot survive a conflicting maker or MAC. Keep `hostname`, `friendlyName`, `manufacturer`, and MAC-prefix `vendor` distinct. If a field moves, search every consumer of the old field, including type inference, matching, UI detail, alerts, and exports. Review both platforms and the legacy companion fields alongside the `inventory.v1` identity payload.

Exercise at least one counterexample for each affected boundary: a name present only as a friendly name; an IP reused by a different MAC or device name; a private MAC that rotates; and an early hostname guess contradicted by later discovery. Assert the resulting user-visible identity or saved-row selection, rather than only the intermediate merge value. Run the repository's relevant focused tests under its current test policy.

Evidence for this review path: [PR #440](https://github.com/jbcrane13/NetMonitor-2.0/pull/440#discussion_r4650408596) found an early guess surviving a maker conflict; [PR #477](https://github.com/jbcrane13/NetMonitor-2.0/pull/477#discussion_r4657183834) found type inference still reading hostname after friendly names were separated; [PR #481](https://github.com/jbcrane13/NetMonitor-2.0/pull/481#discussion_r4658427140) found the legacy companion feed dropping a friendly name. These reviews informed this checklist; they do not by themselves establish a defect in the current head.

# Private read projection

Add a local recent-read relation independent of the library. Identify a visit by owner and canonical article, with article ID fallback. Retain only the last visit timestamp, sufficient title/source metadata and references to reopen. No full body, cookies, tokens, text snippets, or account email. Use URLComponents to normalize the host, fragment and tracking variants without lowercasing a case-sensitive path or query. The legacy general-purpose key lowercases the entire URL, so it is unsuitable for suppressing stories. Last-visit order is independent of savedAt, progress and rank.

A reader visit updates the same entry. Mark unread, remove from history, clear history, sign out and account erasure retire the corresponding local records. A library deletion must not leave a dead link to private content. Active scope changes invalidate old projections. The legacy library activity map is not a record of unsaved visits.

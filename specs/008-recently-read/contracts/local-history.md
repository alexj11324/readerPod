# Local contract

- Input: a visible, readable article for the current account, or an intentional mark-read. No view impressions or negative feedback.
- Output: a private membership check for recommendation presentation and descending, reopenable rows for the current account. Never mutate the source feed.
- Reopen: prefer a matching live library entry, otherwise use the existing transient public web preview; do not create a new saved item.
- Mark unread or clear: remove local membership and recency. All normal eligibility checks (artwork, personalization and dismissals) still apply.
- Exports: add a Recently Read section in Markdown and a recently_read array in JSON, excluding credentials, account keys and other owners. No wire/API changes.

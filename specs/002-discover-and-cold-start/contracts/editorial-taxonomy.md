# Editorial metadata v3

ReaderPod maintains an original bilingual vocabulary. [IPTC Media Topics](https://iptc.org/standards/media-topics/) informs the subject hierarchy, [IAB Content Taxonomy](https://iabtechlab.com/standards/content-taxonomy/) the separate descriptive dimensions, and [SKOS](https://www.w3.org/TR/skos-primer/) the distinction between stable concepts and localized or alternate labels. These are design references. No external classification IDs or conformance claims are implied.

## Data and display

- The Worker and Django Jev use article_intel_v3 from backend/apps/discovery/editorial_topics.json. Each assessment can have zero or one primary topic and up to two secondary topics. The minimum topic fit is 0.55 and secondary probability is 0.22. Keep existing v2 decisions and preference slugs. Classic longform remains a legacy curation tag. The separate on-demand library classifier is unchanged.
- Card topics combine subjects and feed terms. The Worker merges up to five. The app can save these as library tags. Queue and Inbox preview up to three with overflow. This release leaves native rendering and manually saved tags alone.
- Private implementation detail in public catalog rows only — ranking_features.editorial_facets holds version editorial_v3, up to five subtopics and five entity IDs. Scan public title before summary. Never infer a person from a surname or assign a topic based only on its source. Aliases are curated, not exhaustive. Blank results are valid. Do not export these fields to recommendation explanations or overwrite manually reviewed facets.
- Related ranking adds 0.35 per shared subtopic up to 0.70 among eligible candidates. This cannot independently admit a work. Entities do not influence ranking.
- Keep individual triage decisions, scores and model evidence off user-facing tags. See [Apple layout](https://developer.apple.com/design/human-interface-guidelines/layout) and [Material chips](https://m3.material.io/components/chips/guidelines) for hierarchy and task-oriented controls. Numeric display budgets are ReaderPod choices.

## Backfill

Queue an operator message with kind editorial_backfill, runId (unique ASCII letters, digits, dash or underscore), cursor empty and step zero. Only the Worker can POST /v1/discover/catalog/editorial-backfill with a UUID cursor or empty string. Each transaction re-reads at most 250 eligible records under lock. Pages run sequentially. No new model or scraping requests are made by this job. A replay can undercount updated rows if the prior response was lost after commit. Verify coverage using PostgreSQL and discover/editorial-backfill/<runId>/complete.json. New and updated content continues through the ingestion paths. Updating the Jev question version may re-evaluate daily candidates within the normal shared budget.

# Public directory contract

- `GET/HEAD /reading-lists` and `/reading-lists/<registered-slug>` serve HTML 200 through the existing SEO surface, canonical HTTPS with no trailing slash; HEAD body empty. Unknown namespace paths 404. No new `/v1` API or writes.
- Each record is a static editorial object: slug, title, description, heading, lead, source label/URL, distinct source notes, dated original links (title, publisher, HTTPS URL, editorial note), reading guidance, lastModified ISO date. HTML text/URL attributes escaped. Source URLs are not fetched by Worker or embedded. No article body or account/identifier.
- Hub links and machine indexes are generated from the same finite list. Existing pages retain previous canonical and substantive lastmod. Tests verify controls, new paths, title/description, copy/metadata, non-registered paths and no network path.
